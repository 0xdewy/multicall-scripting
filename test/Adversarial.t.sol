// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";

contract AttackTarget {
    uint256 public total;
    uint256 public calls;

    function add(uint256 value) external payable returns (uint256) {
        total += value;
        ++calls;
        return value + 1;
    }

    function forbiddenUnderStatic(uint256 operation) external {
        assembly ("memory-safe") {
            switch operation
            case 0 { sstore(0, 1) }
            case 1 { tstore(0, 1) }
            case 2 { log0(0, 0) }
            case 3 { pop(create(0, 0, 0)) }
            case 4 { selfdestruct(caller()) }
            case 5 { pop(call(gas(), caller(), 1, 0, 0, 0, 0)) }
        }
    }

    function revertBytes(bytes memory data) external pure {
        assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
    }

    function caller() external view returns (address) {
        return msg.sender;
    }

    function returnFalse() external pure returns (bool) {
        return false;
    }

    function requireTrue(bool ok) external pure {
        require(ok, "Operation returned false");
    }

    function twoNumbers() external pure returns (uint256[] memory numbers) {
        numbers = new uint256[](2);
        numbers[0] = 42;
        numbers[1] = 77;
    }

    function secondNumber(uint256[] calldata x, uint256[] calldata) external pure returns (uint256) {
        return x[1];
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        return data;
    }
}

contract ReentrantCaller is CallBuilder {
    MulticallScripter immutable executor;
    AttackTarget immutable target;
    uint256 public refunds;
    address replayAccount;
    bytes replayData;
    bool public replaySucceeded;

    constructor(MulticallScripter e, AttackTarget t) {
        executor = e;
        target = t;
    }

    function nested(uint256 n) external returns (uint256) {
        executor.execute(encodeCall(address(target), abi.encodeCall(target.add, (n))));
        return n + 1;
    }

    function refundBatch() external payable {
        executor.execute{value: msg.value}(hex"");
    }

    receive() external payable {
        ++refunds;
        uint256 half = msg.value / 2;
        executor.execute{value: half}(encodeCall(address(target), abi.encodeCall(target.add, (11)), half));
    }

    function setReplay(address account, bytes memory data) external {
        replayAccount = account;
        replayData = data;
    }

    function replay() external {
        (replaySucceeded,) = replayAccount.call(replayData);
        require(!replaySucceeded, "Reentrant signature replay succeeded");
    }
}

contract EchoTarget {
    fallback(bytes calldata data) external returns (bytes memory) {
        return data;
    }
}

contract ForcedEther {
    constructor(address payable recipient) payable {
        selfdestruct(recipient);
    }
}

contract AdversarialTest is Test, CallBuilder {
    MulticallScripter executor;
    MulticallScripterReadOnly reader;
    AttackTarget target;

    function setUp() public {
        executor = new MulticallScripter();
        reader = new MulticallScripterReadOnly();
        target = new AttackTarget();
        vm.deal(address(this), 100 ether);
    }

    receive() external payable {}

    function testFuzz_static_context_blocks_every_stateful_opcode(uint8 op, bool isStatic) public {
        op = uint8(bound(op, 0, 5));
        bytes memory cd = abi.encodeCall(target.forbiddenUnderStatic, (op));
        bytes memory script = isStatic ? encodeStatic(address(target), cd) : encodeCall(address(target), cd);
        vm.expectRevert();
        reader.execute{gas: 150_000}(script);

        bytes memory staticScript = encodeStatic(address(target), cd);
        vm.expectRevert();
        executor.execute{gas: 150_000}(staticScript);
        assertEq(target.total(), 0);
        assertEq(address(target).balance, 0);
    }

    function testFuzz_revert_bytes_bubble_exactly_and_rollback(uint16 length, bytes32 seed) public {
        length = uint16(bound(length, 0, 4096));
        bytes memory reason = new bytes(length);
        for (uint256 i; i < length; ++i) {
            reason[i] = seed[i % 32];
        }
        bytes memory script = bytes.concat(
            encodeCall(address(target), abi.encodeCall(target.add, (42)), 1 ether),
            encodeCall(address(target), abi.encodeCall(target.revertBytes, (reason)))
        );
        (bool ok, bytes memory returned) =
            address(executor).call{value: 2 ether}(abi.encodeCall(executor.execute, (script)));
        assertFalse(ok);
        assertEq(returned, reason);
        assertEq(target.calls(), 0);
        assertEq(target.total(), 0);
        assertEq(address(target).balance, 0);
        assertEq(address(executor).balance, 0);
        assertEq(address(this).balance, 100 ether);

        bytes memory readScript = bytes.concat(
            encodeStatic(address(target), hex"112233"),
            encodeStatic(address(target), abi.encodeCall(target.revertBytes, (reason)))
        );
        (ok, returned) = address(reader).staticcall(abi.encodeCall(reader.execute, (readScript)));
        assertFalse(ok);
        assertEq(returned, reason);
    }

    function test_nested_execute_does_not_corrupt_outer_splice() public {
        ReentrantCaller reentrant = new ReentrantCaller(executor, target);
        bytes memory script = bytes.concat(
            encodeCall(address(reentrant), abi.encodeCall(reentrant.nested, (7)), 0, uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(target), abi.encodeCall(target.add, (0)))
        );
        executor.execute(script);
        assertEq(target.calls(), 2);
        assertEq(target.total(), 15);
    }

    function test_refund_callback_can_execute_a_separate_batch() public {
        ReentrantCaller reentrant = new ReentrantCaller(executor, target);
        reentrant.refundBatch{value: 2 ether}();
        assertEq(reentrant.refunds(), 1);
        assertEq(target.calls(), 1);
        assertEq(target.total(), 11);
        assertEq(address(target).balance, 1 ether);
        assertEq(address(reentrant).balance, 1 ether);
        assertEq(address(executor).balance, 0);
    }

    function test_reentrant_signature_replay_cannot_reuse_nonce() public {
        uint256 key = 0xA11CE;
        address eoa = vm.addr(key);
        vm.etch(eoa, address(new SevenSevenZeroTwoCaller()).code);
        SevenSevenZeroTwoCaller account = SevenSevenZeroTwoCaller(payable(eoa));
        ReentrantCaller reentrant = new ReentrantCaller(executor, target);
        bytes memory script = encodeCall(address(reentrant), abi.encodeCall(reentrant.replay, ()));
        uint256 deadline = block.timestamp + 100;
        bytes32 digest = account.hashExecute(script, 0, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        bytes memory batch = abi.encodeCall(account.executeWithSignature, (script, deadline, abi.encodePacked(r, s, v)));
        reentrant.setReplay(eoa, batch);
        (bool ok,) = eoa.call(batch);
        assertTrue(ok);
        assertFalse(reentrant.replaySucceeded());
        assertEq(account.nonce(), 1);
    }

    function test_forced_eth_is_publicly_spendable() public {
        new ForcedEther{value: 1 ether}(payable(address(executor)));
        bytes memory script = encodeCall(address(target), abi.encodeCall(target.add, (1)), 1 ether);
        vm.prank(address(0xBAD));
        executor.execute(script);
        assertEq(address(executor).balance, 0);
        assertEq(address(target).balance, 1 ether);
    }

    function test_reader_and_writer_have_distinct_caller_contexts() public {
        address echo = address(new EchoTarget());
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.caller, ()), uint24(CD_OFFSET), 0, 32),
            encodeStatic(echo, abi.encode(uint256(0)))
        );
        bytes[] memory result = reader.execute(script);
        assertEq(result[0], abi.encode(address(reader)));
        assertEq(result[1], result[0]);
        vm.expectCall(echo, abi.encode(address(executor)));
        executor.execute(script);
    }

    function test_false_return_is_data_not_a_revert() public {
        bytes memory script = encodeCall(address(target), abi.encodeCall(target.returnFalse, ()));
        executor.execute(script);
        bytes[] memory result = reader.execute(script);
        assertFalse(abi.decode(result[0], (bool)));
    }

    function test_public_executor_can_spend_any_allowance_granted_to_it() public {
        MockERC20 token = new MockERC20();
        address victim = address(0xA11CE);
        address thief = address(0xBAD);
        deal(address(token), victim, 10 ether);
        vm.prank(victim);
        token.approve(address(executor), 10 ether);
        bytes memory script = encodeCall(address(token), abi.encodeCall(token.transferFrom, (victim, thief, 10 ether)));
        vm.prank(thief);
        executor.execute(script);
        assertEq(token.balanceOf(victim), 0);
        assertEq(token.balanceOf(thief), 10 ether);
    }

    function test_false_return_can_be_checked_explicitly_and_roll_back() public {
        bytes memory script = bytes.concat(
            encodeCall(address(target), abi.encodeCall(target.add, (42))),
            encodeCall(address(target), abi.encodeCall(target.returnFalse, ()), 0, uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(target), abi.encodeCall(target.requireTrue, (true)))
        );
        vm.expectRevert(bytes("Operation returned false"));
        executor.execute(script);
        assertEq(target.calls(), 0);
        assertEq(target.total(), 0);
    }

    function test_wrong_dynamic_length_can_consume_an_adjacent_argument() public {
        uint256[] memory x = new uint256[](1);
        uint256[] memory y = new uint256[](1);
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.twoNumbers, ()), uint24(CD_OFFSET + 68), 32, 64),
            encodeStatic(address(target), abi.encodeCall(target.secondNumber, (x, y)))
        );
        bytes[] memory observed = reader.execute(script);
        assertEq(abi.decode(observed[1], (uint256)), 1);
        bytes memory consumed = abi.encodeCall(target.secondNumber, (x, y));
        assembly ("memory-safe") {
            mstore(add(consumed, 100), 2)
            mstore(add(consumed, 132), 42)
        }
        vm.expectCall(address(target), consumed);
        executor.execute(script);
    }

    function test_dynamic_value_exceeding_balance_reverts_and_rolls_back() public {
        address echo = address(new EchoTarget());
        bytes memory script = bytes.concat(
            encodeCall(address(target), abi.encodeCall(target.add, (42))),
            encodeStatic(echo, abi.encode(type(uint256).max), uint24(HEADER_BYTES), 0, 32),
            encodeDynamicValueCall(address(target), abi.encodeCall(target.add, (1)))
        );

        uint256 beforeBal = address(this).balance;
        vm.expectRevert();
        executor.execute{value: 1 ether}(script);
        assertEq(target.calls(), 0);
        assertEq(target.total(), 0);
        assertEq(address(executor).balance, 0);
        assertEq(address(this).balance, beforeBal);
    }

    function test_dynamic_value_and_spliced_arg_together() public {
        uint256 amt = 0.3 ether;
        address echo = address(new EchoTarget());

        Splice[] memory s0 = new Splice[](2);
        s0[0] = Splice(uint24(HEADER_BYTES), 0, 32); // call 1 inline ETH value
        s0[1] = Splice(uint24(HEADER_BYTES + VALUE_BYTES + ARGS_LEN_BYTES + 4), 0, 32); // call 1 uint256 arg

        Splice[] memory s1 = new Splice[](1);
        s1[0] = Splice(uint24(CD_OFFSET + 4), 0, 32);

        bytes memory script = bytes.concat(
            encodeStatic(echo, abi.encode(amt), s0),
            encodeRecord(address(target), abi.encodeCall(target.add, (0)), false, true, 0, s1),
            encodeCall(address(target), abi.encodeCall(target.add, (0)))
        );

        uint256 beforeBal = address(this).balance;
        executor.execute{value: 1 ether}(script);
        assertEq(target.calls(), 2);
        assertEq(target.total(), amt + (amt + 1));
        assertEq(address(target).balance, amt);
        assertEq(address(executor).balance, 0);
        assertEq(beforeBal - address(this).balance, amt);
    }

    function test_7702_signed_inline_value_cannot_be_tampered() public {
        uint256 key = 0xB0B;
        address eoa = vm.addr(key);
        vm.etch(eoa, address(new SevenSevenZeroTwoCaller()).code);
        vm.deal(eoa, 5 ether);
        SevenSevenZeroTwoCaller account = SevenSevenZeroTwoCaller(payable(eoa));

        bytes memory script = encodeCall(address(target), abi.encodeCall(target.add, (7)), 1 ether);
        uint256 deadline = block.timestamp + 100;
        bytes32 digest = account.hashExecute(script, 0, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        bytes memory sig = abi.encodePacked(r, s, v);

        bytes memory tampered = bytes.concat(script);
        tampered[HEADER_BYTES + 31] ^= 0x01;
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(tampered, deadline, sig);
        assertEq(account.nonce(), 0);

        account.executeWithSignature(script, deadline, sig);
        assertEq(account.nonce(), 1);
        assertEq(target.total(), 7);
        assertEq(address(target).balance, 1 ether);
        assertEq(eoa.balance, 4 ether);
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {CallBuilder} from "./CallBuilder.sol";

contract MockTarget {
    uint256 public value;
    address public caller;
    uint256 public callValue;

    function setValue(uint256 _value) external payable {
        value = _value;
        caller = msg.sender;
        callValue = msg.value;
    }
}

/// @dev The EOA is simulated by etching the delegate's runtime code at the EOA address, which is
/// what an EIP-7702 delegation designator resolves to at call time.
contract SevenSevenZeroTwoCallerTest is Test, CallBuilder {
    uint256 constant EOA_KEY = 0xA11CE;
    uint256 constant OTHER_KEY = 0xB0B;

    address eoa = vm.addr(EOA_KEY);
    address relayer = address(0xEE);
    SevenSevenZeroTwoCaller impl;
    SevenSevenZeroTwoCaller account;
    MockTarget target;
    bytes script;

    function setUp() public {
        impl = new SevenSevenZeroTwoCaller();
        vm.etch(eoa, address(impl).code);
        account = SevenSevenZeroTwoCaller(payable(eoa));
        target = new MockTarget();
        vm.deal(eoa, 10 ether);
        vm.deal(relayer, 1 ether);

        script = encodeCall(address(target), abi.encodeWithSelector(MockTarget.setValue.selector, 42));
    }

    function _sign(uint256 key, bytes memory s, uint256 nonce, uint256 deadline) internal view returns (bytes memory) {
        bytes32 digest = account.hashExecute(s, nonce, deadline);
        (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(key, digest);
        return abi.encodePacked(r, sigS, v);
    }

    // ───────────────────────────── self-call path ─────────────────────────────

    function test_execute_as_self() public {
        vm.prank(eoa);
        account.execute(script);

        assertEq(target.value(), 42);
        assertEq(target.caller(), eoa, "calls must originate from the EOA");
    }

    function test_execute_rejects_other_callers() public {
        vm.prank(relayer);
        vm.expectRevert(SevenSevenZeroTwoCaller.Unauthorized.selector);
        account.execute(script);

        vm.expectRevert(SevenSevenZeroTwoCaller.Unauthorized.selector);
        account.execute(script);
    }

    function test_execute_spends_account_balance() public {
        bytes memory valScript =
            encodeCall(address(target), abi.encodeWithSelector(MockTarget.setValue.selector, 42), 1 ether);

        vm.prank(eoa);
        account.execute(valScript);

        assertEq(target.callValue(), 1 ether);
        assertEq(eoa.balance, 9 ether, "value comes from the account, nothing else leaves");
    }

    function test_receives_eth() public {
        (bool ok,) = eoa.call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(eoa.balance, 11 ether);
    }

    // ───────────────────────────── signature path ─────────────────────────────

    function test_execute_with_signature() public {
        bytes memory sig = _sign(EOA_KEY, script, 0, block.timestamp + 100);

        vm.prank(relayer);
        account.executeWithSignature(script, block.timestamp + 100, sig);

        assertEq(target.value(), 42);
        assertEq(target.caller(), eoa);
        assertEq(account.nonce(), 1);
    }

    function testFuzz_previous_signature_domains_rejected(uint8 previous) public {
        previous = uint8(bound(previous, 1, 3));
        uint256 deadline = block.timestamp + 100;
        string memory ver = previous == 1 ? "1" : previous == 2 ? "2" : "3";
        bytes32 oldDomain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("MulticallScripter7702"),
                keccak256(bytes(ver)),
                block.chainid,
                eoa
            )
        );
        bytes32 structHash = keccak256(abi.encode(account.EXECUTE_TYPEHASH(), keccak256(script), uint256(0), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", oldDomain, structHash));
        (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(EOA_KEY, digest);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, abi.encodePacked(r, sigS, v));
        assertEq(account.nonce(), 0);
    }

    function test_signature_covers_every_script_byte() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        bytes memory mutated = bytes.concat(script);
        mutated[mutated.length - 1] ^= 0x01;
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(mutated, deadline, sig);
        assertEq(account.nonce(), 0);
    }

    function test_signature_cannot_be_replayed() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        account.executeWithSignature(script, deadline, sig);

        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, sig);
    }

    function test_signature_expired() public {
        bytes memory sig = _sign(EOA_KEY, script, 0, block.timestamp - 1);
        vm.expectRevert(SevenSevenZeroTwoCaller.SignatureExpired.selector);
        account.executeWithSignature(script, block.timestamp - 1, sig);
    }

    function test_signature_from_other_key_rejected() public {
        bytes memory sig = _sign(OTHER_KEY, script, 0, block.timestamp + 100);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, block.timestamp + 100, sig);
    }

    function test_signature_bound_to_batch() public {
        bytes memory sig = _sign(EOA_KEY, script, 0, block.timestamp + 100);
        bytes memory other = encodeCall(address(target), abi.encodeWithSelector(MockTarget.setValue.selector, 1337));

        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(other, block.timestamp + 100, sig);
    }

    function test_signature_bound_to_values() public {
        bytes memory sig = _sign(EOA_KEY, script, 0, block.timestamp + 100);
        bytes memory withVal =
            encodeCall(address(target), abi.encodeWithSelector(MockTarget.setValue.selector, 42), 1 ether);

        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(withVal, block.timestamp + 100, sig);
    }

    function test_signature_bound_to_account() public {
        bytes32 digest = impl.hashExecute(script, 0, block.timestamp + 100);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(EOA_KEY, digest);

        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, block.timestamp + 100, abi.encodePacked(r, s, v));
        assertTrue(impl.domainSeparator() != account.domainSeparator());
    }

    function test_malformed_signature_rejected() public {
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, block.timestamp + 100, hex"deadbeef");
    }

    function test_relayer_overpayment_refunded() public {
        bytes memory sig = _sign(EOA_KEY, script, 0, block.timestamp + 100);

        vm.prank(relayer);
        account.executeWithSignature{value: 0.5 ether}(script, block.timestamp + 100, sig);

        assertEq(relayer.balance, 1 ether);
        assertEq(eoa.balance, 10 ether);
    }

    function test_failed_call_reverts_and_keeps_nonce() public {
        bytes memory bad = encodeCall(address(target), abi.encodeWithSignature("doesNotExist()"));
        bytes memory sig = _sign(EOA_KEY, bad, 0, block.timestamp + 100);

        vm.expectRevert(bytes(""));
        account.executeWithSignature(bad, block.timestamp + 100, sig);
        assertEq(account.nonce(), 0);
    }

    function test_fuzz_signature_bound_to_chain(uint64 otherChain) public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        vm.assume(otherChain != block.chainid);
        vm.chainId(otherChain);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, sig);
        assertEq(account.nonce(), 0);
    }

    function test_fuzz_signature_bound_to_every_byte(uint256 idx) public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        idx = bound(idx, 0, script.length - 1);
        bytes memory mutated = bytes.concat(script);
        mutated[idx] ^= 0x01;
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(mutated, deadline, sig);
        assertEq(account.nonce(), 0);
        assertEq(target.value(), 0);
    }

    function test_migration_writing_slot_zero_cannot_revive_a_used_signature() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        account.executeWithSignature(script, deadline, sig);
        vm.store(eoa, bytes32(0), bytes32(0));
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, sig);
        assertEq(account.nonce(), 1);
    }

    function test_nonce_namespace_matches_erc7201_and_preserves_other_storage() public {
        bytes32 slot =
            keccak256(abi.encode(uint256(keccak256("multicall-scripting.7702.nonce")) - 1)) & ~bytes32(uint256(0xff));
        vm.store(eoa, bytes32(0), bytes32(uint256(999)));
        assertEq(account.nonce(), 0);
        uint256 deadline = block.timestamp + 100;
        account.executeWithSignature(script, deadline, _sign(EOA_KEY, script, 0, deadline));
        assertEq(vm.load(eoa, slot), bytes32(uint256(1)));
        assertEq(vm.load(eoa, bytes32(0)), bytes32(uint256(999)));
    }

    function testFuzz_malleated_signature_cannot_bypass_nonce(uint256 value) public {
        bytes memory s = encodeCall(address(target), abi.encodeCall(target.setValue, (value)));
        uint256 deadline = block.timestamp + 100;
        bytes32 digest = account.hashExecute(s, 0, deadline);
        (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(EOA_KEY, digest);
        bytes32 highS = bytes32(0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141 - uint256(sigS));
        bytes memory twin = abi.encodePacked(r, highS, uint8(v == 27 ? 28 : 27));
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(s, deadline, twin);
        account.executeWithSignature(s, deadline, abi.encodePacked(r, sigS, v));
        assertEq(account.nonce(), 1);
        assertEq(target.value(), value);
    }

    function test_empty_signed_batch_cancels_pending_nonce() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory pending = _sign(EOA_KEY, script, 0, deadline);
        bytes memory emptySig = _sign(EOA_KEY, hex"", 0, deadline);
        account.executeWithSignature(hex"", deadline, emptySig);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, pending);
        assertEq(target.value(), 0);
        assertEq(account.nonce(), 1);
    }

    function test_invalidateNonces_cancels_current_and_future_signatures() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory current = _sign(EOA_KEY, script, 0, deadline);
        bytes memory future = _sign(EOA_KEY, script, 4, deadline);
        vm.prank(eoa);
        account.invalidateNonces(5);
        assertEq(account.nonce(), 5);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, current);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, future);
        account.executeWithSignature(script, deadline, _sign(EOA_KEY, script, 5, deadline));
        assertEq(account.nonce(), 6);
        assertEq(target.value(), 42);
    }

    function test_invalidateNonces_is_self_only_and_forward_only() public {
        vm.prank(relayer);
        vm.expectRevert(SevenSevenZeroTwoCaller.Unauthorized.selector);
        account.invalidateNonces(1);
        vm.prank(eoa);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidNonce.selector);
        account.invalidateNonces(0);
        vm.prank(eoa);
        account.invalidateNonces(3);
        vm.prank(eoa);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidNonce.selector);
        account.invalidateNonces(3);
    }

    function test_compact_signature_executes_batch() public {
        uint256 deadline = block.timestamp + 100;
        bytes32 digest = account.hashExecute(script, 0, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(EOA_KEY, digest);
        bytes32 vs = bytes32(uint256(s) | (uint256(v - 27) << 255));
        account.executeWithSignature(script, deadline, abi.encodePacked(r, vs));
        assertEq(account.nonce(), 1);
        assertEq(target.value(), 42);
    }

    function test_deadline_is_inclusive_but_cannot_be_extended() public {
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline + 1, sig);
        vm.warp(deadline);
        account.executeWithSignature(script, deadline, sig);
        vm.warp(deadline + 1);
        vm.expectRevert(SevenSevenZeroTwoCaller.SignatureExpired.selector);
        account.executeWithSignature(script, deadline, sig);
    }

    function test_rejected_relayer_refund_rolls_back_nonce_and_calls() public {
        address rejectsEth = address(new MockTarget());
        vm.deal(rejectsEth, 1 ether);
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(EOA_KEY, script, 0, deadline);
        vm.prank(rejectsEth);
        vm.expectRevert(MulticallScripter.RefundFailed.selector);
        account.executeWithSignature{value: 1 ether}(script, deadline, sig);
        assertEq(account.nonce(), 0);
        assertEq(target.value(), 0);
        assertEq(rejectsEth.balance, 1 ether);
        assertEq(eoa.balance, 10 ether);
    }

    function test_invalid_script_through_wrapper() public {
        vm.prank(eoa);
        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        account.execute(hex"c00000000000000000000000000000000000000000");
    }
}

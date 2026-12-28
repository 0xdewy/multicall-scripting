// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {AttackTarget} from "./Adversarial.t.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";

contract PairSource {
    function pair(uint256 a, uint256 b) external pure returns (uint256, uint256) {
        return (a, b);
    }
}

contract NestedRelay is CallBuilder {
    MulticallScripter immutable executor;
    AttackTarget immutable sink;

    constructor(MulticallScripter _executor, AttackTarget _sink) {
        executor = _executor;
        sink = _sink;
    }

    function runNested(uint256 innerVal, uint256 innerEth, bool failInner) external payable returns (uint256) {
        bytes memory inner = failInner
            ? bytes.concat(
                encodeCall(address(sink), abi.encodeCall(sink.add, (innerVal)), innerEth),
                encodeCall(address(sink), abi.encodeCall(sink.revertBytes, (hex"beef")))
            )
            : encodeCall(address(sink), abi.encodeCall(sink.add, (innerVal)), innerEth);
        executor.execute{value: msg.value}(inner);
        return innerVal + 7;
    }

    receive() external payable {}
}

contract ExecutorHandler is Test, CallBuilder {
    uint256 public constant INITIAL = 100_000 ether;
    MulticallScripter public executor = new MulticallScripter();
    AttackTarget public sink = new AttackTarget();
    PairSource public pairSource = new PairSource();
    NestedRelay public nestedRelay;

    uint256 public expectedTotal;
    uint256 public expectedCalls;
    uint256 public expectedSpent;
    uint256 public expectedRelayEth;
    uint256 public successes;
    uint256 public failures;
    bool rejectRefund;

    constructor() {
        nestedRelay = new NestedRelay(executor, sink);
        vm.deal(address(this), INITIAL);
    }

    receive() external payable {
        require(!rejectRefund, "Refund rejected");
    }

    // 1. Chained calls (1..6) with static ETH value, late revert rollback, and refund rejection.
    function batch(uint96 amountSeed, uint96 refundSeed, uint64 first, uint8 count, uint8 mode) external {
        count = uint8(bound(count, 1, 6));
        mode = uint8(bound(mode, 0, 3));
        uint256 amount = bound(amountSeed, 0, 1 ether);
        uint256 refund = bound(refundSeed, 1, 1 ether);

        bytes memory script;
        for (uint256 i; i < count; ++i) {
            bytes memory cd = (mode == 2 && i == count - 1)
                ? abi.encodeCall(sink.revertBytes, (hex"deadbeef"))
                : abi.encodeCall(sink.add, (i == 0 ? uint256(first) : 0));
            if (i == count - 1) {
                script = bytes.concat(script, encodeCall(address(sink), cd, amount));
            } else {
                uint24 nextArgDest = uint24(HEADER_BYTES + (amount > 0 ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + 4);
                script = bytes.concat(script, encodeCall(address(sink), cd, amount, nextArgDest, 0, 32));
            }
        }

        rejectRefund = mode == 3;
        uint256 sent = amount * count;
        (bool ok,) = address(executor).call{value: sent + refund}(abi.encodeCall(executor.execute, (script)));
        rejectRefund = false;
        assertEq(ok, mode < 2);
        if (ok) {
            expectedTotal += uint256(first) * count + uint256(count) * (count - 1) / 2;
            expectedCalls += count;
            expectedSpent += sent;
            ++successes;
        } else {
            ++failures;
        }
    }

    // 2. Dynamic ETH value spliced straight into call 1's inline 32-byte value field.
    function dynamicValueBatch(uint96 amountSeed, uint96 refundSeed, uint8 mode) external {
        mode = uint8(bound(mode, 0, 3));
        uint256 base = bound(amountSeed, 0, 1 ether);
        uint256 dynamicVal = base + 1;
        uint256 refund = bound(refundSeed, 1, 1 ether);

        bytes memory innerCall =
            mode == 2 ? abi.encodeCall(sink.revertBytes, (hex"cafe")) : abi.encodeCall(sink.add, (1));
        bytes memory script = bytes.concat(
            encodeCall(address(sink), abi.encodeCall(sink.add, (base)), 0, uint24(HEADER_BYTES), 0, 32),
            encodeDynamicValueCall(address(sink), innerCall)
        );

        rejectRefund = mode == 3;
        (bool ok,) = address(executor).call{value: dynamicVal + refund}(abi.encodeCall(executor.execute, (script)));
        rejectRefund = false;
        assertEq(ok, mode < 2);
        if (ok) {
            expectedTotal += base + 1;
            expectedCalls += 2;
            expectedSpent += dynamicVal;
            ++successes;
        } else {
            ++failures;
        }
    }

    // 3. Multi-splice fan-out + non-zero src offset (src=32) + cross-record jump + dynamic ETH value.
    //    Call 0 (static, 3 splices): pair(a, b) -> a to call 1 arg; b to call 2 value AND call 2 arg.
    function fanoutAndSliceBatch(uint64 aSeed, uint64 bSeed, uint96 refundSeed, bool fail) external {
        uint256 a = bound(aSeed, 0, 10_000);
        uint256 b = bound(bSeed, 0, 1 ether);
        uint256 refund = bound(refundSeed, 1, 1 ether);

        bytes memory call1 = encodeCall(address(sink), abi.encodeCall(sink.add, (0)));
        bytes memory call2 = encodeDynamicValueCall(address(sink), abi.encodeCall(sink.add, (0)));

        Splice[] memory s0 = new Splice[](3);
        s0[0] = Splice(uint24(CD_OFFSET + 4), 0, 32); // a -> call 1 arg
        s0[1] = Splice(uint24(call1.length + HEADER_BYTES), 32, 32); // b -> call 2 inline value
        s0[2] = Splice(uint24(call1.length + HEADER_BYTES + VALUE_BYTES + ARGS_LEN_BYTES + 4), 32, 32); // b -> call 2 arg

        bytes memory script = bytes.concat(
            encodeStatic(address(pairSource), abi.encodeCall(pairSource.pair, (a, b)), s0),
            call1,
            call2
        );
        if (fail) {
            script = bytes.concat(script, encodeCall(address(sink), abi.encodeCall(sink.revertBytes, (hex"1234"))));
        }

        (bool ok,) = address(executor).call{value: b + refund}(abi.encodeCall(executor.execute, (script)));
        assertEq(ok, !fail);
        if (ok) {
            expectedTotal += a + b;
            expectedCalls += 2;
            expectedSpent += b;
            ++successes;
        } else {
            ++failures;
        }
    }

    // 4. Reentrant nested execute() mid-batch with pending outer splice and ETH refunds.
    function reentrantBatch(uint64 innerValSeed, uint96 innerEthSeed, uint96 extraEthSeed, bool failInner) external {
        uint256 innerVal = bound(innerValSeed, 0, 10_000);
        uint256 innerEth = bound(innerEthSeed, 0, 1 ether);
        uint256 extraRelay = bound(extraEthSeed, 0, 0.5 ether);

        bytes memory script = bytes.concat(
            encodeCall(
                address(nestedRelay),
                abi.encodeCall(nestedRelay.runNested, (innerVal, innerEth, failInner)),
                innerEth + extraRelay,
                uint24(CD_OFFSET + 4),
                0,
                32
            ),
            encodeCall(address(sink), abi.encodeCall(sink.add, (0)))
        );

        (bool ok,) =
            address(executor).call{value: innerEth + extraRelay + 0.1 ether}(abi.encodeCall(executor.execute, (script)));
        assertEq(ok, !failInner);
        if (ok) {
            // Inner call added innerVal (with innerEth), outer call 1 added (innerVal + 7).
            // Unspent extraRelay was refunded from inner execute() to nestedRelay.
            expectedTotal += innerVal + (innerVal + 7);
            expectedCalls += 2;
            expectedSpent += innerEth;
            expectedRelayEth += extraRelay;
            ++successes;
        } else {
            ++failures;
        }
    }

    // 5. Malformed scripts (invalid flags, truncated records, OOB splice) must always revert cleanly.
    function malformedBatch(uint8 kind, uint16 badDest) external {
        kind = uint8(bound(kind, 0, 3));
        bytes memory script;
        if (kind == 0) {
            // FLAG_STATIC | FLAG_VALUE
            script = new bytes(60);
            script[0] = bytes1(uint8(FLAG_STATIC | FLAG_VALUE));
        } else if (kind == 1) {
            // Truncated valid call
            bytes memory full = encodeCall(address(sink), abi.encodeCall(sink.add, (99)));
            script = new bytes(full.length - 1);
            for (uint256 i; i < script.length; ++i) script[i] = full[i];
        } else if (kind == 2) {
            // Splice on last call (always OOB)
            script = encodeCall(address(sink), abi.encodeCall(sink.add, (99)), 0, uint24(badDest), 0, 32);
        } else {
            // Short returndata: ask for 64 bytes from a 32-byte returning call
            script = bytes.concat(
                encodeCall(address(sink), abi.encodeCall(sink.add, (99)), 0, uint24(CD_OFFSET + 4), 0, 64),
                encodeCall(address(sink), abi.encodeCall(sink.add, (0)))
            );
        }

        (bool ok,) = address(executor).call{value: 0.1 ether}(abi.encodeCall(executor.execute, (script)));
        assertFalse(ok);
        ++failures;
    }
}

contract ExecutorInvariantTest is Test, CallBuilder {
    ExecutorHandler handler;
    MulticallScripterReadOnly reader;

    function setUp() public {
        handler = new ExecutorHandler();
        reader = new MulticallScripterReadOnly();
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = handler.batch.selector;
        selectors[1] = handler.dynamicValueBatch.selector;
        selectors[2] = handler.fanoutAndSliceBatch.selector;
        selectors[3] = handler.reentrantBatch.selector;
        selectors[4] = handler.malformedBatch.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    function invariant_state_and_eth_match_only_committed_batches() public view {
        assertEq(handler.sink().total(), handler.expectedTotal());
        assertEq(handler.sink().calls(), handler.expectedCalls());
        assertEq(address(handler.sink()).balance, handler.expectedSpent());
        assertEq(address(handler.nestedRelay()).balance, handler.expectedRelayEth());
        assertEq(
            address(handler).balance,
            handler.INITIAL() - handler.expectedSpent() - handler.expectedRelayEth()
        );
        assertEq(address(handler.executor()).balance, 0);
    }

    function invariant_reader_observes_the_same_state() public view {
        bytes memory script = bytes.concat(
            encodeStatic(address(handler.sink()), abi.encodeCall(handler.sink().total, ())),
            encodeStatic(address(handler.sink()), abi.encodeCall(handler.sink().calls, ()))
        );
        bytes[] memory result = reader.execute(script);
        assertEq(abi.decode(result[0], (uint256)), handler.expectedTotal());
        assertEq(abi.decode(result[1], (uint256)), handler.expectedCalls());
    }
}

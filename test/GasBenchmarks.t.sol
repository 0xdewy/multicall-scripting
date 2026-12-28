// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "../src/MulticallScripter.sol";
import {Math, Events, DynamicReturn} from "./Helpers.sol";

/// @notice Returns configurable-length bytes for marshalling benchmarks.
contract BufferReturn {
    function getBytes(uint256 length) public pure returns (bytes memory) {
        bytes memory buf = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            buf[i] = bytes1(uint8(i & 0xFF));
        }
        return buf;
    }
}

contract WriteReturn {
    uint256 public value;

    function setAndReturn(uint256 n) external payable returns (uint256) {
        value = n;
        return n + 1;
    }
}

/// @notice Execution-only gas caps from the pre-review executor at f8d42dfc4d73a9c571e033c704f430de4b31e668.
/// Baseline compiled with the SAME solc 0.8.28 / via-IR / 1,000,000 runs / Prague settings and
/// identical callees/workloads. lastCallGas excludes test setup, storage-to-memory copying and
/// ABI encoding in the caller. No tolerance: every workload must stay at or below its baseline.
contract GasBenchmarksTest is Test, CallBuilder {
    MulticallScripter multicall;
    Math math;
    Events events;
    BufferReturn bufReturn;

    function setUp() public {
        multicall = new MulticallScripter();
        math = new Math();
        events = new Events();
        bufReturn = new BufferReturn();
    }

    function gasUsedFromExecute(bytes memory script) internal returns (uint256) {
        multicall.execute(script);
        return vm.lastCallGas().gasTotalUsed;
    }

    // ─── A. Dispatch-only: N no-op staticcalls, no return-data chaining ────

    function test_benchmark_dispatch_only() public {
        uint256 N = 30;
        bytes memory rec = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2));
        bytes memory script;
        for (uint256 i = 0; i < N; i++) {
            script = bytes.concat(script, rec);
        }

        uint256 gas = gasUsedFromExecute(script);
        console2.log("dispatch-only (30 calls, no chaining): ", gas);
        console2.log("dispatch-only per-call: ", gas / N);
        assertLe(gas, 22_570, "dispatch-only gas");
    }

    function test_benchmark_dispatch_only_10() public {
        uint256 N = 10;
        bytes memory rec = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2));
        bytes memory script;
        for (uint256 i = 0; i < N; i++) {
            script = bytes.concat(script, rec);
        }
        uint256 gas = gasUsedFromExecute(script);
        console2.log("dispatch-only (10 calls): ", gas);
        assertLe(gas, 9_909, "dispatch-only-10 gas");
    }

    // ─── B. Marshalling: chained uint256 (32 bytes) between calls ──────────

    function test_benchmark_marshalling_32bytes() public {
        uint256 N = 30;
        bytes memory script = encodeStatic(
            address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), uint24(CD_OFFSET + 0x24), 0, 0x20
        );

        for (uint256 i = 1; i < N; i++) {
            uint24 dest = uint24(CD_OFFSET + (i == N - 1 ? 0x04 : 0x24));
            script = bytes.concat(
                script, encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, uint256(0)), dest, 0, 0x20)
            );
        }
        script = bytes.concat(script, encodeCall(address(events), abi.encodeWithSelector(Events.logUint.selector, uint256(0))));

        uint256 gas = gasUsedFromExecute(script);
        console2.log("marshalling-32B (30-chain, uint256): ", gas);
        assertLe(gas, 26_812, "marshalling-32B gas");
    }

    // ─── C. Marshalling: 320 bytes between calls ───────────────────────────

    function test_benchmark_marshalling_320bytes() public {
        uint256 N = 5;
        uint256 payload = 320;
        bytes memory largeCalldata = _makeBytesCalldata(payload);
        bytes memory stepRec = encodeStatic(address(bufReturn), largeCalldata, uint24(CD_OFFSET + 0x24), 0, uint16(64 + payload));
        bytes memory script;
        for (uint256 i = 0; i < N; i++) {
            script = bytes.concat(script, stepRec);
        }
        script = bytes.concat(script, encodeStatic(address(bufReturn), largeCalldata));

        uint256 gas = gasUsedFromExecute(script);
        console2.log("marshalling-320B (5-chain): ", gas);
        assertLe(gas, 222_091, "marshalling-320B gas");
    }

    // ─── D. Marshalling: 1024 bytes between calls ──────────────────────────

    function test_benchmark_marshalling_1024bytes() public {
        uint256 N = 5;
        uint256 payload = 1024;
        bytes memory largeCalldata = _makeBytesCalldata(payload);
        bytes memory stepRec = encodeStatic(address(bufReturn), largeCalldata, uint24(CD_OFFSET + 0x24), 0, uint16(64 + payload));
        bytes memory script;
        for (uint256 i = 0; i < N; i++) {
            script = bytes.concat(script, stepRec);
        }
        script = bytes.concat(script, encodeStatic(address(bufReturn), largeCalldata));

        uint256 gas = gasUsedFromExecute(script);
        console2.log("marshalling-1024B (5-chain): ", gas);
        assertLe(gas, 689_248, "marshalling-1024B gas");
    }

    function _makeBytesCalldata(uint256 payload) internal pure returns (bytes memory) {
        bytes memory b = new bytes(4 + 32 + 64 + payload);
        uint32 sel = uint32(BufferReturn.getBytes.selector);
        b[0] = bytes1(uint8(sel >> 24));
        b[1] = bytes1(uint8((sel >> 16) & 0xFF));
        b[2] = bytes1(uint8((sel >> 8) & 0xFF));
        b[3] = bytes1(uint8(sel & 0xFF));
        uint256 p = payload;
        for (uint256 j = 0; j < 32; j++) {
            b[4 + j] = bytes1(uint8((p >> (248 - j * 8)) & 0xFF));
        }
        return b;
    }

    // ─── E. Partial-return slices ─────────────────────────────────────────

    function test_benchmark_partial_return_3vars() public {
        uint256 N = 5;
        DynamicReturn dr = new DynamicReturn();

        Splice[] memory splices = new Splice[](3);
        splices[0] = Splice(uint24(CD_OFFSET + 0x04), 0x00, 0x20);
        splices[1] = Splice(uint24(CD_OFFSET + 0x24), 0x20, 0x20);
        splices[2] = Splice(uint24(CD_OFFSET + 0x44), 0x40, 0x20);

        bytes memory calld = new bytes(100);
        uint32 sel = uint32(DynamicReturn.getTupleConstant.selector);
        calld[0] = bytes1(uint8(sel >> 24));
        calld[1] = bytes1(uint8((sel >> 16) & 0xFF));
        calld[2] = bytes1(uint8((sel >> 8) & 0xFF));
        calld[3] = bytes1(uint8(sel & 0xFF));

        bytes memory script;
        for (uint256 i = 0; i < N; i++) {
            script = bytes.concat(
                script, i == N - 1 ? encodeStatic(address(dr), calld) : encodeStatic(address(dr), calld, splices)
            );
        }

        uint256 gas = gasUsedFromExecute(script);
        console2.log("partial-return-3vars (5x): ", gas);
        assertLe(gas, 8_880, "partial-return-3vars gas");
    }

    function test_benchmark_write_chain() public {
        WriteReturn sink = new WriteReturn();
        bytes memory script;
        for (uint256 i; i < 10; ++i) {
            bytes memory cd = abi.encodeCall(sink.setAndReturn, (1));
            script = bytes.concat(
                script, i == 9 ? encodeCall(address(sink), cd) : encodeCall(address(sink), cd, 0, uint24(CD_OFFSET + 4), 0, 32)
            );
        }
        uint256 used = gasUsedFromExecute(script);
        console2.log("write-chain (10 calls): ", used);
        assertLe(used, 31_667, "write-chain gas");
        assertEq(sink.value(), 10);
    }

    function test_benchmark_write_partial_return() public {
        WriteReturn sink = new WriteReturn();
        // 2 splices per write call (exercises execGeneral multi-splice write path)
        Splice[] memory twoSplices = new Splice[](2);
        twoSplices[0] = Splice(uint24(CD_OFFSET + 4), 0, 32);
        twoSplices[1] = Splice(uint24(CD_OFFSET + 4), 0, 32);
        bytes memory script;
        for (uint256 i; i < 10; ++i) {
            bytes memory cd = abi.encodeCall(sink.setAndReturn, (1));
            script = bytes.concat(
                script, i == 9 ? encodeCall(address(sink), cd) : encodeCall(address(sink), cd, 0, twoSplices)
            );
        }
        uint256 used = gasUsedFromExecute(script);
        console2.log("write-multi-splice (10 calls, 2 splices each): ", used);
        assertLe(used, 34_135, "write-multi-splice gas");
        assertEq(sink.value(), 10);
    }

    function test_benchmark_value_calls() public {
        WriteReturn sink = new WriteReturn();
        bytes memory script;
        for (uint256 i; i < 10; ++i) {
            script = bytes.concat(script, encodeCall(address(sink), abi.encodeCall(sink.setAndReturn, (i + 1)), 1));
        }
        multicall.execute{value: 10}(script);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        console2.log("value-calls (10 calls): ", used);
        assertLe(used, 99_100, "value-calls gas");
        assertEq(sink.value(), 10);
        assertEq(address(sink).balance, 10);
    }
}

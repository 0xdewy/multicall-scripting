// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Constants} from "src/MulticallScripter.sol";

/// @dev Test-only helpers: packed script encoders (mirroring js/encoding.js and rust/crates/codec)
/// plus a small Solidity DSL (`Scripter`) for building call chains in Foundry tests. Not deployed.
contract CallBuilder is Constants {
    uint256 internal constant HEADER_BYTES = 21;
    uint256 internal constant VALUE_BYTES = 32;
    uint256 internal constant ARGS_LEN_BYTES = 2;
    uint256 internal constant CD_OFFSET = HEADER_BYTES + ARGS_LEN_BYTES; // 23 bytes

    struct Splice {
        uint24 dest;
        uint16 src;
        uint16 len;
    }

    function encodeRecord(
        address target,
        bytes memory data,
        bool isStatic,
        bool hasValue,
        uint256 value,
        Splice[] memory splices
    ) internal pure returns (bytes memory rec) {
        bool includeValue = hasValue || value > 0;
        require(!(isStatic && includeValue), "static call with value");
        require(data.length <= type(uint16).max, "calldata too long");
        require(splices.length <= SPLICE_COUNT_MASK, "too many splices");

        uint8 flags = uint8(splices.length);
        if (isStatic) flags |= uint8(FLAG_STATIC);
        if (includeValue) flags |= uint8(FLAG_VALUE);

        uint256 total = HEADER_BYTES + (includeValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + data.length
            + splices.length * SPLICE_SIZE;
        rec = new bytes(total);

        uint256 cursor;
        assembly ("memory-safe") {
            let base := add(rec, 32)
            mstore8(base, flags)
            // write 20-byte address starting at base + 1
            let shifted := shl(96, target)
            for { let i := 0 } lt(i, 20) { i := add(i, 1) } {
                mstore8(add(base, add(1, i)), byte(i, shifted))
            }
            cursor := 21
            if includeValue {
                mstore(add(base, cursor), value)
                cursor := add(cursor, 32)
            }
            let len := mload(data)
            mstore8(add(base, cursor), shr(8, len))
            mstore8(add(base, add(cursor, 1)), and(len, 0xFF))
            cursor := add(cursor, 2)
            mcopy(add(base, cursor), add(data, 32), len)
            cursor := add(cursor, len)
        }

        for (uint256 i; i < splices.length; ++i) {
            uint24 dest = splices[i].dest;
            uint16 src = splices[i].src;
            uint16 slen = splices[i].len;
            assembly ("memory-safe") {
                let p := add(add(rec, 32), cursor)
                mstore8(p, shr(16, dest))
                mstore8(add(p, 1), and(shr(8, dest), 0xFF))
                mstore8(add(p, 2), and(dest, 0xFF))
                mstore8(add(p, 3), shr(8, src))
                mstore8(add(p, 4), and(src, 0xFF))
                mstore8(add(p, 5), shr(8, slen))
                mstore8(add(p, 6), and(slen, 0xFF))
            }
            cursor += SPLICE_SIZE;
        }
    }

    function encodeStatic(address target, bytes memory data) internal pure returns (bytes memory) {
        Splice[] memory empty;
        return encodeRecord(target, data, true, false, 0, empty);
    }

    function encodeStatic(address target, bytes memory data, uint24 dest, uint16 src, uint16 len)
        internal
        pure
        returns (bytes memory)
    {
        Splice[] memory splices = new Splice[](1);
        splices[0] = Splice(dest, src, len);
        return encodeRecord(target, data, true, false, 0, splices);
    }

    function encodeStatic(address target, bytes memory data, Splice[] memory splices)
        internal
        pure
        returns (bytes memory)
    {
        return encodeRecord(target, data, true, false, 0, splices);
    }

    function encodeCall(address target, bytes memory data) internal pure returns (bytes memory) {
        Splice[] memory empty;
        return encodeRecord(target, data, false, false, 0, empty);
    }

    function encodeCall(address target, bytes memory data, uint256 value) internal pure returns (bytes memory) {
        Splice[] memory empty;
        return encodeRecord(target, data, false, value > 0, value, empty);
    }

    function encodeCall(address target, bytes memory data, uint256 value, uint24 dest, uint16 src, uint16 len)
        internal
        pure
        returns (bytes memory)
    {
        Splice[] memory splices = new Splice[](1);
        splices[0] = Splice(dest, src, len);
        return encodeRecord(target, data, false, value > 0, value, splices);
    }

    function encodeCall(address target, bytes memory data, uint256 value, Splice[] memory splices)
        internal
        pure
        returns (bytes memory)
    {
        return encodeRecord(target, data, false, value > 0, value, splices);
    }

    function encodeDynamicValueCall(address target, bytes memory data) internal pure returns (bytes memory) {
        Splice[] memory empty;
        return encodeRecord(target, data, false, true, 0, empty);
    }
}

library VarLib {
    struct Var {
        uint256 callIndex;
        uint256 start;
        uint256 length;
    }

    function first(uint256 callIndex) internal pure returns (Var memory) {
        return Var(callIndex, 0x0, 0x20);
    }

    function second(uint256 callIndex) internal pure returns (Var memory) {
        return Var(callIndex, 0x20, 0x20);
    }

    function third(uint256 callIndex) internal pure returns (Var memory) {
        return Var(callIndex, 0x40, 0x20);
    }

    function withMemRange(uint256 callIndex, uint256 start, uint256 length) internal pure returns (Var memory) {
        return Var(callIndex, start, length);
    }
}

/// @dev Minimal Solidity-side transaction builder for tests: record calls, wire outputs to inputs
/// or ETH values, then `build()` the packed `bytes script` `MulticallScripter.execute` expects.
contract Scripter is CallBuilder {
    struct LogicalSplice {
        uint256 consumer;
        bool isValue;
        uint256 targetOffset;
        uint16 src;
        uint16 len;
    }

    struct Call {
        address target;
        bytes fnCalldata;
        bool isStatic;
        bool hasValue;
        uint256 msgValue;
        LogicalSplice[] splices;
    }

    Call[] public calls;

    function _pushCall(address target, bytes memory callData, bool isStatic, bool hasValue, uint256 value)
        private
        returns (uint256 idx)
    {
        idx = calls.length;
        calls.push();
        Call storage c = calls[idx];
        c.target = target;
        c.fnCalldata = callData;
        c.isStatic = isStatic;
        c.hasValue = hasValue || value > 0;
        c.msgValue = value;
    }

    function call_static(address target, bytes memory callData) external returns (uint256) {
        return _pushCall(target, callData, true, false, 0);
    }

    function call(address target, bytes memory callData, uint256 value) external returns (uint256) {
        return _pushCall(target, callData, false, value > 0, value);
    }

    function callDynamicValue(address target, bytes memory callData) external returns (uint256) {
        return _pushCall(target, callData, false, true, 0);
    }

    function useCallOutput(VarLib.Var memory returnData, VarLib.Var memory callParameter) public {
        require(returnData.callIndex < callParameter.callIndex, "Can only use output from previous calls");
        calls[returnData.callIndex].splices.push(
            LogicalSplice({
                consumer: callParameter.callIndex,
                isValue: false,
                targetOffset: callParameter.start + 4,
                src: uint16(returnData.start),
                len: uint16(callParameter.length)
            })
        );
    }

    function useCallOutputAsValue(VarLib.Var memory returnData, uint256 consumerCallIndex) public {
        require(returnData.callIndex < consumerCallIndex, "Can only use output from previous calls");
        require(calls[consumerCallIndex].hasValue, "Consumer call must have hasValue");
        calls[returnData.callIndex].splices.push(
            LogicalSplice({
                consumer: consumerCallIndex,
                isValue: true,
                targetOffset: 0,
                src: uint16(returnData.start),
                len: 32
            })
        );
    }

    function build() external view returns (bytes memory script) {
        uint256 n = calls.length;
        uint256[] memory recStart = new uint256[](n);
        uint256[] memory recEnd = new uint256[](n);
        uint256 cursor;

        for (uint256 i; i < n; ++i) {
            Call storage c = calls[i];
            recStart[i] = cursor;
            cursor += HEADER_BYTES + (c.hasValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + c.fnCalldata.length
                + c.splices.length * SPLICE_SIZE;
            recEnd[i] = cursor;
        }

        for (uint256 i; i < n; ++i) {
            Call storage c = calls[i];
            Splice[] memory resolved = new Splice[](c.splices.length);
            for (uint256 j; j < c.splices.length; ++j) {
                LogicalSplice storage ls = c.splices[j];
                Call storage consumer = calls[ls.consumer];
                uint256 absDest = ls.isValue
                    ? recStart[ls.consumer] + HEADER_BYTES
                    : recStart[ls.consumer] + HEADER_BYTES + (consumer.hasValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES
                        + ls.targetOffset;
                resolved[j] = Splice(uint24(absDest - recEnd[i]), ls.src, ls.len);
            }
            script = bytes.concat(script, encodeRecord(c.target, c.fnCalldata, c.isStatic, c.hasValue, c.msgValue, resolved));
        }
    }
}

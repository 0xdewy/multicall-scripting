// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Constants} from "./MulticallScripter.sol";

/// @title MulticallScripterReadOnly
/// @notice Read-only twin of `MulticallScripter`: same packed `script` encoding and splicing,
/// but every call runs as `staticcall` and the function returns the complete return data of every
/// call. Use it through `eth_call` to evaluate a chain of reads in one round trip with intermediate
/// values visible.
///
/// Differences from the executor:
/// - `view`: non-static records (including ones with FLAG_VALUE) run as `staticcall`, so a callee
///   that writes reverts. Inline ETH values are skipped; no ETH can be sent.
/// - returns `bytes[]` with one entry per call holding that call's full return data, regardless
///   of how much of it the splices copied onward.
/// - has no asset recovery path. Never send tokens to this address.
contract MulticallScripterReadOnly is Constants {
    /// @dev 0x16c412f8 — truncated record, FLAG_STATIC combined with FLAG_VALUE, or self-modified record count
    error InvalidScript();
    /// @dev 0xd558ad4e — a return-data write would land outside the script buffer
    error InvalidMemoryTarget();
    /// @dev 0xcbce8a22 — callee returned fewer bytes than a splice requires
    error InsufficientReturnData();

    /// @notice Run every call record in `script` as a staticcall, splicing return data into later
    /// records as specified, and return every call's full return data.
    function execute(bytes calldata script) external view returns (bytes[] memory) {
        assembly ("memory-safe") {
            function fail(selector) {
                mstore(0x00, selector)
                revert(0x1c, 0x04)
            }

            function bubble() {
                returndatacopy(0x00, 0, returndatasize())
                revert(0x00, returndatasize())
            }

            // Copy the packed script once.
            let regionStart := mload(0x40)
            let regionEnd := add(regionStart, script.length)
            calldatacopy(regionStart, script.offset, script.length)

            // ---- 1. Pre-scan to count records and validate framing before allocating the output head table.
            let n := 0
            for { let scan := regionStart } lt(scan, regionEnd) {} {
                let flags := shr(248, mload(scan))
                let isStatic := and(flags, FLAG_STATIC)
                let hasValue := and(flags, FLAG_VALUE)
                let numSplices := and(flags, SPLICE_COUNT_MASK)
                let p := add(scan, 21)
                if hasValue {
                    if isStatic { fail(0x16c412f8) } // InvalidScript()
                    if gt(add(p, 34), regionEnd) { fail(0x16c412f8) } // InvalidScript()
                    p := add(p, 32)
                }
                if gt(add(p, 2), regionEnd) { fail(0x16c412f8) } // InvalidScript()
                let argsLen := shr(240, mload(p))
                scan := add(add(add(p, 2), argsLen), mul(numSplices, SPLICE_SIZE))
                if gt(scan, regionEnd) { fail(0x16c412f8) } // InvalidScript()
                n := add(n, 1)
            }

            // ---- 2. Result header right after the script buffer: [0x20][n][ptr_0 .. ptr_{n-1}]; entries follow.
            let ret := regionEnd
            mstore(ret, 0x20)
            mstore(add(ret, 0x20), n)
            let heads := add(ret, 0x40)
            let free := add(heads, shl(5, n))
            mstore(0x40, free)

            // ---- 3. Execute records, appending each return data as the next entry.
            let i := 0
            for { let ptr := regionStart } lt(ptr, regionEnd) {} {
                if eq(i, n) { fail(0x16c412f8) } // InvalidScript()

                let header := mload(ptr)
                let flags := shr(248, header)
                let target := and(shr(88, header), 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF)
                let isStatic := and(flags, FLAG_STATIC)
                let hasValue := and(flags, FLAG_VALUE)
                let numSplices := and(flags, SPLICE_COUNT_MASK)

                let p := add(ptr, 21)
                if hasValue {
                    if isStatic { fail(0x16c412f8) } // InvalidScript()
                    if gt(add(p, 34), regionEnd) { fail(0x16c412f8) } // InvalidScript()
                    p := add(p, 32)
                }
                if gt(add(p, 2), regionEnd) { fail(0x16c412f8) } // InvalidScript()

                let argsLen := shr(240, mload(p))
                let args := add(p, 2)
                let sPtr := add(args, argsLen)
                let nextRec := add(sPtr, mul(numSplices, SPLICE_SIZE))
                if gt(nextRec, regionEnd) { fail(0x16c412f8) } // InvalidScript()

                if iszero(staticcall(gas(), target, args, argsLen, 0x00, 0x00)) { bubble() }

                let size := returndatasize()
                mstore(add(heads, shl(5, i)), sub(free, heads))
                let data := add(free, 0x20)
                mstore(free, size)
                returndatacopy(data, 0x00, size)
                free := add(data, and(add(size, 31), not(31)))
                mstore(0x40, free)

                for {} lt(sPtr, nextRec) { sPtr := add(sPtr, SPLICE_SIZE) } {
                    let w := mload(sPtr)
                    let dest := add(nextRec, shr(232, w))
                    let src := and(shr(216, w), 0xFFFF)
                    let len := and(shr(200, w), 0xFFFF)
                    if gt(add(dest, len), regionEnd) { fail(0xd558ad4e) } // InvalidMemoryTarget()
                    if gt(add(src, len), size) { fail(0xcbce8a22) } // InsufficientReturnData()
                    mcopy(dest, add(data, src), len)
                }

                ptr := nextRec
                i := add(i, 1)
            }

            if iszero(eq(i, n)) { fail(0x16c412f8) } // InvalidScript()
            return(ret, sub(free, ret))
        }
    }
}

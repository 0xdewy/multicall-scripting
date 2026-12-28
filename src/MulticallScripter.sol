// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

/// @dev Packed script binary layout constants. The canonical definition is schema/offset-schema.json;
/// the JS and Rust layers derive their constants from it and this file mirrors it by hand.
contract Constants {
    uint256 constant FLAG_STATIC = 0x80;
    uint256 constant FLAG_VALUE = 0x40;
    uint256 constant SPLICE_COUNT_MASK = 0x3F;
    uint256 constant SPLICE_SIZE = 7;
}

/// @title MulticallScripter
/// @notice Stateless, permissionless executor for a packed sequence of calls whose return data can
/// be spliced into the calldata or ETH value of later calls, all inside one transaction.
///
/// Trust model: the caller supplies the entire `script` buffer. The contract only guarantees that
/// it executes the call records in order, splices return data exactly as the records describe, and
/// reverts (bubbling the callee's revert data) if any call fails.
///
/// Because anyone can call `execute`, anything left in this contract (tokens, allowances, ETH) is
/// claimable by anyone. Scripts must move every asset out before the transaction ends. Unspent
/// `msg.value` is refunded to the caller automatically; ETH sent outside `execute` is rejected.
///
/// Script binary layout (concatenated call records, big-endian, no padding):
///   [1 byte flags][20 bytes target][32 bytes value if FLAG_VALUE][2 bytes argsLen][argsLen bytes args]
///   [numSplices * 7 bytes splices]
///
/// - flags:
///     bit 7 (0x80): FLAG_STATIC (1 = staticcall, 0 = call)
///     bit 6 (0x40): FLAG_VALUE  (1 = 32-byte value follows target; invalid with FLAG_STATIC)
///     bits 0..5 (0x3F): numSplices (0..63)
/// - Each 7-byte splice is [uint24 dest][uint16 src][uint16 len]:
///     dest: byte offset relative to the start of the *next* call record (can target a later call's
///           calldata or its inline 32-byte value field).
///     src:  byte offset into the current call's returndata.
///     len:  number of bytes to copy (callee must return at least src + len bytes).
contract MulticallScripter is Constants {
    /// @dev 0x16c412f8 — truncated record or FLAG_STATIC combined with FLAG_VALUE
    error InvalidScript();
    /// @dev 0xd558ad4e — a return-data write would land outside the script buffer
    error InvalidMemoryTarget();
    /// @dev 0xcbce8a22 — callee returned fewer bytes than a splice requires
    error InsufficientReturnData();
    /// @dev 0xf0c49d44 — could not refund unspent msg.value to the caller
    error RefundFailed();
    /// @dev 0x60f8f321 — direct ETH transfers are rejected; send value through execute()
    error EthNotAccepted();

    receive() external payable virtual {
        revert EthNotAccepted();
    }

    /// @notice Execute every call record in `script` in order, splicing return data into later
    /// records as specified. Reverts on the first failing call. Unspent msg.value is refunded.
    /// @param script Concatenated binary call records.
    function execute(bytes calldata script) public payable virtual {
        assembly ("memory-safe") {
            function fail(selector) {
                mstore(0x00, selector)
                revert(0x1c, 0x04)
            }

            function bubble() {
                returndatacopy(0x00, 0, returndatasize())
                revert(0x00, returndatasize())
            }

            function execGeneral(ptr, regionEnd, flags, target) -> nextRec, spent {
                let isStatic := and(flags, FLAG_STATIC)
                let hasValue := and(flags, FLAG_VALUE)
                let numSplices := and(flags, SPLICE_COUNT_MASK)

                let p := add(ptr, 21)
                if hasValue {
                    if isStatic { fail(0x16c412f8) } // InvalidScript()
                    spent := mload(p)
                    p := add(p, 32)
                }

                let argsLen := shr(240, mload(p))
                let args := add(p, 2)
                let sPtr := add(args, argsLen)
                nextRec := add(sPtr, mul(numSplices, SPLICE_SIZE))
                if gt(nextRec, regionEnd) { fail(0x16c412f8) } // InvalidScript()

                switch isStatic
                case 0 {
                    if iszero(call(gas(), target, spent, args, argsLen, 0, 0)) { bubble() }
                }
                default {
                    if iszero(staticcall(gas(), target, args, argsLen, 0, 0)) { bubble() }
                }

                for {} lt(sPtr, nextRec) { sPtr := add(sPtr, SPLICE_SIZE) } {
                    let w := mload(sPtr)
                    let dest := add(nextRec, shr(232, w))
                    let src := and(shr(216, w), 0xFFFF)
                    let len := and(shr(200, w), 0xFFFF)
                    if gt(add(dest, len), regionEnd) { fail(0xd558ad4e) } // InvalidMemoryTarget()
                    if gt(add(src, len), returndatasize()) { fail(0xcbce8a22) } // InsufficientReturnData()
                    returndatacopy(dest, src, len)
                }
            }

            let ptr := mload(0x40)
            let regionEnd := add(ptr, script.length)
            calldatacopy(ptr, script.offset, script.length)
            // Keep 96 bytes of headroom past regionEnd so fixed-width mload peeks stay within
            // allocated memory before bounds checks reject truncated records.
            mstore(0x40, add(regionEnd, 0x60))

            let ethSpent := 0

            for {} lt(ptr, regionEnd) {} {
                let header := mload(ptr)
                let flags := shr(248, header)
                let target := shr(88, header)

                switch flags
                case 0x80 {
                    // staticcall, 0 splices
                    let argsLen := and(shr(72, header), 0xFFFF)
                    let args := add(ptr, 23)
                    ptr := add(args, argsLen)
                    if gt(ptr, regionEnd) { fail(0x16c412f8) }
                    if iszero(staticcall(gas(), target, args, argsLen, 0, 0)) { bubble() }
                }
                case 0x81 {
                    // staticcall, 1 splice
                    let argsLen := and(shr(72, header), 0xFFFF)
                    let args := add(ptr, 23)
                    let sPtr := add(args, argsLen)
                    ptr := add(sPtr, SPLICE_SIZE)
                    if gt(ptr, regionEnd) { fail(0x16c412f8) }
                    let w := mload(sPtr)
                    let dest := add(ptr, shr(232, w))
                    let src := and(shr(216, w), 0xFFFF)
                    let len := and(shr(200, w), 0xFFFF)
                    if gt(add(dest, len), regionEnd) { fail(0xd558ad4e) }
                    if iszero(src) {
                        if iszero(staticcall(gas(), target, args, argsLen, dest, len)) { bubble() }
                        if lt(returndatasize(), len) { fail(0xcbce8a22) }
                        continue
                    }
                    if iszero(staticcall(gas(), target, args, argsLen, 0, 0)) { bubble() }
                    if gt(add(src, len), returndatasize()) { fail(0xcbce8a22) }
                    returndatacopy(dest, src, len)
                }
                case 0x00 {
                    // call, 0 value, 0 splices
                    let argsLen := and(shr(72, header), 0xFFFF)
                    let args := add(ptr, 23)
                    ptr := add(args, argsLen)
                    if gt(ptr, regionEnd) { fail(0x16c412f8) }
                    if iszero(call(gas(), target, 0, args, argsLen, 0, 0)) { bubble() }
                }
                case 0x01 {
                    // call, 0 value, 1 splice
                    let argsLen := and(shr(72, header), 0xFFFF)
                    let args := add(ptr, 23)
                    let sPtr := add(args, argsLen)
                    ptr := add(sPtr, SPLICE_SIZE)
                    if gt(ptr, regionEnd) { fail(0x16c412f8) }
                    let w := mload(sPtr)
                    let dest := add(ptr, shr(232, w))
                    let src := and(shr(216, w), 0xFFFF)
                    let len := and(shr(200, w), 0xFFFF)
                    if gt(add(dest, len), regionEnd) { fail(0xd558ad4e) }
                    if iszero(src) {
                        if iszero(call(gas(), target, 0, args, argsLen, dest, len)) { bubble() }
                        if lt(returndatasize(), len) { fail(0xcbce8a22) }
                        continue
                    }
                    if iszero(call(gas(), target, 0, args, argsLen, 0, 0)) { bubble() }
                    if gt(add(src, len), returndatasize()) { fail(0xcbce8a22) }
                    returndatacopy(dest, src, len)
                }
                default {
                    let spent
                    ptr, spent := execGeneral(ptr, regionEnd, flags, target)
                    ethSpent := add(ethSpent, spent)
                }
            }

            // Refund unspent msg.value so nothing is left for the next caller to sweep.
            // A 7702 account calling itself already holds that ETH, so skip the self-transfer.
            if gt(callvalue(), ethSpent) {
                if iszero(eq(caller(), address())) {
                    if iszero(call(gas(), caller(), sub(callvalue(), ethSpent), 0x00, 0x00, 0x00, 0x00)) {
                        fail(0xf0c49d44) // RefundFailed()
                    }
                }
            }
        }
    }
}

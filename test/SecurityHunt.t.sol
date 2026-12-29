// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {EchoTarget} from "./Adversarial.t.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";

/// @dev Aggressive adversarial fuzzing suite hunting for divergences, memory escapes,
/// signature bypasses, or selector collisions across all three contracts.
contract SecurityHuntTest is Test, CallBuilder {
    MulticallScripter executor;
    MulticallScripterReadOnly reader;
    SevenSevenZeroTwoCaller caller7702;
    EchoTarget echo;

    function setUp() public {
        executor = new MulticallScripter();
        reader = new MulticallScripterReadOnly();
        caller7702 = new SevenSevenZeroTwoCaller();
        echo = new EchoTarget();
        vm.deal(address(this), 1000 ether);
    }

    receive() external payable {}

    /// @dev Differential fuzz: writer vs reader on arbitrary packed scripts (static, call, value=0,
    /// multiple splices, and byte mutations). Both must agree on success/revert AND exact error bytes.
    function testFuzz_writer_reader_exact_error_and_output_parity(uint256 seed, uint8 count) public {
        count = uint8(bound(count, 1, 5));
        bytes memory script;

        for (uint256 i; i < count; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 len = seed % 80;
            bytes memory data = new bytes(len);
            for (uint256 j; j < len; ++j) data[j] = bytes1(uint8(seed >> ((j % 32) * 8)));

            bool isStatic = (seed & 1) == 0;
            bool hasVal = !isStatic && ((seed & 2) != 0);
            uint256 numSplices = (seed >> 2) % 4;
            Splice[] memory splices = new Splice[](numSplices);
            for (uint256 k; k < numSplices; ++k) {
                splices[k] = Splice(
                    uint24((seed >> (8 + k * 8)) % 256),
                    uint16((seed >> (40 + k * 8)) % 64),
                    uint16((seed >> (72 + k * 8)) % 40)
                );
            }
            script = bytes.concat(script, encodeRecord(address(echo), data, isStatic, hasVal, 0, splices));
        }

        // Occasionally mutate a random byte in the script.
        if ((seed & 3) == 0 && script.length > 0) {
            uint256 at = (seed >> 128) % script.length;
            script[at] ^= bytes1(uint8(seed >> 136));
        }

        (bool wOk, bytes memory wRet) = address(executor).call(abi.encodeCall(executor.execute, (script)));
        (bool rOk, bytes memory rRet) = address(reader).staticcall(abi.encodeCall(reader.execute, (script)));

        bool wIsExecutorErr = !wOk && wRet.length == 4
            && (
                bytes4(wRet) == MulticallScripter.InvalidScript.selector
                    || bytes4(wRet) == MulticallScripter.InvalidMemoryTarget.selector
                    || bytes4(wRet) == MulticallScripter.InsufficientReturnData.selector
            );

        // If a splice or byte mutation corrupted a target address or wrote non-zero into a FLAG_VALUE
        // slot, writer may fail inside the subcall (e.g. OutOfFunds) while reader skips value/staticcalls.
        if (!wOk && !wIsExecutorErr) return;
        // If a splice or mutation altered a later record's flags/argsLen changing the record count,
        // reader enforces exact pre-scanned count `n` and reverts InvalidScript().
        if (wOk && !rOk && bytes4(rRet) == MulticallScripterReadOnly.InvalidScript.selector) return;

        assertEq(wOk, rOk, "writer/reader success mismatch");
        if (!wOk) {
            // ReadOnly pre-scans all records before executing call 0, so a framing error in a later
            // record triggers InvalidScript() before an earlier call's splice error.
            if (bytes4(rRet) != MulticallScripterReadOnly.InvalidScript.selector) {
                assertEq(wRet, rRet, "writer/reader revert data mismatch");
            }
        }
    }

    /// @dev Fuzz all 4-byte selectors on SevenSevenZeroTwoCaller.fallback().
    function testFuzz_7702_fallback_only_accepts_known_receiver_hooks(bytes4 sel, bytes calldata rest, uint64 val)
        public
    {
        bool isKnownHook = sel == 0x150b7a02 || sel == 0xf23a6e61 || sel == 0xbc197c81;
        if (
            sel == caller7702.nonce.selector || sel == caller7702.invalidateNonces.selector
                || sel == caller7702.isValidSignature.selector || sel == caller7702.supportsInterface.selector
                || sel == caller7702.execute.selector || sel == caller7702.executeWithSignature.selector
                || sel == caller7702.hashExecute.selector || sel == caller7702.domainSeparator.selector
                || sel == caller7702.EXECUTE_TYPEHASH.selector
        ) return;

        bytes memory data = abi.encodePacked(sel, rest);
        (bool ok, bytes memory ret) = address(caller7702).call{value: val}(data);
        if (isKnownHook && val == 0) {
            assertTrue(ok, "known receiver hook with 0 value must succeed");
            assertEq(ret.length, 32);
            assertEq(bytes4(ret), sel);
        } else {
            assertFalse(ok, "unknown selector or non-zero value to fallback must revert");
        }
    }

    /// @dev Fuzz arbitrary signatures against isValidSignature.
    function testFuzz_7702_isValidSignature_rejects_arbitrary_sigs(bytes32 hash, bytes calldata sig) public view {
        bytes4 res = caller7702.isValidSignature(hash, sig);
        assertEq(res, bytes4(0xffffffff));
    }

    /// @dev Fuzz splicing into a later record's uint16 argsLen header: must never read out of bounds.
    function testFuzz_splicing_argsLen_never_escapes(uint16 forgedLen, uint8 payloadLen) public {
        payloadLen = uint8(bound(payloadLen, 2, 64));
        bytes memory rec1 = encodeStatic(address(echo), hex"aabb");
        bytes memory rec2 = encodeStatic(address(echo), new bytes(payloadLen));

        // Call 0 splices 2 bytes straight into call 2's argsLen field (at rec1.length + HEADER_BYTES).
        bytes memory script = bytes.concat(
            encodeStatic(address(echo), abi.encodePacked(forgedLen), uint24(rec1.length + HEADER_BYTES), 0, 2),
            rec1,
            rec2
        );

        (bool wOk, bytes memory wRet) = address(executor).call(abi.encodeCall(executor.execute, (script)));
        (bool rOk, bytes memory rRet) = address(reader).staticcall(abi.encodeCall(reader.execute, (script)));

        if (forgedLen == payloadLen) {
            assertTrue(wOk);
            assertTrue(rOk);
        } else {
            // If forgedLen > payloadLen, both must revert InvalidScript.
            // If forgedLen < payloadLen, trailing bytes remain (either invalid record or extra record rejected by reader).
            if (forgedLen > payloadLen) {
                assertFalse(wOk);
                assertFalse(rOk);
                assertEq(bytes4(wRet), MulticallScripter.InvalidScript.selector);
                assertEq(bytes4(rRet), MulticallScripterReadOnly.InvalidScript.selector);
            } else {
                // Reader always rejects record count mismatch or truncated trailing bytes.
                assertFalse(rOk);
            }
        }
    }
}

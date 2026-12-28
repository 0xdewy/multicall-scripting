// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";

contract FormalTarget {
    uint256 public number;
    uint256 public received;

    function add(uint256 a, uint256 b) external pure returns (uint256) {
        unchecked {
            return a + b;
        }
    }

    function echo(uint256 x) external pure returns (uint256) {
        return x;
    }

    function pair(uint256 a, uint256 b) external pure returns (uint256, uint256) {
        return (a, b);
    }

    function setNum(uint256 n) external payable {
        number = n;
        received += msg.value;
    }
}

/// @notice Symbolic verification suite executed with Halmos (`uvx --from halmos halmos --contract FormalTest`).
/// Proves properties directly on the compiled Solc 0.8.28 via-IR EVM bytecode for all 2^256 inputs.
contract FormalTest is Test, CallBuilder {
    MulticallScripter executor;
    MulticallScripterReadOnly reader;
    SevenSevenZeroTwoCaller account;
    FormalTarget target;

    receive() external payable {}

    function setUp() public {
        executor = new MulticallScripter();
        reader = new MulticallScripterReadOnly();
        account = new SevenSevenZeroTwoCaller();
        target = new FormalTarget();
    }

    /// @dev For all symbolic msgVal and callVal, executor retains 0 ETH and refunds exact surplus.
    function check_executor_eth_conservation(uint128 msgVal, uint128 callVal) public {
        vm.assume(msgVal >= callVal);
        vm.deal(address(this), msgVal);

        bytes memory script = encodeCall(address(target), abi.encodeCall(target.setNum, (42)), callVal);
        uint256 beforeBal = address(this).balance;
        executor.execute{value: msgVal}(script);

        assert(address(executor).balance == 0);
        assert(address(target).balance == callVal);
        assert(target.received() == callVal);
        assert(address(this).balance == beforeBal - callVal);
    }

    /// @dev FLAG_STATIC | FLAG_VALUE always reverts InvalidScript for all symbolic numSplices, target, val.
    function check_executor_static_with_value_always_reverts(uint8 numSplices, address to, uint256 val) public {
        vm.assume(numSplices <= SPLICE_COUNT_MASK);
        bytes memory bad = new bytes(55);
        bad[0] = bytes1(uint8(FLAG_STATIC | FLAG_VALUE | numSplices));
        bytes20 tBytes = bytes20(to);
        for (uint256 i; i < 20; ++i) bad[1 + i] = tBytes[i];
        assembly ("memory-safe") {
            mstore(add(add(bad, 32), 21), val)
        }

        (bool ok, bytes memory ret) = address(executor).call(abi.encodeCall(executor.execute, (bad)));
        assert(!ok);
        assert(bytes4(ret) == MulticallScripter.InvalidScript.selector);
    }

    /// @dev A 1-call script with any non-zero splice target or length always reverts InvalidMemoryTarget.
    function check_executor_last_call_splice_always_reverts(bool isStatic, uint24 dest, uint16 src, uint16 len) public {
        vm.assume(dest > 0 || len > 0);
        Splice[] memory s = new Splice[](1);
        s[0] = Splice(dest, src, len);
        bytes memory script = encodeRecord(address(target), abi.encodeCall(target.echo, (1)), isStatic, false, 0, s);

        (bool ok, bytes memory ret) = address(executor).call(abi.encodeCall(executor.execute, (script)));
        assert(!ok);
        assert(bytes4(ret) == MulticallScripter.InvalidMemoryTarget.selector);
    }

    /// @dev Splicing past the 32 bytes returned by echo() always reverts InsufficientReturnData.
    function check_executor_short_returndata_always_reverts(uint16 src, uint16 len) public {
        vm.assume(uint256(src) + uint256(len) > 32);
        vm.assume(len <= 32);
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.echo, (1)), uint24(CD_OFFSET + 4), src, len),
            encodeCall(address(target), abi.encodeCall(target.setNum, (0)))
        );

        (bool ok, bytes memory ret) = address(executor).call(abi.encodeCall(executor.execute, (script)));
        assert(!ok);
        assert(bytes4(ret) == MulticallScripter.InsufficientReturnData.selector);
    }

    /// @dev Chained arithmetic add(a, b) -> add(c, res) -> setNum(res) computes a + b + c for all uint256.
    function check_executor_splice_exact_arithmetic(uint256 a, uint256 b, uint256 c) public {
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.add, (a, b)), uint24(CD_OFFSET + 36), 0, 32),
            encodeStatic(address(target), abi.encodeCall(target.add, (c, 0)), uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(target), abi.encodeCall(target.setNum, (0)))
        );
        executor.execute(script);

        uint256 expected;
        unchecked {
            expected = a + b + c;
        }
        assert(target.number() == expected);
    }

    /// @dev Dynamic ETH value spliced from call 0 into call 1's value field conserves ETH for all values.
    function check_executor_dynamic_value_exact(uint128 val, uint128 extra) public {
        uint256 totalSent = uint256(val) + uint256(extra);
        vm.deal(address(this), totalSent);

        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.echo, (val)), uint24(HEADER_BYTES), 0, 32),
            encodeDynamicValueCall(address(target), abi.encodeCall(target.setNum, (7)))
        );
        uint256 beforeBal = address(this).balance;
        executor.execute{value: totalSent}(script);

        assert(target.number() == 7);
        assert(target.received() == val);
        assert(address(target).balance == val);
        assert(address(executor).balance == 0);
        assert(address(this).balance == beforeBal - val);
    }

    /// @dev Any non-self caller attempting 7702 execute or invalidateNonces always reverts Unauthorized.
    function check_7702_unauthorized_always_reverts(address caller, uint256 newNonce) public {
        vm.assume(caller != address(account));
        uint256 nonceBefore = account.nonce();

        vm.prank(caller);
        (bool ok1, bytes memory ret1) = address(account).call(abi.encodeCall(account.execute, (hex"")));
        assert(!ok1);
        assert(bytes4(ret1) == SevenSevenZeroTwoCaller.Unauthorized.selector);

        vm.prank(caller);
        (bool ok2, bytes memory ret2) = address(account).call(abi.encodeCall(account.invalidateNonces, (newNonce)));
        assert(!ok2);
        assert(bytes4(ret2) == SevenSevenZeroTwoCaller.Unauthorized.selector);
        assert(account.nonce() == nonceBefore);
    }

    /// @dev Self-called invalidateNonces succeeds iff newNonce > currentNonce and updates nonce exactly.
    function check_7702_invalidateNonces_strictly_monotonic(uint256 newNonce) public {
        uint256 before = account.nonce();
        vm.prank(address(account));
        (bool ok, bytes memory ret) = address(account).call(abi.encodeCall(account.invalidateNonces, (newNonce)));
        if (newNonce > before) {
            assert(ok);
            assert(account.nonce() == newNonce);
        } else {
            assert(!ok);
            assert(bytes4(ret) == SevenSevenZeroTwoCaller.InvalidNonce.selector);
            assert(account.nonce() == before);
        }
    }

    /// @dev Expired executeWithSignature always reverts SignatureExpired regardless of signature bytes.
    function check_7702_expired_signature_always_reverts(uint256 deadline, uint256 ts) public {
        vm.assume(ts > deadline);
        vm.warp(ts);
        uint256 before = account.nonce();
        (bool ok, bytes memory ret) =
            address(account).call(abi.encodeCall(account.executeWithSignature, (hex"", deadline, new bytes(65))));
        assert(!ok);
        assert(bytes4(ret) == SevenSevenZeroTwoCaller.SignatureExpired.selector);
        assert(account.nonce() == before);
    }

    /// @dev 7702 fallback accepts only the 3 ERC-721/1155 receiver selectors with 0 ETH and returns selector.
    function check_7702_fallback_only_accepts_known_hooks(bytes4 sel, uint64 val) public {
        vm.assume(
            sel != account.nonce.selector && sel != account.invalidateNonces.selector
                && sel != account.isValidSignature.selector && sel != account.supportsInterface.selector
                && sel != account.execute.selector && sel != account.executeWithSignature.selector
                && sel != account.hashExecute.selector && sel != account.domainSeparator.selector
                && sel != account.EXECUTE_TYPEHASH.selector
        );
        vm.deal(address(this), val);
        (bool ok, bytes memory ret) = address(account).call{value: val}(abi.encodePacked(sel));
        bool isHook = sel == 0x150b7a02 || sel == 0xf23a6e61 || sel == 0xbc197c81;
        if (isHook && val == 0) {
            assert(ok);
            assert(ret.length == 32);
            assert(bytes4(ret) == sel);
        } else {
            assert(!ok);
        }
    }

    /// @dev ReadOnly executor computes exact chained arithmetic for all uint256 inputs.
    function check_readonly_matches_direct_for_all_inputs(uint256 a, uint256 b) public view {
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.add, (a, b)), uint24(CD_OFFSET + 36), 0, 32),
            encodeStatic(address(target), abi.encodeCall(target.add, (a, 0)))
        );
        bytes[] memory res = reader.execute(script);
        uint256 sum1;
        uint256 sum2;
        unchecked {
            sum1 = a + b;
            sum2 = a + sum1;
        }
        assert(res.length == 2);
        assert(abi.decode(res[0], (uint256)) == sum1);
        assert(abi.decode(res[1], (uint256)) == sum2);
    }

    /// @dev Multi-splice fan-out (execGeneral path) with src=0 and src=32 into two consumers.
    function check_executor_multi_splice_fanout_exact(uint256 a, uint256 b) public {
        bytes memory call1 = encodeCall(address(target), abi.encodeCall(target.setNum, (0)));
        Splice[] memory s = new Splice[](2);
        s[0] = Splice(uint24(CD_OFFSET + 4), 0, 32); // a -> call 1
        s[1] = Splice(uint24(call1.length + CD_OFFSET + 4), 32, 32); // b -> call 2
        bytes memory script = bytes.concat(
            encodeStatic(address(target), abi.encodeCall(target.pair, (a, b)), s),
            call1,
            encodeCall(address(target), abi.encodeCall(target.setNum, (0)))
        );
        executor.execute(script);
        assert(target.number() == b);
    }

    /// @dev Any 1-record script whose declared argsLen exceeds actual payload always reverts InvalidScript.
    function check_executor_truncated_record_always_reverts(bool isStatic, uint16 declaredLen) public {
        vm.assume(declaredLen > 4);
        bytes memory bad = new bytes(27); // 21 header + 2 argsLen + 4 actual bytes
        bad[0] = isStatic ? bytes1(uint8(FLAG_STATIC)) : bytes1(0);
        bad[21] = bytes1(uint8(declaredLen >> 8));
        bad[22] = bytes1(uint8(declaredLen & 0xFF));

        (bool ok, bytes memory ret) = address(executor).call(abi.encodeCall(executor.execute, (bad)));
        assert(!ok);
        assert(bytes4(ret) == MulticallScripter.InvalidScript.selector);
    }

    /// @dev EIP-2: any 65-byte signature with high-s ALWAYS fails ERC-1271 isValidSignature.
    function check_7702_high_s_malleable_rejected(bytes32 hash, bytes32 r, uint256 s, uint8 v) public view {
        vm.assume(s > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0);
        bytes4 res = account.isValidSignature(hash, abi.encodePacked(r, bytes32(s), v));
        assert(res == bytes4(0xffffffff));
    }

    /// @dev Any 65-byte signature with v not in {0, 1, 27, 28} ALWAYS fails ERC-1271 isValidSignature.
    function check_7702_invalid_v_rejected(bytes32 hash, bytes32 r, bytes32 s, uint8 v) public view {
        vm.assume(v != 0 && v != 1 && v != 27 && v != 28);
        bytes4 res = account.isValidSignature(hash, abi.encodePacked(r, s, v));
        assert(res == bytes4(0xffffffff));
    }

    /// @dev ReadOnly also rejects FLAG_STATIC | FLAG_VALUE with InvalidScript for all symbolic inputs.
    function check_readonly_static_with_value_always_reverts(uint8 numSplices, address to, uint256 val) public view {
        vm.assume(numSplices <= SPLICE_COUNT_MASK);
        bytes memory bad = new bytes(55);
        bad[0] = bytes1(uint8(FLAG_STATIC | FLAG_VALUE | numSplices));
        bytes20 tBytes = bytes20(to);
        for (uint256 i; i < 20; ++i) bad[1 + i] = tBytes[i];
        assembly ("memory-safe") {
            mstore(add(add(bad, 32), 21), val)
        }
        (bool ok, bytes memory ret) = address(reader).staticcall(abi.encodeCall(reader.execute, (bad)));
        assert(!ok);
        assert(bytes4(ret) == MulticallScripterReadOnly.InvalidScript.selector);
    }
}

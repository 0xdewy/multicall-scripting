// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {Math, DynamicReturn, SimpleReturn, ArrayElementAccess} from "./Helpers.sol";
import {Reverting} from "./MulticallScripter.t.sol";

contract BlobEcho {
    function echo(bytes calldata data) external pure returns (bytes memory) {
        return data;
    }

    function raw(uint256 len) external pure returns (bytes memory) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            for { let i := 0 } lt(i, len) { i := add(i, 1) } { mstore8(add(p, i), add(0xa0, i)) }
            return(p, len)
        }
    }
}

contract MulticallScripterReadOnlyTest is Test, CallBuilder {
    MulticallScripterReadOnly reader;
    MulticallScripter writer;
    Math math;
    DynamicReturn dynamicReturn;
    SimpleReturn simpleReturn;
    ArrayElementAccess arrayAccess;
    BlobEcho blobEcho;

    function setUp() public {
        reader = new MulticallScripterReadOnly();
        writer = new MulticallScripter();
        math = new Math();
        dynamicReturn = new DynamicReturn();
        simpleReturn = new SimpleReturn();
        arrayAccess = new ArrayElementAccess();
        blobEcho = new BlobEcho();
    }

    function test_chain_returns_every_result() public view {
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 2, 2), uint24(CD_OFFSET + 36), 0, 32),
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 2, 0), uint24(CD_OFFSET + 36), 0, 32),
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 10, 0))
        );

        bytes[] memory results = reader.execute(script);
        assertEq(results.length, 3);
        assertEq(abi.decode(results[0], (uint256)), 4);
        assertEq(abi.decode(results[1], (uint256)), 6);
        assertEq(abi.decode(results[2], (uint256)), 16);
    }

    function test_partial_slices_into_a_later_call() public view {
        Splice[] memory splices = new Splice[](2);
        splices[0] = Splice(uint24(CD_OFFSET + 4), 0x00, 32);
        splices[1] = Splice(uint24(CD_OFFSET + 36), 0x40, 32);

        bytes memory script = bytes.concat(
            encodeStatic(address(dynamicReturn), abi.encodeWithSelector(DynamicReturn.getTupleConstant.selector), splices),
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 0, 0))
        );

        bytes[] memory results = reader.execute(script);
        assertEq(results.length, 2);
        (uint256 a, uint256 b, uint256 c) = abi.decode(results[0], (uint256, uint256, uint256));
        assertEq(a, 1);
        assertEq(b, 2);
        assertEq(c, 3);
        assertEq(abi.decode(results[1], (uint256)), 4);
    }

    function test_consumer_two_calls_later() public view {
        bytes memory mid = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2));
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 10, 20), uint24(mid.length + CD_OFFSET + 4), 0, 32),
            mid,
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 0, 5))
        );
        bytes[] memory results = reader.execute(script);
        assertEq(abi.decode(results[0], (uint256)), 30);
        assertEq(abi.decode(results[1], (uint256)), 3);
        assertEq(abi.decode(results[2], (uint256)), 35);
    }

    function test_fuzz_returns_calldata_sized_data(bytes calldata blob) public view {
        vm.assume(blob.length <= 2048);
        bytes memory script = encodeStatic(address(blobEcho), abi.encodeCall(BlobEcho.echo, (blob)));
        bytes[] memory results = reader.execute(script);
        assertEq(results.length, 1);
        assertEq(abi.decode(results[0], (bytes)), blob);
    }

    function test_raw_returns_have_canonical_padding() public view {
        bytes memory script = bytes.concat(
            encodeStatic(address(blobEcho), abi.encodeCall(BlobEcho.raw, (1))),
            encodeStatic(address(blobEcho), abi.encodeCall(BlobEcho.raw, (33)))
        );
        bytes[] memory results = reader.execute(script);
        assertEq(results.length, 2);
        assertEq(results[0].length, 1);
        assertEq(results[1].length, 33);
        assertEq(uint8(results[0][0]), 0xa0);
        assertEq(uint8(results[1][32]), 0xc0);
    }

    function test_empty_batch() public view {
        bytes[] memory results = reader.execute(hex"");
        assertEq(results.length, 0);
    }

    function test_state_change_reverts() public {
        bytes memory script = encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(7)));
        vm.expectRevert();
        reader.execute(script);
    }

    function test_call_flag_and_value_on_pure_function_is_fine() public view {
        bytes memory script = encodeCall(address(math), abi.encodeWithSelector(Math.add.selector, 3, 4), 1 ether);
        bytes[] memory results = reader.execute(script);
        assertEq(abi.decode(results[0], (uint256)), 7);
    }

    function test_callee_revert_bubbles() public {
        Reverting rev = new Reverting();
        bytes memory script = encodeStatic(address(rev), abi.encodeWithSelector(Reverting.boom.selector, uint256(99)));
        vm.expectRevert(abi.encodeWithSelector(Reverting.Boom.selector, 99));
        reader.execute(script);
    }

    function test_short_return_data_reverts() public {
        bytes memory call2 = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 0, 0));
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), uint24(CD_OFFSET + 4), 32, 32),
            call2
        );
        vm.expectRevert(MulticallScripterReadOnly.InsufficientReturnData.selector);
        reader.execute(script);
    }

    function test_out_of_bounds_target_reverts() public {
        bytes memory script = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), 0, 0, 32);
        vm.expectRevert(MulticallScripterReadOnly.InvalidMemoryTarget.selector);
        reader.execute(script);
    }

    function test_invalid_script_reverts_both_executors() public {
        bytes memory bad = new bytes(60);
        bad[0] = bytes1(uint8(FLAG_STATIC | FLAG_VALUE));

        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        writer.execute(bad);

        vm.expectRevert(MulticallScripterReadOnly.InvalidScript.selector);
        reader.execute(bad);
    }

    function test_element_access_chain() public view {
        Splice[] memory splices = new Splice[](3);
        uint256 midLen = CD_OFFSET + 68 + SPLICE_SIZE;
        splices[0] = Splice(uint24(CD_OFFSET + 4), 64, 32);
        splices[1] = Splice(uint24(CD_OFFSET + 36), 96, 32);
        splices[2] = Splice(uint24(midLen + CD_OFFSET + 36), 128, 32);

        bytes memory script = bytes.concat(
            encodeStatic(address(arrayAccess), abi.encodeWithSelector(ArrayElementAccess.getConstantNumbers.selector), splices),
            encodeStatic(address(arrayAccess), abi.encodeWithSelector(ArrayElementAccess.sumTwoNumbers.selector, 0, 0), uint24(CD_OFFSET + 4), 0, 32),
            encodeStatic(address(arrayAccess), abi.encodeWithSelector(ArrayElementAccess.sumTwoNumbers.selector, 0, 0))
        );
        bytes[] memory results = reader.execute(script);
        assertEq(results.length, 3);
        assertEq(abi.decode(results[1], (uint256)), 300);
        assertEq(abi.decode(results[2], (uint256)), 600);
    }
}

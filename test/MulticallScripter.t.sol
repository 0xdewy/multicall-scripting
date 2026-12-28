// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {Math, SimpleReturn, DynamicReturn, Fuzzy} from "./Helpers.sol";

contract Reverting {
    error Boom(uint256 code);

    function boom(uint256 code) external pure {
        revert Boom(code);
    }
}

contract RejectsEth {}

contract MulticallScripterTest is Test, CallBuilder {
    MulticallScripter multicall;
    SimpleReturn simpleReturn;
    DynamicReturn dynamicReturn;
    Math math;
    Fuzzy fuzzy;

    function setUp() public {
        multicall = new MulticallScripter();
        simpleReturn = new SimpleReturn();
        dynamicReturn = new DynamicReturn();
        math = new Math();
        fuzzy = new Fuzzy();
    }

    receive() external payable {}

    // ────────────────────────── core chaining ──────────────────────────

    // math.add(2, 2) = 4 -> math.add(2, 4) = 6 -> math.setNum(6)
    function test_simple_usage_raw() public {
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 2, 2), uint24(CD_OFFSET + 36), 0, 32),
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 2, 0), uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, 0))
        );
        multicall.execute(script);
        assertEq(math.number(), 6);
    }

    function test_use_static_call_data_simple() public {
        bytes memory script = bytes.concat(
            encodeStatic(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.getConstant.selector), uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUint.selector, uint256(0)))
        );
        multicall.execute(script);
        assertEq(simpleReturn.getUint(), simpleReturn.getConstant());
    }

    function test_fuzz_simple_set_and_get(uint256 set) public {
        bytes memory script = bytes.concat(
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUint.selector, set)),
            encodeStatic(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.getUint.selector), uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)))
        );
        multicall.execute(script);
        assertEq(math.number(), set);
    }

    function test_use_state_changing_call_return(uint256 val, uint256 val2) public {
        bytes memory script = bytes.concat(
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUint.selector, val), 0, uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0))),
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUint.selector, val2), 0, uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)))
        );
        multicall.execute(script);
        assertEq(math.number(), val2);
    }

    function test_use_tuple_data() public {
        bytes memory script = bytes.concat(
            encodeStatic(address(dynamicReturn), abi.encodeWithSelector(DynamicReturn.getTupleConstant.selector), uint24(CD_OFFSET + 4), 0, 96),
            encodeCall(address(dynamicReturn), abi.encodeWithSelector(DynamicReturn.setTuple.selector, 0, 0, 0))
        );
        multicall.execute(script);
        (uint256 a, uint256 b, uint256 c) = dynamicReturn.tuple();
        assertEq(a, 1);
        assertEq(b, 2);
        assertEq(c, 3);
    }

    function test_partial_return_data() public {
        Splice[] memory splices = new Splice[](2);
        splices[0] = Splice(uint24(CD_OFFSET + 0x04), 0x00, 0x20);
        splices[1] = Splice(uint24(CD_OFFSET + 0x44), 0x40, 0x20);

        bytes memory script = bytes.concat(
            encodeCall(
                address(dynamicReturn),
                abi.encodeWithSelector(DynamicReturn.setTuple.selector, type(uint256).max, type(uint256).max, type(uint256).max)
            ),
            encodeStatic(address(dynamicReturn), abi.encodeWithSelector(DynamicReturn.getTupleConstant.selector), splices),
            encodeCall(
                address(dynamicReturn),
                abi.encodeWithSelector(DynamicReturn.setTuple.selector, uint256(0), type(uint256).max, uint256(0))
            )
        );
        multicall.execute(script);
        (uint256 a, uint256 b, uint256 c) = dynamicReturn.tuple();
        assertEq(a, 1);
        assertEq(b, type(uint256).max);
        assertEq(c, 3);
    }

    function test_call_partial_return_with_value() public {
        Splice[] memory splices = new Splice[](1);
        splices[0] = Splice(uint24(CD_OFFSET + 4), 0, 32);

        bytes memory script = bytes.concat(
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUint.selector, uint256(77)), 0, splices),
            encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)))
        );
        multicall.execute(script);
        assertEq(simpleReturn.getUint(), 77);
        assertEq(math.number(), 77);
    }

    function test_fuzz_bytes(bytes calldata startData) public {
        vm.assume(startData.length <= 2048);
        bytes memory setData = abi.encodeWithSelector(Fuzzy.changeState.selector, startData);
        bytes memory emptyPlaceholder = abi.encodeWithSelector(Fuzzy.changeState.selector, new bytes(startData.length));
        uint256 paddedLen = ((startData.length + 31) / 32) * 32;
        uint256 sliceLen = 32 + paddedLen;

        bytes memory script = bytes.concat(
            encodeCall(address(fuzzy), setData),
            encodeStatic(
                address(fuzzy),
                abi.encodeWithSelector(Fuzzy.getState.selector),
                uint24(CD_OFFSET + 36),
                32,
                uint16(sliceLen)
            ),
            encodeCall(address(fuzzy), emptyPlaceholder)
        );
        multicall.execute(script);
        assertEq(fuzzy.getState(), startData);
    }

    function test_empty_batch() public {
        multicall.execute(hex"");
    }

    function test_fanout_more_than_three_splices_in_one_call() public {
        // One static call splices into 5 consecutive calls directly (up to 63 supported).
        uint256 recLen = CD_OFFSET + 36;
        Splice[] memory splices = new Splice[](5);
        for (uint256 i; i < 5; ++i) {
            splices[i] = Splice(uint24(i * recLen + CD_OFFSET + 4), 0, 32);
        }
        bytes memory setZero = encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)));
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 10, 20), splices),
            setZero,
            setZero,
            setZero,
            setZero,
            setZero
        );
        multicall.execute(script);
        assertEq(math.number(), 30);
    }

    // ────────────────────────── ETH value & refunds ──────────────────────────

    function test_raw_data_simple_value() public {
        bytes memory script = encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 0x420);
        multicall.execute{value: 0x420}(script);
        assertEq(simpleReturn.getUint(), 0x420);
    }

    function test_raw_data_multiple_values() public {
        bytes memory script = bytes.concat(
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 1 ether),
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 2 ether)
        );
        multicall.execute{value: 3 ether}(script);
        assertEq(simpleReturn.getUint(), 2 ether);
        assertEq(address(simpleReturn).balance, 3 ether);
    }

    function test_unspent_value_is_refunded() public {
        uint256 before = address(this).balance;
        bytes memory script = encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 1 ether);
        multicall.execute{value: 3 ether}(script);
        assertEq(address(this).balance, before - 1 ether);
        assertEq(address(multicall).balance, 0);
    }

    function test_refund_to_non_payable_caller_reverts() public {
        RejectsEth caller = new RejectsEth();
        vm.deal(address(caller), 2 ether);
        bytes memory script = encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 1 ether);
        vm.prank(address(caller));
        vm.expectRevert(MulticallScripter.RefundFailed.selector);
        multicall.execute{value: 2 ether}(script);
    }

    function test_dynamic_eth_value_spliced_from_return() public {
        // Call 0 returns 0.37 ether and splices it straight into Call 1's inline 32-byte value field (offset HEADER_BYTES = 21).
        uint256 amt = 0.37 ether;
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 0.2 ether, 0.17 ether), uint24(HEADER_BYTES), 0, 32),
            encodeDynamicValueCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector))
        );
        uint256 before = address(this).balance;
        multicall.execute{value: 1 ether}(script);
        assertEq(simpleReturn.getUint(), amt);
        assertEq(address(simpleReturn).balance, amt);
        assertEq(address(multicall).balance, 0);
        assertEq(address(this).balance, before - amt, "unspent msg.value refunded");
    }

    function test_direct_eth_rejected() public {
        (bool ok, bytes memory ret) = address(multicall).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(bytes4(ret), MulticallScripter.EthNotAccepted.selector);
    }

    // ────────────────────────── validation & error paths ──────────────────────────

    function test_static_with_value_flag_reverts() public {
        bytes memory bad = new bytes(60);
        bad[0] = bytes1(uint8(FLAG_STATIC | FLAG_VALUE));
        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        multicall.execute(bad);
    }

    function test_truncated_record_reverts() public {
        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        multicall.execute(hex"80");

        // Header + target (21 bytes) missing argsLen
        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        multicall.execute(new bytes(21));

        // FLAG_VALUE set but too short for 32-byte value + 2-byte argsLen
        bytes memory shortVal = new bytes(54);
        shortVal[0] = bytes1(uint8(FLAG_VALUE));
        vm.expectRevert(MulticallScripter.InvalidScript.selector);
        multicall.execute(shortVal);
    }

    function test_last_call_cannot_write_return_data() public {
        bytes memory script = encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), 0, 0, 32);
        vm.expectRevert(MulticallScripter.InvalidMemoryTarget.selector);
        multicall.execute(script);
    }

    function test_splice_out_of_bounds_reverts() public {
        bytes memory call2 = encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)));
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), uint24(call2.length), 0, 32),
            call2
        );
        vm.expectRevert(MulticallScripter.InvalidMemoryTarget.selector);
        multicall.execute(script);
    }

    function test_short_return_data_reverts() public {
        bytes memory call2 = encodeCall(address(math), abi.encodeWithSelector(Math.setNum.selector, uint256(0)));
        bytes memory script = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(Math.add.selector, 1, 2), uint24(CD_OFFSET + 4), 32, 32),
            call2
        );
        vm.expectRevert(MulticallScripter.InsufficientReturnData.selector);
        multicall.execute(script);
    }

    function test_callee_revert_bubbles() public {
        Reverting rev = new Reverting();
        bytes memory script = encodeCall(address(rev), abi.encodeWithSelector(Reverting.boom.selector, uint256(42)));
        vm.expectRevert(abi.encodeWithSelector(Reverting.Boom.selector, 42));
        multicall.execute(script);
    }
}

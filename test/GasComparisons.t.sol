// SPDX-License-Identifier: Unlicense
pragma solidity >=0.8.0 <0.9.0;

import {Test} from "forge-std/Test.sol";
import "weiroll-huff/weiroll/Planner.sol";
import "weiroll-huff/weiroll/Weiroll.sol";
import "weiroll-huff/weiroll/CommandBuilder.sol";
import {Events, Math} from "./Helpers.sol";
import {MulticallScripter} from "../src/MulticallScripter.sol";
import {CallBuilder} from "./CallBuilder.sol";

interface IWeiroll {
    function execute(bytes32[] calldata _commands, bytes[] memory _state) external payable;
}

contract GasTest is Test, Events, CallBuilder {
    MulticallScripter multicall;
    Weiroll weiroll;
    Planner planner;
    Events events;
    Math math;

    function setUp() public {
        multicall = new MulticallScripter();
        weiroll = new Weiroll();
        planner = new Planner();
        events = new Events();
        math = new Math();
    }

    // call math.add() 30 times — assert Scripter beats Weiroll and stays within 3x direct cost
    function testGasCompareAddUints() public {
        uint256 a = 10000;
        uint256 b = 32490283094;

        uint256 weirollGas;
        uint256 scripterGas;
        uint256 directGas;
        uint256 g;

        assertGt(address(math).code.length, 0);
        assertGt(address(events).code.length, 0);

        // encode weiroll calls
        for (uint256 i = 0; i < 30; i++) {
            planner.staticCall(address(math), math.add.selector);
            planner.withRawArg(abi.encode(a), false);
            planner.withRawArg(abi.encode(b), false);
            bytes1 stateIndex = planner.saveOutput();
            planner.regularCall(address(events), events.logUint.selector);
            planner.withArg(stateIndex);
        }
        (bytes32[] memory _commands, bytes[] memory _state) = planner.encode();
        weiroll.execute(_commands, _state);
        weirollGas = vm.lastCallGas().gasTotalUsed;

        // encode calls for scripter contract
        bytes memory pairRec = bytes.concat(
            encodeStatic(address(math), abi.encodeWithSelector(math.add.selector, a, b), uint24(CD_OFFSET + 4), 0, 32),
            encodeCall(address(events), abi.encodeWithSelector(events.logUint.selector, uint256(0)))
        );
        bytes memory script;
        for (uint256 i = 0; i < 30; i++) {
            script = bytes.concat(script, pairRec);
        }
        multicall.execute(script);
        scripterGas = vm.lastCallGas().gasTotalUsed;

        // make calls directly for baseline
        g = gasleft();
        for (uint256 i = 0; i < 30; i++) {
            uint256 val = math.add(a, b);
            events.logUint(val);
        }
        directGas = g - gasleft();

        assertLt(scripterGas, weirollGas, "Scripter must beat Weiroll on 30-call chain");
        assertLt(scripterGas, directGas * 3, "Scripter overhead >3x direct calls");
        assertLt(weirollGas, directGas * 30, "Weiroll too slow vs direct");
    }
}

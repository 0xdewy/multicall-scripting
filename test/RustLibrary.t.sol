// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {Math, SimpleReturn} from "./Helpers.sol";

// Authoritative Rust <-> Solidity parity: builds a return-value-chaining script with the Rust
// CLI (crates/cli) over FFI, executes it through the real contract, and asserts on-chain state.
contract RustLibrary is Test {
    MulticallScripter multicall;
    Math math;
    SimpleReturn simpleReturn;

    function setUp() public {
        multicall = new MulticallScripter();
        math = new Math();
        simpleReturn = new SimpleReturn();
    }

    function test_rust_cli_chain_executes() public {
        string memory addr = vm.toString(address(math));
        string memory abiPath = "out/Helpers.sol/Math.json";

        string memory calls = string.concat(
            "[",
            _call(abiPath, addr, "add", '["2","2"]'),
            ",",
            _call(abiPath, addr, "add", '["2",{"callIndex":0,"offset":0,"size":32}]'),
            ",",
            _call(abiPath, addr, "setNum", '[{"callIndex":1,"offset":0,"size":32}]'),
            "]"
        );

        string memory json = _runRust(calls);
        multicall.execute(vm.parseJsonBytes(json, ".script"));

        assertEq(math.number(), 6, "rust-built chain did not execute correctly");
    }

    function test_rust_cli_value_call() public {
        uint256 sendValue = 0.5 ether;
        string memory addr = vm.toString(address(simpleReturn));

        string memory calls = string.concat(
            "[", _callV("out/Helpers.sol/SimpleReturn.json", addr, "setUintValue", "[]", '"500000000000000000"'), "]"
        );

        string memory json = _runRust(calls);
        vm.deal(address(this), sendValue);
        multicall.execute{value: sendValue}(vm.parseJsonBytes(json, ".script"));

        assertEq(simpleReturn.a(), sendValue, "msg.value did not reach the payable call");
    }

    function test_rust_cli_dynamic_value_call() public {
        string memory mathAddr = vm.toString(address(math));
        string memory srAddr = vm.toString(address(simpleReturn));

        string memory calls = string.concat(
            "[",
            _call("out/Helpers.sol/Math.json", mathAddr, "add", '["300","400"]'),
            ",",
            _callV(
                "out/Helpers.sol/SimpleReturn.json",
                srAddr,
                "setUintValue",
                "[]",
                '{"callIndex":0,"offset":0,"size":32}'
            ),
            "]"
        );

        string memory json = _runRust(calls);
        vm.deal(address(this), 1000);
        multicall.execute{value: 1000}(vm.parseJsonBytes(json, ".script"));

        assertEq(simpleReturn.a(), 700, "dynamic msg.value did not reach the payable call");
    }

    function _runRust(string memory calls) internal returns (string memory) {
        string[] memory inputs = new string[](9);
        inputs[0] = "cargo";
        inputs[1] = "run";
        inputs[2] = "--manifest-path";
        inputs[3] = "rust/Cargo.toml";
        inputs[4] = "-q";
        inputs[5] = "-p";
        inputs[6] = "multicall-scripter-cli";
        inputs[7] = "--";
        inputs[8] = calls;
        return string(vm.ffi(inputs));
    }

    function _callV(
        string memory abiPath,
        string memory target,
        string memory fn,
        string memory args,
        string memory valueJson
    ) internal pure returns (string memory) {
        return string.concat(
            '{"abiPath":"',
            abiPath,
            '","target":"',
            target,
            '","functionName":"',
            fn,
            '","args":',
            args,
            ',"value":',
            valueJson,
            "}"
        );
    }

    function _call(string memory abiPath, string memory target, string memory fn, string memory args)
        internal
        pure
        returns (string memory)
    {
        return _callV(abiPath, target, fn, args, '"0"');
    }

    receive() external payable {}
}

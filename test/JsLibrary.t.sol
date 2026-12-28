// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CallBuilder} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {
    SimpleReturn,
    DynamicReturn,
    Structs,
    DynamicVar,
    ArrayElementAccess,
    StringAndBytesOperations,
    Layouts
} from "./Helpers.sol";

contract JsLibrary is Test, CallBuilder {
    MulticallScripter multicall;

    SimpleReturn simpleReturn;
    DynamicReturn dynamicReturn;
    Structs structs;
    DynamicVar dynamicVar;
    ArrayElementAccess arrayElementAccess;
    StringAndBytesOperations stringAndBytesOps;
    Layouts layouts;

    function setUp() public {
        multicall = new MulticallScripter();
        simpleReturn = new SimpleReturn();
        dynamicReturn = new DynamicReturn();
        structs = new Structs();
        dynamicVar = new DynamicVar();
        arrayElementAccess = new ArrayElementAccess();
        stringAndBytesOps = new StringAndBytesOperations();
        layouts = new Layouts();
    }

    function _ffiScript(string memory scriptFile, address target, string memory abiPath) internal returns (bytes memory) {
        string[] memory inputs = new string[](4);
        inputs[0] = "bun";
        inputs[1] = scriptFile;
        inputs[2] = vm.toString(target);
        inputs[3] = abiPath;
        string memory json = string(vm.ffi(inputs));
        return vm.parseJsonBytes(json, ".script");
    }

    function _runJs(string memory scriptFile, address target, string memory abiPath) internal {
        multicall.execute(_ffiScript(scriptFile, target, abiPath));
    }

    function test_js_readonly() public {
        MulticallScripterReadOnly reader = new MulticallScripterReadOnly();
        bytes memory script =
            _ffiScript("js/test/readonly.js", address(arrayElementAccess), "out/Helpers.sol/ArrayElementAccess.json");
        bytes[] memory results = reader.execute(script);

        assertEq(results.length, 3);
        uint256[] memory numbers = abi.decode(results[0], (uint256[]));
        assertEq(numbers[2], 300);
        assertEq(abi.decode(results[1], (uint256)), 300, "numbers[0] + numbers[1]");
        assertEq(abi.decode(results[2], (uint256)), 600, "a + numbers[2], consumed two calls later");
    }

    function test_js_layouts() public {
        _runJs("js/test/layouts.js", address(layouts), "out/Helpers.sol/Layouts.json");

        assertEq(layouts.x(), 2 * 0xC0FFEE, "one descriptor feeds both tuple fields");
        assertEq(layouts.y(), 0xC0FFEE, "word spliced after a static tuple parameter");
        assertEq(layouts.numsLength(), 3);
        assertEq(layouts.nums(0), 30, "nums[2] spliced into array element 0");
        assertEq(layouts.nums(1), 5);
        assertEq(layouts.nums(2), 10, "nums[0] spliced into array element 2");
        assertEq(layouts.pairsLength(), 2);
        (uint256 a0, uint256 b0) = layouts.pairs(0);
        (uint256 a1, uint256 b1) = layouts.pairs(1);
        assertEq(a0, 4, "pairs[1].nB spliced into a struct inside an array");
        assertEq(b0, 9);
        assertEq(a1, 8);
        assertEq(b1, 1, "pairs[0].nA spliced into a struct inside an array");
        assertEq(layouts.text(), unicode"héllo ✓");
        assertEq(layouts.text2(), "seven", "dynamic tuple field spliced after a non-ASCII literal");
        assertEq(layouts.copiedSum(), 1234, "four in-order fields merged into one copy");
        assertEq(layouts.fixedPair(0), 11, "fixed-array output passed whole");
        assertEq(layouts.fixedPair(1), 22);
    }

    function test_js_complex_structs() public {
        _runJs("js/test/complexStructs.js", address(structs), "out/Helpers.sol/Structs.json");

        Structs.Complex memory stored = structs.getComplexStruct();
        assertEq(stored.a, 1);
        assertEq(stored.nested.nA, 2);
        assertEq(stored.nested.nB, 300, "descriptor inside a nested struct argument");
    }

    function test_js_raw_data_simple_value() public {
        bytes memory expected =
            encodeCall(address(simpleReturn), abi.encodeWithSelector(SimpleReturn.setUintValue.selector), 0x420);
        bytes memory jsScript =
            _ffiScript("js/test/simpleValue.js", address(simpleReturn), "out/Helpers.sol/SimpleReturn.json");
        assertEq(jsScript, expected, "JS script does not match Solidity encoder");

        multicall.execute{value: 0x420}(jsScript);
        assertEq(simpleReturn.getUint(), 0x420, "Wrong value was set");
    }

    function test_js_partial_return_data() public {
        bytes memory set1 = abi.encodeWithSelector(
            DynamicReturn.setTuple.selector, type(uint256).max, type(uint256).max, type(uint256).max
        );
        bytes memory get = abi.encodeWithSelector(DynamicReturn.getTupleConstant.selector);
        bytes memory set2 =
            abi.encodeWithSelector(DynamicReturn.setTuple.selector, uint256(0), type(uint256).max, uint256(0));

        Splice[] memory splices = new Splice[](2);
        splices[0] = Splice(uint24(CD_OFFSET + 0x04), 0x00, 0x20);
        splices[1] = Splice(uint24(CD_OFFSET + 0x44), 0x40, 0x20);

        bytes memory expected = bytes.concat(
            encodeCall(address(dynamicReturn), set1),
            encodeStatic(address(dynamicReturn), get, splices),
            encodeCall(address(dynamicReturn), set2)
        );

        bytes memory jsScript =
            _ffiScript("js/test/multiple_variables.js", address(dynamicReturn), "out/Helpers.sol/DynamicReturn.json");
        assertEq(jsScript, expected, "JS script does not match Solidity encoder");

        multicall.execute(jsScript);
        (uint256 a, uint256 b, uint256 c) = dynamicReturn.tuple();
        assertEq(a, 1);
        assertEq(b, type(uint256).max);
        assertEq(c, 3);
    }

    function test_js_calldata_dynamic_var() public {
        _runJs("js/test/calldataDynamicVar.js", address(dynamicVar), "out/Helpers.sol/DynamicVar.json");
        address[] memory storedAddresses = dynamicVar.getAddresses();
        assertEq(storedAddresses.length, 3);
        assertEq(storedAddresses[0], address(0xcafe));
        assertEq(storedAddresses[1], address(0xbeef));
        assertEq(storedAddresses[2], address(0xdead));
    }

    function test_js_dynamic_array() public {
        _runJs("js/test/dynamicArray.js", address(dynamicVar), "out/Helpers.sol/DynamicVar.json");
        address[] memory storedAddresses = dynamicVar.getAddresses();
        assertEq(storedAddresses.length, 3);
        assertEq(storedAddresses[0], address(0xcafe));
        assertEq(storedAddresses[1], address(0xbeef));
        assertEq(storedAddresses[2], address(0xdead));
    }

    function test_js_use_dynamic_var() public {
        _runJs("js/test/useDynamicVar.js", address(dynamicVar), "out/Helpers.sol/DynamicVar.json");
        address[] memory storedAddresses = dynamicVar.getAddresses();
        assertEq(storedAddresses.length, 3);
        assertEq(storedAddresses[0], address(0xcafe));
        assertEq(storedAddresses[1], address(0xbeef));
        assertEq(storedAddresses[2], address(0xdead));
    }

    function test_js_array_element_access_numbers() public {
        _runJs("js/test/arrayElementAccess.js", address(arrayElementAccess), "out/Helpers.sol/ArrayElementAccess.json");
        assertEq(arrayElementAccess.getNumberAt(0), 300);
        assertEq(arrayElementAccess.getNumberAt(1), 2);
        assertEq(arrayElementAccess.getNumberAt(2), 3);
        assertEq(arrayElementAccess.getAddressAt(0), address(0x1111111111111111111111111111111111111111));
        assertEq(arrayElementAccess.getAddressAt(1), address(0x2222222222222222222222222222222222222222));
        assertEq(arrayElementAccess.getAddressAt(2), address(0x3333333333333333333333333333333333333333));
    }

    function test_js_string_operations() public {
        _runJs(
            "js/test/stringOperations.js", address(stringAndBytesOps), "out/Helpers.sol/StringAndBytesOperations.json"
        );
        assertEq(stringAndBytesOps.getText(), string("Hello, Multicall Scripting!"));
    }

    function test_js_bytes_operations() public {
        _runJs(
            "js/test/bytesOperations.js", address(stringAndBytesOps), "out/Helpers.sol/StringAndBytesOperations.json"
        );
        assertEq(stringAndBytesOps.getDynamicBytes(), hex"deadbeefcafebabe1234567890abcdef11223344");
    }

    function test_js_encoding_roundtrip() public {
        string[] memory inputs = new string[](2);
        inputs[0] = "bun";
        inputs[1] = "js/test/encodingRoundtrip.js";
        string memory json = string(vm.ffi(inputs));

        address T = address(1);
        assertEq(
            vm.parseJsonBytes(json, ".staticCallSimple"),
            encodeStatic(T, hex"70a08231", 0x24, 0, 0x20),
            "staticCallSimple mismatch"
        );
        assertEq(
            vm.parseJsonBytes(json, ".stateChangingNoValue"),
            encodeCall(T, hex"12345678"),
            "stateChangingNoValue mismatch"
        );
        assertEq(
            vm.parseJsonBytes(json, ".stateChangingWithValue"),
            encodeCall(T, hex"12345678", 1000),
            "stateChangingWithValue mismatch"
        );
        assertEq(
            vm.parseJsonBytes(json, ".partialReturnOne"),
            encodeStatic(T, hex"70a08231", 0x04, 0x20, 0x20),
            "partialReturnOne mismatch"
        );
        Splice[] memory two = new Splice[](2);
        two[0] = Splice(0x04, 0x00, 0x20);
        two[1] = Splice(0x44, 0x40, 0x20);
        assertEq(
            vm.parseJsonBytes(json, ".partialReturnTwo"),
            encodeStatic(T, hex"70a08231", two),
            "partialReturnTwo mismatch"
        );
    }

    function test_js_cli_dynamic_value_call() public {
        string memory calls = string.concat(
            '[{"abiPath":"out/Helpers.sol/SimpleReturn.json","target":"',
            vm.toString(address(simpleReturn)),
            '","functionName":"getConstant","args":[],"value":"0"},',
            '{"abiPath":"out/Helpers.sol/SimpleReturn.json","target":"',
            vm.toString(address(simpleReturn)),
            '","functionName":"setUintValue","args":[],"value":{"callIndex":0,"offset":0,"size":32}}]'
        );
        string[] memory inputs = new string[](3);
        inputs[0] = "bun";
        inputs[1] = "js/cli.js";
        inputs[2] = calls;
        bytes memory script = vm.parseJsonBytes(string(vm.ffi(inputs)), ".script");

        uint256 before = address(this).balance;
        multicall.execute{value: 100}(script);
        assertEq(simpleReturn.getUint(), 69, "dynamic ETH value from JS CLI");
        assertEq(address(this).balance, before - 69, "unspent ETH refunded");
    }

    receive() external payable {}
}

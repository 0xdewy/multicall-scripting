// Unit tests for the builder's position arithmetic: every splice dest / src / len below is worked
// out by hand from the ABI encoding and packed record layout. The same layouts are executed
// on-chain in test/JsLibrary.t.sol:test_js_layouts via js/test/layouts.js.

import { describe, test, expect } from "bun:test";
import { TransactionBuilder, decodeScript, HEADER_BYTES, VALUE_BYTES, ARGS_LEN_BYTES, SPLICE_BYTES } from "../index.js";

const T = "0x0000000000000000000000000000000000000001";
const fn = (name, inputs, outputs, stateMutability = "view") => ({ type: "function", name, inputs, outputs, stateMutability });
const u = (name = "") => ({ name, type: "uint256" });
const STATIC = { name: "s", type: "tuple", components: [u("nA"), u("nB")] };

// Calldata inside the next record (without value) starts after [1 flags][20 target][2 argsLen] = 23 bytes.
const CD = HEADER_BYTES + ARGS_LEN_BYTES;

const ABI = [
    fn("getWord", [], [u()]),
    fn("getItem", [], [{ name: "", type: "tuple", components: [u("id"), { name: "name", type: "string" }] }]),
    fn("getCountAndNums", [], [u(), { name: "", type: "uint256[]" }]),
    fn("getPairs", [], [{ name: "", type: "tuple[]", components: [u("nA"), u("nB")] }]),
    fn("getTwoStrings", [], [{ name: "a", type: "string" }, { name: "b", type: "string" }]),
    fn("getFixed", [], [{ name: "", type: "uint256[2]" }]),
    fn("setWord", [u("w")], [], "nonpayable"),
    fn("payWord", [u("w")], [], "payable"),
    fn("setStaticThenWord", [STATIC, u("w")], [], "nonpayable"),
    fn("setNums", [u("a"), { name: "n", type: "uint256[]" }], [], "nonpayable"),
    fn("setPairs", [{ name: "p", type: "tuple[]", components: [u("nA"), u("nB")] }], [], "nonpayable"),
    fn("setTexts", [{ name: "a", type: "string" }, { name: "b", type: "string" }], [], "nonpayable"),
    fn("setBytes", [{ name: "b", type: "bytes" }], [], "nonpayable"),
];

const first = (b) => decodeScript(b.build())[0].splices;

describe("return-data offsets", () => {
    test("field of a dynamic tuple output sits behind the pointer word", () => {
        const b = new TransactionBuilder();
        const item = b.addCall(ABI, T, "getItem", []);
        b.addCall(ABI, T, "setWord", [item.id]);
        expect(first(b)).toEqual([{ dest: CD + 4, src: 32, len: 32 }]);
    });

    test("string field of a dynamic tuple output: tail after the tuple heads", () => {
        const b = new TransactionBuilder();
        const item = b.addCall(ABI, T, "getItem", []);
        item.name.with_length(5);
        b.addCall(ABI, T, "setTexts", ["", item.name]);
        // return: [ptr][id][name ptr][len][data] -> name tail at 96, 64 bytes copied
        // calldata: 4 + heads(64) + tail a(32) = 100 -> b's tail
        expect(first(b)).toEqual([{ dest: CD + 100, src: 96, len: 64 }]);
    });

    test("elements of a dynamic array that is the second output", () => {
        const b = new TransactionBuilder();
        const [, nums] = b.addCall(ABI, T, "getCountAndNums", []);
        nums.with_length(3);
        b.addCall(ABI, T, "setWord", [nums[1]]);
        // return: [count][ptr][len][e0][e1][e2] -> e1 at 128
        expect(first(b)).toEqual([{ dest: CD + 4, src: 128, len: 32 }]);
    });

    test("whole dynamic array output copied into an array argument", () => {
        const b = new TransactionBuilder();
        const [count, nums] = b.addCall(ABI, T, "getCountAndNums", []);
        nums.with_length(3);
        b.addCall(ABI, T, "setNums", [count, nums]);
        expect(first(b)).toEqual([
            { dest: CD + 4, src: 0, len: 32 },
            { dest: CD + 68, src: 64, len: 32 + 3 * 32 },
        ]);
    });

    test("struct field inside an array-of-structs output", () => {
        const b = new TransactionBuilder();
        const pairs = b.addCall(ABI, T, "getPairs", []);
        pairs.with_length(2);
        b.addCall(ABI, T, "setWord", [pairs[1].nB]);
        // return: [ptr][len][a0][b0][a1][b1] -> b1 at 160
        expect(first(b)).toEqual([{ dest: CD + 4, src: 160, len: 32 }]);
    });

    test("fixed-size array output is indexable inline", () => {
        const b = new TransactionBuilder();
        const arr = b.addCall(ABI, T, "getFixed", []);
        b.addCall(ABI, T, "setWord", [arr[1]]);
        expect(first(b)).toEqual([{ dest: CD + 4, src: 32, len: 32 }]);
    });

    test("second dynamic output is rejected, static outputs stay usable", () => {
        const b = new TransactionBuilder();
        const [a, c] = b.addCall(ABI, T, "getTwoStrings", []);
        expect(() => a.with_length(1)).toThrow("more than one dynamic value");
        expect(() => c.with_length(1)).toThrow("more than one dynamic value");
    });
});

describe("calldata targets", () => {
    test("descriptor inside a struct argument, after a static tuple parameter", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        const w2 = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setStaticThenWord", [{ nA: 1n, nB: w2 }, w]);
        const recs = decodeScript(b.build());
        // call 1 (w2) -> nB at CD + 4 + 32 = CD + 36 in call 2
        expect(recs[1].splices).toEqual([{ dest: CD + 36, src: 0, len: 32 }]);
        // call 0 (w) -> w at CD + 4 + 64 = CD + 68 in call 2, plus call 1's record (23 + 4 + 7 = 34 bytes)
        expect(recs[0].splices).toEqual([{ dest: 34 + CD + 68, src: 0, len: 32 }]);
    });

    test("descriptor inside an array argument of a multi-parameter function", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setNums", [1n, [2n, w]]);
        // heads 64 -> array tail at 4 + 64 = 68: [len][e0][e1] -> e1 at 68 + 64 = 132
        expect(first(b)).toEqual([{ dest: CD + 132, src: 0, len: 32 }]);
    });

    test("descriptor inside a struct inside an array argument", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setPairs", [[{ nA: 1n, nB: 2n }, { nA: w, nB: 3n }]]);
        // tail at 4 + 32 = 36: [len][a0][b0][a1][b1] -> a1 at 36 + 32 + 64 = 132
        expect(first(b)).toEqual([{ dest: CD + 132, src: 0, len: 32 }]);
    });

    test("non-ASCII literal before a dynamic descriptor is measured in UTF-8 bytes", () => {
        const b = new TransactionBuilder();
        const item = b.addCall(ABI, T, "getItem", []);
        item.name.with_length(5);
        b.addCall(ABI, T, "setTexts", ["héllo ✓", item.name]); // 9 bytes -> 32 padded
        expect(first(b)).toEqual([{ dest: CD + 132, src: 96, len: 64 }]);
    });

    test("consumer several calls after the producer", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setWord", [1n]); // record: 23 + 36 = 59
        b.addCall(ABI, T, "setWord", [2n]); // 59
        b.addCall(ABI, T, "setWord", [w]);
        expect(first(b)).toEqual([{ dest: 59 + 59 + CD + 4, src: 0, len: 32 }]);
    });

    test("dynamic ETH msg.value splices into the inline 32-byte value field", () => {
        const b = new TransactionBuilder();
        const amt = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "payWord", [amt], amt);
        const recs = decodeScript(b.build());
        expect(recs[1].hasValue).toBe(true);
        expect(recs[1].value).toBe(0n);
        expect(recs[0].splices).toEqual([
            { dest: HEADER_BYTES + VALUE_BYTES + ARGS_LEN_BYTES + 4, src: 0, len: 32 },
            { dest: HEADER_BYTES, src: 0, len: 32 },
        ]);
    });
});

describe("validation", () => {
    test("dynamic descriptor needs with_length", () => {
        const b = new TransactionBuilder();
        const item = b.addCall(ABI, T, "getItem", []);
        expect(() => b.addCall(ABI, T, "setTexts", ["", item.name])).toThrow("requires with_length()");
    });

    test("with_length only on dynamic values, and only non-negative integers", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        expect(() => w.with_length(1)).toThrow("is static");
        const item = b.addCall(ABI, T, "getItem", []);
        expect(() => item.name.with_length(-1)).toThrow("non-negative integer");
        expect(() => item.name.with_length(1.5)).toThrow("non-negative integer");
    });

    test("array elements need with_length and are bounds-checked", () => {
        const b = new TransactionBuilder();
        const [, nums] = b.addCall(ABI, T, "getCountAndNums", []);
        expect(() => nums[0]).toThrow("before indexing");
        nums.with_length(2);
        expect(() => nums[2]).toThrow("out of range");
        expect([...nums].length).toBe(2);
    });

    test("descriptor type must match the parameter kind", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        expect(() => b.addCall(ABI, T, "setBytes", [w])).toThrow("cannot pass a uint256 return value as a bytes argument");
    });

    test("msg.value on a view call is rejected", () => {
        const b = new TransactionBuilder();
        expect(() => b.addCall(ABI, T, "getWord", [], 1n)).toThrow("cannot receive msg.value");
    });

    test("a descriptor can feed multiple consumers", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setWord", [w]);
        b.addCall(ABI, T, "setWord", [w]);
        // call 1 record is 23 + 36 = 59 bytes
        expect(first(b)).toEqual([
            { dest: CD + 4, src: 0, len: 32 },
            { dest: 59 + CD + 4, src: 0, len: 32 },
        ]);
    });

    test("incompatible array shapes are rejected before any splice is recorded", () => {
        const b = new TransactionBuilder();
        const pairs = b.addCall(ABI, T, "getPairs", []).with_length(2);
        expect(() => b.addCall(ABI, T, "setNums", [0n, pairs])).toThrow("cannot pass");
        const wrongTuple = [{ ...ABI.find((f) => f.name === "setPairs"), inputs: [{ type: "tuple[]", components: [u("nA")] }] }];
        expect(() => b.addCall(wrongTuple, T, "setPairs", [pairs])).toThrow("cannot pass");
        b.addCall(ABI, T, "setPairs", [pairs]);
        expect(first(b)).toEqual([{ dest: CD + 36, src: 32, len: 160 }]);
    });

    test("failed calldata encoding leaves a descriptor reusable", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        expect(() => b.addCall(ABI, T, "setStaticThenWord", [{ nA: "invalid", nB: 0n }, w])).toThrow();
        b.addCall(ABI, T, "setWord", [w]);
        expect(first(b)).toEqual([{ dest: CD + 4, src: 0, len: 32 }]);
    });

    test("up to 63 slices per producing call; 64th is rejected cleanly", () => {
        const b = new TransactionBuilder();
        const w = b.addCall(ABI, T, "getWord", []);
        for (let i = 0; i < 63; i++) b.addCall(ABI, T, "setWord", [w]);
        expect(() => b.addCall(ABI, T, "setWord", [w])).toThrow("Too many variables");
        expect(b.calls).toHaveLength(64);
        expect(first(b)).toHaveLength(63);
    });

    test("contiguous slices merge into one copy", () => {
        const b = new TransactionBuilder();
        const pairs = b.addCall(ABI, T, "getPairs", []);
        pairs.with_length(2);
        b.addCall(ABI, T, "setPairs", [[{ nA: pairs[0].nA, nB: pairs[0].nB }, { nA: pairs[1].nA, nB: pairs[1].nB }]]);
        expect(first(b)).toEqual([{ dest: CD + 68, src: 64, len: 128 }]);
    });

    test("a fixed-array output that is not the only output can be passed as an array", () => {
        const abi = [fn("getMixed", [], [u("a"), { name: "arr", type: "uint256[2]" }]), fn("setArr", [{ name: "x", type: "uint256[2]" }], [], "nonpayable")];
        const b = new TransactionBuilder();
        const [, arr] = b.addCall(abi, T, "getMixed", []);
        expect(Array.isArray(arr)).toBe(true);
        b.addCall(abi, T, "setArr", [arr]);
        expect(first(b)).toEqual([{ dest: CD + 4, src: 32, len: 64 }]);
    });

    test("more than 254 calls with msg.value are supported", () => {
        const b = new TransactionBuilder();
        for (let i = 0; i < 260; i++) b.addCall(ABI, T, "payWord", [1n], 1n);
        const recs = decodeScript(b.build());
        expect(recs).toHaveLength(260);
        expect(recs.every((r) => r.hasValue && r.value === 1n)).toBe(true);
    });

    test("calltype follows state mutability", () => {
        const b = new TransactionBuilder();
        b.addCall(ABI, T, "getWord", []);
        b.addCall(ABI, T, "setWord", [1n]);
        const recs = decodeScript(b.build());
        expect(recs[0].isStatic).toBe(true);
        expect(recs[1].isStatic).toBe(false);
    });
});

test("references from another builder cannot silently bind to the same call index", () => {
    const a = new TransactionBuilder(), b = new TransactionBuilder();
    const [, own] = a.addCall(ABI, T, "getCountAndNums", []);
    const [, foreign] = b.addCall(ABI, T, "getCountAndNums", []);
    foreign.with_length(2);
    const before = a.build();
    expect(() => a.addCall(ABI, T, "setWord", [foreign[0]])).toThrow("another builder");
    expect(a.build()).toEqual(before);
    own.with_length(2);
    a.addCall(ABI, T, "setWord", [own[0]]);
    expect(decodeScript(a.build())).toHaveLength(2);
});

test("sole struct output with a field named length or unnamed components preserves field access", () => {
    const abi = [
        fn("getRange", [], [{ name: "r", type: "tuple", components: [u("start"), u("length")] }]),
        fn("takeUint", [u("n")], []),
        fn("getUnnamed", [], [{ name: "", type: "tuple", components: [u(""), u("")] }]),
    ];
    const b = new TransactionBuilder();
    const range = b.addCall(abi, T, "getRange", []);
    expect(range.start.offset).toBe(0);
    expect(range.length.offset).toBe(32);
    expect(range[1]).toBe(range.length);
    const [s, l] = range;
    expect(s).toBe(range.start);
    expect(l).toBe(range.length);
    b.addCall(abi, T, "takeUint", [range.length]);
    expect(first(b)).toEqual([{ dest: CD + 4, src: 32, len: 32 }]);
    const unnamed = b.addCall(abi, T, "getUnnamed", []);
    expect(Object.keys(unnamed)).toEqual(["0", "1"]);
    expect([...unnamed]).toEqual([unnamed[0], unnamed[1]]);
});

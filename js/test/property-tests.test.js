// Public-API batches checked against a separate ABI interpreter. Fixed seeds make failures replayable.
import { test, expect } from "bun:test";
import { encodeAbiParameters, decodeFunctionData, encodeFunctionData } from "viem";
import { TransactionBuilder, FLAG_STATIC, FLAG_VALUE, SPLICE_COUNT_MASK, SPLICE_BYTES } from "../index.js";

const T = "0x0000000000000000000000000000000000000001";
const ABI = [
    { type: "function", name: "add", stateMutability: "pure", inputs: [{ type: "uint256" }, { type: "uint256" }], outputs: [{ type: "uint256" }] },
    { type: "function", name: "echo", stateMutability: "pure", inputs: [{ type: "bytes" }], outputs: [{ type: "bytes" }] },
    { type: "function", name: "numbers", stateMutability: "pure", inputs: [{ type: "uint256[]" }], outputs: [{ type: "uint256[]" }] },
    { type: "function", name: "pay", stateMutability: "payable", inputs: [{ type: "uint256" }], outputs: [] },
];
const bytes = (hex) => Buffer.from(hex.slice(2), "hex");

function checkSeed(seed) {
    let state = seed;
    const random = (n) => {
        state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
        return (state >>> 0) % n;
    };
    const b = new TransactionBuilder();
    const calls = [];
    const outputs = [];
    for (let i = 0, n = 3 + random(10); i < n; ++i) {
        const fn = ABI[random(ABI.length)];
        const expectedArgs = [];
        const args = fn.inputs.map((param) => {
            const candidates = outputs.filter((o) => o.type === param.type && o.uses < 10);
            if (candidates.length && random(3) !== 0) {
                const source = candidates[random(candidates.length)];
                ++source.uses;
                expectedArgs.push(source.value);
                return source.ref;
            }
            const value = param.type === "uint256" ? BigInt(random(1000))
                : param.type === "bytes" ? "0x" + Array.from({ length: random(98) }, () => random(256).toString(16).padStart(2, "0")).join("")
                : Array.from({ length: random(5) }, () => BigInt(random(1000)));
            expectedArgs.push(value);
            return value;
        });
        let msgValue = 0n;
        let expectedValue = 0n;
        if (fn.name === "pay") {
            const uintOutputs = outputs.filter((o) => o.type === "uint256" && o.uses < 10);
            if (uintOutputs.length && random(2) === 0) {
                const source = uintOutputs[random(uintOutputs.length)];
                ++source.uses;
                msgValue = source.ref;
                expectedValue = source.value;
            } else {
                msgValue = BigInt(random(1000));
                expectedValue = msgValue;
            }
        }
        const value = fn.name === "add" ? expectedArgs[0] + expectedArgs[1] : fn.name === "pay" ? null : expectedArgs[0];
        const ref = b.addCall(ABI, T, fn.name, args, msgValue);
        if (fn.name === "echo" || fn.name === "numbers") {
            ref.with_length(fn.name === "echo" ? (value.length - 2) / 2 : value.length);
        }
        if (fn.outputs.length > 0) {
            outputs.push({ ref, value, type: fn.outputs[0].type, uses: 0 });
        }
        calls.push({
            fn,
            expectedArgs,
            expectedValue,
            result: fn.outputs.length > 0 ? bytes(encodeAbiParameters(fn.outputs, [value])) : Buffer.alloc(0),
        });
    }

    const region = bytes(b.build());
    let ptr = 0;
    for (const call of calls) {
        const flags = region[ptr];
        const isStatic = Boolean(flags & FLAG_STATIC);
        const hasValue = Boolean(flags & FLAG_VALUE);
        const numSplices = flags & SPLICE_COUNT_MASK;
        expect(isStatic && hasValue).toBe(false);

        let p = ptr + 21;
        let value = 0n;
        if (hasValue) {
            value = BigInt("0x" + region.subarray(p, p + 32).toString("hex"));
            p += 32;
        }
        expect(value).toBe(call.expectedValue);

        const argsLen = region.readUInt16BE(p);
        const argsStart = p + 2;
        const sPtr = argsStart + argsLen;
        const nextRec = sPtr + numSplices * SPLICE_BYTES;
        expect(nextRec).toBeLessThanOrEqual(region.length);

        const actualHex = "0x" + region.subarray(argsStart, sPtr).toString("hex");
        expect(decodeFunctionData({ abi: ABI, data: actualHex }).args).toEqual(call.expectedArgs);
        expect(actualHex).toBe(encodeFunctionData({ abi: ABI, functionName: call.fn.name, args: call.expectedArgs }));

        for (let s = 0; s < numSplices; s++) {
            const off = sPtr + s * SPLICE_BYTES;
            const dest = nextRec + ((region[off] << 16) | (region[off + 1] << 8) | region[off + 2]);
            const src = region.readUInt16BE(off + 3);
            const len = region.readUInt16BE(off + 5);
            expect(dest + len).toBeLessThanOrEqual(region.length);
            expect(src + len).toBeLessThanOrEqual(call.result.length);
            call.result.copy(region, dest, src, src + len);
        }
        ptr = nextRec;
    }
    expect(ptr).toBe(region.length);
}

test("generated scalar, bytes, array, and dynamic-value chains match an ABI reference interpreter", () => {
    for (let seed = 1; seed <= 100; ++seed) {
        try { checkSeed(seed); }
        catch (error) { throw new Error(`Replay with checkSeed(${seed}): ${error.message}`, { cause: error }); }
    }
});

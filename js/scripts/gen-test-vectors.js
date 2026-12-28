// Generates js/test-vectors.json — shared golden vectors for cross-language packed-record parity.
//
// The JS encoders are the source of truth for the vectors; both the JS suite
// (js/test/goldenVectors.test.js) and the Rust codec tests assert against this file. Regenerate
// with:  bun js/scripts/gen-test-vectors.js   (commit the result).

import { writeFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, join } from "path";
import { encodeCall, encodeScript } from "../encoding.js";

const T1 = "0x0000000000000000000000000000000000000001";
const T2 = "0xdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef";

const vectors = [];

function addVec(name, records) {
    vectors.push({
        name,
        records: records.map((r) => ({
            target: r.target,
            calldata: r.calldata ?? "0x",
            is_static: Boolean(r.isStatic),
            has_value: Boolean(r.hasValue) || BigInt(r.value ?? 0) > 0n,
            value: BigInt(r.value ?? 0).toString(),
            splices: (r.splices ?? []).map((s) => ({ dest: s.dest, src: s.src, len: s.len })),
        })),
        script: encodeScript(records),
    });
}

// 1. Empty script
addVec("empty", []);

// 2. Single static call, no splices
addVec("static_no_splices", [
    { target: T1, calldata: "0x70a08231", isStatic: true },
]);

// 3. Single state-changing call, no value, no splices
addVec("call_no_value", [
    { target: T2, calldata: "0x12345678", isStatic: false },
]);

// 4. State-changing call with static ETH value
addVec("call_with_value", [
    { target: T2, calldata: "0xd0e30db0", isStatic: false, value: 1000000000000000000n },
]);

// 5. State-changing call with dynamic ETH value placeholder (hasValue=true, value=0)
addVec("call_with_zero_value_slot", [
    { target: T2, calldata: "0xd0e30db0", isStatic: false, hasValue: true, value: 0n },
]);

// 6. Static call with 1 splice
addVec("static_one_splice", [
    { target: T1, calldata: "0x70a08231", isStatic: true, splices: [{ dest: 27, src: 0, len: 32 }] },
]);

// 7. Call with value and 3 splices (including boundary values)
addVec("call_value_and_boundary_splices", [
    {
        target: T2,
        calldata: "0xaabbccdd",
        isStatic: false,
        value: (1n << 256n) - 1n,
        splices: [
            { dest: 0, src: 0, len: 32 },
            { dest: 0xffffff, src: 0xffff, len: 0xffff },
            { dest: 12345, src: 64, len: 128 },
        ],
    },
]);

// 8. Multi-record script
addVec("two_records", [
    { target: T1, calldata: "0x11223344", isStatic: true, splices: [{ dest: 27, src: 0, len: 32 }] },
    { target: T2, calldata: "0x55667788" + "00".repeat(32), isStatic: false, value: 42n },
]);

// 9. Sanity check encodeCall matches single-record encodeScript
if (encodeCall({ target: T1, calldata: "0x", isStatic: true }) !== encodeScript([{ target: T1, calldata: "0x", isStatic: true }])) {
    throw new Error("encodeCall mismatch");
}

const outPath = join(dirname(fileURLToPath(import.meta.url)), "..", "test-vectors.json");
writeFileSync(outPath, JSON.stringify(vectors, null, 2) + "\n");
process.stdout.write(`wrote ${vectors.length} vectors to ${outPath}\n`);

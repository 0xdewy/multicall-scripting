// Asserts the JS encoders reproduce the committed golden vectors (js/test-vectors.json).
// The same file is consumed by the Rust codec tests (rust/crates/codec/tests/golden.rs), so this
// guards JS-side drift and pins JS<->Rust parity. Regenerate: bun js/scripts/gen-test-vectors.js

import { describe, test, expect } from "bun:test";
import { readFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, join } from "path";
import { encodeScript, decodeScript } from "../encoding.js";

const vectorsPath = join(dirname(fileURLToPath(import.meta.url)), "..", "test-vectors.json");
const vectors = JSON.parse(readFileSync(vectorsPath, "utf8"));

describe("golden vectors", () => {
    test("JS encoders and decoders match committed vectors", () => {
        expect(vectors.length).toBeGreaterThan(0);
        for (const v of vectors) {
            const records = v.records.map((r) => ({
                target: r.target,
                calldata: r.calldata,
                isStatic: r.is_static,
                hasValue: r.has_value,
                value: BigInt(r.value),
                splices: r.splices,
            }));
            expect(encodeScript(records)).toBe(v.script);
            expect(decodeScript(v.script)).toEqual(records);
        }
    });
});

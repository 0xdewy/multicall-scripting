import { describe, test, expect } from "bun:test";
import {
    encodeCall,
    encodeScript,
    decodeScript,
    recordByteLength,
    FLAG_STATIC,
    FLAG_VALUE,
    SPLICE_COUNT_MASK,
    MAX_SPLICES,
    MAX_ARGS_LEN,
    MAX_SPLICE_DEST,
    MAX_SPLICE_SRC,
    MAX_SPLICE_LEN,
} from "../encoding.js";

const T = "0x0000000000000000000000000000000000000001";

describe("packed script encoding", () => {
    test("roundtrips static call, state-changing call, value call, and splices", () => {
        const records = [
            { target: T, calldata: "0x70a08231", isStatic: true, hasValue: false, value: 0n, splices: [{ dest: 27, src: 0, len: 32 }] },
            { target: T, calldata: "0x12345678", isStatic: false, hasValue: true, value: 123456789n, splices: [] },
            { target: T, calldata: "0x", isStatic: false, hasValue: true, value: 0n, splices: [{ dest: MAX_SPLICE_DEST, src: MAX_SPLICE_SRC, len: MAX_SPLICE_LEN }] },
        ];
        const script = encodeScript(records);
        expect(decodeScript(script)).toEqual(records);
        const expectedLen = records.reduce((n, r) => n + recordByteLength(r), 0);
        expect((script.length - 2) / 2).toBe(expectedLen);
    });

    test("flag bits match schema", () => {
        const staticHex = encodeCall({ target: T, calldata: "0x", isStatic: true, splices: [{ dest: 0, src: 0, len: 32 }] });
        expect(parseInt(staticHex.slice(2, 4), 16)).toBe(FLAG_STATIC | 1);

        const valueHex = encodeCall({ target: T, calldata: "0x", isStatic: false, value: 1n, splices: [{ dest: 0, src: 0, len: 32 }, { dest: 32, src: 0, len: 32 }] });
        expect(parseInt(valueHex.slice(2, 4), 16)).toBe(FLAG_VALUE | 2);
        expect(SPLICE_COUNT_MASK).toBe(0x3f);
    });

    test("allows up to 63 splices and rejects 64", () => {
        const splices63 = Array.from({ length: MAX_SPLICES }, (_, i) => ({ dest: i * 32, src: 0, len: 32 }));
        const encoded = encodeCall({ target: T, calldata: "0x", isStatic: true, splices: splices63 });
        expect(decodeScript(encoded)[0].splices).toHaveLength(63);

        const splices64 = [...splices63, { dest: 0, src: 0, len: 32 }];
        expect(() => encodeCall({ target: T, calldata: "0x", isStatic: true, splices: splices64 })).toThrow("Too many splices");
    });

    test("rejects static call with ETH value", () => {
        expect(() => encodeCall({ target: T, calldata: "0x", isStatic: true, value: 1n })).toThrow("Static call cannot have ETH value");
        expect(() => encodeCall({ target: T, calldata: "0x", isStatic: true, hasValue: true })).toThrow("Static call cannot have ETH value");
    });

    test("rejects out-of-range fields and malformed scripts", () => {
        expect(() => encodeCall({ target: "0x1234", calldata: "0x" })).toThrow("Invalid target address");
        expect(() => encodeCall({ target: T, calldata: "0x" + "00".repeat(MAX_ARGS_LEN + 1) })).toThrow("exceeds");
        expect(() => encodeCall({ target: T, calldata: "0x", value: 1n << 256n })).toThrow("uint256");
        expect(() => encodeCall({ target: T, calldata: "0x", value: -1n })).toThrow("unsigned");
        expect(() => encodeCall({ target: T, calldata: "0x", splices: [{ dest: MAX_SPLICE_DEST + 1, src: 0, len: 0 }] })).toThrow("splice dest");
        expect(() => encodeCall({ target: T, calldata: "0x", splices: [{ dest: 0, src: MAX_SPLICE_SRC + 1, len: 0 }] })).toThrow("splice src");
        expect(() => encodeCall({ target: T, calldata: "0x", splices: [{ dest: 0, src: 0, len: MAX_SPLICE_LEN + 1 }] })).toThrow("splice len");
        expect(() => decodeScript("0x80")).toThrow("Truncated");
        expect(() => decodeScript("0xc0" + "00".repeat(60))).toThrow("FLAG_STATIC combined with FLAG_VALUE");
    });

    test("index.js re-exports encoding.js symbols", async () => {
        const idx = await import("../index.js");
        const enc = await import("../encoding.js");
        expect(idx.FLAG_STATIC).toBe(enc.FLAG_STATIC);
        expect(idx.FLAG_VALUE).toBe(enc.FLAG_VALUE);
        expect(idx.encodeCall).toBe(enc.encodeCall);
        expect(idx.encodeScript).toBe(enc.encodeScript);
        expect(idx.decodeScript).toBe(enc.decodeScript);
    });
});

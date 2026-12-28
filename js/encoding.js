// Packed script encoding/decoding for the JS layer. Constants come from offset-schema.js
// (generated from schema/offset-schema.json — run `bun run sync:schema`).
// src/MulticallScripter.sol and rust/crates/codec must agree with this file byte for byte.

import schema from "./offset-schema.js";

export const FLAG_STATIC = Number(BigInt(schema.flags.FLAG_STATIC));
export const FLAG_VALUE = Number(BigInt(schema.flags.FLAG_VALUE));
export const SPLICE_COUNT_MASK = Number(BigInt(schema.flags.SPLICE_COUNT_MASK));

export const HEADER_BYTES = Number(schema.sizes.header_bytes);
export const VALUE_BYTES = Number(schema.sizes.value_bytes);
export const ARGS_LEN_BYTES = Number(schema.sizes.args_len_bytes);
export const SPLICE_BYTES = Number(schema.sizes.splice_bytes);

export const MAX_SPLICES = Number(schema.limits.max_splices);
export const MAX_ARGS_LEN = Number(schema.limits.max_args_len);
export const MAX_SPLICE_DEST = Number(schema.limits.max_splice_dest);
export const MAX_SPLICE_SRC = Number(schema.limits.max_splice_src);
export const MAX_SPLICE_LEN = Number(schema.limits.max_splice_len);

const UINT256_MAX = (1n << 256n) - 1n;

function unsigned(value, label = "value") {
    if (!["bigint", "string", "number"].includes(typeof value)
        || (typeof value === "string" && value.trim() === "")
        || (typeof value === "number" && !Number.isSafeInteger(value))) {
        throw new Error(`Expected an exact unsigned integer for ${label}; use BigInt or a string for large integers`);
    }
    const n = BigInt(value);
    if (n < 0n) throw new Error(`Expected an unsigned integer for ${label}`);
    return n;
}

function unsignedInt(value, max, label) {
    const n = unsigned(value, label);
    if (n > BigInt(max)) throw new Error(`${label} exceeds ${max}`);
    return Number(n);
}

function normalizeAddress(target) {
    if (typeof target !== "string" || !/^0x[0-9a-fA-F]{40}$/.test(target)) {
        throw new Error(`Invalid target address: ${target}`);
    }
    return target.slice(2).toLowerCase();
}

function normalizeHex(data, label = "calldata") {
    if (typeof data !== "string" || !/^0x(?:[0-9a-fA-F]{2})*$/.test(data)) {
        throw new Error(`Invalid hex ${label}`);
    }
    return data.slice(2).toLowerCase();
}

export function recordByteLength({ calldata = "0x", hasValue = false, value = 0n, splices = [] }) {
    const argsBytes = (calldata.length - 2) / 2;
    const includeValue = Boolean(hasValue) || unsigned(value, "value") > 0n;
    return HEADER_BYTES + (includeValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + argsBytes + splices.length * SPLICE_BYTES;
}

/**
 * Encode one call record:
 *   [1:flags][20:target][optional 32:value][2:argsLen][argsLen:args][numSplices*7:splices]
 * Each splice is [3:dest][2:src][2:len].
 */
export function encodeCall({ target, calldata = "0x", isStatic = false, value = 0n, hasValue = false, splices = [] }) {
    const val = unsigned(value, "value");
    if (val > UINT256_MAX) throw new Error("value must fit uint256");
    const includeValue = Boolean(hasValue) || val > 0n;
    if (isStatic && includeValue) throw new Error("Static call cannot have ETH value");

    if (!Array.isArray(splices)) throw new Error("splices must be an array");
    if (splices.length > MAX_SPLICES) {
        throw new Error(`Too many splices (${splices.length}); at most ${MAX_SPLICES} per call`);
    }

    const addrHex = normalizeAddress(target);
    const argsHex = normalizeHex(calldata, "calldata");
    const argsLen = argsHex.length / 2;
    if (argsLen > MAX_ARGS_LEN) throw new Error(`calldata exceeds ${MAX_ARGS_LEN} bytes`);

    const flags = (isStatic ? FLAG_STATIC : 0) | (includeValue ? FLAG_VALUE : 0) | splices.length;
    let out = flags.toString(16).padStart(2, "0") + addrHex;
    if (includeValue) out += val.toString(16).padStart(64, "0");
    out += argsLen.toString(16).padStart(4, "0") + argsHex;

    for (const s of splices) {
        const dest = unsignedInt(s.dest, MAX_SPLICE_DEST, "splice dest");
        const src = unsignedInt(s.src, MAX_SPLICE_SRC, "splice src");
        const len = unsignedInt(s.len, MAX_SPLICE_LEN, "splice len");
        out += dest.toString(16).padStart(6, "0")
            + src.toString(16).padStart(4, "0")
            + len.toString(16).padStart(4, "0");
    }
    return "0x" + out;
}

/** Encode a list of call records into one packed `0x...` script. */
export function encodeScript(records) {
    if (!Array.isArray(records)) throw new Error("records must be an array");
    return "0x" + records.map((r) => encodeCall(r).slice(2)).join("");
}

/** Decode a packed `0x...` script back into its call records. */
export function decodeScript(scriptHex) {
    const raw = normalizeHex(scriptHex, "script");
    const totalBytes = raw.length / 2;
    const records = [];
    let pos = 0;

    const readHex = (n) => {
        if (pos + n > totalBytes) throw new Error("Truncated script");
        const slice = raw.slice(pos * 2, (pos + n) * 2);
        pos += n;
        return slice;
    };

    while (pos < totalBytes) {
        const flags = parseInt(readHex(1), 16);
        const isStatic = Boolean(flags & FLAG_STATIC);
        const hasValue = Boolean(flags & FLAG_VALUE);
        const numSplices = flags & SPLICE_COUNT_MASK;
        if (isStatic && hasValue) throw new Error("Invalid script: FLAG_STATIC combined with FLAG_VALUE");

        const target = "0x" + readHex(20);
        const value = hasValue ? BigInt("0x" + readHex(32)) : 0n;
        const argsLen = parseInt(readHex(2), 16);
        const calldata = "0x" + readHex(argsLen);

        const splices = [];
        for (let i = 0; i < numSplices; i++) {
            const dest = parseInt(readHex(3), 16);
            const src = parseInt(readHex(2), 16);
            const len = parseInt(readHex(2), 16);
            splices.push({ dest, src, len });
        }
        records.push({ isStatic, hasValue, target, value, calldata, splices });
    }
    return records;
}

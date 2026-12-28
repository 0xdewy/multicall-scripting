// Enso Weiroll -> MulticallScripter translator.
//
// Translates Enso delegate route/bundle responses (`routingStrategy: "delegate"` or
// `"delegate-legacy"`, or raw Weiroll `commands` + `state` programs) into a packed
// MulticallScripter `script` (`bytes`) for execution via SevenSevenZeroTwoCaller (EIP-7702)
// or MulticallScripter.
import { bytesToHex, decodeFunctionData, getAddress, hexToBytes, keccak256, parseAbi } from "viem";
import {
    HEADER_BYTES,
    VALUE_BYTES,
    ARGS_LEN_BYTES,
    SPLICE_BYTES,
    MAX_SPLICES,
    MAX_SPLICE_DEST,
    encodeScript,
} from "./encoding.js";

const WEIROLL_ABIS = parseAbi([
    "function executeShortcut(bytes32 accountId, bytes32 requestId, bytes32[] commands, bytes[] state) payable returns (bytes[])",
    "function executeShortcut(bytes32 requestId, bytes32[] commands, bytes[] state) payable returns (bytes[])",
    "function execute(bytes32[] commands, bytes[] state) payable returns (bytes[])",
]);

const CALL = 1, STATICCALL = 2, VALUECALL = 3, CALLTYPE_MASK = 3;
const DATA = 0x20, EXTENDED = 0x40, TUPLE_RETURN = 0x80;
const VARIABLE = 0x80, VALUE_MASK = 0x7f, END = 0xff;
const USE_STATE = 0xfe, ARRAY_START = 0xfd, TUPLE_START = 0xfc, DYNAMIC_END = 0xfb;
const SPECIAL_INDICES = new Set([USE_STATE, ARRAY_START, TUPLE_START, DYNAMIC_END]);
const IDENTITY_PRECOMPILE = "0x0000000000000000000000000000000000000004";

/** Pinned Ethereum mainnet Enso Weiroll implementations verified against this translator. */
export const ENSO_COMPATIBILITY = Object.freeze({
    chainId: 1,
    weirollVersion: "1.4.1",
    weirollCommit: "900250114203727ff236d3f6313673c17c2d90dd",
    delegateImplementation: "0xA2F4f9C6ec598CA8c633024f8851c79CA5F43e48",
    delegateCodeHash: "0x90154eaeb65bd5ef4b2eb04c3a85bafcf5f14012bcc8a5945a9ba0eb72da5f7b",
    eip7702Implementation: "0x0Aeb78D3f961b0394E4A3B94537b543e9E57Bab1",
    eip7702CodeHash: "0x93b2dfa2f4fa04a1b1f2b15652bda0319f96e715a9d55eb91cb360ce7227b7d3",
    legacyDelegateImplementation: "0x38147794fF247E5Fc179EDBae6C37FFf88f68C52",
    legacyDelegateCodeHash: "0xfd6e1e2c01dedb7df3d1430f421c7b62c8702aab192b60ce137f8fcdcae2c7d1",
});

const KNOWN_DELEGATE_TARGETS = new Set([
    ENSO_COMPATIBILITY.delegateImplementation,
    ENSO_COMPATIBILITY.eip7702Implementation,
    ENSO_COMPATIBILITY.legacyDelegateImplementation,
].map((a) => getAddress(a)));

const strip0x = (value) => value.slice(2);
const byteLength = (value) => strip0x(value).length / 2;

function hex(value, label) {
    if (typeof value !== "string" || !/^0x(?:[0-9a-fA-F]{2})*$/.test(value)) {
        throw new Error(`Enso ${label} must be an even-length hex string`);
    }
    return value.toLowerCase();
}

function address(value, label) {
    try { return getAddress(value); }
    catch { throw new Error(`Enso ${label} is not a valid address`); }
}

function uint256(value, label) {
    if (!["bigint", "string", "number"].includes(typeof value)
        || (typeof value === "string" && value.trim() === "")
        || (typeof value === "number" && !Number.isSafeInteger(value))) {
        throw new Error(`Enso ${label} must fit uint256`);
    }
    let parsed;
    try { parsed = BigInt(value); }
    catch { throw new Error(`Enso ${label} must fit uint256`); }
    if (parsed < 0n || parsed >= (1n << 256n)) throw new Error(`Enso ${label} must fit uint256`);
    return parsed;
}

function word(value, label) {
    value = hex(value, label);
    if (byteLength(value) !== 32) throw new Error(`Enso ${label} must be 32 bytes`);
    return hexToBytes(value);
}

function routeTransaction(entry, label, caller) {
    const tx = label === "tx" ? entry : entry?.tx;
    if (!tx || typeof tx !== "object") throw new Error(`Enso ${label} is missing tx`);
    if (caller !== undefined && address(tx.from, `${label}.from`) !== caller) {
        throw new Error(`Enso ${label}.from does not match the execution account`);
    }
    return {
        from: address(tx.from, `${label}.from`),
        target: address(tx.to, `${label}.to`),
        data: hex(tx.data, `${label}.data`),
        value: uint256(tx.value ?? 0n, `${label}.value`),
    };
}

function readState(slots, index, commandIndex, role) {
    const slot = slots[index & VALUE_MASK];
    if (!slot) throw new Error(`Enso command #${commandIndex} ${role} references missing state slot ${index & VALUE_MASK}`);
    return slot;
}

function buildCalldata(selector, indices, slots, commandIndex) {
    const heads = [], tails = [], dependencies = [];
    for (const index of indices) {
        if (index === END) break;
        if (SPECIAL_INDICES.has(index)) {
            throw new Error(`Enso command #${commandIndex} uses unsupported Weiroll state index 0x${index.toString(16)}`);
        }
        const slot = readState(slots, index, commandIndex, "argument");
        if (index & VARIABLE) {
            if (slot.producer !== undefined) {
                throw new Error(`Enso command #${commandIndex} consumes a dynamic return value; its runtime length cannot be translated safely`);
            }
            const length = byteLength(slot.data);
            if (length === 0 || length % 32 !== 0) {
                throw new Error(`Enso command #${commandIndex} dynamic state slot ${index & VALUE_MASK} is not word-aligned`);
            }
            heads.push(null);
            tails.push(slot.data);
        } else {
            if (slot.producer !== undefined) {
                if (slot.dynamic) {
                    throw new Error(`Enso command #${commandIndex} consumes a dynamic return value as a static argument`);
                }
                dependencies.push({ producer: slot.producer, kind: "arg", position: 4 + heads.length * 32 });
                heads.push("0x" + "00".repeat(32));
            } else {
                if (byteLength(slot.data) !== 32) {
                    throw new Error(`Enso command #${commandIndex} static state slot ${index} is not 32 bytes`);
                }
                heads.push(slot.data);
            }
            tails.push(null);
        }
    }
    let tailOffset = heads.length * 32;
    for (let i = 0; i < heads.length; i++) {
        if (heads[i] === null) {
            heads[i] = `0x${BigInt(tailOffset).toString(16).padStart(64, "0")}`;
            tailOffset += byteLength(tails[i]);
        }
    }
    return {
        data: `${bytesToHex(selector)}${heads.map(strip0x).join("")}${tails.filter(Boolean).map(strip0x).join("")}`,
        dependencies,
    };
}

/** Check that the RPC node exposes the pinned Enso Weiroll bytecode on mainnet. */
export async function verifyEnsoCompatibility(client, { chainId = ENSO_COMPATIBILITY.chainId } = {}) {
    if (chainId !== ENSO_COMPATIBILITY.chainId) {
        throw new Error(`Enso compatibility is pinned to chain ${ENSO_COMPATIBILITY.chainId}`);
    }
    const targets = [
        ["delegate", ENSO_COMPATIBILITY.delegateImplementation, ENSO_COMPATIBILITY.delegateCodeHash],
        ["EIP-7702", ENSO_COMPATIBILITY.eip7702Implementation, ENSO_COMPATIBILITY.eip7702CodeHash],
    ];
    for (const [label, impl, expectedHash] of targets) {
        const code = await client.getCode({ address: impl });
        if (!code || code === "0x") throw new Error(`Pinned Enso ${label} implementation (${impl}) is not deployed`);
        const codeHash = keccak256(code);
        if (codeHash !== expectedHash) {
            throw new Error(`Pinned Enso ${label} code hash mismatch: ${codeHash}`);
        }
    }
    return ENSO_COMPATIBILITY;
}

/**
 * Translate raw Weiroll `(commands, state)` arrays (plus optional `preTransactions`) into a
 * packed MulticallScripter `script` (`0x...`).
 */
export function decodeWeirollProgram(commands, state, { preTransactions = [] } = {}) {
    if (!Array.isArray(commands)) throw new Error("Enso commands must be an array");
    if (!Array.isArray(state)) throw new Error("Enso state must be an array");
    const slots = state.map((data, i) => ({ data: hex(data, `state[${i}]`) }));
    const calls = preTransactions.map((tx) => ({
        target: tx.target,
        data: tx.data,
        value: tx.value,
        hasValue: tx.value > 0n,
        dynamicValue: false,
        isStatic: false,
        dependencies: [],
    }));

    for (let cursor = 0, commandIndex = 0; cursor < commands.length; cursor++, commandIndex++) {
        const command = word(commands[cursor], `commands[${cursor}]`);
        const flags = command[4];
        const calltype = flags & CALLTYPE_MASK;
        if (calltype === 0) throw new Error(`Enso command #${commandIndex} is a delegatecall`);
        if (![CALL, STATICCALL, VALUECALL].includes(calltype)) {
            throw new Error(`Enso command #${commandIndex} has invalid call type ${calltype}`);
        }
        let indices;
        if (flags & EXTENDED) {
            cursor++;
            if (cursor >= commands.length) {
                throw new Error(`Enso command #${commandIndex} is missing its extended index word`);
            }
            indices = [...word(commands[cursor], `commands[${cursor}]`)];
        } else {
            indices = [...command.subarray(5, 11)];
        }
        const target = address(bytesToHex(command.subarray(12)), `command #${commandIndex} target`);
        let value = 0n;
        let dynamicValueProducer;
        if (calltype === VALUECALL) {
            const valueIndex = indices.shift();
            if (valueIndex === undefined || valueIndex === END || (valueIndex & VARIABLE) || SPECIAL_INDICES.has(valueIndex)) {
                throw new Error(`Enso command #${commandIndex} has an unsupported ETH value reference`);
            }
            const valueSlot = readState(slots, valueIndex, commandIndex, "ETH value");
            if (valueSlot.producer !== undefined) {
                if (valueSlot.dynamic) {
                    throw new Error(`Enso command #${commandIndex} uses a dynamic-length return value as ETH value`);
                }
                dynamicValueProducer = valueSlot.producer;
            } else {
                if (valueSlot.dynamic || byteLength(valueSlot.data) !== 32) {
                    throw new Error(`Enso command #${commandIndex} ETH value slot is not 32 bytes`);
                }
                value = BigInt(valueSlot.data);
            }
        }
        let built;
        if (flags & DATA) {
            const dataIndex = indices[0];
            if (dataIndex === undefined || dataIndex === END || SPECIAL_INDICES.has(dataIndex)) {
                throw new Error(`Enso command #${commandIndex} has an unsupported raw calldata reference`);
            }
            const dataSlot = readState(slots, dataIndex, commandIndex, "raw calldata");
            if (dataSlot.producer !== undefined) {
                throw new Error(`Enso command #${commandIndex} computes raw calldata at runtime`);
            }
            built = { data: dataSlot.data, dependencies: [] };
        } else {
            built = buildCalldata(command.subarray(0, 4), indices, slots, commandIndex);
        }
        if (dynamicValueProducer !== undefined) {
            built = {
                data: built.data,
                dependencies: [
                    { producer: dynamicValueProducer, kind: "value", position: 0 },
                    ...built.dependencies,
                ],
            };
        }
        const callIndex = calls.length;
        calls.push({
            target,
            data: built.data,
            value,
            hasValue: dynamicValueProducer !== undefined || value > 0n,
            dynamicValue: dynamicValueProducer !== undefined,
            isStatic: calltype === STATICCALL,
            dependencies: built.dependencies,
        });
        const output = command[11];
        if (output === END) continue;
        if (SPECIAL_INDICES.has(output)) {
            throw new Error(`Enso command #${commandIndex} uses unsupported Weiroll output index 0x${output.toString(16)}`);
        }
        const outputSlot = output & VALUE_MASK;
        if (outputSlot >= slots.length) {
            throw new Error(`Enso command #${commandIndex} writes missing state slot ${outputSlot}`);
        }
        slots[outputSlot] = {
            data: "0x",
            producer: callIndex,
            dynamic: Boolean((flags & TUPLE_RETURN) || (output & VARIABLE)),
        };
    }

    // Collect consumer uses per producer. Expand via identity-precompile relays only if a single
    // producer exceeds MAX_SPLICES (63) consumers.
    const uses = calls.map(() => []);
    calls.forEach((call, consumer) => {
        for (const dependency of call.dependencies) {
            if (!calls[dependency.producer] || dependency.producer >= consumer) {
                throw new Error("Enso command dependency is not produced by an earlier call");
            }
            uses[dependency.producer].push({ consumer, kind: dependency.kind, position: dependency.position });
        }
    });

    const expanded = [], oldToNew = [], relays = [];
    calls.forEach((call, oldIndex) => {
        oldToNew[oldIndex] = expanded.length;
        expanded.push(call);
        const relayIndexes = [];
        const relayCount = uses[oldIndex].length > MAX_SPLICES
            ? Math.ceil((uses[oldIndex].length - MAX_SPLICES) / (MAX_SPLICES - 1))
            : 0;
        for (let i = 0; i < relayCount; i++) {
            relayIndexes.push(expanded.length);
            expanded.push({
                target: IDENTITY_PRECOMPILE,
                data: "0x" + "00".repeat(32),
                value: 0n,
                hasValue: false,
                dynamicValue: false,
                isStatic: true,
                dependencies: [],
            });
        }
        relays[oldIndex] = relayIndexes;
    });

    const patches = expanded.map(() => []);
    uses.forEach((producerUses, oldProducer) => {
        const sources = [oldToNew[oldProducer], ...relays[oldProducer]];
        let cursor = 0;
        sources.forEach((source, level) => {
            const hasNext = level + 1 < sources.length;
            const directCount = Math.min(hasNext ? MAX_SPLICES - 1 : MAX_SPLICES, producerUses.length - cursor);
            for (let i = 0; i < directCount; i++, cursor++) {
                const use = producerUses[cursor];
                patches[source].push({ consumer: oldToNew[use.consumer], kind: use.kind, position: use.position });
            }
            if (hasNext) patches[source].push({ consumer: sources[level + 1], kind: "arg", position: 0 });
        });
        if (cursor !== producerUses.length) throw new Error("Could not expand Enso return-value fan-out");
    });

    // Compute exact record start/end offsets in the packed script buffer.
    const recStart = [];
    const recEnd = [];
    let cursor = 0;
    for (let i = 0; i < expanded.length; i++) {
        const c = expanded[i];
        recStart.push(cursor);
        cursor += HEADER_BYTES + (c.hasValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + byteLength(c.data) + patches[i].length * SPLICE_BYTES;
        recEnd.push(cursor);
    }

    const records = expanded.map((c, i) => ({
        target: c.target,
        calldata: c.data,
        isStatic: c.isStatic,
        hasValue: c.hasValue,
        value: c.value,
        splices: patches[i].map((p) => {
            const consumer = expanded[p.consumer];
            const absDest = p.kind === "value"
                ? recStart[p.consumer] + HEADER_BYTES
                : recStart[p.consumer] + HEADER_BYTES + (consumer.hasValue ? VALUE_BYTES : 0) + ARGS_LEN_BYTES + p.position;
            const dest = absDest - recEnd[i];
            if (dest < 0 || dest > MAX_SPLICE_DEST) {
                throw new Error(`Enso splice destination out of range (${dest})`);
            }
            return { dest, src: 0, len: 32 };
        }),
    }));

    const script = encodeScript(records);
    const commandValue = calls.slice(preTransactions.length).reduce((sum, c) => sum + c.value, 0n);
    const dynamicValueCount = calls.filter((c) => c.dynamicValue).length;
    const preTxValue = preTransactions.reduce((sum, tx) => sum + tx.value, 0n);
    return {
        script,
        commandValue,
        dynamicValueCount,
        preTxValue,
        commandCount: expanded.length - preTransactions.length,
        relayCount: relays.reduce((sum, indexes) => sum + indexes.length, 0),
    };
}

/**
 * Translate an Enso `/shortcuts/route` or `/shortcuts/bundle` response (built with
 * `routingStrategy: "delegate"` or `"delegate-legacy"`) into a packed MulticallScripter `script`.
 */
export function translateEnsoRoute(
    response,
    { caller, routingStrategy = "delegate", allowedDelegateTargets = [] } = {},
) {
    if (routingStrategy !== "delegate" && routingStrategy !== "delegate-legacy") {
        throw new Error(
            `Only Enso delegate strategies ("delegate", "delegate-legacy") expose an account-scoped Weiroll program for direct Scripter execution (got "${routingStrategy}")`,
        );
    }
    if (!response || typeof response !== "object") throw new Error("Enso response must be an object");
    const expectedCaller = caller !== undefined ? address(caller, "caller") : undefined;
    const main = routeTransaction(response.tx, "tx", expectedCaller);
    const executionAccount = expectedCaller ?? main.from;

    if (response.preTransactions !== undefined && !Array.isArray(response.preTransactions)) {
        throw new Error("Enso preTransactions must be an array");
    }
    const preTransactions = (response.preTransactions ?? []).map((entry, i) =>
        routeTransaction(entry, `preTransactions[${i}]`, executionAccount));

    const allowedTargets = new Set(KNOWN_DELEGATE_TARGETS);
    allowedTargets.add(executionAccount);
    for (const extra of allowedDelegateTargets) allowedTargets.add(address(extra, "allowedDelegateTargets"));

    if (!allowedTargets.has(main.target)) {
        throw new Error(
            `Enso delegate tx.to (${main.target}) is neither the execution account nor a known Enso delegate contract`,
        );
    }

    let decoded;
    try {
        decoded = decodeFunctionData({ abi: WEIROLL_ABIS, data: main.data });
    } catch {
        throw new Error("Enso delegate tx.data is not executeShortcut or Weiroll execute calldata");
    }

    const commands = decoded.args[decoded.args.length - 2];
    const state = decoded.args[decoded.args.length - 1];

    const compiled = decodeWeirollProgram(commands, state, { preTransactions });
    const requiredExecutionValue = main.value > compiled.commandValue ? main.value : compiled.commandValue;
    const value = compiled.preTxValue + requiredExecutionValue;

    return {
        script: compiled.script,
        value,
        txValue: main.value,
        commandValue: compiled.commandValue,
        dynamicValueCount: compiled.dynamicValueCount,
        commandCount: compiled.commandCount,
        relayCount: compiled.relayCount,
        delegateTarget: main.target,
        entrypoint: decoded.functionName,
    };
}

/** Backwards-compatible alias for `translateEnsoRoute`. */
export const decodeEnsoDelegateRoute = translateEnsoRoute;

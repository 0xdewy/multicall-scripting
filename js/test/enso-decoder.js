// Test-only decoder: translates Enso Weiroll 1.4.1 `executeShortcut` calldata into
// MulticallScripter batches for differential parity and gas benchmarking.
import { bytesToHex, decodeFunctionData, getAddress, hexToBytes, keccak256, parseAbi } from "viem";
import { callPartialReturn, stateChangingCall, staticCall, staticCallPartialReturn } from "../encoding.js";

const EXECUTE_SHORTCUT_ABI = parseAbi([
    "function executeShortcut(bytes32 accountId, bytes32 requestId, bytes32[] commands, bytes[] state) payable returns (bytes[])",
]);
const CALL = 1, STATICCALL = 2, VALUECALL = 3, CALLTYPE_MASK = 3;
const DATA = 0x20, EXTENDED = 0x40, TUPLE_RETURN = 0x80;
const VARIABLE = 0x80, VALUE_MASK = 0x7f, END = 0xff;
const USE_STATE = 0xfe, ARRAY_START = 0xfd, TUPLE_START = 0xfc, DYNAMIC_END = 0xfb;
const SPECIAL_INDICES = new Set([USE_STATE, ARRAY_START, TUPLE_START, DYNAMIC_END]);
const IDENTITY_PRECOMPILE = "0x0000000000000000000000000000000000000004";

export const ENSO_COMPATIBILITY = Object.freeze({
    chainId: 1,
    weirollVersion: "1.4.1",
    weirollCommit: "900250114203727ff236d3f6313673c17c2d90dd",
    eip7702Implementation: "0x0Aeb78D3f961b0394E4A3B94537b543e9E57Bab1",
    eip7702CodeHash: "0x93b2dfa2f4fa04a1b1f2b15652bda0319f96e715a9d55eb91cb360ce7227b7d3",
});

const strip0x = (value) => value.slice(2);
const byteLength = (value) => strip0x(value).length / 2;
const pad32 = (n) => Math.ceil(n / 32) * 32;
const regionSize = (data) => 32 + pad32(byteLength(data));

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
    if (address(tx.from, `${label}.from`) !== caller) {
        throw new Error(`Enso ${label}.from does not match the execution account`);
    }
    return {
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
                dependencies.push({producer: slot.producer, position: 4 + heads.length * 32});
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

function packFrames(calls) {
    return "0x" + calls.map(({data}) => {
        const length = byteLength(data);
        return BigInt(length).toString(16).padStart(64, "0")
            + strip0x(data).padEnd(pad32(length) * 2, "0");
    }).join("");
}

/** Check that the fork uses the exact Enso EIP-7702 implementation this decoder targets. */
export async function verifyEnsoCompatibility(client, {chainId = ENSO_COMPATIBILITY.chainId} = {}) {
    if (chainId !== ENSO_COMPATIBILITY.chainId) throw new Error(`Enso compatibility is pinned to chain ${ENSO_COMPATIBILITY.chainId}`);
    const code = await client.getCode({address: ENSO_COMPATIBILITY.eip7702Implementation});
    if (!code || code === "0x") throw new Error("Pinned Enso EIP-7702 implementation is not deployed");
    const codeHash = keccak256(code);
    if (codeHash !== ENSO_COMPATIBILITY.eip7702CodeHash) {
        throw new Error(`Pinned Enso EIP-7702 code hash mismatch: ${codeHash}`);
    }
    return ENSO_COMPATIBILITY;
}

/** Decode an Enso delegate route into a MulticallScripter batch for parity/gas testing. */
export function decodeEnsoDelegateRoute(response, {caller, routingStrategy = "delegate"} = {}) {
    if (routingStrategy !== "delegate") {
        throw new Error("Only Enso delegate responses expose a program for direct Scripter execution");
    }
    if (!response || typeof response !== "object") throw new Error("Enso response must be an object");
    const executionAccount = address(caller, "caller");
    if (response.preTransactions !== undefined && !Array.isArray(response.preTransactions)) {
        throw new Error("Enso preTransactions must be an array");
    }
    const preTransactions = (response.preTransactions ?? []).map((entry, i) =>
        routeTransaction(entry, `preTransactions[${i}]`, executionAccount));
    const main = routeTransaction(response.tx, "tx", executionAccount);
    if (main.target !== executionAccount) {
        throw new Error("Enso delegate tx.to must be the delegated execution account");
    }
    let decoded;
    try { decoded = decodeFunctionData({abi: EXECUTE_SHORTCUT_ABI, data: main.data}); }
    catch { throw new Error("Enso delegate tx.data is not executeShortcut calldata"); }
    const commands = decoded.args[2];
    const slots = decoded.args[3].map((data, i) => ({data: hex(data, `state[${i}]`)}));
    const calls = preTransactions.map(tx => ({...tx, isStatic: false, dependencies: []}));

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
            if (cursor >= commands.length) throw new Error(`Enso command #${commandIndex} is missing its extended index word`);
            indices = [...word(commands[cursor], `commands[${cursor}]`)];
        } else {
            indices = [...command.subarray(5, 11)];
        }
        const target = address(bytesToHex(command.subarray(12)), `command #${commandIndex} target`);
        let value = 0n;
        if (calltype === VALUECALL) {
            const valueIndex = indices.shift();
            if (valueIndex === undefined || valueIndex === END || valueIndex & VARIABLE || SPECIAL_INDICES.has(valueIndex)) {
                throw new Error(`Enso command #${commandIndex} has an unsupported ETH value reference`);
            }
            const valueSlot = readState(slots, valueIndex, commandIndex, "ETH value");
            if (valueSlot.producer !== undefined || valueSlot.dynamic || byteLength(valueSlot.data) !== 32) {
                throw new Error(`Enso command #${commandIndex} computes its ETH value at runtime`);
            }
            value = BigInt(valueSlot.data);
        }
        let built;
        if (flags & DATA) {
            const dataIndex = indices[0];
            if (dataIndex === undefined || dataIndex === END || (dataIndex & VARIABLE) || SPECIAL_INDICES.has(dataIndex)) {
                throw new Error(`Enso command #${commandIndex} has an unsupported raw calldata reference`);
            }
            const dataSlot = readState(slots, dataIndex, commandIndex, "raw calldata");
            if (dataSlot.producer !== undefined) throw new Error(`Enso command #${commandIndex} computes raw calldata at runtime`);
            built = {data: dataSlot.data, dependencies: []};
        } else {
            built = buildCalldata(command.subarray(0, 4), indices, slots, commandIndex);
        }
        const callIndex = calls.length;
        calls.push({target, data: built.data, value, isStatic: calltype === STATICCALL, dependencies: built.dependencies});
        const output = command[11];
        if (output === END) continue;
        if (SPECIAL_INDICES.has(output)) {
            throw new Error(`Enso command #${commandIndex} uses unsupported Weiroll output index 0x${output.toString(16)}`);
        }
        const outputSlot = output & VALUE_MASK;
        if (outputSlot >= slots.length) throw new Error(`Enso command #${commandIndex} writes missing state slot ${outputSlot}`);
        slots[outputSlot] = {data: "0x", producer: callIndex, dynamic: Boolean((flags & TUPLE_RETURN) || (output & VARIABLE))};
    }

    // Expand scalar fan-out (>3 consumers) via 32-byte identity-precompile relays.
    const uses = calls.map(() => []);
    calls.forEach((call, consumer) => {
        for (const dependency of call.dependencies) {
            if (!calls[dependency.producer] || dependency.producer >= consumer) {
                throw new Error("Enso command dependency is not produced by an earlier call");
            }
            uses[dependency.producer].push({consumer, position: dependency.position});
        }
    });
    const expanded = [], oldToNew = [], relays = [];
    calls.forEach((call, oldIndex) => {
        oldToNew[oldIndex] = expanded.length;
        expanded.push(call);
        const relayIndexes = [];
        const relayCount = uses[oldIndex].length > 3 ? Math.ceil((uses[oldIndex].length - 3) / 2) : 0;
        for (let i = 0; i < relayCount; i++) {
            relayIndexes.push(expanded.length);
            expanded.push({
                target: IDENTITY_PRECOMPILE, data: "0x" + "00".repeat(32), value: 0n,
                isStatic: true, dependencies: [],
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
            const directCount = Math.min(hasNext ? 2 : 3, producerUses.length - cursor);
            for (let i = 0; i < directCount; i++, cursor++) {
                const use = producerUses[cursor];
                patches[source].push({consumer: oldToNew[use.consumer], position: use.position});
            }
            if (hasNext) patches[source].push({consumer: sources[level + 1], position: 0});
        });
        if (cursor !== producerUses.length) throw new Error("Could not expand Enso return-value fan-out");
    });
    const memTargets = patches.map((destinations, producer) => destinations.map(destination =>
        expanded.slice(producer + 1, destination.consumer)
            .reduce((sum, item) => sum + regionSize(item.data), 0) + destination.position));
    const targets = expanded.map(call => call.target);
    const msgValues = [];
    const offsets = expanded.map((call, i) => {
        let valueIndex = 0;
        if (call.value > 0n) { msgValues.push(call.value); valueIndex = msgValues.length; }
        const destinations = memTargets[i];
        if (destinations.length > 3) throw new Error("Internal fan-out expansion exceeded three destinations");
        if (destinations.length === 0) return call.isStatic ? staticCall(0, 0) : stateChangingCall(valueIndex);
        if (destinations.length === 1) return call.isStatic
            ? staticCall(destinations[0], 32) : stateChangingCall(valueIndex, destinations[0], 32);
        const lengths = destinations.map(() => 32), sources = destinations.map(() => 0);
        return call.isStatic
            ? staticCallPartialReturn(destinations, lengths, sources, 32)
            : callPartialReturn(valueIndex, destinations, lengths, sources, 32);
    });
    const value = preTransactions.reduce((sum, tx) => sum + tx.value, main.value);
    return {
        batch: {targets, offsets, calldatas: packFrames(expanded), msgValues},
        value,
        commandCount: expanded.length - preTransactions.length,
        relayCount: relays.reduce((sum, indexes) => sum + indexes.length, 0),
    };
}

import { describe, expect, test } from "bun:test";
import { encodeFunctionData, parseAbi } from "viem";
import { decodeMemTarget, decodeResultLength } from "../encoding.js";
import {
    ENSO_COMPATIBILITY, assertEnsoSimulation, buildEnsoDelegateBatch, inspectEnsoDelegateRoute,
} from "../enso.js";

const CALLER = "0x00000000000000000000000000000000000000AA";
const TOKEN = "0x00000000000000000000000000000000000000bb";
const RECEIVER = "0x00000000000000000000000000000000000000cc";
const ATTACKER = "0x00000000000000000000000000000000000000dd";
const ABI = parseAbi(["function executeShortcut(bytes32,bytes32,bytes32[],bytes[]) payable returns (bytes[])"]);
const ZERO = `0x${"00".repeat(32)}`;
const stateWord = (value) => `0x${BigInt(value).toString(16).padStart(64, "0")}`;
const addressWord = (value) => `0x${value.slice(2).padStart(64, "0")}`;

function command(selector, flags, indices, output, target = TOKEN) {
    return `0x${selector.slice(2)}${flags.toString(16).padStart(2, "0")}${indices.map(i => i.toString(16).padStart(2, "0")).join("").padEnd(12, "f")}${output.toString(16).padStart(2, "0")}${target.slice(2)}`;
}

function response(commands, state, value = 0n) {
    return {tx: {from: CALLER, to: CALLER, value: value.toString(), data: encodeFunctionData({
        abi: ABI, functionName: "executeShortcut", args: [ZERO, ZERO, commands, state],
    })}};
}

function frames(packed) {
    const bytes = Buffer.from(packed.slice(2), "hex"), result = [];
    for (let cursor = 0; cursor < bytes.length;) {
        const length = Number(BigInt(`0x${bytes.subarray(cursor, cursor + 32).toString("hex")}`));
        cursor += 32;
        result.push(`0x${bytes.subarray(cursor, cursor + length).toString("hex")}`);
        cursor += Math.ceil(length / 32) * 32;
    }
    return result;
}

describe("Enso delegate translator", () => {
    test("removes the Enso executor and wires a scalar result into the next protocol call", () => {
        const balanceOf = command("0x70a08231", 0x02, [0], 2);
        const transfer = command("0xa9059cbb", 0x01, [1, 2], 0xff);
        const route = response([balanceOf, transfer], [addressWord(CALLER), addressWord(RECEIVER), "0x"]);
        const inspected = inspectEnsoDelegateRoute(route, {caller: CALLER});
        expect("batch" in inspected).toBe(false);
        const {batch, value, commandCount} = buildEnsoDelegateBatch(route, {
            caller: CALLER,
            policy: {maxEthSpend: 0n, allowedTargets: [TOKEN], expectedReceiver: RECEIVER},
        });
        expect(batch.targets).toEqual([TOKEN, TOKEN]);
        expect(frames(batch.calldatas)).toEqual([
            `0x70a08231${CALLER.slice(2).padStart(64, "0").toLowerCase()}`,
            `0xa9059cbb${RECEIVER.slice(2).padStart(64, "0").toLowerCase()}${"00".repeat(32)}`,
        ]);
        expect(decodeMemTarget(batch.offsets[0])).toBe(36n);
        expect(decodeResultLength(batch.offsets[0])).toBe(32n);
        expect(batch.msgValues).toEqual([]);
        expect(value).toBe(0n);
        expect(commandCount).toBe(2);
    });

    test("reconstructs literal dynamic arguments and fixed call value", () => {
        const dynamic = `0x${stateWord(3).slice(2)}010203${"00".repeat(29)}`;
        const call = command("0x12345678", 0x03, [0, 0x81], 0xff);
        // Delegate routes may spend the EOA's existing balance with tx.value == 0.
        const {batch, value} = buildEnsoDelegateBatch(response([call], [stateWord(7), dynamic]), {
            caller: CALLER, policy: {maxEthSpend: 7n, allowedTargets: [TOKEN]},
        });
        expect(frames(batch.calldatas)).toEqual([`0x12345678${stateWord(32).slice(2)}${dynamic.slice(2)}`]);
        expect(batch.msgValues).toEqual([7n]);
        expect(value).toBe(0n);
    });

    test("supports extended commands", () => {
        const first = command("0x12345678", 0x41, [], 0xff);
        const indices = `0x${[0, 1, 2, 3, 4, 5, 6].map(i => i.toString(16).padStart(2, "0")).join("").padEnd(64, "f")}`;
        const {batch} = buildEnsoDelegateBatch(response([first, indices], Array.from({length: 7}, (_, i) => stateWord(i))), {
            caller: CALLER, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN]},
        });
        expect(frames(batch.calldatas)[0]).toBe(`0x12345678${Array.from({length: 7}, (_, i) => stateWord(i).slice(2)).join("")}`);
    });

    test("expands scalar fan-out beyond three destinations through the identity precompile", () => {
        const producer = command("0x12345678", 0x02, [], 0);
        const consumers = Array.from({length: 4}, () => command("0x87654321", 0x01, [0], 0xff));
        const {batch, commandCount, relayCount} = buildEnsoDelegateBatch(
            response([producer, ...consumers], [ZERO]),
            {caller: CALLER, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN]}},
        );
        expect(commandCount).toBe(6);
        expect(relayCount).toBe(1);
        expect(batch.targets[1]).toBe("0x0000000000000000000000000000000000000004");
        expect(frames(batch.calldatas)[1]).toBe(ZERO);
        expect(batch.offsets).toHaveLength(6);
    });

    test.each([
        ["router strategy", response([], []), {routingStrategy: "router"}],
        ["non-shortcut calldata", {tx: {from: CALLER, to: TOKEN, value: "0", data: "0x12345678"}}, {}],
        ["delegatecall", response([command("0x12345678", 0x00, [], 0xff)], []), {}],
        ["self-call target", response([command("0x12345678", 0x01, [], 0xff, CALLER)], []), {}],
        ["self-call preTransaction", {preTransactions: [{tx: {from: CALLER, to: CALLER, value: "0", data: "0x12345678"}}], ...response([], [])}, {}],
        ["computed value", response([command("0x12345678", 0x01, [], 0), command("0x12345678", 0x03, [0], 0xff)], [ZERO]), {}],
        ["dynamic return consumer", response([command("0x12345678", 0x01, [], 0x80), command("0x12345678", 0x01, [0x80], 0xff)], ["0x"]), {}],
        ["state replacement", response([command("0x12345678", 0x01, [], 0xfe)], []), {}],
        ["composite input", response([command("0x12345678", 0x01, [0xfd], 0xff)], []), {}],
    ])("rejects %s", (_, route, options) => {
        expect(() => inspectEnsoDelegateRoute(route, {caller: CALLER, ...options})).toThrow();
    });

    test("requires an explicit target, approval, recipient and ETH policy before execution", () => {
        const approve = command("0x095ea7b3", 0x01, [0, 1], 0xff);
        const route = response([approve], [addressWord(RECEIVER), stateWord(99)]);
        const base = {caller: CALLER};
        expect(() => buildEnsoDelegateBatch(route, base)).toThrow("policy is required");
        expect(() => buildEnsoDelegateBatch(route, {...base, policy: {maxEthSpend: 0n}})).toThrow("allowedTargets");
        expect(() => buildEnsoDelegateBatch(route, {...base, policy: {
            maxEthSpend: 0n, allowedTargets: [TOKEN], allowedApprovals: [],
        }})).toThrow("is not allowed by policy");
        const result = buildEnsoDelegateBatch(route, {...base, policy: {
            maxEthSpend: 0n, allowedTargets: [TOKEN], expectedReceiver: RECEIVER,
            allowedApprovals: [{token: TOKEN, operator: RECEIVER, maxAmount: 99n}],
        }});
        expect(result.approvals).toEqual([{callIndex: 0, token: TOKEN, operator: RECEIVER, amount: 99n, kind: "approve"}]);
        expect(result.compatibility.weirollVersion).toBe("1.4.1");
    });

    test("enforces cumulative approval caps across repeated calls", () => {
        const inc = command("0x39509351", 0x01, [0, 1], 0xff);
        const route = response([inc, inc], [addressWord(RECEIVER), stateWord(60)]);
        expect(() => buildEnsoDelegateBatch(route, {
            caller: CALLER,
            policy: {
                maxEthSpend: 0n, allowedTargets: [TOKEN],
                allowedApprovals: [{token: TOKEN, operator: RECEIVER, maxAmount: 100n}],
            },
        })).toThrow("exceeds policy");
    });

    test("caps aggregate internal ETH spend independently of outer msg.value", () => {
        const pay = command("0x12345678", 0x03, [0], 0xff);
        const route = response([pay], [stateWord(8)]);
        const options = {caller: CALLER, policy: {maxEthSpend: 7n, allowedTargets: [TOKEN]}};
        expect(() => buildEnsoDelegateBatch(route, options)).toThrow("above policy.maxEthSpend");
    });

    test("rejects permit, Permit2, protocol authorizations, and enforces bounds on legacy increaseApproval", () => {
        for (const selector of [
            "0x87517c45", "0x2b67b570", "0x2a2d80d1", "0x36c78516", "0x0d58b1db",
            "0xc04a8a10", "0x959b8c3f", "0xeecea000", "0x110496e5",
        ]) {
            const call = command(selector, 0x01, [0, 1, 2, 3], 0xff);
            expect(() => inspectEnsoDelegateRoute(
                response([call], [addressWord(TOKEN), addressWord(RECEIVER), stateWord(1), stateWord(1)]),
                {caller: CALLER},
            )).toThrow("unsupported permit or Permit2 authorization");
        }
        const inc = command("0xd73dd623", 0x01, [0, 1], 0xff);
        expect(() => buildEnsoDelegateBatch(
            response([inc], [addressWord(RECEIVER), stateWord(50)]),
            {caller: CALLER, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN], allowedApprovals: []}},
        )).toThrow("is not allowed by policy");
    });

    test("rejects approvals with runtime-computed operator or amount", () => {
        const balanceOf = command("0x70a08231", 0x02, [0], 2);
        const chainedApproveAmount = command("0x095ea7b3", 0x01, [1, 2], 0xff);
        const chainedApproveOp = command("0x095ea7b3", 0x01, [2, 3], 0xff);
        const chainedSetAll = command("0xa22cb465", 0x01, [1, 2], 0xff);
        const state = [addressWord(CALLER), addressWord(RECEIVER), "0x", stateWord(0)];
        for (const call of [chainedApproveAmount, chainedApproveOp, chainedSetAll]) {
            expect(() => inspectEnsoDelegateRoute(response([balanceOf, call], state), {
                caller: CALLER,
            })).toThrow("runtime-computed operator or amount");
        }
    });

    test("blocks transfers (including transferAndCall and ERC-777 send) to unallowlisted recipients", () => {
        const base = {caller: CALLER};
        for (const selector of ["0xa9059cbb", "0x4000aea0", "0x1296ee62", "0x9bd9bbc6"]) {
            const drain = command(selector, 0x01, [0, 1], 0xff);
            expect(() => buildEnsoDelegateBatch(
                response([drain], [addressWord(ATTACKER), stateWord(100)]),
                {...base, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN], expectedReceiver: RECEIVER}},
            )).toThrow("is not allowed by policy");
        }
        const allowExplicit = buildEnsoDelegateBatch(
            response([command("0xa9059cbb", 0x01, [0, 1], 0xff)], [addressWord(ATTACKER), stateWord(100)]),
            {...base, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN], allowedTransferRecipients: [ATTACKER]}},
        );
        expect(allowExplicit.transfers).toHaveLength(1);
        const balanceOf = command("0x70a08231", 0x02, [0], 2);
        const chainedTransfer = command("0xa9059cbb", 0x01, [2, 1], 0xff);
        expect(() => inspectEnsoDelegateRoute(
            response([balanceOf, chainedTransfer], [addressWord(CALLER), stateWord(100), "0x"]),
            base,
        )).toThrow("runtime-computed recipient");
    });

    test("accepts routes without forcing token substring checks or mainnet-only chainId", () => {
        const unwrap = command("0x2e1a7d4d", 0x01, [0], 0xff);
        const result = buildEnsoDelegateBatch(
            response([unwrap], [stateWord(50)]),
            {caller: CALLER, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN]}},
        );
        expect(result.batchHash).toMatch(/^0x[0-9a-f]{64}$/);
    });

    test("pins chainId, forkBlock, batchHash and exact differential simulation deltas", () => {
        expect(ENSO_COMPATIBILITY.weirollCommit).toHaveLength(40);
        const routeHash = `0x${"12".repeat(32)}`;
        const batchHash = `0x${"34".repeat(32)}`;
        expect(assertEnsoSimulation({routeHash, batchHash, chainId: 8453, forkBlock: 100,
            enso: {routeHash, chainId: 8453, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash, chainId: 8453, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            minOutput: 19n, maxInput: 10n,
            otherAssetDeltas: [{asset: TOKEN, ensoDelta: 0n, scripterDelta: 0n}],
        })).toEqual({inputDelta: 10n, outputDelta: 20n});
        expect(() => assertEnsoSimulation({routeHash, batchHash, chainId: 8453, forkBlock: 100,
            enso: {routeHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash, chainId: 8453, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            minOutput: 0n, maxInput: 20n,
        })).toThrow("match chainId");
        expect(() => assertEnsoSimulation({routeHash, batchHash, chainId: 1, forkBlock: 100,
            enso: {routeHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash, chainId: 1, forkBlock: 101, inputDelta: 10n, outputDelta: 20n},
            minOutput: 0n, maxInput: 20n,
        })).toThrow("same forkBlock");
        expect(() => assertEnsoSimulation({routeHash, batchHash, chainId: 1, forkBlock: 100,
            enso: {routeHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash: `0x${"56".repeat(32)}`, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            minOutput: 0n, maxInput: 20n,
        })).toThrow("batchHash");
        expect(() => assertEnsoSimulation({routeHash, batchHash, chainId: 1, forkBlock: 100,
            enso: {routeHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            minOutput: 0n, maxInput: 20n,
            otherAssetDeltas: [{asset: TOKEN, ensoDelta: -5n, scripterDelta: -5n}],
        })).toThrow("unexpected outflow");
        expect(() => assertEnsoSimulation({routeHash, batchHash, chainId: 1, forkBlock: 100,
            enso: {routeHash, chainId: 1, forkBlock: 100, inputDelta: 10n, outputDelta: 20n},
            scripter: {routeHash, batchHash, chainId: 1, forkBlock: 100, inputDelta: 11n, outputDelta: 20n},
            minOutput: 0n, maxInput: 20n,
        })).toThrow("different balance deltas");
    });

    test("generated scalar fan-out plans stay within the three-patch offset limit", () => {
        let seed = 0x51c7;
        for (let run = 0; run < 1024; run++) {
            seed = (seed * 1103515245 + 12345) >>> 0;
            const fanout = seed % 65;
            const producer = command("0x12345678", 0x02, [], 0);
            const consumers = Array.from({length: fanout}, () => command("0x87654321", 0x01, [0], 0xff));
            const built = buildEnsoDelegateBatch(response([producer, ...consumers], [ZERO]), {
                caller: CALLER, policy: {maxEthSpend: 0n, allowedTargets: [TOKEN]},
            });
            const expectedRelays = fanout > 3 ? Math.ceil((fanout - 3) / 2) : 0;
            expect(built.relayCount).toBe(expectedRelays);
            expect(built.commandCount).toBe(1 + fanout + expectedRelays);
            expect(built.batch.targets).toHaveLength(built.commandCount);
            expect(built.batch.offsets).toHaveLength(built.commandCount);
        }
    });
});

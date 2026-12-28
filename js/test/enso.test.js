import { describe, expect, test } from "bun:test";
import { encodeFunctionData, parseAbi } from "viem";
import { HEADER_BYTES, ARGS_LEN_BYTES, decodeScript } from "../encoding.js";
import { ENSO_COMPATIBILITY, decodeEnsoDelegateRoute, decodeWeirollProgram, translateEnsoRoute } from "../enso.js";

const CALLER = "0x00000000000000000000000000000000000000AA";
const TOKEN = "0x00000000000000000000000000000000000000bb";
const RECEIVER = "0x00000000000000000000000000000000000000cc";
const ABI = parseAbi(["function executeShortcut(bytes32,bytes32,bytes32[],bytes[]) payable returns (bytes[])"]);
const ZERO = `0x${"00".repeat(32)}`;
const CD = HEADER_BYTES + ARGS_LEN_BYTES;
const stateWord = (value) => `0x${BigInt(value).toString(16).padStart(64, "0")}`;
const addressWord = (value) => `0x${value.slice(2).padStart(64, "0")}`;

function command(selector, flags, indices, output, target = TOKEN) {
    return `0x${selector.slice(2)}${flags.toString(16).padStart(2, "0")}${indices.map((i) => i.toString(16).padStart(2, "0")).join("").padEnd(12, "f")}${output.toString(16).padStart(2, "0")}${target.slice(2)}`;
}

function response(commands, state, value = 0n) {
    return {
        tx: {
            from: CALLER,
            to: CALLER,
            value: value.toString(),
            data: encodeFunctionData({
                abi: ABI, functionName: "executeShortcut", args: [ZERO, ZERO, commands, state],
            }),
        },
    };
}

describe("Enso Weiroll translator (js/enso.js)", () => {
    test("wires a scalar return value into the next protocol call", () => {
        const balanceOf = command("0x70a08231", 0x02, [0], 2);
        const transfer = command("0xa9059cbb", 0x01, [1, 2], 0xff);
        const route = response([balanceOf, transfer], [addressWord(CALLER), addressWord(RECEIVER), "0x"]);
        const { script, value, commandCount } = decodeEnsoDelegateRoute(route, { caller: CALLER });
        const recs = decodeScript(script);
        expect(recs.map((r) => r.target)).toEqual([TOKEN, TOKEN]);
        expect(recs.map((r) => r.calldata)).toEqual([
            `0x70a08231${CALLER.slice(2).padStart(64, "0").toLowerCase()}`,
            `0xa9059cbb${RECEIVER.slice(2).padStart(64, "0").toLowerCase()}${"00".repeat(32)}`,
        ]);
        expect(recs[0].isStatic).toBe(true);
        expect(recs[0].splices).toEqual([{ dest: CD + 36, src: 0, len: 32 }]);
        expect(recs[1].hasValue).toBe(false);
        expect(value).toBe(0n);
        expect(commandCount).toBe(2);
        expect(ENSO_COMPATIBILITY.weirollVersion).toBe("1.4.1");
    });

    test("reconstructs literal dynamic arguments and fixed call value", () => {
        const dynamic = `0x${stateWord(3).slice(2)}010203${"00".repeat(29)}`;
        const call = command("0x12345678", 0x03, [0, 0x81], 0xff);
        const { script, value, txValue, commandValue } = translateEnsoRoute(response([call], [stateWord(7), dynamic]), { caller: CALLER });
        const [rec] = decodeScript(script);
        expect(rec.calldata).toBe(`0x12345678${stateWord(32).slice(2)}${dynamic.slice(2)}`);
        expect(rec.hasValue).toBe(true);
        expect(rec.value).toBe(7n);
        expect(value).toBe(7n);
        expect(txValue).toBe(0n);
        expect(commandValue).toBe(7n);
    });

    test("accepts pinned Enso delegate target (0xA2F4...) and defaults caller to tx.from", () => {
        const call = command("0xd0e30db0", 0x03, [0], 0xff);
        const route = {
            tx: {
                from: CALLER,
                to: ENSO_COMPATIBILITY.delegateImplementation,
                value: "0",
                data: encodeFunctionData({
                    abi: ABI, functionName: "executeShortcut", args: [ZERO, ZERO, [call], [stateWord(1000)]],
                }),
            },
        };
        const { script, value, txValue, delegateTarget } = translateEnsoRoute(route);
        const [rec] = decodeScript(script);
        expect(rec.target).toBe(TOKEN);
        expect(rec.value).toBe(1000n);
        expect(value).toBe(1000n);
        expect(txValue).toBe(0n);
        expect(delegateTarget).toBe(ENSO_COMPATIBILITY.delegateImplementation);
    });

    test("supports delegate-legacy 3-arg executeShortcut and vanilla 2-arg Weiroll execute", () => {
        const legacyAbi = parseAbi(["function executeShortcut(bytes32,bytes32[],bytes[]) payable returns (bytes[])"]);
        const vanillaAbi = parseAbi(["function execute(bytes32[],bytes[]) payable returns (bytes[])"]);
        const call = command("0x70a08231", 0x02, [0], 0xff);
        const legacyRoute = {
            tx: {
                from: CALLER,
                to: ENSO_COMPATIBILITY.legacyDelegateImplementation,
                value: "0",
                data: encodeFunctionData({
                    abi: legacyAbi, functionName: "executeShortcut", args: [ZERO, [call], [addressWord(CALLER)]],
                }),
            },
        };
        const legacyOut = translateEnsoRoute(legacyRoute, { caller: CALLER, routingStrategy: "delegate-legacy" });
        expect(decodeScript(legacyOut.script).map((r) => r.target)).toEqual([TOKEN]);
        expect(legacyOut.commandCount).toBe(1);

        const vanillaRoute = {
            tx: {
                from: CALLER,
                to: CALLER,
                value: "0",
                data: encodeFunctionData({
                    abi: vanillaAbi, functionName: "execute", args: [[call], [addressWord(CALLER)]],
                }),
            },
        };
        const vanillaOut = translateEnsoRoute(vanillaRoute, { caller: CALLER });
        expect(decodeScript(vanillaOut.script).map((r) => r.target)).toEqual([TOKEN]);
        expect(vanillaOut.entrypoint).toBe("execute");
    });

    test("supports custom allowedDelegateTargets for non-mainnet chains and raw DATA flag", () => {
        const customDelegate = "0x000000000000000000000000000000000000dEaD";
        const rawCalldata = "0xdeadbeef01020304";
        const dataCmd = command("0x00000000", 0x21, [0], 0xff);
        const route = {
            tx: {
                from: CALLER,
                to: customDelegate,
                value: "0",
                data: encodeFunctionData({
                    abi: ABI, functionName: "executeShortcut", args: [ZERO, ZERO, [dataCmd], [rawCalldata]],
                }),
            },
        };
        expect(() => translateEnsoRoute(route, { caller: CALLER })).toThrow(/neither the execution account/);
        const { script } = translateEnsoRoute(route, { caller: CALLER, allowedDelegateTargets: [customDelegate] });
        expect(decodeScript(script)[0].calldata).toBe(rawCalldata);
    });

    test("wires same scalar return value into multiple arguments of the same call", () => {
        const producer = command("0x70a08231", 0x02, [0], 1);
        const consumer = command("0x12345678", 0x01, [1, 1], 0xff);
        const { script, relayCount } = decodeWeirollProgram([producer, consumer], [addressWord(CALLER), "0x"]);
        expect(decodeScript(script).map((r) => r.target)).toEqual([TOKEN, TOKEN]);
        expect(relayCount).toBe(0);
    });

    test("supports extended commands", () => {
        const first = command("0x12345678", 0x41, [], 0xff);
        const indices = `0x${[0, 1, 2, 3, 4, 5, 6].map((i) => i.toString(16).padStart(2, "0")).join("").padEnd(64, "f")}`;
        const { script } = decodeEnsoDelegateRoute(
            response([first, indices], Array.from({ length: 7 }, (_, i) => stateWord(i))),
            { caller: CALLER },
        );
        expect(decodeScript(script)[0].calldata).toBe(`0x12345678${Array.from({ length: 7 }, (_, i) => stateWord(i).slice(2)).join("")}`);
    });

    test("handles 4-way fan-out directly with zero relays and expands >63 via identity precompile", () => {
        const producer = command("0x12345678", 0x02, [], 0);
        const consumers4 = Array.from({ length: 4 }, () => command("0x87654321", 0x01, [0], 0xff));
        const res4 = decodeEnsoDelegateRoute(response([producer, ...consumers4], [ZERO]), { caller: CALLER });
        expect(res4.commandCount).toBe(5);
        expect(res4.relayCount).toBe(0);
        expect(decodeScript(res4.script)[0].splices).toHaveLength(4);

        const consumers64 = Array.from({ length: 64 }, () => command("0x87654321", 0x01, [0], 0xff));
        const res64 = decodeEnsoDelegateRoute(response([producer, ...consumers64], [ZERO]), { caller: CALLER });
        expect(res64.relayCount).toBe(1);
        const recs64 = decodeScript(res64.script);
        expect(recs64[1].target).toBe("0x0000000000000000000000000000000000000004");
        expect(recs64[0].splices).toHaveLength(63);
    });

    test("supports runtime-computed ETH value spliced directly into consumer value field", () => {
        const swap = command("0x12345678", 0x01, [], 0);
        const deposit = command("0xd0e30db0", 0x03, [0], 0xff);
        const { script, value, commandValue, dynamicValueCount } = translateEnsoRoute(
            response([swap, deposit], [ZERO]),
            { caller: CALLER },
        );
        const recs = decodeScript(script);
        expect(recs.map((r) => r.target)).toEqual([TOKEN, TOKEN]);
        expect(recs.map((r) => r.calldata)).toEqual(["0x12345678", "0xd0e30db0"]);
        expect(recs[0].splices).toEqual([{ dest: HEADER_BYTES, src: 0, len: 32 }]);
        expect(recs[1].hasValue).toBe(true);
        expect(recs[1].value).toBe(0n);
        expect(value).toBe(0n);
        expect(commandValue).toBe(0n);
        expect(dynamicValueCount).toBe(1);
    });

    test.each([
        ["router strategy", response([], []), { routingStrategy: "router" }],
        ["non-shortcut calldata", { tx: { from: CALLER, to: TOKEN, value: "0", data: "0x12345678" } }, {}],
        ["delegatecall", response([command("0x12345678", 0x00, [], 0xff)], []), {}],
        ["dynamic-length value", response([command("0x12345678", 0x01, [], 0x80), command("0x12345678", 0x03, [0], 0xff)], ["0x"]), {}],
        ["dynamic return consumer", response([command("0x12345678", 0x01, [], 0x80), command("0x12345678", 0x01, [0x80], 0xff)], ["0x"]), {}],
        ["state replacement", response([command("0x12345678", 0x01, [], 0xfe)], []), {}],
        ["composite input", response([command("0x12345678", 0x01, [0xfd], 0xff)], []), {}],
    ])("rejects %s", (_, route, options) => {
        expect(() => decodeEnsoDelegateRoute(route, { caller: CALLER, ...options })).toThrow();
    });
});

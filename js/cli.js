#!/usr/bin/env node
import { realpathSync } from "fs";
import { fileURLToPath } from "url";
import { TransactionBuilder, Descriptor } from "./index.js";
import { loadABI } from "./abi.js";

function parseRefInt(value) {
  if (typeof value === "number") return Number.isSafeInteger(value) && value >= 0 ? value : NaN;
  if (typeof value === "string" && /^\d+$/.test(value)) {
    const n = Number(value);
    return Number.isSafeInteger(n) ? n : NaN;
  }
  return NaN;
}

export function addCallsAndBuild(calls) {
  const transactionBuilder = new TransactionBuilder();
  for (const call of calls) {
    try {
      const abi = loadABI(call.abiPath);
      const functionAbi = abi.find(
        (item) => item.type === "function" && item.name === call.functionName,
      );
      if (!functionAbi) {
        throw new Error(`Function ${call.functionName} not found in ABI`);
      }
      const processedArgs = call.args.map((arg, index) => {
        if (arg && typeof arg === "object" && !Array.isArray(arg) && "callIndex" in arg) {
          const [callIndex, offset, size] = [arg.callIndex, arg.offset, arg.size].map(parseRefInt);
          if (![callIndex, offset, size].every(Number.isSafeInteger)) {
            throw new Error(`Invalid partial return reference object at index ${index}`);
          }
          return new Descriptor({ callIndex, offset, size, type: "ref", isDynamic: false, requiresLength: false, unsupported: null });
        }
        const inputType = functionAbi.inputs[index]?.type;
        if (inputType?.includes("int") &&
            typeof arg === "string" && (arg.startsWith("0x") || /^-?\d+$/.test(arg))) {
          try {
            return BigInt(arg);
          } catch {
            throw new Error(`Failed to parse "${arg}" to BigInt`);
          }
        }
        return arg;
      });
      let msgValue = call.value == null ? 0n : call.value;
      if (msgValue && typeof msgValue === "object" && !Array.isArray(msgValue) && "callIndex" in msgValue) {
        const [callIndex, offset, size] = [msgValue.callIndex, msgValue.offset, msgValue.size].map(parseRefInt);
        if (![callIndex, offset, size].every(Number.isSafeInteger)) {
          throw new Error("Invalid dynamic value reference object");
        }
        msgValue = new Descriptor({ callIndex, offset, size, type: "ref", isDynamic: false, requiresLength: false, unsupported: null });
      }
      transactionBuilder.addCall(
        abi,
        call.target,
        call.functionName,
        processedArgs,
        msgValue,
      );
    } catch (error) {
      throw new Error(`Error processing call ${call.functionName}: ${error.message}`, { cause: error });
    }
  }
  return transactionBuilder.build();
}

function main() {
  const args = process.argv.slice(2);
  if (args.length === 0) {
    process.stderr.write("Usage: node cli.js <callsJSON>\n");
    process.exit(1);
  }
  try {
    const calls = JSON.parse(args[0], (_key, value) => {
      if (typeof value !== "number") return value;
      if (!Number.isSafeInteger(value)) throw new Error("JSON numbers must be safe integers; quote large integers");
      return value.toString();
    });
    const script = addCallsAndBuild(calls);
    console.log(JSON.stringify({ script }));
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n`);
    if (error.cause) process.stderr.write(`Caused by: ${error.cause.message}\n`);
    process.exit(1);
  }
}

let isMain = false;
try {
  isMain = Boolean(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
} catch {}
if (isMain) main();

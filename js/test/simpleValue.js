import { TransactionBuilder } from "../index.js";
import { loadABI } from "./common.js";

function main() {
  const targetAddress = process.argv[2];
  const abiPath = process.argv[3];

  const abi = loadABI(abiPath);
  const builder = new TransactionBuilder();

  builder.addCall(
    abi,
    targetAddress,
    "setUintValue",
    [],
    BigInt(0x420),
  );

  const script = builder.build();
  console.log(JSON.stringify({ script }));
}

main();

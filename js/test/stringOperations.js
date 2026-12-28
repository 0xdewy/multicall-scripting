import { TransactionBuilder } from "../index.js";
import { loadABI } from "./common.js";

function main() {
  const targetAddress = process.argv[2];
  const abiPath = process.argv[3];

  const abi = loadABI(abiPath);
  const builder = new TransactionBuilder();

  const constantString = builder.addCall(
    abi,
    targetAddress,
    "getConstantString",
    [],
    BigInt(0),
  );

  constantString.with_length(24);

  builder.addCall(
    abi,
    targetAddress,
    "setText",
    [constantString],
    BigInt(0),
  );

  const script = builder.build();
  console.log(JSON.stringify({ script }));
}

main();

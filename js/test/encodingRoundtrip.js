import { encodeCall } from "../index.js";

// Emit known encoded records so Solidity can verify JS <-> Solidity binary layout parity.
function main() {
    const T = "0x0000000000000000000000000000000000000001";
    const cases = {
        staticCallSimple: encodeCall({ target: T, calldata: "0x70a08231", isStatic: true, splices: [{ dest: 0x24, src: 0, len: 0x20 }] }),
        stateChangingNoValue: encodeCall({ target: T, calldata: "0x12345678", isStatic: false }),
        stateChangingWithValue: encodeCall({ target: T, calldata: "0x12345678", isStatic: false, value: 1000n }),
        partialReturnOne: encodeCall({ target: T, calldata: "0x70a08231", isStatic: true, splices: [{ dest: 0x04, src: 0x20, len: 0x20 }] }),
        partialReturnTwo: encodeCall({ target: T, calldata: "0x70a08231", isStatic: true, splices: [{ dest: 0x04, src: 0x00, len: 0x20 }, { dest: 0x44, src: 0x40, len: 0x20 }] }),
    };

    console.log(JSON.stringify(cases));
}

main();

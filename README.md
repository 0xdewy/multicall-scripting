# multicall-scripting

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL3-blue.svg)](LICENSE)
[![Solidity](https://img.shields.io/badge/Solidity-^0.8.28-363636?logo=solidity)](https://soliditylang.org/)
[![Foundry](https://img.shields.io/badge/Built%20with-Foundry-FF6C37?logo=ethereum)](https://getfoundry.sh/)

Execute a sequence of contract calls in one atomic transaction, feeding return values from earlier calls directly into the arguments of later calls.

Plain multicall (such as Multicall3) only batches independent calls. When step 3 depends on the output of step 1, you normally write a custom contract or split the flow across transactions. `multicall-scripting` precomputes byte-level splice offsets off-chain and runs a stateless Yul executor on-chain that patches return data directly into upcoming calldata.

## Components

| Component | Path | Purpose |
|---|---|---|
| `MulticallScripter` | [`src/MulticallScripter.sol`](src/MulticallScripter.sol) | Stateless Yul executor (`execute(targets, offsets, calldatas, values)`). |
| `MulticallScripterReadOnly` | [`src/MulticallScripterReadOnly.sol`](src/MulticallScripterReadOnly.sol) | `view` twin: runs every call via `staticcall` and returns `bytes[]` of all return data. |
| `SevenSevenZeroTwoCaller` | [`src/7702Caller.sol`](src/7702Caller.sol) | Optional EIP-7702 delegate so an EOA can run batches as itself or via EIP-712 signed relayer calls. |
| `multicall-scripter` (JS) | [`js/`](js/) | `TransactionBuilder`, offset codec, CLI (`tx-builder`), and Enso route translator (`multicall-scripter/enso`). |
| `multicall-scripter` (Rust) | [`rust/`](rust/) | Alloy-based codec, builder (scalar + single dynamic value), and CLI (`tx-builder-rs`). |
| Offset schema | [`schema/offset-schema.json`](schema/offset-schema.json) | Canonical 256-bit offset-word layout shared by Solidity, JS, and Rust. |

## Quick start

```bash
git clone https://github.com/0xdewy/multicall-scripting && cd multicall-scripting
forge install             # Solidity (Foundry)
cd js && bun install      # JavaScript (Node 18+ or Bun)
cd ../rust && cargo build # Rust (optional)
```

### Chain a balance read into a transfer

```javascript
import { TransactionBuilder } from "multicall-scripter";

const builder = new TransactionBuilder();

// addCall returns a descriptor representing the future return value
const balance = builder.addCall(ERC20_ABI, token, "balanceOf", [EXECUTOR]);

// Pass the descriptor into a later call; the executor splices the real bytes at run time
builder.addCall(ERC20_ABI, token, "transfer", [recipient, balance]);

const { targets, offsets, calldatas, msgValues } = builder.build();

await walletClient.writeContract({
  address: EXECUTOR,
  abi: EXECUTOR_ABI,
  functionName: "execute",
  args: [targets, offsets, calldatas, msgValues],
  value: msgValues.reduce((a, b) => a + b, 0n),
});
```

Calls execute with the executor as `msg.sender`. See [`js/examples`](js/examples) for a full ETH → WETH → DAI → USDC swap example on a local fork.

### Structs, multiple returns, and nested arguments

```javascript
// Multiple outputs return an array of descriptors
const [reserve0, reserve1] = builder.addCall(PAIR_ABI, pair, "getReserves", []);

// Struct outputs expose fields by name and position
const acct = builder.addCall(AAVE_ABI, pool, "getUserAccountData", [me]);
builder.addCall(AAVE_ABI, pool, "borrow", [dai, acct.availableBorrowsBase, 2, 0, me]);

// Descriptors can sit inside structs, arrays, or structs inside arrays
builder.addCall(abi, target, "setPairs", [[{ a: reserve0, b: 1n }, { a: 2n, b: reserve1 }]]);
```

### Dynamic return values

`bytes`, `string`, and `T[]` returns require their exact runtime length before use so the builder can reserve calldata space:

```javascript
const owners = builder.addCall(SAFE_ABI, safe, "getOwners", []);
owners.with_length(3); // element count for T[], byte length for bytes/string

builder.addCall(abi, target, "setOwners", [owners]);      // whole array
builder.addCall(abi, target, "transfer", [owners[0], 1n]); // single element
```

`with_length(n)` is an exact precondition, not a runtime length check. Returning fewer bytes reverts (`InsufficientReturnData`); returning a different length than declared can misalign adjacent arguments.

### Read-only chains (`eth_call`)

`MulticallScripterReadOnly.execute` accepts the same four inputs, runs every call via `staticcall`, ignores `values`, and returns `bytes[]` containing every call's full return data:

```javascript
const results = await publicClient.readContract({
  address: READER,
  abi: READER_ABI,
  functionName: "execute",
  args: [targets, offsets, calldatas, msgValues],
});
const quote = decodeAbiParameters([{ type: "uint256" }], results[1])[0];
```

Targets see the reader as `msg.sender` (not the write executor or a delegated EOA), so pass explicit account arguments when reads depend on caller identity.

## EIP-7702 (`SevenSevenZeroTwoCaller`)

Delegate an EOA to `SevenSevenZeroTwoCaller` to run batches with the EOA as `msg.sender`, using its own ETH balance and token allowances:

- **`execute(targets, offsets, calldatas, values)`** — callable only by the EOA itself (`msg.sender == address(this)`).
- **`executeWithSignature(targets, offsets, calldatas, values, deadline, signature)`** — callable by any relayer with an EIP-712 signature from the EOA.

Signature details:
- **Domain:** `{ name: "MulticallScripter7702", version: "3", chainId, verifyingContract: <EOA> }`
- **Type:** `Execute(bytes32 batchHash,uint256 nonce,uint256 deadline)` where `batchHash = keccak256(abi.encode(targets, offsets, calldatas, values))`
- **Helpers:** `hashExecute(...)` returns the digest to sign; `nonce()` returns the next nonce.
- **Storage:** One ERC-7201 namespaced slot (`multicall-scripting.7702.nonce`). No owners, entry points, or admin functions.

Removing EIP-7702 delegation preserves account storage and does **not** cancel unused signatures. To invalidate a pending nonce, sign and submit an empty batch with that nonce.

## Enso route translation

`multicall-scripter/enso` translates Enso `delegate` routes (Weiroll `executeShortcut` calldata) into direct `MulticallScripter` batches, removing the on-chain Weiroll interpreter overhead:

```javascript
import {
  assertEnsoSimulation,
  buildEnsoDelegateBatch,
  verifyEnsoCompatibility,
} from "multicall-scripter/enso";

const route = await enso.getRouteData({
  chainId,
  fromAddress: DELEGATED_EOA,
  routingStrategy: "delegate",
  // tokenIn, tokenOut, amountIn, receiver, slippage...
});

// Optional on Ethereum mainnet: verify Enso's deployed EIP-7702 bytecode hash
// await verifyEnsoCompatibility(publicClient);

const { batch, value, routeHash, batchHash } = buildEnsoDelegateBatch(route, {
  caller: DELEGATED_EOA,
  policy: {
    maxEthSpend: amountIn,
    expectedReceiver: RECEIVER,
    allowedTargets: APPROVED_PROTOCOL_TARGETS, // required independent allowlist
    allowedApprovals: [
      // { token, operator, maxAmount, allowAll?: false }
    ],
  },
});

const { forkBlock, ensoSim, scripterSim, otherAssetDeltas } =
  await simulateOnFork(route, batch, value);

assertEnsoSimulation({
  routeHash,
  batchHash,
  chainId,
  forkBlock,
  enso: ensoSim,
  scripter: scripterSim,
  otherAssetDeltas,
  minOutput: INDEPENDENT_QUOTE_MIN_OUT,
  maxInput: amountIn,
});

await walletClient.writeContract({
  address: DELEGATED_EOA,
  abi: SEVEN_SEVEN_ZERO_TWO_CALLER_ABI,
  functionName: "execute",
  args: [batch.targets, batch.offsets, batch.calldatas, batch.msgValues],
  value,
});
```

Key behavior:
- **Weiroll 1.4.1 decoding:** Translates `call`, `staticcall`, and `valuecall` commands into packed Scripter batches, expanding scalar fan-out (>3 consumers) via the identity precompile (`0x04`). Reviewed against Enso's mainnet Weiroll 1.4.1 deployment; `verifyEnsoCompatibility(publicClient)` checks that mainnet bytecode hash.
- **Fail-closed translation:** Rejects self-calls targeting `caller`, `delegatecall`, runtime-sized return consumers, computed ETH values, state replacement, composite state indices, and permit/Permit2/protocol authorization selectors (`permit`, Permit2, `approveDelegation`, `authorizeOperator`, `setAuthorization`, `allow`).
- **Policy enforcement:** Requires `maxEthSpend` (caps aggregate and outer ETH spend) and an independent `allowedTargets` allowlist; enforces cumulative approval bounds per `(token, operator)` (rejecting runtime-computed operators/amounts); bounds decoded transfer recipients (`transfer`, `transferFrom`, `transferAndCall`, ERC-777 `send`/`operatorSend`).
- **Simulation gate:** `assertEnsoSimulation` binds `routeHash`, `batchHash`, `chainId`, same-block `forkBlock`, input/output deltas, and optional `otherAssetDeltas` before signing.

## CLI & Rust

Both `js/cli.js` (`tx-builder`) and `rust/crates/cli` (`tx-builder-rs`) accept a JSON array of calls and output `{ targets, offsets, calldatas, msgValues }`:

```bash
bun js/cli.js '[{"abiPath":"path/to/ERC20.json","target":"0x...","functionName":"balanceOf","args":["0x..."],"value":"0"}]'
```

Quote integers larger than `Number.MAX_SAFE_INTEGER` (`9007199254740991`); both CLIs reject unsafe JSON numbers. For overloaded functions, supply an ABI containing only the intended overload.

## How it works

`execute(address[] targets, uint256[] offsets, bytes calldatas, uint256[] values)` copies the packed `calldatas` buffer into memory once, then loops over each call:

1. Decodes the 256-bit `offsets[i]` word and looks up `msg.value` from `values` if needed.
2. Executes `staticcall` or `call` using the current packed frame (`[uint256 length][bytes padded to 32]`).
3. Writes return data directly into a later call's calldata frame (regular mode) or copies up to 3 slices via `returndatacopy` (partial mode).
4. Bubbles any callee revert unchanged, and refunds unspent `msg.value` to the caller at the end.

Memory targets are byte offsets relative to the start of the **next** call's calldata. Builders automatically add the frame sizes of intermediate calls.

> **v2 ABI note:** `execute` takes a single packed `bytes` buffer (`calldatas`) instead of `bytes[]`, `SevenSevenZeroTwoCaller` uses EIP-712 domain version `3` with an ERC-7201 namespaced nonce, and Rust's `decode_partial_return` returns `Result`. Rebuild saved batches and signatures from v1.

### Offset word layouts

Canonical definition: [`schema/offset-schema.json`](schema/offset-schema.json).

**Regular** (`0xFF` staticcall, `0xFE` call):

| Bits | Field | Notes |
|---:|---|---|
| 8 | `calltype` | `0xFF` or `0xFE` |
| 8 | `valueIndex` | 1-based index into `values` (`0` = none; `0xFE` only) |
| 120 | `memTarget` | Destination byte offset from the next call's calldata |
| 120 | `resultLength` | Bytes written (callee must return at least this many) |

**Partial return** (`0xFC` staticcall, `0xFB` call):

| Bits | Field | Notes |
|---:|---|---|
| 8 | `calltype` | `0xFC` or `0xFB` |
| 8 | `valueIndex` | 1-based index into `values` (`0` = none; `0xFB` only) |
| 3 × 40 | `memTargets` | Destination byte offset per slice (MSB-first) |
| 3 × 16 | `resultLengths` | Byte length per slice |
| 3 × 16 | `returnOffsets` | Source byte offset in return data per slice |
| 16 | `returnDataSize` | Minimum return data size required (max `65535`) |
| 8 | `numVars` | Active slices (`0..3`) |

### Errors

| Error | Selector | Meaning |
|---|---|---|
| `LengthMismatch()` | `0xff633a38` | `targets`, `offsets`, and frame counts differ, or buffer is not 32-byte padded |
| `InvalidOffset(uint256)` | `0x6115f2de` | Unknown `calltype` byte or `numVars > 3` |
| `InvalidMemoryTarget()` | `0xd558ad4e` | Frame or splice target escapes the calldata region |
| `InvalidValueIndex()` | `0x3b1a9b29` | `valueIndex > values.length` |
| `InsufficientReturnData()` | `0xcbce8a22` | Callee returned fewer bytes than required |
| `RefundFailed()` | `0xf0c49d44` | Caller rejected unspent `msg.value` refund |
| `EthNotAccepted()` | `0x60f8f321` | ETH sent directly to `MulticallScripter` outside `execute` |
| `Unauthorized()` | `0x82b42900` | `SevenSevenZeroTwoCaller.execute` called by a non-self address |
| `SignatureExpired()` | `0x0819bdcd` | `executeWithSignature` called after `deadline` |
| `InvalidSignature()` | `0x8baa579f` | Invalid EIP-712 signature, wrong nonce/chain/EOA, or high-`s` |

Any other revert is the callee's revert data bubbled unchanged.

## Rules & limits

- **Shared executor is permissionless.** Never approve `MulticallScripter` to spend your tokens, and never leave residual tokens, ETH, or allowances in it at the end of a batch. Use `SevenSevenZeroTwoCaller` (EIP-7702) when spending an EOA's own balances or approvals.
- **False booleans do not revert.** The executor only checks EVM call success; it does not decode ERC-20 boolean returns.
- **Up to 3 return slices per call.** Read a value twice (or relay via `0x04`) if more than 3 consumers need it.
- **One dynamic value per return, no arrays of dynamic elements.** Positions that depend on runtime lengths of earlier dynamic outputs are rejected.
- **EVM version:** Requires Cancun or later (`mcopy`); `SevenSevenZeroTwoCaller` requires Prague (EIP-7702).

## Deployment & testing

Deploy deterministically on any EVM chain with Arachnid's CREATE2 factory (`0x4e59b44847b379578588920cA78FbF26c0B4956C`):

```bash
# Dry run (add --broadcast and Foundry wallet flags to submit)
DEPLOY_7702=true script/deploy.sh https://your-rpc --sender YOUR_ADDRESS
```

Run the test suites:

```bash
forge test                                          # Solidity + JS/Rust FFI + fuzz + invariants
cd js && bun test                                   # JavaScript unit + property tests
cd rust && cargo test && cargo clippy --all-targets -- -D warnings
uv run script/check-memory-bounds.py                # Z3 memory-bound checks
script/rehearse.sh                                  # Local mainnet-fork deployment & protocol rehearsal
```

Rehearsal options: set `ETH_RPC_URL` / `FORK_BLOCK` for a pinned archive fork, `ENSO_API_KEY` (exported or in `.env`) to enable live Enso routes, `SKIP_ENSO_LIVE=1` to skip live Enso queries, or `SKIP_ENSO=1` to skip all Enso steps.

## Security & related

Not independently audited. Read [`SECURITY.md`](SECURITY.md) for the trust model and limitations, and [`AGENTS.md`](AGENTS.md) for contributor invariants.

- [Multicall3](https://github.com/mds1/multicall) — batching without return-value chaining
- [Weiroll](https://github.com/weiroll/weiroll) — full on-chain scripting VM

Licensed under [GPL-3.0](LICENSE).

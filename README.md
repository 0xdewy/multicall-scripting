# multicall-scripting

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL3-blue.svg)](LICENSE)
[![Solidity](https://img.shields.io/badge/Solidity-^0.8.28-363636?logo=solidity)](https://soliditylang.org/)
[![Foundry](https://img.shields.io/badge/Built%20with-Foundry-FF6C37?logo=ethereum)](https://getfoundry.sh/)

Execute a sequence of contract calls in one atomic transaction, feeding return values from earlier calls directly into the arguments or ETH `msg.value` of later calls.

Plain multicall (such as Multicall3) only batches independent calls. When step 3 depends on the output of step 1, you normally write a custom contract or split the flow across transactions. `multicall-scripting` packs the entire batch into a single `bytes script` off-chain and runs a stateless Yul executor (`execute(bytes script)`) on-chain that patches return data directly into upcoming call records.

## Components

| Component | Path | Purpose |
|---|---|---|
| `MulticallScripter` | [`src/MulticallScripter.sol`](src/MulticallScripter.sol) | Stateless Yul executor (`execute(bytes script)`). |
| `MulticallScripterReadOnly` | [`src/MulticallScripterReadOnly.sol`](src/MulticallScripterReadOnly.sol) | `view` twin: runs every call via `staticcall` and returns `bytes[]` of all return data. |
| `SevenSevenZeroTwoCaller` | [`src/7702Caller.sol`](src/7702Caller.sol) | Optional EIP-7702 delegate so an EOA can run scripts as itself or via EIP-712 signed relayer calls. |
| `multicall-scripter` (JS) | [`js/`](js/) | `TransactionBuilder`, script codec, Enso translator (`multicall-scripter/enso`), and CLI (`tx-builder`). |
| `multicall-scripter` (Rust) | [`rust/`](rust/) | Alloy-based codec, builder (scalar + dynamic ETH value + single dynamic value), and CLI (`tx-builder-rs`). |
| Script schema | [`schema/offset-schema.json`](schema/offset-schema.json) | Canonical v3 packed-script binary layout shared by Solidity, JS, and Rust. |

## Quick start

```bash
git clone https://github.com/0xdewy/multicall-scripting && cd multicall-scripting
forge install             # Solidity (Foundry)
cd js && bun install      # JavaScript (Node 18+ or Bun)
cd ../rust && cargo build # Rust (optional; forge test needs bun and cargo on PATH for FFI suites)
```

### Chain a balance read into a transfer

```javascript
import { TransactionBuilder } from "multicall-scripter";

const builder = new TransactionBuilder();

// addCall returns a descriptor representing the future return value
const balance = builder.addCall(ERC20_ABI, token, "balanceOf", [EXECUTOR]);

// Pass the descriptor into a later call; the executor splices the real bytes at run time
builder.addCall(ERC20_ABI, token, "transfer", [recipient, balance]);

const script = builder.build();

await walletClient.writeContract({
  address: EXECUTOR,
  abi: EXECUTOR_ABI,
  functionName: "execute",
  args: [script],
  value: 0n,
});
```

Calls execute with the executor as `msg.sender`. See [`js/examples`](js/examples) for full examples including an ETH -> WETH -> DAI -> USDC swap on a local fork.

### Structs, multiple returns, dynamic ETH values, and nested arguments

```javascript
// Multiple outputs return an array of descriptors
const [reserve0, reserve1] = builder.addCall(PAIR_ABI, pair, "getReserves", []);

// Struct outputs expose fields by name and position
const acct = builder.addCall(AAVE_ABI, pool, "getUserAccountData", [me]);
builder.addCall(AAVE_ABI, pool, "borrow", [dai, acct.availableBorrowsBase, 2, 0, me]);

// Descriptors can sit inside structs, arrays, structs inside arrays, or as a call's msg.value
builder.addCall(abi, target, "setPairs", [[{ a: reserve0, b: 1n }, { a: 2n, b: reserve1 }]]);
builder.addCall(WETH_ABI, weth, "deposit", [], reserve0); // dynamic ETH msg.value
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

`MulticallScripterReadOnly.execute(bytes script)` accepts the exact same packed script, runs every call via `staticcall`, skips inline ETH values, and returns `bytes[]` containing every call's full return data:

```javascript
const results = await publicClient.readContract({
  address: READER,
  abi: READER_ABI,
  functionName: "execute",
  args: [script],
});
const quote = decodeAbiParameters([{ type: "uint256" }], results[1])[0];
```

Targets see the reader as `msg.sender` (not the write executor or a delegated EOA), so pass explicit account arguments when reads depend on caller identity.

## EIP-7702 (`SevenSevenZeroTwoCaller`)

Delegate an EOA to `SevenSevenZeroTwoCaller` to run scripts with the EOA as `msg.sender`, using its own ETH balance and token allowances:

- **`execute(bytes script)`**: callable only by the EOA itself (`msg.sender == address(this)`).
- **`executeWithSignature(bytes script, uint256 deadline, bytes signature)`**: callable by any relayer with an EIP-712 signature from the EOA.
- **`invalidateNonces(uint256 newNonce)`**: callable only by the EOA itself; advances the nonce to cancel unused signatures below `newNonce`, including future-nonce ones.
- **ERC-1271 & receiver hooks:** `isValidSignature(hash, signature)` validates the EOA's own signatures (65-byte and EIP-2098 64-byte) for Permit2/Seaport compatibility; `fallback` handles `onERC721Received`, `onERC1155Received`, and `onERC1155BatchReceived`, advertised via ERC-165 `supportsInterface`.

Signature details:
- **Domain:** `{ name: "MulticallScripter7702", version: "4", chainId, verifyingContract: <EOA> }`
- **Type:** `Execute(bytes32 scriptHash,uint256 nonce,uint256 deadline)` where `scriptHash = keccak256(script)`
- **Formats & helpers:** Accepts 65-byte and EIP-2098 64-byte low-`s` signatures; `hashExecute(script, nonce, deadline)` returns the digest to sign; `nonce()` returns the next nonce.
- **Storage:** One ERC-7201 namespaced slot (`multicall-scripting.7702.nonce`). No owners, entry points, or admin functions.

Removing EIP-7702 delegation preserves account storage and does **not** cancel unused signatures. To cancel pending signatures, call `invalidateNonces` from the EOA (or sign and submit an empty script `0x` with the current nonce). Pending cancellations can be raced until confirmed (see [`SECURITY.md`](SECURITY.md)).

## Enso route translation (`multicall-scripter/enso`)

Translate Enso `/shortcuts/route` or `/shortcuts/bundle` responses (`routingStrategy: "delegate"` or `"delegate-legacy"`), or raw Weiroll `(commands, state)` programs, into a packed MulticallScripter `script` for execution through `SevenSevenZeroTwoCaller` (EIP-7702) or `MulticallScripter`:

```javascript
import { translateEnsoRoute } from "multicall-scripter/enso";

const { script, value } = translateEnsoRoute(ensoDelegateResponse, {
  caller: eoaAddress, // optional; defaults to ensoDelegateResponse.tx.from
});

await walletClient.writeContract({
  address: eoaAddress, // delegated to SevenSevenZeroTwoCaller
  abi: CALLER_7702_ABI,
  functionName: "execute",
  args: [script],
  value: 0n, // or `value` when calling standalone MulticallScripter
});
```

Up to 63 consumers per return value are spliced directly (fan-out beyond 63 expands automatically via the `0x04` identity precompile), and runtime-computed ETH `msg.value` calls splice straight into the consumer's inline 32-byte value field. Commands that use `delegatecall` or consume dynamic-length return values are rejected explicitly.

## CLI & Rust

Both `js/cli.js` (`tx-builder`) and `rust/crates/cli` (`tx-builder-rs`) accept a JSON array of calls and output `{"script":"0x..."}`:

```bash
bun js/cli.js '[{"abiPath":"path/to/ERC20.json","target":"0x...","functionName":"balanceOf","args":["0x..."],"value":"0"}]'
```

Quote integers larger than `Number.MAX_SAFE_INTEGER` (`9007199254740991`); both CLIs reject unsafe JSON numbers. For overloaded functions, supply an ABI containing only the intended overload.

## How it works

`execute(bytes calldata script)` copies `script` into memory once, then loops through the concatenated call records until the end of the buffer:

```text
Record = [1 byte flags][20 bytes target][optional 32 bytes value][2 bytes argsLen][argsLen bytes args][numSplices * 7 bytes splices]
Splice = [3 bytes dest][2 bytes src][2 bytes len]
```

Canonical definition: [`schema/offset-schema.json`](schema/offset-schema.json).

- **`flags`:** bit 7 (`0x80`) = `FLAG_STATIC`, bit 6 (`0x40`) = `FLAG_VALUE` (32-byte inline value follows `target`; invalid with `FLAG_STATIC`), bits `0..5` (`0x3F`) = `numSplices` (`0..63`).
- **`dest`:** 24-bit byte offset relative to the start of the **next** call record (can target a later record's calldata or its inline 32-byte `value` field).
- **`src` / `len`:** 16-bit byte offset and length in the current call's returndata (`src + len <= returndatasize()`).
- Any callee revert bubbles unchanged, and unspent `msg.value` is refunded to the caller at the end (skipped for EIP-7702 self-calls).

### Errors

| Error | Selector | Meaning |
|---|---|---|
| `InvalidScript()` | `0x16c412f8` | Truncated record, `FLAG_STATIC` combined with `FLAG_VALUE`, or self-modified record count in read-only mode |
| `InvalidMemoryTarget()` | `0xd558ad4e` | Splice destination `dest + len` escapes the script buffer |
| `InsufficientReturnData()` | `0xcbce8a22` | Callee returned fewer than `src + len` bytes |
| `RefundFailed()` | `0xf0c49d44` | Caller rejected unspent `msg.value` refund |
| `EthNotAccepted()` | `0x60f8f321` | ETH sent directly to `MulticallScripter` outside `execute` |
| `Unauthorized()` | `0x82b42900` | `SevenSevenZeroTwoCaller.execute` or `invalidateNonces` called by a non-self address |
| `SignatureExpired()` | `0x0819bdcd` | `executeWithSignature` called after `deadline` |
| `InvalidSignature()` | `0x8baa579f` | Invalid EIP-712 signature, wrong nonce/chain/EOA, or high-`s` |
| `InvalidNonce()` | `0x756688fe` | `invalidateNonces(newNonce)` called with `newNonce <= nonce()` |

Any other revert is the callee's revert data bubbled unchanged.

## Rules & limits

- **Shared executor is permissionless.** Never approve `MulticallScripter` to spend your tokens, and never leave residual tokens, ETH, or allowances in it at the end of a batch. Use `SevenSevenZeroTwoCaller` (EIP-7702) when spending an EOA's own balances or approvals.
- **False booleans do not revert.** The executor only checks EVM call success; it does not decode ERC-20 boolean returns.
- **Up to 63 return slices per call.** Contiguous slices are merged into one, and a single slice at offset 0 writes straight into the destination without an extra copy.
- **One dynamic value per return, no arrays of dynamic elements.** Positions that depend on runtime lengths of earlier dynamic outputs are rejected.
- **EVM version:** Requires Cancun or later (`mcopy`); `SevenSevenZeroTwoCaller` requires Prague (EIP-7702).

## Deployment & testing

Deploy deterministically on any Cancun+ EVM chain (Prague for `SevenSevenZeroTwoCaller`) with Arachnid's CREATE2 factory (`0x4e59b44847b379578588920cA78FbF26c0B4956C`):

```bash
# Dry run (add EXPECTED_CHAIN_ID=<id> --broadcast and Foundry wallet flags to submit)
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

Rehearsal options: set `ETH_RPC_URL` / `FORK_BLOCK` for a pinned archive fork, `ENSO_API_KEY` (exported or in `.env`) to run live Enso parity benchmarks, or `SKIP_ENSO=1` to skip Enso parity tests.

## Security & related

Not independently audited. Read [`SECURITY.md`](SECURITY.md) for the trust model and limitations, and [`AGENTS.md`](AGENTS.md) for contributor invariants.

- [Multicall3](https://github.com/mds1/multicall) — batching without return-value chaining
- [Weiroll](https://github.com/weiroll/weiroll) — full on-chain scripting VM

Licensed under [GPL-3.0](LICENSE).

---
name: multicall-scripting
description: Build and execute atomic multi-call transactions with return-value chaining using the multicall-scripter JS library and MulticallScripter executor. Use when a user wants to batch contract calls where a later call needs an earlier call's return value (balance -> transfer, reserves -> swap, deposit -> borrow), when debugging an execute() revert, or when wiring an EOA through the EIP-7702 delegate.
---

# multicall-scripting

Copy this folder into `.claude/skills/` of any project that uses the library.

## Mental model

- `TransactionBuilder.addCall(abi, target, fn, args, msgValue?)` records a call and returns a
  **descriptor** for its return value. A descriptor is a placeholder, not a value.
- Passing a descriptor inside a later call's `args` (or as its `msgValue`) tells the builder "put
  the real return data here at run time". Descriptors may sit anywhere in `args`: top level, struct
  fields, array elements, structs inside arrays.
- `build()` returns a single packed `bytes` hex string (`script`). Submit it to
  `MulticallScripter.execute(script)` with `value` equal to the total ETH the script spends.
- Calls run **from the executor's address**. Tokens received mid-batch land in the executor;
  `balanceOf(executorAddress)` reads them; the batch must send them onward before it ends.

## Recipe

```javascript
import { TransactionBuilder } from "multicall-scripter";

const b = new TransactionBuilder();

// 1. reads: view/pure functions -> static calls; their outputs are descriptors
const bal = b.addCall(ERC20, token, "balanceOf", [EXECUTOR]);
const [r0, r1] = b.addCall(PAIR, pair, "getReserves", []);      // multiple outputs
const acct = b.addCall(AAVE, pool, "getUserAccountData", [me]); // struct: acct.availableBorrowsBase

// 2. dynamic returns need an exact length before use (elements for T[], bytes for bytes/string)
const owners = b.addCall(SAFE, safe, "getOwners", []);
owners.with_length(3);

// 3. writes: nonpayable/payable functions -> calls; last arg is msg.value (bigint or descriptor)
b.addCall(WETH, weth, "deposit", [], 10n ** 18n);
b.addCall(ERC20, token, "transfer", [owners[0], bal]);
b.addCall(ROUTER, router, "getAmountOut", [1n, r0, r1]);

// 4. build and send
const script = b.build();
await wallet.writeContract({
  address: EXECUTOR,
  abi: EXECUTOR_ABI,
  functionName: "execute",
  args: [script],
  value: 10n ** 18n,
});
```

Executor ABI fragment:

```json
[{"type":"function","name":"execute","stateMutability":"payable",
  "inputs":[{"name":"script","type":"bytes"}],"outputs":[]}]
```

## Reading without a transaction

`MulticallScripterReadOnly.execute(script)` is `view`, takes the same packed `bytes script`, runs
everything as `staticcall`, skips inline ETH values, and returns `bytes[]` (one entry per call with
its full return data). Use it via `eth_call` / `readContract` for quote pipelines and to inspect
every intermediate value of a batch before sending it to the real executor.

## Rules the builder enforces (and the errors it throws)

| Rule | Error text |
|---|---|
| Dynamic values need `with_length(n)` first | `requires with_length() before use` |
| At most 63 slices per producing call | `Too many variables` |
| One dynamic value per return | `more than one dynamic value in the return data` |
| No arrays of dynamic elements | `arrays of dynamic elements are not supported` |
| Descriptor kind must match the parameter (static<->static, dynamic<->dynamic) | `cannot pass a X return value as a Y argument` |
| No `msg.value` on view/pure | `cannot receive msg.value` |

`with_length` must be exact: the original length word is copied. An incorrect declaration can
revert or make the consumer read adjacent arguments; it is not a safe truncation operation.

## Decoding an `execute(bytes)` revert

| Selector | Error | Usual cause |
|---|---|---|
| `0x16c412f8` | `InvalidScript()` | Truncated record, `FLAG_STATIC` combined with `FLAG_VALUE`, or self-modified record count in read-only mode |
| `0xcbce8a22` | `InsufficientReturnData()` | Wrong target address (no code), wrong ABI, or `with_length` too large |
| `0xd558ad4e` | `InvalidMemoryTarget()` | Hand-built splice destination out of bounds, or last call trying to splice |
| `0xf0c49d44` | `RefundFailed()` | Caller is a contract without `receive()` and overpaid `msg.value` |
| `0x60f8f321` | `EthNotAccepted()` | ETH sent directly to the executor outside `execute` |
| `0x82b42900` | `Unauthorized()` | 7702 `execute()` or `invalidateNonces()` called by an address other than the EOA itself |
| `0x0819bdcd` | `SignatureExpired()` | 7702 `executeWithSignature()` called past `deadline` |
| `0x8baa579f` | `InvalidSignature()` | Bad 7702 signature, wrong nonce/chain/EOA, or malleable high-`s` |
| `0x756688fe` | `InvalidNonce()` | `invalidateNonces(newNonce)` called with `newNonce <= nonce()` |
| anything else | callee revert | Bubbled unchanged; decode with the callee's ABI |

## Safety checklist before sending

0. The user has **not** approved the executor address for any token (anyone could `transferFrom`
   them). Funds enter a batch via `msg.value`, via transfers made inside the batch, or by running
   the batch from the user's EOA through the 7702 delegate.
1. The last call(s) move every asset the batch received out of the executor.
2. No approvals are left on the executor beyond what the batch consumes.
3. `value` on the transaction equals total ETH spent; surplus is refunded but wastes gas.
4. Simulate first (`eth_call` / `simulateContract`).
5. Slippage: put `amountOutMin` literals in the same batch to bound the outcome.

## EIP-7702

Delegate the EOA to `SevenSevenZeroTwoCaller` and either:

- send the transaction **to your own address** calling `execute(script)`, or
- sign `hashExecute(script, nonce(), deadline)` (EIP-712, domain `MulticallScripter7702`/`4`,
  verifying contract = the EOA) and let a relayer call `executeWithSignature(script, deadline, signature)`.

It also supports `invalidateNonces(newNonce)` (self-call only), ERC-1271 `isValidSignature`
(65-byte and EIP-2098 64-byte), and ERC-721/1155 receiver hooks.

## Enso translation

```javascript
import { translateEnsoRoute } from "multicall-scripter/enso";
const { script, value } = translateEnsoRoute(ensoDelegateResponse, { caller: eoa });
```

## CLI

`bun js/cli.js '<calls json>'` (or `tx-builder '<calls json>'`) where each call is
`{"abiPath","target","functionName","args","value"}` and any arg or `value` may be a reference
`{"callIndex":0,"offset":0,"size":32}`. Prints `{"script":"0x..."}`.

## Limits

- Cancun or later chains only (`mcopy`); the 7702 delegate needs Prague.
- Per-call calldata and splice source/length are capped at 65535 bytes; splice destination offset is 24-bit (16 MiB).
- Fixed-size array outputs are indexable; fixed-size arrays *containing* dynamic types are not.
- The Rust builder supports scalar chaining, dynamic ETH values, and one dynamic return value; nested references are JS-only.

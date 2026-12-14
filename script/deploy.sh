#!/usr/bin/env bash
set -euo pipefail

# One endpoint per invocation. Dry-run unless --broadcast is explicitly passed to forge.
# Broadcasting requires EXPECTED_CHAIN_ID to match the RPC's chain ID.
# Example: EXPECTED_CHAIN_ID=31337 script/deploy.sh http://127.0.0.1:8545 --sender ADDRESS --unlocked --broadcast
if [[ $# -lt 1 ]]; then
  echo 'Usage: [EXPECTED_CHAIN_ID=ID] script/deploy.sh RPC_URL [forge wallet/broadcast/verification options]' >&2
  exit 2
fi
DEPLOY_RPC=$1
shift
BROADCASTING=false
for arg in "$@"; do
  if [[ "$arg" == "--broadcast" ]]; then BROADCASTING=true; break; fi
done
DEPLOY_CHAIN=$(cast chain-id --rpc-url "$DEPLOY_RPC")
if [[ "$BROADCASTING" == true && -z "${EXPECTED_CHAIN_ID:-}" ]]; then
  echo "Set EXPECTED_CHAIN_ID=$DEPLOY_CHAIN to confirm the target chain before broadcasting" >&2
  exit 2
fi
if [[ -n "${EXPECTED_CHAIN_ID:-}" && "$DEPLOY_CHAIN" != "$EXPECTED_CHAIN_ID" ]]; then
  echo "Expected chain ID $EXPECTED_CHAIN_ID, got $DEPLOY_CHAIN" >&2
  exit 1
fi
# Probe MCOPY (Cancun, EIP-5656) on the target RPC before simulating or broadcasting.
if ! PROBE_ERR=$(cast rpc eth_call '{"data":"0x6000600060005e"}' latest --rpc-url "$DEPLOY_RPC" 2>&1 >/dev/null); then
  echo "Target RPC failed MCOPY probe (Cancun or later is required): $PROBE_ERR" >&2
  exit 1
fi
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"
exec forge script script/Deploy.s.sol:Deploy --rpc-url "$DEPLOY_RPC" "$@"

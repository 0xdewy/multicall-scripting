#!/usr/bin/env bash
set -euo pipefail

# One endpoint per invocation. Dry-run unless --broadcast is explicitly passed to forge.
# Example: script/deploy.sh http://127.0.0.1:8545 --sender ADDRESS --unlocked --broadcast
if [[ $# -lt 1 ]]; then
  echo 'Usage: script/deploy.sh RPC_URL [forge wallet/broadcast/verification options]' >&2
  exit 2
fi
DEPLOY_RPC=$1
shift
# Probe MCOPY (Cancun, EIP-5656) on the target RPC before simulating or broadcasting.
if ! cast rpc eth_call '{"data":"0x6000600060005e"}' latest --rpc-url "$DEPLOY_RPC" >/dev/null 2>&1; then
  echo "Target RPC failed MCOPY probe (Cancun or later is required)" >&2
  exit 1
fi
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"
exec forge script script/Deploy.s.sol:Deploy --rpc-url "$DEPLOY_RPC" "$@"

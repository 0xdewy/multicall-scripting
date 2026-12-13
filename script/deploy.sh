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
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"
exec forge script script/Deploy.s.sol:Deploy --rpc-url "$DEPLOY_RPC" "$@"

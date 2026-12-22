#!/usr/bin/env bash
# Local devnet that mimics QMS Testnet (chain id 19480, 30M gas blocks), with the full qUSD
# system deployed using PUBLIC anvil development keys. Writes services/deployments/local.json and
# app/public/deployment.local.json.
#   scripts/devnet.sh            start anvil (if not running) and deploy
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
export PATH="$HOME/.foundry/bin:$PATH"

if ! cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then
  nohup anvil --chain-id 19480 --gas-limit 30000000 --port "$PORT" >/tmp/qusd-anvil.log 2>&1 &
  for _ in $(seq 50); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.2; done
fi

# Public anvil accounts: 0 deployer, 1 oracle signer, 2 council, 3 agent, 4 guardian, 5 treasury.
export ORACLE_SIGNER=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
export COUNCIL=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
export AGENT=0x90F79bf6EB2c4f870365E785982E1f101E93b906
export GUARDIAN=0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65
export TREASURY=0x9965507D1a55bcC2695C58ba16FB0d4bD9F4dc65
SIGN="node $ROOT/tools/vectors/sign.mjs"
ORACLE_SIGNER_PK=$($SIGN pk 0x0a2b0c73401bfb099896c0328553e4ff0927d89d797c216f81054232d4d0c397)
COUNCIL_PK=$($SIGN pk 0x738ffc505a95d086be318654cebd50df603f5fcc576385adbbbf92c7a231f5fb)
export ORACLE_SIGNER_PK COUNCIL_PK

cd "$ROOT/contracts"
forge script script/Deploy.s.sol --rpc-url "$RPC" --broadcast --slow --unlocked \
  --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 >/tmp/qusd-devnet-deploy.log 2>&1 \
  || { tail -20 /tmp/qusd-devnet-deploy.log; exit 1; }

python3 - "$ROOT" <<'PY'
import json, os, subprocess, sys
root = sys.argv[1]
run = json.load(open(f"{root}/contracts/broadcast/Deploy.s.sol/19480/run-latest.json"))
out = {"chainId": 19480, "network": "local anvil devnet"}
# Two TestToken instances (wrapped BTC, then the PSM's stablecoin) and the market pool get
# clearer names in the address book.
alias = {"MLDSA44VerifierFast": ["MLDSA44Verifier"], "ConstantProductPool": ["Market"],
         "TestToken": ["TestWBTC", "TestUSDC"]}
for t in run["transactions"]:
    if t["transactionType"] == "CREATE":
        names = alias.get(t["contractName"])
        out[names.pop(0) if names else t["contractName"]] = t["contractAddress"]
if "MLDSA44Verifier" not in out and os.environ.get("VERIFIER"):
    out["MLDSA44Verifier"] = os.environ["VERIFIER"]
q = subprocess.check_output(["cast", "call", out["VaultEngine"], "qusd()(address)", "--rpc-url", f"http://127.0.0.1:{__import__('os').environ.get('PORT','8545')}"]).decode().strip()
out["QUSD"] = q
for path in (f"{root}/services/deployments/local.json", f"{root}/app/public/deployment.local.json"):
    json.dump(out, open(path, "w"), indent=2)
print(json.dumps(out, indent=2))
PY

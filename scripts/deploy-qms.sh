#!/usr/bin/env bash
# Deploys the full qUSD system to QMS Testnet (chain id 19480) and writes the address book for the
# services (services/deployments/19480.json) and the web app (app/public/deployment.json).
#
# Required environment (see docs/DEPLOY.md):
#   DEPLOYER_KEY          private key of a funded QMS account (pays for the deployment)
#   ORACLE_SIGNER         ECDSA address of the oracle signer
#   ORACLE_MLDSA_SEED     32-byte hex seed of the oracle signer's ML-DSA-44 key
#   COUNCIL               ECDSA address of the council
#   COUNCIL_MLDSA_SEED    32-byte hex seed of the council's ML-DSA-44 key
#   AGENT                 address of the AI risk agent
#   GUARDIAN              address allowed to pause new borrowing
#   TREASURY              address that receives the surplus
# Optional: RPC_URL (default https://rpc.testnet.qms.finance)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="${RPC_URL:-https://rpc.testnet.qms.finance}"

for v in DEPLOYER_KEY ORACLE_SIGNER ORACLE_MLDSA_SEED COUNCIL COUNCIL_MLDSA_SEED AGENT GUARDIAN TREASURY; do
  [ -n "${!v:-}" ] || { echo "missing $v" >&2; exit 1; }
done

chain=$(cast chain-id --rpc-url "$RPC")
[ "$chain" = "19480" ] || { echo "RPC reports chain id $chain, expected 19480" >&2; exit 1; }

SIGN="node $ROOT/tools/vectors/sign.mjs"
ORACLE_SIGNER_PK=$($SIGN pk "$ORACLE_MLDSA_SEED")
COUNCIL_PK=$($SIGN pk "$COUNCIL_MLDSA_SEED")
export ORACLE_SIGNER COUNCIL AGENT GUARDIAN TREASURY ORACLE_SIGNER_PK COUNCIL_PK

cd "$ROOT/contracts"
# QMS (Osaka) caps a transaction at 2^24 gas (EIP-7825). The largest deployment transaction
# uses about 15M, so the usual 30% estimate margin would exceed the cap: use 10%. That margin can
# be too small for the last calls, whose gas refunds Forge's estimate subtracts, so if Forge stops
# there the hand-over below finishes the job with the node's own estimates.
forge script script/Deploy.s.sol --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" --broadcast --slow \
  --gas-estimate-multiplier 110 || echo "forge stopped early: checking the deployment" >&2

python3 - "$ROOT" "$RPC" <<'PY2'
import json, os, subprocess, sys
root, rpc = sys.argv[1], sys.argv[2]
cast = lambda *a: subprocess.check_output(["cast", *a, "--rpc-url", rpc]).decode().strip()
run = json.load(open(f"{root}/contracts/broadcast/Deploy.s.sol/19480/run-latest.json"))
out = {"chainId": 19480, "network": "QMS Testnet", "explorerApi": "https://testnet.qmsscan.io/api"}
for t in run["transactions"]:
    if t["transactionType"] == "CREATE":
        out[t["contractName"]] = t["contractAddress"]
for name in ("MLDSA44Verifier", "HybridOracle", "VaultEngine", "RiskGovernor", "TestWETH"):
    if cast("code", out[name]) in ("", "0x"):
        sys.exit(f"{name} was not deployed: run the script again")
gov, key = out["RiskGovernor"], os.environ["DEPLOYER_KEY"]
zero = "0x0000000000000000000000000000000000000000"
if cast("call", gov, "bootstrapper()(address)") != zero:
    cast("send", gov, "finishBootstrap()", "--private-key", key)
for name in ("VaultEngine", "HybridOracle"):
    if cast("call", out[name], "governor()(address)").lower() != gov.lower():
        cast("send", out[name], "transferGovernor(address)", gov, "--private-key", key)
    assert cast("call", out[name], "governor()(address)").lower() == gov.lower()
out["QUSD"] = cast("call", out["VaultEngine"], "qusd()(address)")
blocks = [int(r["blockNumber"], 16) for r in run.get("receipts", []) if r.get("blockNumber")]
if blocks:
    out["fromBlock"] = min(blocks)
for path in (f"{root}/services/deployments/19480.json", f"{root}/app/public/deployment.json"):
    json.dump(out, open(path, "w"), indent=2)
print(json.dumps(out, indent=2))
PY2

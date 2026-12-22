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
# Optional: RPC_URL (default https://rpc.testnet.qms.finance), VERIFIER (reuse a deployed,
#           stateless MLDSA44VerifierFast instead of deploying a new one)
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
[ -n "${VERIFIER:-}" ] && export VERIFIER

cd "$ROOT/contracts"
# QMS (Osaka) caps a transaction at 2^24 gas (EIP-7825). The largest deployment transaction
# uses about 9M. The 10% margin (instead of Forge's usual 30%) stays well inside the cap, but it can
# be too small for configuration calls whose estimate nets out storage refunds, so if Forge stops
# early the step below replays the remaining calls, in order, with a wider margin.
forge script script/Deploy.s.sol --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" --broadcast --slow \
  --gas-estimate-multiplier 110 || echo "forge stopped early: checking the deployment" >&2

python3 - "$ROOT" "$RPC" <<'PY2'
import json, os, subprocess, sys
root, rpc = sys.argv[1], sys.argv[2]
cast = lambda *a: subprocess.check_output(["cast", *a, "--rpc-url", rpc]).decode().strip()
run = json.load(open(f"{root}/contracts/broadcast/Deploy.s.sol/19480/run-latest.json"))
out = {"chainId": 19480, "network": "QMS Testnet", "explorerApi": "https://testnet.qmsscan.io/api"}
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
for name in ("MLDSA44Verifier", "HybridOracle", "VaultEngine", "RiskGovernor", "TestWETH", "TestWBTC",
             "TestUSDC", "SavingsQUSD", "StabilityPool", "Market"):
    if cast("code", out[name]) in ("", "0x"):
        sys.exit(f"{name} was not deployed: run the script again")
key = os.environ["DEPLOYER_KEY"]
# Finish what Forge did not: replay, in order, every configuration call that has no successful
# receipt. Forge's gas estimates can fall short on calls that get storage refunds, and the
# 2^24 per-transaction cap rules out a larger global margin, so each replayed call gets twice
# the node's estimate. The hand-over to the RiskGovernor comes last in the script, so it only
# happens once every earlier call has succeeded.
ok = {r["transactionHash"] for r in run.get("receipts", []) if int(r["status"], 16) == 1}
for t in run["transactions"]:
    if t["transactionType"] != "CALL" or t["hash"] in ok:
        continue
    to, data = t["transaction"]["to"], t["transaction"]["input"]
    gas = min(2 * int(cast("estimate", to, data, "--from", t["transaction"]["from"])), 16_000_000)
    res = subprocess.run(["cast", "send", to, data, "--private-key", key, "--gas-limit", str(gas),
                          "--rpc-url", rpc, "--json"], capture_output=True, text=True)
    if res.returncode != 0 or json.loads(res.stdout).get("status") not in ("0x1", 1):
        sys.exit(f"replaying {t.get('function')} failed: {res.stderr[-300:]}")
    print(f"replayed {t.get('function')}", file=sys.stderr)
gov = out["RiskGovernor"]
zero = "0x0000000000000000000000000000000000000000"
assert cast("call", gov, "bootstrapper()(address)") == zero, "bootstrap still open"
for name in ("VaultEngine", "HybridOracle"):
    assert cast("call", out[name], "governor()(address)").lower() == gov.lower(), f"{name} not handed over"
out["QUSD"] = cast("call", out["VaultEngine"], "qusd()(address)")
blocks = [int(r["blockNumber"], 16) for r in run.get("receipts", []) if r.get("blockNumber")]
if blocks:
    out["fromBlock"] = min(blocks)
for path in (f"{root}/services/deployments/19480.json", f"{root}/app/public/deployment.json"):
    json.dump(out, open(path, "w"), indent=2)
print(json.dumps(out, indent=2))
PY2

# Deploying to QMS Testnet

Chain id 19480 · RPC `https://rpc.testnet.qms.finance` · explorer `https://testnet.qmsscan.io`

## 0. Prerequisites

- Foundry (`forge`, `cast`) 1.5 or later; Node.js 22 or later; Python 3.
- Install the dependencies once:

```bash
(cd contracts && npm ci) && (cd tools/vectors && npm ci) && (cd services && npm ci) && (cd app && npm ci)
```

- Run the tests before deploying:

```bash
(cd contracts && forge test) && (cd services && npm test)
```

## 1. Keys

You need six roles. On a testnet one person may hold several of them; on anything real they
should be different people and machines.

| Role | ECDSA key | ML-DSA-44 seed | Needs QMS for gas |
|---|---|---|---|
| Deployer | ✓ | | ✓ (about 0.2 QMS at testnet prices) |
| Oracle signer | ✓ | ✓ | ✓ (it relays its own batches) |
| Council | ✓ | ✓ | only to relay its own actions |
| AI agent | ✓ | | ✓ |
| Guardian | address only | | |
| Treasury | address only | | |

Generate them:

```bash
cast wallet new          # once per ECDSA role
openssl rand -hex 32     # once per ML-DSA seed (oracle and council)
```

Fund the deployer, the oracle signer and the agent from the QMS testnet faucet. Keep the seeds
offline. The public keys are derived from them deterministically
(`node tools/vectors/sign.mjs pk 0x<seed>`).

## 2. Deploy the contracts

```bash
export DEPLOYER_KEY=0x...
export ORACLE_SIGNER=0x...      ORACLE_MLDSA_SEED=0x...
export COUNCIL=0x...            COUNCIL_MLDSA_SEED=0x...
export AGENT=0x...  GUARDIAN=0x...  TREASURY=0x...
```

```bash
scripts/deploy-qms.sh
```

The script checks the chain id and derives the ML-DSA public keys. It then runs
`contracts/script/Deploy.s.sol` with `--slow` (one transaction at a time) and writes the
addresses and the deployment block to:

- `services/deployments/19480.json` (read by the services);
- `app/public/deployment.json` (read by the web app).

What the deployment does, in order:

1. Deploys the verifier, oracle, governor, engine (which deploys qUSD) and `TestWETH`.
2. Registers the oracle signer. The contract expands the ML-DSA key on-chain and stores its hash
   (about 12M gas).
3. Configures the ETH/USD feed: 1 h maximum age, 10% freeze band, 5 min confirmation.
4. Adds tWETH: 150% minimum ratio, 130% liquidation ratio, 10% bonus, a 1M qUSD ceiling,
   100 qUSD minimum debt and a 2% APR stability fee.
5. Installs the policies and the emergency allowlist, closes the bootstrap, and hands the engine
   and the oracle to `RiskGovernor`. From here the deployer has no powers
   (`test_DeployerKeepsNoPower`).

QMS Testnet has a 36M block gas limit and caps each transaction at 2^24 = 16.78M gas
(EIP-7825). Deploying `RiskGovernor` uses about 15M, so the script runs Forge with a 10% gas
margin instead of the default 30%. That margin can be too small for the last hand-over calls,
because Forge subtracts their gas refunds from its estimate. If Forge stops there, the script
finishes the hand-over itself with the node's estimates and checks it.

The public RPC answers `eth_getLogs` for at most 100 blocks. The deployment file therefore names
the explorer's Blockscout API (`explorerApi`), and the services and the app read event history
from it (`services/src/logs.ts`).

## 3. Verify the source on QMS Scan (Blockscout)

Run this for each contract in `services/deployments/19480.json`:

```bash
cd contracts
forge verify-contract <address> src/oracle/HybridOracle.sol:HybridOracle \
  --chain-id 19480 --verifier blockscout \
  --verifier-url https://testnet.qmsscan.io/api/ --watch
```

For contracts with constructor arguments, add `--guess-constructor-args`, or pass them with
`--constructor-args $(cast abi-encode ...)`. `qUSD` is created by `VaultEngine`; verify it once
QMS Scan shows its address as a contract.

## 4. Run the services

All services read `RPC_URL` (defaults to QMS Testnet) and `DEPLOYMENT` (defaults to
`deployments/19480.json`). Run each one from `services/`.

**Oracle signer.** It publishes every 10 minutes, or sooner on a 0.5% move.

```bash
ORACLE_ECDSA_KEY=0x... ORACLE_MLDSA_SEED=0x... npm run oracle
```

To keep the price fresh without a server, use the `oracle` GitHub Actions workflow
(`.github/workflows/oracle.yml`). Every 10 minutes it runs the signer once (`ONCE=1`) and exits.
To turn it on, add two repository secrets under **Settings → Secrets and variables → Actions**:

| Secret | Value |
|---|---|
| `ORACLE_ECDSA_KEY` | the oracle signer's ECDSA private key |
| `ORACLE_MLDSA_SEED` | the oracle signer's ML-DSA-44 seed |

Until both exist, the workflow prints a notice and does nothing. Start a first run by hand from
the Actions tab (**oracle → Run workflow**). Each update costs about 4.7M gas, about 0.0005 QMS at
0.1 gwei, so one QMS covers about two weeks at this rate. GitHub can delay scheduled runs; the
contracts accept a price for 1 hour, so a few late runs are harmless.

On your own machine, the same one-shot mode works from cron:

```bash
*/10 * * * * cd /path/to/QMS-Network/services && ONCE=1 ORACLE_ECDSA_KEY=0x... ORACLE_MLDSA_SEED=0x... npx tsx src/oracle/main.ts >> oracle.log 2>&1
```

**Keeper.** It needs qUSD to repay the debt it liquidates.

```bash
KEEPER_KEY=0x... npm run keeper
```

**AI risk agent.** Do a dry run first: it writes the report and proposes nothing.

```bash
ant auth login   # or set ANTHROPIC_API_KEY
AGENT_KEY=0x... DRY_RUN=1 npm run agent
```

Then propose for real. Publish `reports/` at `REPORT_BASE_URI`, for example GitHub Pages or IPFS.

```bash
AGENT_KEY=0x... DRY_RUN=0 REPORT_BASE_URI=https://<host>/reports/ npm run agent
```

**Council.** These commands need the council's keys.

```bash
export COUNCIL_ECDSA_KEY=0x... COUNCIL_MLDSA_SEED=0x...
```

```bash
npm run council -- list
```

```bash
npm run council -- show 0       # checks the report against its on-chain hash
```

```bash
npm run council -- approve 0    # hybrid signature; starts the timelock
```

```bash
npm run council -- execute 0    # after the timelock; anyone may run this
```

To run the agent on a schedule, use cron, a systemd timer or a CI schedule, once a day for
example. Proposals respect the per-parameter cooldowns in any case.

## 5. The web app

```bash
cd app && npm run build
```

Serve `app/dist` from any static host, for example GitHub Pages. The page reads
`deployment.json` at runtime. Add `?net=local` to the URL to use the local devnet instead.

## Local devnet (no QMS needed)

```bash
scripts/devnet.sh
```

```bash
cd services && npx tsx scripts/seed-demo.ts
```

```bash
cd app && npm run dev     # then open http://localhost:5173/?net=local
```

`devnet.sh` starts anvil with chain id 19480 and 30M-gas blocks, deploys with public anvil
development keys, and writes `services/deployments/local.json`. `seed-demo.ts` publishes a
price, opens two vaults, runs the agent and has the council approve its proposal. Never use the
development keys anywhere else.

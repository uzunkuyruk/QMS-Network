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

1. Deploys the verifier (or reuses the one at `VERIFIER`, since it is stateless), oracle, governor,
   engine (which deploys qUSD), the test tokens tWETH, tWBTC and tUSDC, `SavingsQUSD`,
   `StabilityPool` and the qUSD/tWETH `ConstantProductPool`.
2. Registers the oracle signer. The contract expands the ML-DSA key on-chain and stores its hash
   (about 6.2M gas).
3. Configures the ETH/USD and BTC/USD feeds: 1 h maximum age, 10% freeze band, 5 min confirmation.
4. Adds tWETH and tWBTC: 150% minimum ratio, 130% liquidation ratio, 10% bonus, 0.5% redemption
   fee, a 1M qUSD ceiling, 100 qUSD minimum debt and a 2% APR stability fee. Connects savings at
   1% APR and the PSM with tUSDC, a 100,000 qUSD ceiling and a 0.1% fee.
5. Installs the policies for all ten parameters and the emergency allowlist (pause minting,
   global shutdown, resolve a frozen feed), closes the bootstrap, and hands the engine
   and the oracle to `RiskGovernor`. From here the deployer has no powers
   (`test_DeployerKeepsNoPower`).

QMS Testnet has a 36M block gas limit and caps each transaction at 2^24 = 16.78M gas
(EIP-7825). The largest deployment, `RiskGovernor`, uses about 9M. The script runs Forge
with a 10% gas margin instead of the default 30%. That margin can be too small for the last hand-over calls,
because Forge subtracts their gas refunds from its estimate. The script therefore replays, in
order, every call that has no successful receipt, with twice the node's estimate (at most 16M).
Only then does it finish the hand-over. It checks that every contract has code, that the
bootstrap is closed and that both governors are `RiskGovernor`.

**A QMS gas quirk.** For a call that ends with a refunded storage write (OpenZeppelin's
`ReentrancyGuard` resets its flag), the node's estimate is exact. EIP-2200's reentrancy sentry
then fails a transaction sent with exactly that much gas (`ReentrancySentryOOG`). The services
and the app add a margin: `estimate × 1.3 + 25,000` (`withHeadroom` in `services/src/chain.ts`).

The public RPC answers `eth_getLogs` for at most 100 blocks. The deployment file therefore names
the explorer's Blockscout API (`explorerApi`), and the services and the app read event history
from it (`services/src/logs.ts`).

## 3. Verify the source on QMS Scan (Blockscout)

With network access to `binaries.soliditylang.org`, Forge can verify each contract:

```bash
cd contracts
forge verify-contract <address> src/oracle/HybridOracle.sol:HybridOracle \
  --chain-id 19480 --verifier blockscout \
  --verifier-url https://testnet.qmsscan.io/api/ --watch --guess-constructor-args
```

Without it, send the compiler's standard JSON input to Blockscout's API. This is how the testnet
deployment was verified:

```bash
cd contracts && forge build --build-info --skip test --skip script
```

```bash
jq '.input' out/build-info/<the file that contains src/core/VaultEngine.sol>.json > std-input.json
```

```bash
curl -X POST https://testnet.qmsscan.io/api/v2/smart-contracts/<address>/verification/via/standard-input \
  --form-string compiler_version=v0.8.30+commit.73712a01 --form-string contract_name=HybridOracle \
  --form-string autodetect_constructor_args=true --form-string license_type=mit \
  -F "files[0]=@std-input.json;type=application/json"
```

`qUSD` is created by `VaultEngine`, so verify it once QMS Scan shows its address as a contract.

## 4. Run the services

All services read `RPC_URL` (defaults to QMS Testnet) and `DEPLOYMENT` (defaults to
`deployments/19480.json`). Run each one from `services/`.

**Oracle signer.** It publishes every 10 minutes, or sooner on a 0.5% move.

```bash
ORACLE_ECDSA_KEY=0x... ORACLE_MLDSA_SEED=0x... npm run oracle
```

To keep the price fresh without a server, use the `oracle` GitHub Actions workflow
(`.github/workflows/oracle.yml`). Each run keeps the signer polling for about 5.5 hours, then
starts the next run itself. Its 10-minute cron only restarts the chain if it breaks. GitHub's
cron is best-effort and may not fire for hours, so the workflow does not depend on it. To turn it
on, add two repository secrets under **Settings → Secrets and variables → Actions**:

| Secret | Value |
|---|---|
| `ORACLE_ECDSA_KEY` | the oracle signer's ECDSA private key |
| `ORACLE_MLDSA_SEED` | the oracle signer's ML-DSA-44 seed |

Until both exist, the workflow prints a notice and does nothing. Start the first run by hand from
the Actions tab (**oracle → Run workflow**). A batch with both feeds costs about 1.7M gas, about
0.0002 QMS at 0.1 gwei. At one batch every 10 minutes, one QMS lasts more than a month.

On your own machine, the same one-shot mode works from cron:

```bash
*/10 * * * * cd /path/to/QMS-Network/services && ONCE=1 ORACLE_ECDSA_KEY=0x... ORACLE_MLDSA_SEED=0x... npx tsx src/oracle/main.ts >> oracle.log 2>&1
```

**Keeper.** It liquidates with its own qUSD when it has enough, and otherwise through the
stability pool. It also arbitrages the qUSD/tWETH market back to $1 when the price leaves a 0.3%
band (`PEG_BAND_BPS`): below $1 it buys qUSD with tWETH and redeems it against the riskiest
healthy vault (`PEG_REDEEM=0` keeps the qUSD instead), above $1 it mints qUSD through the PSM
with tUSDC and sells it. Each trade is at most `PEG_MAX_USD` (5,000) and sized with the pool's own
formula; on testnet the keeper tops up tWETH and tUSDC from their faucets. After a global
shutdown it fixes the final prices, settles every vault and opens cash-out.

```bash
KEEPER_KEY=0x... npm run keeper
KEEPER_KEY=0x... ONCE=1 npm run keeper   # one pass, then exit
```

On testnet the keeper and the risk agent run from `.github/workflows/keeper.yml`, which restarts
itself like the oracle workflow. Each run starts the agent once (it proposes only when a change
passes the on-chain policy and no proposal for that parameter is already open, and commits the
report of a new proposal under `services/reports`), then runs the keeper for about 5.3 hours.
It needs the repository secrets `KEEPER_KEY` and, for the agent, `AGENT_KEY`; with
`ANTHROPIC_API_KEY` Claude also reviews each report.

**AI risk agent.** Do a dry run first: it writes the report and proposes nothing.

```bash
ant auth login   # or set ANTHROPIC_API_KEY
AGENT_KEY=0x... DRY_RUN=1 npm run agent
```

Then propose for real. Publish `reports/` at `REPORT_BASE_URI`, for example GitHub Pages, IPFS
or the repository itself. The council CLI fetches a `github.com/.../blob/...` link from
`raw.githubusercontent.com`, so the hash check sees the committed bytes.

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

```bash
npm run council -- pause 0x<collateral>   # emergency: stop new borrowing against one collateral
```

```bash
npm run council -- shutdown --confirm     # emergency: global shutdown, cannot be undone
```

To run the agent on a schedule, use cron, a systemd timer or a CI schedule, once a day for
example. Proposals respect the per-parameter cooldowns in any case.

**Seeding a fresh testnet deployment.** `scripts/seed-testnet.ts` puts every part to use, so the
app and QMS Scan show a live system. It opens ETH and BTC vaults, adds market liquidity, deposits
into savings and the stability pool, makes a PSM swap, and redeems against another vault. Both
keys need a little QMS, and the prices must be live.

```bash
USER_KEY=0x... OTHER_KEY=0x... npx tsx scripts/seed-testnet.ts
```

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

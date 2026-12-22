<p align="center"><img src="app/public/brand/qusd-lockup.svg" width="420" alt="qUSD" /></p>

# qUSD: a post-quantum secured stablecoin on QMS

[![ci](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml/badge.svg)](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml)
**[Live app](https://qms-network-eight.vercel.app/)** · [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Run it](docs/DEPLOY.md)

qUSD is an over-collateralized USD stablecoin for the [QMS Network](https://qms.finance). Its
trust-critical paths use the same hybrid cryptography QMS uses for finality: **ECDSA and
ML-DSA-44 (FIPS 204), both required, verified on-chain in Solidity.** Its risk parameters are
managed by **an AI agent that proposes, a human council that approves, and contract-enforced
bounds**. Five mechanisms hold it at $1: **redemptions** (a hard floor), a **peg stability module**
(a 1:1 swap band against a stable asset), a **savings rate** paid only from fees, a **stability pool**
that backs liquidations, and a **global shutdown** that settles every qUSD pro rata.

![The qUSD app on QMS Testnet: a live hybrid-signed price re-verified in the browser, and the peg and collateral stats](docs/screenshot-testnet.png)

## Live on QMS Testnet

**App: https://qms-network-eight.vercel.app/** (mirror: https://uzunkuyruk.github.io/QMS-Network/)

Deployed on QMS Testnet (chain id 19480) from block 185761. Every contract's source is verified on
QMS Scan. The first hybrid-signed batch, ETH/USD and BTC/USD in one transaction, is
[`0xf48e7ce1…65545`](https://testnet.qmsscan.io/tx/0xf48e7ce13fa96adc55ed0b0a87d423d00462c07af54a5781b330c07d7cf65545) (4.72M gas). The web app re-verifies both
signatures of the latest round, and its finality, in the visitor's browser. When no fresh price
arrives, it shows the last signed price as stale and which actions the contracts still allow.

The testnet deployment is in real use. There are ETH and BTC vaults, a qUSD/tWETH market, savings,
the stability pool, a PSM swap, and a redemption against another user's vault. The AI agent's first proposal (minimum ratio 150% → 160%,
[report](services/reports/0x2cabe3c3edb210654350f8ea099e8096fdf8f1b2c32c7d765ecb2a06e54f460f.json)) went on-chain in
[`0x0580d572…6beb1`](https://testnet.qmsscan.io/tx/0x0580d5729587c2fc86f53dc1408e9938e1029cc775bf4cb0eb44af11f1e6beb1). The council approved it with a hybrid signature in
[`0xc532109b…e6d09`](https://testnet.qmsscan.io/tx/0xc532109b8923fac2fb6fc12d641fb4c8d0e57182e45aeed9aebb44a4b7de6d09), and after the 1-hour timelock it was executed in
[`0x9fa8252e…f1009`](https://testnet.qmsscan.io/tx/0x9fa8252e7c419364fbc43a1483baf3c42405e17d24af95534ff70e95c6ff1009). The minimum ratio is now 160%.

| Contract | Address |
|---|---|
| qUSD | [`0x6c65D46b8D990f0B643FE30Bd9d20aF256dFcE65`](https://testnet.qmsscan.io/address/0x6c65D46b8D990f0B643FE30Bd9d20aF256dFcE65) |
| VaultEngine | [`0x86d45858c46df6708d861dd01937475e0ce2f99f`](https://testnet.qmsscan.io/address/0x86d45858c46df6708d861dd01937475e0ce2f99f) |
| HybridOracle | [`0xf7df65dc016dbac5da0839389033fdf582225f34`](https://testnet.qmsscan.io/address/0xf7df65dc016dbac5da0839389033fdf582225f34) |
| RiskGovernor | [`0x3e72bd6def7e1ad7e29cd0034eb201c45b2bdbaf`](https://testnet.qmsscan.io/address/0x3e72bd6def7e1ad7e29cd0034eb201c45b2bdbaf) |
| MLDSA44Verifier | [`0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4`](https://testnet.qmsscan.io/address/0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4) |
| SavingsQUSD (sqUSD) | [`0xfdd97a2ee0ac4470d3ef71fc8e94d8beab243136`](https://testnet.qmsscan.io/address/0xfdd97a2ee0ac4470d3ef71fc8e94d8beab243136) |
| StabilityPool | [`0x95abbd59674ff5712cbb1f4711d5026b220c8f7d`](https://testnet.qmsscan.io/address/0x95abbd59674ff5712cbb1f4711d5026b220c8f7d) |
| Market (qUSD/tWETH pool) | [`0xc3a1c747dd2f088f7519de5890579fa58c362156`](https://testnet.qmsscan.io/address/0xc3a1c747dd2f088f7519de5890579fa58c362156) |
| TestWETH (tWETH) | [`0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929`](https://testnet.qmsscan.io/address/0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929) |
| TestWBTC (tWBTC) | [`0x84110177476e659e9fe56f2fe28a9ebb647c62f0`](https://testnet.qmsscan.io/address/0x84110177476e659e9fe56f2fe28a9ebb647c62f0) |
| TestUSDC (tUSDC) | [`0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff`](https://testnet.qmsscan.io/address/0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff) |

## Why

QMS protects block production and finality against quantum attackers. The stablecoin and oracle
layers above them still run on classical signatures. A price oracle or a governance key is where
a "harvest now, forge later" attacker would aim: forge one price update or one admin approval
and the collateral is gone. qUSD closes that gap for the stablecoin case:

| Layer | Typical stablecoin | qUSD |
|---|---|---|
| Price reports | one ECDSA signature, or an AMM TWAP | threshold of **ECDSA + ML-DSA-44** signatures, both checked on-chain |
| Governance | multisig or EOA (ECDSA) | council approves with **ECDSA + ML-DSA-44**, then a timelock |
| Risk management | manual, or an off-chain bot with keys | AI agent **can only propose**, inside on-chain policy bounds, with its report hash on-chain |
| Bad oracle batch | moves prices immediately | moves beyond a band **freeze** the feed until a second batch confirms |
| Shutdown | admin key or multisig | **hybrid-signed** council call, then permissionless settlement and pro-rata cash-out |

A hybrid signature stays secure as long as **either** scheme is unbroken: ECDSA covers an
undiscovered flaw in the young lattice scheme today, and ML-DSA covers a quantum computer tomorrow.
No system is unbreakable; this one avoids depending on a single assumption.

## Holding the peg

| Mechanism | What it does | Where |
|---|---|---|
| Redemption (floor) | Anyone burns qUSD for $1 of collateral from a vault that is still above the liquidation ratio. The 0.5% fee stays with the vault owner. A redemption can never lower the redeemed vault's ratio | `VaultEngine.redeem` |
| Peg stability module (band) | Swaps test USDC and qUSD 1:1 for a 0.1% fee, up to a governed ceiling. Arbitrage keeps the market price inside the fee band | `VaultEngine.psmSell`, `psmBuy` |
| Savings rate (demand) | sqUSD, an ERC-4626 vault, earns a governed rate. Payouts come only from fee surplus already collected, so savings can never create bad debt | `SavingsQUSD`, `VaultEngine.paySavings` |
| Stability pool (backstop) | Pooled qUSD repays unsafe vaults. Anyone can trigger it, and depositors share the seized collateral and the bonus | `StabilityPool` |
| Global shutdown (last resort) | A hybrid-signed council call freezes prices. Anyone can then settle each vault, and every qUSD is cashed out for its share of the collateral and the PSM reserve | `VaultEngine.shutdown`, `settleVault`, `cash` |

All four governed values (redemption fee, savings rate, PSM ceiling, PSM fee) move only through the
same AI-proposes, council-approves, timelock path as the other risk parameters, within hard bounds.

## What is in this repository

```
contracts/   Solidity (Foundry): ML-DSA-44 verifier, oracle, vault engine, governor
services/    TypeScript: oracle signer, keeper, AI risk agent, council CLI
app/         Web app (Vite + viem): vaults, live in-browser signature verification
tools/       Code generators (Keccak-f, NTT constants) and test vector generator
scripts/     devnet.sh: a local chain that mimics QMS Testnet, with everything deployed
docs/        Architecture, security model, deployment, Builder Program application
```

### Contracts

| Contract | Role |
|---|---|
| `MLDSA44Verifier` | Stateless FIPS 204 verifier, usable by any QMS contract. `expandKey` precomputes the key-only work once (12M gas), so each later verification costs **4.4M gas** instead of 15.5M |
| `HybridOracle` | Threshold hybrid-signed price batches; round and freshness checks; two-phase confirmation of large moves; reads fail closed |
| `VaultEngine` | Collateralized debt positions minting qUSD against several collaterals: 150% to borrow by default (160% on testnet since the first governance change), liquidation below 130% with a 10% bonus, stability fee, bad-debt accounting. Also redemptions, the PSM, the savings payout and global shutdown |
| `QUSD` | ERC-20 + permit. Only the engine can mint or burn. No admin, no upgrades, no blocklist |
| `RiskGovernor` | Agent proposals within on-chain policy (bounds, step size, cooldown), council approval by hybrid signature, 1h/24h/48h timelocks, emergency allowlist |
| `SavingsQUSD` | sqUSD: ERC-4626 savings vault, paid from the engine's fee surplus |
| `StabilityPool` | Pooled qUSD for liquidations; pays out in kind, pro rata |
| `ConstantProductPool` | Minimal x·y=k pool with a 0.3% fee, the qUSD/tWETH market |
| `TestWETH`, `TestToken` | Testnet-only tWETH, tWBTC and tUSDC with daily faucets; tWETH and tWBTC are priced by the real ETH/USD and BTC/USD feeds |

We know of no other FIPS 204 ML-DSA verifier written in Solidity for a post-quantum chain. It is
checked against `@noble/post-quantum` vectors: valid signatures, tampered
`z` and `c`, wrong messages, wrong keys and malformed hints, plus random bit-flip fuzzing.

### Services

- **Oracle signer** (`services/src/oracle`): ETH/USD and BTC/USD from Coinbase, Kraken, Bitstamp and Gemini; median
  after dropping outliers; publishes nothing unless 3 sources agree within 1%. Signs each batch with
  ECDSA and ML-DSA-44. On testnet it runs from a GitHub Actions workflow that keeps itself alive.
- **Keeper** (`services/src/keeper`): finds vaults below the liquidation ratio on every collateral and
  liquidates them, with its own qUSD or through the stability pool. It also holds the market pool
  at $1 by arbitrage: below $1 it buys qUSD and redeems it against the riskiest healthy vault, above
  $1 it mints through the PSM and sells. After a shutdown it fixes the final prices, settles every
  vault and opens cash-out. On testnet it runs from a self-restarting GitHub Actions workflow
  (`keeper.yml`), which also runs the risk agent once per run.
- **AI risk agent** (`services/src/agent`): a deterministic risk model (EWMA volatility, 99% VaR and
  expected shortfall, crash scenarios, bad-debt simulation) computes the numbers. Claude
  (`claude-opus-5-5`) reviews the report for the council with structured output and flags
  concerns, but cannot change a number. The report's keccak256 hash goes on-chain with the proposal.
- **Council CLI** (`services/src/council`): shows a proposal with its report, **checks the report
  against the on-chain hash**, and approves or vetoes with a hybrid signature. It can also pause minting or trigger the global
  shutdown, both through the emergency allowlist.

## Quick start (local devnet)

Prerequisites: [Foundry](https://getfoundry.sh), Node.js 22+.

```bash
(cd contracts && npm install && forge build)
(cd tools/vectors && npm install)
(cd services && npm install)
scripts/devnet.sh
```

`scripts/devnet.sh` starts anvil with chain id 19480 and 30M-gas blocks, deploys the whole system
with public anvil development keys, and writes `services/deployments/local.json`.

```bash
cd services
npx tsx scripts/seed-demo.ts        # a price, two vaults, an AI proposal the council approved
npm test                            # unit tests + the full lifecycle on the devnet
cd ../app && npm install
npm run dev                         # open http://localhost:5173/?net=local
```

### Tests

```bash
cd contracts && forge test          # 113 tests: unit, fuzz, invariant, end-to-end
cd services && npm test             # 14 tests, including the whole stack on the devnet
```

The Solidity tests sign with real ML-DSA-44 keys through `vm.ffi` (Node and `@noble/post-quantum`).
Two invariant suites run thousands of random action sequences and check after every step that:

- `sum(vault debt) + PSM debt + bad debt == qUSD supply + fee surplus`, with rounding only in the protocol's favour;
- a redemption never leaves the redeemed vault with a lower ratio, and the PSM always holds the stable asset behind its qUSD;
- savings payouts never create bad debt;
- the engine holds exactly the collateral it accounts for, and no vault holds dust debt;
- no borrow or withdrawal leaves a vault below the minimum ratio, and only unsafe vaults are liquidated;
- while the price feed is down, nothing that adds risk succeeds;
- the oracle never accepts a jump outside its band without a later confirmation, and `getPrice`
  returns the stored fresh price or reverts.

Planted bugs in the oracle band, the withdrawal check, the redemption fee and the savings payout
are each caught by these suites. Slither runs
in CI; the triage of its findings is in [SECURITY.md](docs/SECURITY.md#static-analysis).

## Gas (measured)

| Operation | Gas |
|---|---|
| ML-DSA-44 verify from a raw public key | 15.5M |
| ML-DSA-44 verify from an expanded key | 4.36M |
| Key expansion (once per signer, at registration) | 12.0M |
| `HybridOracle.submit`, 1 signer, 1 feed (incl. calldata) | ~4.7M |
| Council approval (hybrid signature) | ~4.7M |
| Redemption | ~122K |
| Largest deployment transaction | 15.0M |

Each transaction fits QMS Testnet's per-transaction cap of 16.78M gas (EIP-7825, Osaka) and its
36M-gas blocks. QMS fees are paid in QMS at about 0.1 gwei, so a hybrid-signed price update costs
about 0.0005 QMS. That makes post-quantum verification on-chain affordable here in a way it is not
on Ethereum mainnet.

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Security model and known limitations](docs/SECURITY.md)
- [Deploying to QMS Testnet](docs/DEPLOY.md)
- [Builder Program application (draft)](docs/APPLICATION.md)

## Status

Testnet software, **not audited**. Do not use it with real value. See [SECURITY.md](docs/SECURITY.md).

License: MIT.

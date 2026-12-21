# qUSD: a post-quantum secured stablecoin on QMS

[![ci](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml/badge.svg)](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml)
**[Live app](https://uzunkuyruk.github.io/QMS-Network/)** · [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Run it](docs/DEPLOY.md)

qUSD is an over-collateralized USD stablecoin for the [QMS Network](https://qms.finance). Its
trust-critical paths use the same hybrid cryptography QMS uses for finality: **ECDSA and
ML-DSA-44 (FIPS 204), both required, verified on-chain in Solidity.** Its risk parameters are
managed by **an AI agent that proposes, a human council that approves, and contract-enforced
bounds**.

![The qUSD app on QMS Testnet: a live hybrid-signed price, re-verified in the browser](docs/screenshot-testnet.png)

## Live on QMS Testnet

**App: https://uzunkuyruk.github.io/QMS-Network/**

Deployed on QMS Testnet (chain id 19480) from block 178374. The sources are verified on QMS Scan.
The first hybrid-signed ETH/USD price was published in
[`0x9cccd583…6317c`](https://testnet.qmsscan.io/tx/0x9cccd583fd5f403523d6ae9535b1d55e0ec3370b55c4eada3782c0da5f56317c)
(4.71M gas). The web app re-verifies both signatures of the latest round, and its finality, in
the visitor's browser. When no fresh price arrives, it shows the last signed price as stale and
which actions the contracts still allow.

| Contract | Address |
|---|---|
| qUSD | [`0xE9FDECfeEAB052DC343F64Dbb6327094c7ac6Bb2`](https://testnet.qmsscan.io/address/0xE9FDECfeEAB052DC343F64Dbb6327094c7ac6Bb2) |
| VaultEngine | [`0x7e42a66fAB750b1AdB6649A2bD35A6d249E80FeA`](https://testnet.qmsscan.io/address/0x7e42a66fAB750b1AdB6649A2bD35A6d249E80FeA) |
| HybridOracle | [`0x39a222DbfF76fd2BA172Ac17eeB48F1ccFADd261`](https://testnet.qmsscan.io/address/0x39a222DbfF76fd2BA172Ac17eeB48F1ccFADd261) |
| RiskGovernor | [`0x9B7CDE9c4Ac931910e1ED54428EDed06c24B07A1`](https://testnet.qmsscan.io/address/0x9B7CDE9c4Ac931910e1ED54428EDed06c24B07A1) |
| MLDSA44Verifier | [`0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4`](https://testnet.qmsscan.io/address/0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4) |
| TestWETH (tWETH) | [`0xc78D342491116150B6007dd0F852607540Fb9F5C`](https://testnet.qmsscan.io/address/0xc78D342491116150B6007dd0F852607540Fb9F5C) |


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

A hybrid signature stays secure as long as **either** scheme is unbroken: ECDSA covers an
undiscovered flaw in the young lattice scheme today, and ML-DSA covers a quantum computer tomorrow.
No system is unbreakable; this one avoids depending on a single assumption.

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
| `VaultEngine` | Collateralized debt positions minting qUSD: 150% to borrow, liquidation below 130% with a 10% bonus, stability fee, bad-debt accounting |
| `QUSD` | ERC-20 + permit. Only the engine can mint or burn. No admin, no upgrades, no blocklist |
| `RiskGovernor` | Agent proposals within on-chain policy (bounds, step size, cooldown), council approval by hybrid signature, 1h/24h/48h timelocks, emergency allowlist |
| `TestWETH` | Testnet-only collateral token with a daily faucet, priced by the real ETH/USD feed |

We know of no other FIPS 204 ML-DSA verifier written in Solidity for a post-quantum chain. It is
checked against `@noble/post-quantum` vectors: valid signatures, tampered
`z` and `c`, wrong messages, wrong keys and malformed hints, plus random bit-flip fuzzing.

### Services

- **Oracle signer** (`services/src/oracle`): ETH/USD from Coinbase, Kraken, Bitstamp and Gemini; median
  after dropping outliers; publishes nothing unless 3 sources agree within 1%. Signs each batch with
  ECDSA and ML-DSA-44.
- **Keeper** (`services/src/keeper`): finds vaults below the liquidation ratio and liquidates them.
- **AI risk agent** (`services/src/agent`): a deterministic risk model (EWMA volatility, 99% VaR and
  expected shortfall, crash scenarios, bad-debt simulation) computes the numbers. Claude
  (`claude-opus-5-5`) reviews the report for the council with structured output and flags
  concerns, but cannot change a number. The report's keccak256 hash goes on-chain with the proposal.
- **Council CLI** (`services/src/council`): shows a proposal with its report, **checks the report
  against the on-chain hash**, and approves or vetoes with a hybrid signature.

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
cd contracts && forge test          # 85 tests: unit, fuzz, invariant, end-to-end
cd services && npm test             # 14 tests, including the whole stack on the devnet
```

The Solidity tests sign with real ML-DSA-44 keys through `vm.ffi` (Node and `@noble/post-quantum`).
Two invariant suites run thousands of random action sequences and check after every step that:

- `sum(vault debt) + bad debt == qUSD supply + fee surplus`, with rounding only in the protocol's favour;
- the engine holds exactly the collateral it accounts for, and no vault holds dust debt;
- no borrow or withdrawal leaves a vault below the minimum ratio, and only unsafe vaults are liquidated;
- while the price feed is down, nothing that adds risk succeeds;
- the oracle never accepts a jump outside its band without a later confirmation, and `getPrice`
  returns the stored fresh price or reverts.

Planted bugs in the oracle band and the withdrawal check are caught by these suites. Slither runs
in CI; the triage of its findings is in [SECURITY.md](docs/SECURITY.md#static-analysis).

## Gas (measured)

| Operation | Gas |
|---|---|
| ML-DSA-44 verify from a raw public key | 15.5M |
| ML-DSA-44 verify from an expanded key | 4.36M |
| Key expansion (once per signer, at registration) | 12.0M |
| `HybridOracle.submit`, 1 signer, 1 feed (incl. calldata) | ~4.7M |
| Council approval (hybrid signature) | ~4.7M |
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

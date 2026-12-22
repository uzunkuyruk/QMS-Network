<p align="center"><img src="app/public/brand/qusd-lockup.svg" width="420" alt="qUSD" /></p>

# qUSD

[![ci](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml/badge.svg)](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml)

qUSD is an over-collateralized USD stablecoin on [QMS Testnet](https://qms.finance). Every price
update and every governance approval needs two signatures, **ECDSA and ML-DSA-44** (FIPS 204, the
post-quantum standard), and the contracts verify both on-chain.

**[Open the app](https://qms-network-eight.vercel.app/)** · [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Deployment](docs/DEPLOY.md)

![The qUSD app on QMS Testnet](docs/screenshot-testnet.png)

## How it works

1. **Deposit.** Lock test ETH or BTC in a vault.
2. **Borrow.** Mint qUSD against it. A vault must hold at least 160% collateral to borrow, and can
   be liquidated below 130%.
3. **Use it.** Save it, swap it, or repay the debt and take the collateral back.

**Prices** come from Coinbase, Kraken, Bitstamp and Gemini. An update is published only when at
least three of them agree within 1%. If no fresh price arrives, borrowing and liquidations stop,
and repaying still works.

**Risk parameters** change in three steps. A risk agent proposes a change, a council approves it
with a hybrid signature, and a timelock passes before it takes effect. The contracts limit how far
and how often each parameter can move.

**The peg** is held by five mechanisms:

| Mechanism | What it does |
|---|---|
| Redemption | Burn qUSD for $1 of collateral, minus a 0.5% fee |
| Peg stability module | Swap test USDC and qUSD 1:1 for a 0.1% fee, up to a ceiling |
| Savings | Deposit qUSD to earn a rate paid only from collected fees |
| Stability pool | Pooled qUSD repays unsafe vaults and shares the seized collateral |
| Global shutdown | Settles every vault and lets holders cash out pro rata |

## Try it

Open the [app](https://qms-network-eight.vercel.app/) with a browser wallet and follow the four
steps on the page. Everything uses free test tokens.

## Contracts

QMS Testnet, chain ID 19480. All sources are verified on QMS Scan.

| Contract | Address |
|---|---|
| qUSD | [`0x6c65D46b8D990f0B643FE30Bd9d20aF256dFcE65`](https://testnet.qmsscan.io/address/0x6c65D46b8D990f0B643FE30Bd9d20aF256dFcE65) |
| VaultEngine | [`0x86d45858c46df6708d861dd01937475e0ce2f99f`](https://testnet.qmsscan.io/address/0x86d45858c46df6708d861dd01937475e0ce2f99f) |
| HybridOracle | [`0xf7df65dc016dbac5da0839389033fdf582225f34`](https://testnet.qmsscan.io/address/0xf7df65dc016dbac5da0839389033fdf582225f34) |
| RiskGovernor | [`0x3e72bd6def7e1ad7e29cd0034eb201c45b2bdbaf`](https://testnet.qmsscan.io/address/0x3e72bd6def7e1ad7e29cd0034eb201c45b2bdbaf) |
| MLDSA44Verifier | [`0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4`](https://testnet.qmsscan.io/address/0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4) |
| SavingsQUSD (sqUSD) | [`0xfdd97a2ee0ac4470d3ef71fc8e94d8beab243136`](https://testnet.qmsscan.io/address/0xfdd97a2ee0ac4470d3ef71fc8e94d8beab243136) |
| StabilityPool | [`0x95abbd59674ff5712cbb1f4711d5026b220c8f7d`](https://testnet.qmsscan.io/address/0x95abbd59674ff5712cbb1f4711d5026b220c8f7d) |
| Market (qUSD/tWETH) | [`0xc3a1c747dd2f088f7519de5890579fa58c362156`](https://testnet.qmsscan.io/address/0xc3a1c747dd2f088f7519de5890579fa58c362156) |
| TestWETH (tWETH) | [`0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929`](https://testnet.qmsscan.io/address/0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929) |
| TestWBTC (tWBTC) | [`0x84110177476e659e9fe56f2fe28a9ebb647c62f0`](https://testnet.qmsscan.io/address/0x84110177476e659e9fe56f2fe28a9ebb647c62f0) |
| TestUSDC (tUSDC) | [`0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff`](https://testnet.qmsscan.io/address/0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff) |

Example transactions:

- [Hybrid-signed price update](https://testnet.qmsscan.io/tx/0xf48e7ce13fa96adc55ed0b0a87d423d00462c07af54a5781b330c07d7cf65545)
- First parameter change, minimum ratio 150% to 160%:
  [proposed](https://testnet.qmsscan.io/tx/0x0580d5729587c2fc86f53dc1408e9938e1029cc775bf4cb0eb44af11f1e6beb1),
  [approved](https://testnet.qmsscan.io/tx/0xc532109b8923fac2fb6fc12d641fb4c8d0e57182e45aeed9aebb44a4b7de6d09),
  [executed](https://testnet.qmsscan.io/tx/0x9fa8252e7c419364fbc43a1483baf3c42405e17d24af95534ff70e95c6ff1009)

## Repository

```
contracts/   Solidity contracts and tests (Foundry)
services/    Oracle signer, keeper, risk agent and council CLI (TypeScript)
app/         Web app (Vite, viem)
tools/       Code and test vector generators
scripts/     Local devnet
docs/        Architecture, security, deployment
```

## Run it locally

You need [Foundry](https://getfoundry.sh) and Node.js 22 or later.

```bash
(cd contracts && npm install && forge build)
(cd tools/vectors && npm install)
(cd services && npm install)
scripts/devnet.sh                   # local chain with everything deployed
```

Then:

```bash
cd services
npx tsx scripts/seed-demo.ts        # sample price, vaults and proposal
cd ../app && npm install
npm run dev                         # http://localhost:5173/?net=local
```

Run the tests:

```bash
(cd contracts && forge test)        # 115 tests: unit, fuzz, invariant, end-to-end
(cd services && npm test)           # 14 tests
```

The ML-DSA-44 verifier is also checked against the published test vectors: 135 from NIST (ACVP,
FIPS 204) and 180 from Wycheproof. All pass. This is our own test run, not a NIST certification.

## Gas

| Operation | Gas |
|---|---|
| ML-DSA-44 verification (expanded key) | 4.36M |
| Price update, 1 signer | ~4.7M |
| Council approval | ~4.7M |
| Redemption | ~122K |

## Status

Testnet software, not audited. Do not use it with real value. The oracle currently has one signer
and the council one key, both run by the project's only developer. [SECURITY.md](docs/SECURITY.md) lists the threat
model and known limitations.

License: MIT

<p align="center"><img src="app/public/brand/qusd-lockup.svg" width="420" alt="qUSD" /></p>

# qUSD

[![ci](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml/badge.svg)](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/ci.yml)

qUSD is an over-collateralized USD stablecoin on [QMS Testnet](https://qms.finance). Every price
update and every governance approval needs two signatures, **ECDSA and ML-DSA-44** (FIPS 204, the
post-quantum standard), and the contracts verify both on-chain.

**[Open the app](https://qms-network-eight.vercel.app/)** · [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Deployment](docs/DEPLOY.md)

**[Check it yourself](docs/CHECK.md)**: try to cheat the live oracle, in a few minutes and without a wallet ·
**[Build with qUSD](docs/INTEGRATE.md)**: use the token, the prices or the ML-DSA-44 verifier in your contracts

![The qUSD app on QMS Testnet](docs/screenshot-testnet.png)

## How it works

1. **Deposit.** Lock test ETH or BTC in a vault.
2. **Borrow.** Mint qUSD against it. To borrow, a vault must hold at least 160% collateral in ETH or
   150% in BTC. It can be liquidated below 130%.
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
| qUSD | [`0x7A40428a3c8332275900C3Bcbc3FCD80981AC9ba`](https://testnet.qmsscan.io/address/0x7A40428a3c8332275900C3Bcbc3FCD80981AC9ba) |
| VaultEngine | [`0xb8d544cf5a6b8a17f105050b6c49498bbe86490d`](https://testnet.qmsscan.io/address/0xb8d544cf5a6b8a17f105050b6c49498bbe86490d) |
| HybridOracle | [`0x6daa700c2857f61fdeaef6f46da21641214005cd`](https://testnet.qmsscan.io/address/0x6daa700c2857f61fdeaef6f46da21641214005cd) |
| RiskGovernor | [`0xa321706d2441653536767f506a24cbb59d4cb16a`](https://testnet.qmsscan.io/address/0xa321706d2441653536767f506a24cbb59d4cb16a) |
| MLDSA44VerifierFast | [`0x91a5da23cf822d220a9e87c9d079e3854d3e901a`](https://testnet.qmsscan.io/address/0x91a5da23cf822d220a9e87c9d079e3854d3e901a) |
| SavingsQUSD (sqUSD) | [`0xb36e8239b9851f8c46964d11c03020647f7e53c8`](https://testnet.qmsscan.io/address/0xb36e8239b9851f8c46964d11c03020647f7e53c8) |
| StabilityPool | [`0x25a2518a69e06b5f814ef9c9c5cce35558e091ce`](https://testnet.qmsscan.io/address/0x25a2518a69e06b5f814ef9c9c5cce35558e091ce) |
| Market (qUSD/tWETH) | [`0x77a9cec0d19b577b777f2483a59f580c72147e5d`](https://testnet.qmsscan.io/address/0x77a9cec0d19b577b777f2483a59f580c72147e5d) |
| TestWETH (tWETH) | [`0xb6754d17fcb9c2b728f9bb203f0c5430318272b4`](https://testnet.qmsscan.io/address/0xb6754d17fcb9c2b728f9bb203f0c5430318272b4) |
| TestWBTC (tWBTC) | [`0xee2f88f30e20f581be53bb61370b48af42eccd54`](https://testnet.qmsscan.io/address/0xee2f88f30e20f581be53bb61370b48af42eccd54) |
| TestUSDC (tUSDC) | [`0xbd50a8eef6c8ec007219241cc45163f7d10213cc`](https://testnet.qmsscan.io/address/0xbd50a8eef6c8ec007219241cc45163f7d10213cc) |

Example transactions:

- [Hybrid-signed price update](https://testnet.qmsscan.io/tx/0xa72196d82d87e4999320be553fe48085c122995d1cea3f3f11d1916c9e480742)
- First parameter change, tWETH minimum ratio 150% to 160%:
  [proposed](https://testnet.qmsscan.io/tx/0x97e0049f493d1142010a9cef29997f4d26384a646c81982e32e44714161455e6),
  [approved](https://testnet.qmsscan.io/tx/0xdb5dc97bde89b2dd3dbdbc129ac5f1b608f0a64fec3bde37a0df5e7f43ff6d76),
  [executed](https://testnet.qmsscan.io/tx/0xefef13484f560ed98028092bfbd65efe6879caae1b708f0961dc69c970f4a704)

## Repository

```
contracts/   Solidity contracts and tests (Foundry)
services/    Oracle signer, keeper, risk agent and council CLI (TypeScript)
app/         Web app (Vite, viem)
tools/       Code and test vector generators
scripts/     Local devnet
docs/        Architecture, security, deployment, integration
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
(cd contracts && forge test)        # 146 tests: unit, fuzz, invariant, end-to-end
(cd services && npm test)           # 18 tests, 4 of them against scripts/devnet.sh
```

The ML-DSA-44 verifier is also checked against the published test vectors: 135 from NIST (ACVP,
FIPS 204) and 180 from Wycheproof. All pass. This is our own test run, not a NIST certification.

## Gas

| Operation | Gas |
|---|---|
| ML-DSA-44 verification (expanded key) | 1.31M |
| Price update, 1 signer | 1.68M |
| Council approval | ~1.7M |
| Redemption | ~122K |

## Status

Testnet software, not audited. Do not use it with real value. The oracle currently has one signer
and the council one key, both run by the project's only developer. [SECURITY.md](docs/SECURITY.md) lists the threat
model and known limitations.

License: [MIT](LICENSE). The test vectors in `contracts/test/vectors` keep their own terms: Wycheproof is
Apache-2.0, and the ACVP files are published by NIST.

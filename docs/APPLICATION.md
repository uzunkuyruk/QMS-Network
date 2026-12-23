# QMS Builder Program, Cohort II: application draft

> Draft answers for https://qms.finance/builders-program/apply. Fill in the bracketed fields before
> submitting. Applications close on December 31, 2026, 13:00 UTC.

## Project

**Name:** qUSD

**One line:** An over-collateralized stablecoin whose prices and governance are signed with
ECDSA **and** ML-DSA-44 and verified on-chain, and whose risk parameters an AI proposes, a human
council approves, and on-chain policy bounds.

**Category:** Stablecoins · DeFi · post-quantum infrastructure

**Live app:** https://qms-network-eight.vercel.app/ (mirror on GitHub Pages: https://uzunkuyruk.github.io/QMS-Network/)

**Repository:** https://github.com/uzunkuyruk/QMS-Network

**Stage:** Live on QMS Testnet, with every contract's source verified on QMS Scan:
- the hybrid oracle publishes ETH/USD and BTC/USD in one batch, signed with ECDSA and ML-DSA-44,
  and each batch is verified on-chain (first batch:
  https://testnet.qmsscan.io/tx/0xa72196d82d87e4999320be553fe48085c122995d1cea3f3f11d1916c9e480742);
- ETH and BTC vaults are open; the market pool, savings, the stability pool, the PSM and a
  redemption have all been used on-chain;
- the AI agent's first proposal (tWETH minimum ratio 150% → 160%) went through the whole governance
  cycle: it is on-chain with its report hash, the council approved it with a hybrid signature
  (https://testnet.qmsscan.io/tx/0xdb5dc97bde89b2dd3dbdbc129ac5f1b608f0a64fec3bde37a0df5e7f43ff6d76),
  and after the 1-hour timelock it was executed
  (https://testnet.qmsscan.io/tx/0xefef13484f560ed98028092bfbd65efe6879caae1b708f0961dc69c970f4a704);
- governance belongs to `RiskGovernor`, and the deployer has no powers left.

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
| TestWETH | [`0xb6754d17fcb9c2b728f9bb203f0c5430318272b4`](https://testnet.qmsscan.io/address/0xb6754d17fcb9c2b728f9bb203f0c5430318272b4) |
| TestWBTC | [`0xee2f88f30e20f581be53bb61370b48af42eccd54`](https://testnet.qmsscan.io/address/0xee2f88f30e20f581be53bb61370b48af42eccd54) |
| TestUSDC | [`0xbd50a8eef6c8ec007219241cc45163f7d10213cc`](https://testnet.qmsscan.io/address/0xbd50a8eef6c8ec007219241cc45163f7d10213cc) |


## The problem

QMS secures consensus against quantum attackers with hybrid ML-DSA-44 + Ed25519 finality. A
stablecoin's real attack surface is above consensus, in two kinds of signed messages:

- the **price** that decides who gets liquidated;
- the **governance** action that changes the risk parameters.

Today these are usually signed with ECDSA alone. A quantum adversary would not need to
break QMS's finality: it could forge one oracle update or one admin signature and drain the
system. A post-quantum chain needs post-quantum application primitives, and stablecoins are
where those messages carry the most value.

A second, separate problem: risk parameters are set by people reading dashboards, slowly and
irregularly. AI can do the analysis continuously, but nobody should let a model hold the keys.

## What we built

1. **ML-DSA-44 verification in Solidity** (FIPS 204, pure mode with context strings). It
   includes SHAKE128/256 and Keccak-f[1600] in Yul, the NTT and all the encoding checks, and is
   tested with fuzzing and against the published ML-DSA-44 vectors: 135 from NIST ACVP and 180 from
   Wycheproof, all passing. A verification against an expanded key costs
   1.31M gas, down from 4.36M in our first version.
2. **HybridOracle.** Price batches need both an ECDSA and an ML-DSA-44 signature from a threshold
   of registered signers. It has replay and staleness protection and a circuit breaker that
   freezes a feed on moves above 10% until a later batch confirms them. It fails closed.
3. **VaultEngine + qUSD.** CDPs against several collaterals (tWETH and tWBTC), with a stability
   fee accumulator, liquidations with a close factor and a fuzz-verified full-close rule, and
   explicit bad-debt and surplus accounting, all covered by invariant tests for solvency.
4. **Five peg mechanisms**, the toolkit of a mature stablecoin:
   - **redemption**: burn qUSD for $1 of collateral, minus a 0.5% fee, against any healthy vault (the
     app and the keeper pick the riskiest one), a hard floor;
   - a **peg stability module**: 1:1 swaps with a stable asset, up to a governed ceiling;
   - a **savings rate** (sqUSD, ERC-4626), paid only from collected fees, so it can never create
     bad debt;
   - a **stability pool**: pooled qUSD that backs liquidations and shares the seized collateral;
   - **global shutdown**: a hybrid-signed council call, then permissionless settlement and
     pro-rata cash-out of every qUSD.
5. **RiskGovernor: "AI proposes, human approves, math enforces".**
   - The AI agent can only propose, inside per-parameter policy bounds, steps and cooldowns.
   - A human council approves with a hybrid signature.
   - Risk-reducing changes wait 1 h and risk-increasing ones 24 h; admin changes wait 48 h.
   - The policy is checked again at execution.
6. **AI risk agent.** A deterministic model computes the numbers: EWMA volatility, VaR and
   expected shortfall, crash scenarios. An optional language-model review explains the report to
   the council and cannot change a number; it is built but not yet switched on for the testnet
   deployment. Every proposal commits the report's hash on-chain, and the council CLI does not
   sign if the report does not match.
7. **Services and app.**
   - Services: an oracle signer (median of 4 exchanges, ETH and BTC), a keeper that liquidates
     with the stability pool, arbitrages the market back to $1 (buy and redeem below the peg,
     PSM mint and sell above it) and settles vaults after a shutdown, the agent and a council
     CLI. The oracle, the keeper and the agent run unattended from GitHub Actions.
   - The site opens with a four-step start (wallet, network, test QMS, tWETH) that checks each
     step live, next to public testnet activity counted from QMS Scan.
   - The web app re-verifies the latest price **in the browser**: the ECDSA signature, the
     ML-DSA-44 signature, and QMS finality. It shows the signed price history, a ratio preview
     for every vault action, and, when the price is stale, which actions the contracts still
     allow. Its peg section monitors the market price and runs every peg mechanism from the
     browser.

Quality:
- 146 Foundry tests (unit, fuzz, invariant, end-to-end) and 18 service tests, including the whole
  stack on a devnet.
- Two invariant suites drive thousands of random action sequences. They check solvency, that no
  unsafe position can be opened, that only unsafe vaults are liquidated, that nothing adds risk
  while the feed is down, that redemptions never hurt the redeemed vault, that the PSM is always
  backed, that savings never create bad debt, and that no oracle jump outside the band is
  accepted without confirmation. Four planted bugs are each caught.
- Slither static analysis runs in CI, with every finding triaged in `docs/SECURITY.md`, next to
  the threat model and known limitations.

## Why QMS

- QMS's finality is already hybrid post-quantum. qUSD extends the same hybrid design to the
  messages a stablecoin depends on.
- It is EVM-compatible (Osaka), so the stablecoin can be used by the lending, payments and wallet
  teams of Cohort I from day one.
- QMS's own use of ML-DSA-44 means the ecosystem will already have the key tooling and HSM
  support we need for production signers.

## What we want from the program

1. **Technical:**
   - whether the 2^24 per-transaction gas cap (EIP-7825) will stay, since it bounds the size
     of an oracle signer set (five signers in one batch take under 10M gas);
   - whether a SHAKE or ML-DSA precompile is planned (it would cut our verification cost further);
   - guidance on reading QMS finality from contracts.
2. **Ecosystem:**
   - introductions to Cohort I's lending, payments and wallet teams, as qUSD integrations;
   - independent oracle operators, to move from one signer to t-of-n.
3. **Security:** an audit of the verifier and the engine before any mainnet use.

## Roadmap

| When | Milestone |
|---|---|
| Done | Live on QMS Testnet with verified sources: hybrid oracle (ETH, BTC), two collaterals, redemption, PSM, savings, stability pool, market pool, global shutdown, an AI proposal approved by hybrid signature, public app |
| Month 1 | 3-of-5 independent oracle signers; agent proposals published daily; first outside users through Cohort I teams |
| Month 2 | The QMS token as collateral; a bridged stablecoin in the PSM; Dutch-auction liquidations; peg data dashboards |
| Month 3 | Hybrid-signed ERC-4337 account that holds and repays qUSD; integrations with Cohort I teams |
| Pre-mainnet | External audit, HSM-backed signers, bug bounty |

## Team

One person: [name or handle], founder and only developer of qUSD.

- Responsible for all of it: the contracts, the services, the app and running the testnet deployment.
- Built with AI coding tools. That is why the checks are public: the test suite, the published NIST
  and Wycheproof vectors, static analysis in CI and the verified sources on QMS Scan.
- What one person cannot provide is independence. The oracle and council keys are both mine today,
  so independent oracle operators and an outside audit are the first things I want from the program.
- Background: [one or two true sentences]
- GitHub: https://github.com/uzunkuyruk · X: [link]

## Contact

[Discord handle, Telegram, preferred e-mail]

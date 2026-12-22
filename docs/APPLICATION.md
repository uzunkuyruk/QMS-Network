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
  https://testnet.qmsscan.io/tx/0xf48e7ce13fa96adc55ed0b0a87d423d00462c07af54a5781b330c07d7cf65545);
- ETH and BTC vaults are open; the market pool, savings, the stability pool, the PSM and a
  redemption have all been used on-chain;
- the AI agent's first proposal (minimum ratio 150% → 160%) is on-chain with its report hash, and
  the council approved it with a hybrid signature
  (https://testnet.qmsscan.io/tx/0xc532109b8923fac2fb6fc12d641fb4c8d0e57182e45aeed9aebb44a4b7de6d09),
  and after the 1-hour timelock it was executed
  (https://testnet.qmsscan.io/tx/0x9fa8252e7c419364fbc43a1483baf3c42405e17d24af95534ff70e95c6ff1009);
- governance belongs to `RiskGovernor`, and the deployer has no powers left.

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
| TestWETH | [`0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929`](https://testnet.qmsscan.io/address/0xb757109579b2ec5b3eb21b7a1a1ec343d8ed9929) |
| TestWBTC | [`0x84110177476e659e9fe56f2fe28a9ebb647c62f0`](https://testnet.qmsscan.io/address/0x84110177476e659e9fe56f2fe28a9ebb647c62f0) |
| TestUSDC | [`0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff`](https://testnet.qmsscan.io/address/0x65e878e4de0ea58adf1efedc489fd1cc9eae34ff) |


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
   Wycheproof, all passing. An expanded-key mode reduces
   a verification from 15.5M to 4.36M gas.
2. **HybridOracle.** Price batches need both an ECDSA and an ML-DSA-44 signature from a threshold
   of registered signers. It has replay and staleness protection and a circuit breaker that
   freezes a feed on moves above 10% until a later batch confirms them. It fails closed.
3. **VaultEngine + qUSD.** CDPs against several collaterals (tWETH and tWBTC), with a stability
   fee accumulator, liquidations with a close factor and a fuzz-verified full-close rule, and
   explicit bad-debt and surplus accounting, all covered by invariant tests for solvency.
4. **Five peg mechanisms**, the toolkit of a mature stablecoin:
   - **redemption**: burn qUSD for $1 of collateral from the riskiest healthy vault, a hard floor;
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
   deployment. Every proposal commits the report's hash on-chain, and the council CLI refuses a
   report that does not match.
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
- 115 Foundry tests (unit, fuzz, invariant, end-to-end) and 14 service tests, including the whole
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
   - whether the 2^24 per-transaction gas cap (EIP-7825) will stay, since a t-of-n oracle batch
     with t ≥ 4 does not fit under it today;
   - whether a SHAKE or ML-DSA precompile is planned (it would cut our verification cost several
     times);
   - guidance on reading QMS finality from contracts.
2. **Ecosystem:**
   - introductions to Cohort I's lending, payments and wallet teams, as qUSD integrations;
   - independent oracle operators, to move from one signer to t-of-n.
3. **Security:** an audit of the verifier and the engine before any mainnet use.

## Roadmap

| When | Milestone |
|---|---|
| Done | Live on QMS Testnet with verified sources: hybrid oracle (ETH, BTC), two collaterals, redemption, PSM, savings, stability pool, market pool, global shutdown, an AI proposal approved by hybrid signature, public app |
| Month 1 | 3-of-5 independent oracle signers; agent proposals published daily; Keccak/SHAKE gas optimization; first outside users through Cohort I teams |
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

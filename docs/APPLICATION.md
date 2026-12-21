# QMS Builder Program, Cohort II: application draft

> Draft answers for https://qms.finance/builders-program/apply. Fill in the bracketed fields before
> submitting. Applications close on December 31, 2026, 13:00 UTC.

## Project

**Name:** qUSD

**One line:** An over-collateralized stablecoin whose prices and governance are signed with
ECDSA **and** ML-DSA-44 and verified on-chain, and whose risk parameters an AI proposes, a human
council approves, and on-chain policy bounds.

**Category:** Stablecoins · DeFi · post-quantum infrastructure

**Live app:** https://uzunkuyruk.github.io/QMS-Network/

**Repository:** https://github.com/uzunkuyruk/QMS-Network

**Stage:** Live on QMS Testnet, with sources verified on QMS Scan:
- the hybrid oracle publishes ETH/USD signed with ECDSA and ML-DSA-44, and each update is
  verified on-chain (first update:
  https://testnet.qmsscan.io/tx/0x9cccd583fd5f403523d6ae9535b1d55e0ec3370b55c4eada3782c0da5f56317c);
- a first vault is open;
- governance has been handed to `RiskGovernor`.

| Contract | Address |
|---|---|
| qUSD | [`0xE9FDECfeEAB052DC343F64Dbb6327094c7ac6Bb2`](https://testnet.qmsscan.io/address/0xE9FDECfeEAB052DC343F64Dbb6327094c7ac6Bb2) |
| VaultEngine | [`0x7e42a66fAB750b1AdB6649A2bD35A6d249E80FeA`](https://testnet.qmsscan.io/address/0x7e42a66fAB750b1AdB6649A2bD35A6d249E80FeA) |
| HybridOracle | [`0x39a222DbfF76fd2BA172Ac17eeB48F1ccFADd261`](https://testnet.qmsscan.io/address/0x39a222DbfF76fd2BA172Ac17eeB48F1ccFADd261) |
| RiskGovernor | [`0x9B7CDE9c4Ac931910e1ED54428EDed06c24B07A1`](https://testnet.qmsscan.io/address/0x9B7CDE9c4Ac931910e1ED54428EDed06c24B07A1) |
| MLDSA44Verifier | [`0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4`](https://testnet.qmsscan.io/address/0x33cAbE2A0A9E8663dd6259D472Dc89Bc55120bE4) |
| TestWETH (tWETH) | [`0xc78D342491116150B6007dd0F852607540Fb9F5C`](https://testnet.qmsscan.io/address/0xc78D342491116150B6007dd0F852607540Fb9F5C) |


## The problem

QMS secures consensus against quantum attackers with hybrid ML-DSA-44 + Ed25519 finality. A
stablecoin's real attack surface is above consensus, in two kinds of signed messages:

- the **price** that decides who gets liquidated;
- the **governance** action that changes the risk parameters.

On every chain today these are signed with ECDSA alone. A quantum adversary would not need to
break QMS's finality: it could forge one oracle update or one admin signature and drain the
system. A post-quantum chain needs post-quantum application primitives, and stablecoins are
where those messages carry the most value.

A second, separate problem: risk parameters are set by people reading dashboards, slowly and
irregularly. AI can do the analysis continuously, but nobody should let a model hold the keys.

## What we built

1. **ML-DSA-44 verification in Solidity** (FIPS 204, pure mode with context strings). It
   includes SHAKE128/256 and Keccak-f[1600] in Yul, the NTT and all the encoding checks, and is
   tested against `@noble/post-quantum` vectors and with fuzzing. An expanded-key mode reduces
   a verification from 15.5M to 4.36M gas. We know of no other ML-DSA verifier written in
   Solidity for a post-quantum chain.
2. **HybridOracle.** Price batches need both an ECDSA and an ML-DSA-44 signature from a threshold
   of registered signers. It has replay and staleness protection and a circuit breaker that
   freezes a feed on moves above 10% until a later batch confirms them. It fails closed.
3. **VaultEngine + qUSD.** CDPs with a stability fee accumulator, liquidations with a close
   factor and a fuzz-verified full-close rule, explicit bad-debt and surplus accounting, and
   invariant tests for solvency.
4. **RiskGovernor: "AI proposes, human approves, math enforces".**
   - The AI agent can only propose, inside per-parameter policy bounds, steps and cooldowns.
   - A human council approves with a hybrid signature.
   - Risk-reducing changes wait 1 h and risk-increasing ones 24 h; admin changes wait 48 h.
   - The policy is checked again at execution.
5. **AI risk agent.** A deterministic model computes the numbers: EWMA volatility, VaR and
   expected shortfall, crash scenarios. Claude reviews the report and explains it for the
   council, but cannot change a number. Every proposal commits the report's hash on-chain, and
   the council CLI refuses a report that does not match.
6. **Services and app.**
   - Services: an oracle signer (median of 4 exchanges), a liquidation keeper, the agent and a
     council CLI.
   - The web app re-verifies the latest price **in the browser**: the ECDSA signature, the
     ML-DSA-44 signature, and QMS finality. It shows the signed price history, a ratio preview
     for every vault action, and, when the price is stale, which actions the contracts still
     allow.

Quality:
- 85 Foundry tests (unit, fuzz, invariant, end-to-end) and 14 service tests, including the whole
  stack on a devnet.
- Two invariant suites drive thousands of random action sequences. They check solvency, that no
  unsafe position can be opened, that only unsafe vaults are liquidated, that nothing adds risk
  while the feed is down, and that no oracle jump outside the band is accepted without
  confirmation. Planted bugs are caught.
- Slither static analysis runs in CI, with every finding triaged in `docs/SECURITY.md`, next to
  the threat model and known limitations.

## Why QMS

- QMS is the only chain whose finality is already hybrid post-quantum. qUSD extends the same
  hybrid design to the messages a stablecoin depends on.
- It is EVM-compatible (Osaka), so the stablecoin can be used by the lending, payments and wallet
  teams of Cohort I from day one.
- QMS's own use of ML-DSA-44 means the ecosystem will already have the key tooling and HSM
  support we need for production signers.

## What we want from the program

1. **Technical:**
   - the testnet block gas limit and its roadmap;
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
| Week 1 | Deploy to QMS Testnet, verify sources on QMS Scan, public app, oracle and keeper running |
| Month 1 | 3-of-5 independent oracle signers; agent proposals published daily; Keccak/SHAKE gas optimization |
| Month 2 | Second collateral (QMS token), a peg stability module, a qUSD savings rate |
| Month 3 | Hybrid-signed ERC-4337 account that holds and repays qUSD; integrations with Cohort I teams |
| Pre-mainnet | External audit, NIST ACVP vectors, HSM-backed signers, bug bounty |

## Team

[Names, roles, links (GitHub / X / LinkedIn), relevant experience]

## Contact

[Discord handle, Telegram, preferred e-mail]

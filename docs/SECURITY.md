# Security

**Status: research prototype for QMS Testnet. Not audited. Do not use with real value.**

This document lists what the system defends against, what it assumes, and what is still open.
It tries to be precise about each limit rather than claim more than the code does.

## Security goals

1. No one can move a price without a valid signature from the oracle signer set, under **both**
   ECDSA and ML-DSA-44.
2. No one can change a risk parameter without the human council's hybrid signature. Even with
   that signature, a change must stay inside on-chain policy bounds and wait out a timelock.
3. The AI agent can only *propose*, and only inside the policy. If its key is compromised, the
   worst outcome is a stream of in-policy proposals that the council ignores.
4. When something is wrong (stale price, frozen feed, unknown feed), the system **fails closed**.
   Borrowing, liquidating and withdrawing from indebted vaults stop. Repaying always works.
5. The system's accounting stays solvent by construction: every qUSD is backed by vault debt or
   by the stable asset in the PSM, and bad debt is tracked explicitly, never hidden.
6. Holders have a way out that does not depend on a market: redemption against healthy vaults,
   and in the last resort a shutdown in which every qUSD is cashed out pro rata.

## Threat model

| Threat | Defense | Tested by |
|---|---|---|
| A quantum adversary forges the oracle's ECDSA signature | ML-DSA-44 half must verify too | `test_RejectsWhenOnlyEcdsaIsForged` |
| A flaw in ML-DSA or in our verifier | The ECDSA half must verify too | `test_RejectsWrongEcdsaHalf` |
| Signature reuse across purposes | Domain-separated ML-DSA contexts plus EIP-712 domains | `test_RejectsWrongContext`, `test_ContextStringIsBound`, `test_SignatureCannotBeReplayedOrRetargeted` |
| Replay of an old batch | Strictly increasing rounds, maximum batch age, bounded future drift | `test_RejectsReplay`, `test_RejectsOldBatch`, `test_RejectsFutureBatch` |
| One signer counted twice toward the threshold | Strictly ascending signer indices | `test_RejectsDuplicateSigner` |
| A substituted expanded key | `keccak256(ek)` is fixed at registration, where `ek` is computed on-chain from the real key | `test_SignerKeyIsCommittedOnChain`, `testFuzz_ExpandedKeyBitFlipRejected` |
| Malformed signatures and keys | Length, hint-encoding and norm checks from FIPS 204 | `test_RejectsWrongLengths`, `testFuzz_RandomSignatureBitFlipRejected` |
| A compromised or wrong price source, flash moves | Median of at least 3 exchanges with a 1% agreement band off-chain; on-chain freeze on moves above 10% until a later batch confirms them | `sources.test.ts`, `test_LargeMoveFreezesThenConfirms`, `test_SpikeThenRevertThaws` |
| Oracle downtime | Staleness check, so `getPrice` reverts and the engine fails closed | `test_StalePriceFailsClosed`, `test_StaleOracleFailsClosed` |
| A rogue or compromised AI agent | Only `proposeParam`; policy min/max/step/cooldown; council approval; timelock; policy checked again at execution | `test_OnlyAgentProposes`, `test_AgentCannotLeavePolicy`, `test_CooldownBetweenChanges`, `test_PolicyRecheckedAtExecution` |
| Hallucinated numbers from the LLM | The LLM's output never reaches the chain. Numbers come from the deterministic model; the report hash binds what the council reads | `risk.test.ts`, the council CLI's hash check |
| A council key compromised on one scheme only | Approval requires both halves | `test_ApprovalRequiresCouncilEcdsa`, `test_ApprovalRequiresCouncilMldsa` |
| Governance takeover through admin functions | 48-hour timelock on every admin call; the emergency path is a short allowlist | `test_AdminCallWaits48h`, `test_EmergencyPathIsAllowlisted` |
| The deployer keeps powers | One-off bootstrap, then governorship moves to `RiskGovernor` | `test_DeployerKeepsNoPower`, `test_BootstrapIsOneOff` |
| A partial liquidation that leaves the vault worse off | Full close allowed when `CR < 1 + bonus` | `testFuzz_LiquidationNeverWorsensHealth` |
| Dust vaults that cannot be liquidated profitably | Minimum debt on borrow, partial repay and partial liquidation | `test_PartialRepayCannotLeaveDust`, `invariant_NoDustVaults` |
| Insolvency hidden in the accounting | Invariant `debt + badDebt == supply + surplus` (up to rounding), collateral backing | `invariant_AccountingIdentity`, `invariant_CollateralBacked` |
| A borrow or withdraw that leaves a vault under-collateralized | Minimum ratio checked after every state change | `invariant_NoUnsafePositionsOpened` |
| A healthy vault liquidated | Liquidation requires `CR < liquidation ratio` at the current price | `invariant_OnlyUnsafeVaultsLiquidated` |
| Risk added while the feed is down | Every risk-adding path reads the price, and the read reverts | `invariant_FailsClosed`, `invariant_ReadsFailClosed` |
| A price jump accepted without confirmation, whatever the order of reports | Band check plus confirmation delay, checked against random report sequences | `invariant_NoUnconfirmedJump`, `invariant_RoundsCountAcceptedReports` |
| A forged, tampered or malleated ECDSA half | OpenZeppelin `tryRecover` (rejects high-s), digest covers round, time, feeds and prices | `testFuzz_RejectsAnyOtherEcdsaKey`, `testFuzz_RejectsTamperedBatch`, `test_RejectsMalleatedSignature` |

## The hybrid assumption

A hybrid signature is unforgeable as long as **either** scheme holds:

- ECDSA/secp256k1 stays secure against classical attackers, which is where we are today.
- ML-DSA-44 (FIPS 204, NIST security category 2) is designed to resist quantum attackers.

Requiring both means a new break in the young post-quantum scheme does not open the system today,
and a quantum computer breaking ECDSA tomorrow does not open it either. This follows the hybrid
approach QMS uses for its own finality. qUSD applies it at the application layer, to the two
messages that control a stablecoin: prices and governance.

ML-DSA-44 is category 2. If a stronger margin is wanted, ML-DSA-65 is the natural upgrade. The
verifier is generated from a template, so changing the parameters is a contained change, but it
would cost more gas.

## How the verifier was checked

- **Published vectors.** `MLDSA44Official.t.sol` runs every ML-DSA-44 case that applies to pure
  ML-DSA from two public sets, copied unchanged at pinned commits by `tools/vectors/official.mjs`:
  135 from NIST ACVP (45 sigVer, 90 sigGen) and 180 from Wycheproof, which targets known
  implementation mistakes. All 315 pass, on the raw-key path and, for the 225 message-and-context
  cases, on the expanded-key path too. The same 225 cases, sent as read-only calls, also give the
  right answer on the verifier deployed on QMS Testnet. The pre-hash (HashML-DSA) groups are
  skipped, because the contract does not implement that variant. This is our own test run, not a
  NIST validation or certificate.
- **Do these vectors have teeth?** Five bugs were planted, one at a time: each bound on `z` off by
  one, a repeated hint accepted, non-zero hint padding accepted, and a rounding boundary moved by
  one. The published vectors caught all five. The cross-implementation vectors below caught none.
- **Cross-implementation vectors.** Signatures and keys from `@noble/post-quantum` (an
  independent TypeScript implementation) across many messages. They include accepting cases and
  rejected ones (`test_AllVectors`).
- **Fuzzing.** Random bit flips anywhere in the signature or the expanded key are rejected.
- **The deployed verifier.** `MLDSA44VerifierFast` trades simplicity for gas, so it has its own
  checks. It passes the same 225 message-and-context vectors, in the test suite and through
  read-only calls to the deployed contract. It agrees with the plain verifier under fuzzing. Its
  rounding step is compared with FIPS 204 on every residue modulo q, and `check_bounds.py` bounds
  every lazily reduced value. Five planted bugs were each caught. It is more complex than the plain
  verifier and has not been audited.
- **Primitives.** Keccak-f[1600] is checked against the EVM's own `KECCAK256` opcode with fuzzed
  inputs. SHAKE128 and SHAKE256 are checked against `@noble/hashes` at the edges of the block
  size.
- **Equivalence.** `verifyExpanded` matches `verify` on every vector.
- **Same bytes off-chain.** The browser app verifies the same signatures with noble, so on-chain
  and off-chain verification are compared continuously.

## Property tests

Unit tests check single scenarios; the property tests below run thousands of random sequences of
actions and check, after every step, that a rule still holds.

| Suite | What it drives | Properties |
|---|---|---|
| `VaultEngine.invariant.t.sol` | Deposits, near-maximum borrows, repayments, withdrawals, price moves of up to ±30%, time jumps of up to 30 days, liquidations, redemptions, PSM swaps both ways, savings deposits, withdrawals and drips at 8% APR, the feed going down and coming back | Accounting identity (vault debt + PSM debt + bad debt = supply + surplus), collateral backing, no dust, no unsafe position opened, only unsafe vaults liquidated, fail-closed, redemptions never lower the redeemed vault's ratio, the PSM always holds its stable asset, savings never create bad debt, the count of vaults with debt is exact |
| `PegMechanisms.t.sol` | Unit and fuzz tests of redemption, PSM, savings, stability pool, market pool and global shutdown | Redemption pays $1 minus the fee and only against healthy vaults; the PSM ceiling and fees; savings capped by surplus; pool shares pay out pro rata; shutdown settles every vault and cash-out shares losses pro rata, including the recovery paths for a dead feed |
| `HybridOracle.invariant.t.sol` | Signed reports with random moves (−30% to +40%), returns to the stored level, reports up to 30 s old, time jumps of up to 90 min | No jump outside the band without a confirmation after the delay, rounds count accepted reports, `getPrice` returns the stored fresh price or reverts |
| `HybridOracleSignatureFuzzTest` | Random signing keys, tampered batch fields, random expanded keys | Only the registered key, over the exact batch, with the committed expanded key, passes; a valid ECDSA half alone is not enough |

The oracle property suite replaces the ML-DSA verifier with a stand-in so it can run thousands of
reports; the real verifier is covered by its own vectors and fuzzing, and by the oracle unit tests,
which use it.

**Do the tests have teeth?** Four deliberate bugs were planted, and each was caught:
- Widening the oracle band check to twice the configured band fails `invariant_NoUnconfirmedJump`.
- Checking withdrawals against the liquidation ratio instead of the minimum fails
  `invariant_NoUnsafePositionsOpened`.
- Paying the redemption fee to the redeemer instead of the vault fails
  `invariant_RedemptionsNeverHarmOwners` and a fuzz test.
- Paying savings by minting what is owed, as some savings designs do, instead of capping it at the
  surplus fails `invariant_SavingsNeverCreateBadDebt` and `test_SavingsNeverExceedFees`.

The vault suite reaches liquidations in its random runs; this was confirmed by forcing a failure
on the first liquidation.

## Static analysis

[Slither](https://github.com/crytic/slither) 0.11.6 runs in CI on every push
(`contracts/slither.config.json`) and fails on any medium or high finding. On the current
contracts, the peg modules included, it reports nothing outside the triaged detectors below. Each of those was reviewed, and
none points at a bug:

| Detector | Where | Why it is not a bug |
|---|---|---|
| `weak-prng` (high) | `VaultEngine._rpow` | `n % 2` is the parity test of exponentiation by squaring, not randomness |
| `incorrect-equality` (medium) | `VaultEngine` | Each is an exact zero check (`debt == 0`, `amount == 0`) or a full-repay test (`repaid == debt`), where equality is the intent |
| `uninitialized-local` (medium) | `_checkSignatures.prev`, `liquidate.lost` | Zero is the intended starting value |
| `divide-before-multiply` (medium) | `Shake.hash` | A ceiling division to whole blocks, followed by allocation |
| `incorrect-return` (high) | `MLDSA44VerifierFast._run` | The verifier lays out memory by hand and ends the call itself on purpose; marked on that one function only |
| `unused-return` (medium) | `VaultEngine._price`, `HybridAuth.check` | `getPrice` already reverts on stale prices, so its timestamp is not needed; the third return of `tryRecover` is diagnostic data |

Low findings, not enforced in CI:
- **Missing zero-address checks** in constructors and in `setAgent` and `setGuardian`. The deploy
  script checks every address and the chain state after deployment, and the setters can only be
  reached through the 48-hour governance timelock. Explicit checks are still an open item.
- **Events after external calls**: the calls go to the protocol's own `QUSD` and `VaultEngine`,
  and every user entry point is `nonReentrant`.
- **`block.timestamp` comparisons**: freshness and timelocks need wall-clock time; the few seconds
  a block producer can shift it are far below the 60-second future drift and 5-minute windows.

## Known limitations and open items

1. **No audit.** Neither the verifier, the engine nor the governor has been reviewed by a third
   party. The verifier is hand-written Yul-heavy Solidity; it needs a formal review before any
   real value depends on it.
2. **One oracle signer at launch.** The testnet deployment starts with one signer (threshold 1),
   so a single operator decides prices, within the on-chain freeze. The contract supports N
   signers and threshold t. Adding independent operators is the first step after the testnet.
3. **Hot keys.** The services read ECDSA keys and ML-DSA seeds from environment variables.
   Production needs HSM or KMS custody. ML-DSA in an HSM is still uncommon, so a signing service
   behind a narrow API is the pragmatic route.
4. **Test tokens.** `tWETH` and `tWBTC` are free testnet faucet tokens priced at the real ETH/USD
   and BTC/USD, and `tUSDC` stands in for a bridged stablecoin in the PSM. They exist so the full
   flow can be shown. A real PSM inherits the risk of its stable asset, which is why it has a
   governed ceiling.
5. **Gas and the transaction gas cap.** Verification costs about 1.31M gas (1.68M for a real
   oracle update on QMS Testnet) and registering a key about 6.2M. QMS Testnet has a 36M block gas
   limit, and as an Osaka chain it caps each transaction at 2^24 = 16.78M gas (EIP-7825). Five
   oracle signers in one batch take under 10M gas (`test_FiveSignersFitInOneTransaction`). Each
   signer adds about 19 KB of calldata, so the 128 KB transaction limit common in Ethereum clients
   would stop a batch at six. A SHAKE precompile would cut the gas further.
6. **Price sources.** Four public exchange APIs, read by one process. A real deployment would add
   independent operators, each with its own sources.
7. **Liquidation market.** Liquidations pay a fixed bonus; there is no auction. On a thin testnet
   market this is fine. On mainnet, keeper competition and DEX depth decide whether liquidations
   happen in time.
8. **Peg mechanisms.** Redemptions, the PSM, the savings rate, the stability pool and global
   shutdown are live, but the market is a single small pool on a testnet with little arbitrage. How
   well they hold the peg under real trading is untested. Redemptions use the oracle price, so
   they share the oracle's trust assumptions. A redemption against a vault with a stale price
   reverts, by design.
9. **Report availability.** The report is bound by its hash on-chain, but it is stored off-chain.
   If its URI goes away, the council cannot review it, and the proposal expires unapproved. That
   is the safe failure.
10. **Timestamp trust.** Freshness checks use `block.timestamp`, which validators can skew a
    little. The bounds (60 s future, 300 s age) are wide enough that this does not matter.
11. **Approval delay follows the direction at approval.** The governor decides between 1 h and 24 h
    when the council approves. If another approved change to the same parameter runs first, a change
    approved as risk-reducing can become risk-increasing. The one-day cooldown per parameter still
    makes it wait at least 24 hours (`test_FlippedDirectionStillWaitsADay`). It would take two
    council approvals for the same parameter.
12. **The council signs a proposal's number.** Its content is on-chain under that number, so a reorg
    between reading and signing could swap it. The council CLI therefore checks the report's hash
    and waits until QMS has finalized the proposal before it signs. A different client would have to
    do the same.
13. **A signer can be registered twice.** `addSigner` does not reject a key that is already
    registered, and that key would then count twice towards the threshold. Adding a signer is a
    council action with a 48-hour delay, so it has to be caught in review.
14. **Stability pool exits are instant.** There is no waiting time, so a depositor can join just
    before a liquidation and share its bonus, or leave before one that loses money.

## Fail-closed summary

| Condition | Borrow | Withdraw | Liquidate | Repay | Deposit |
|---|---|---|---|---|---|
| Normal | ✓ | ✓ | ✓ | ✓ | ✓ |
| Price stale or frozen | ✗ | ✗ (✓ for a vault without debt) | ✗ | ✓ | ✓ |
| Minting paused (guardian) | ✗ | ✓ | ✓ | ✓ | ✓ |
| After global shutdown | ✗ | ✓ once the vault is settled | ✗ | ✗ (settled at final prices) | ✗ |

Redemptions also need a fresh price, and so do stability-pool deposits while the pool holds seized
collateral. Stability-pool withdrawals, PSM swaps and savings do not use prices.

## Reporting

This is a testnet research project. Please
[open an issue](https://github.com/uzunkuyruk/QMS-Network/issues/new/choose). For anything
sensitive, ask for a private contact in the issue first and leave the details out.

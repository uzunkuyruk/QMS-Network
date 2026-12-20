/**
 * Quantitative risk model for one collateral type. Pure functions, no I/O: the same inputs
 * always give the same report, so a reviewer can re-run it and check the agent's numbers.
 *
 * The numbers decide; the language model only explains (see llm.ts). The chain then bounds
 * whatever is proposed again (RiskGovernor policies), so no single layer is trusted alone.
 */

export interface Params {
  minCollateralRatioBps: number;
  liquidationRatioBps: number;
  liquidationBonusBps: number;
  debtCeiling: number; // qUSD
  minDebt: number; // qUSD
  stabilityFeeApr: number; // e.g. 0.02
}

export interface Vault {
  owner: string;
  collateral: number; // tokens
  debt: number; // qUSD
}

export interface Policy {
  min: number;
  max: number;
  maxStep: number;
}

export interface Inputs {
  asset: string;
  price: number; // USD
  dailyCloses: number[]; // oldest first, at least 60
  vaults: Vault[];
  params: Params;
  surplus: number; // qUSD of accrued fees that can absorb losses
  pegPrice?: number; // qUSD market price, if a pool exists
  policies: Partial<Record<ParamName, Policy>>;
  /** Days between the price crossing the liquidation line and the liquidation landing. */
  liquidationHorizonDays?: number;
  /** Days a vault at the minimum ratio should survive without reaching the liquidation line. */
  safetyHorizonDays?: number;
}

export type ParamName = 'MinCollateralRatio' | 'LiquidationRatio' | 'LiquidationBonus' | 'DebtCeiling' | 'StabilityFee';

export interface Scenario {
  shock: number; // -0.3 = price down 30%
  liquidatableDebt: number;
  liquidatableVaults: number;
  badDebt: number;
  badDebtAfterSurplus: number;
}

export interface Recommendation {
  param: ParamName;
  current: number;
  target: number; // model's unconstrained target
  proposed: number; // after policy clamping (one step)
  reason: string;
}

export interface RiskReport {
  version: 1;
  asset: string;
  price: number;
  market: {
    observations: number;
    ewmaDailyVol: number;
    annualizedVol: number;
    var99_1d: number;
    var99_liq: number;
    var99_safety: number;
    es99_1d: number;
    worstDay: number;
    maxDrawdown30d: number;
  };
  exposure: {
    totalDebt: number;
    totalCollateralUsd: number;
    systemRatio: number;
    utilization: number;
    weightedRatio: number;
    vaultsBelowMin: number;
    smallestRatio: number;
  };
  requirements: {
    liquidationRatioFloor: number;
    minCollateralRatioFloor: number;
  };
  scenarios: Scenario[];
  recommendations: Recommendation[];
  summary: string;
}

const Z99 = 2.326;

export function logReturns(closes: number[]): number[] {
  const r: number[] = [];
  for (let i = 1; i < closes.length; i++) r.push(Math.log(closes[i]! / closes[i - 1]!));
  return r;
}

/** RiskMetrics EWMA volatility (lambda 0.94), seeded with the sample variance. */
export function ewmaVol(returns: number[], lambda = 0.94): number {
  if (returns.length < 2) throw new Error('need returns');
  const mean = returns.reduce((a, b) => a + b, 0) / returns.length;
  let v = returns.reduce((a, b) => a + (b - mean) ** 2, 0) / (returns.length - 1);
  for (const r of returns) v = lambda * v + (1 - lambda) * r * r;
  return Math.sqrt(v);
}

export function quantile(xs: number[], q: number): number {
  const s = [...xs].sort((a, b) => a - b);
  const pos = (s.length - 1) * q;
  const lo = Math.floor(pos);
  const hi = Math.ceil(pos);
  return s[lo]! + (s[hi]! - s[lo]!) * (pos - lo);
}

/** Worst h-day simple price change over the history, as a positive loss fraction. */
export function historicalLoss(closes: number[], h: number, q = 0.99): number {
  const changes: number[] = [];
  for (let i = h; i < closes.length; i++) changes.push(closes[i]! / closes[i - h]! - 1);
  if (changes.length === 0) return 0;
  return Math.max(0, -quantile(changes, 1 - q));
}

/**
 * 99% loss over `h` days: the larger of a fat-tailed parametric estimate (EWMA vol, square-
 * root-of-time, 1.25x tail factor) and the historical quantile. Conservative by design.
 */
export function var99(closes: number[], sigmaDaily: number, h: number): number {
  const parametric = 1 - Math.exp(-Z99 * 1.25 * sigmaDaily * Math.sqrt(h));
  return Math.max(parametric, historicalLoss(closes, Math.max(1, Math.round(h))));
}

export function expectedShortfall99(returns: number[]): number {
  const cut = quantile(returns, 0.01);
  const tail = returns.filter((r) => r <= cut);
  return tail.length ? -(Math.exp(tail.reduce((a, b) => a + b, 0) / tail.length) - 1) : 0;
}

export function maxDrawdown(closes: number[]): number {
  let peak = -Infinity;
  let dd = 0;
  for (const c of closes) {
    peak = Math.max(peak, c);
    dd = Math.max(dd, 1 - c / peak);
  }
  return dd;
}

/** Instant price shock: which vaults become liquidatable, and what liquidation cannot cover. */
export function stress(vaults: Vault[], price: number, p: Params, shock: number, surplus: number): Scenario {
  const px = price * (1 + shock);
  const bonus = 1 + p.liquidationBonusBps / 10_000;
  let liquidatableDebt = 0;
  let liquidatableVaults = 0;
  let badDebt = 0;
  for (const v of vaults) {
    if (v.debt <= 0) continue;
    const value = v.collateral * px;
    if (value * 10_000 < v.debt * p.liquidationRatioBps) {
      liquidatableDebt += v.debt;
      liquidatableVaults++;
    }
    // Liquidators take collateral at (1 + bonus); what the collateral cannot cover is lost.
    badDebt += Math.max(0, v.debt - value / bonus);
  }
  return { shock, liquidatableDebt, liquidatableVaults, badDebt, badDebtAfterSurplus: Math.max(0, badDebt - surplus) };
}

const roundUp = (x: number, unit: number) => Math.ceil(x / unit) * unit;

/** Moves from `current` toward `target`, at most one policy step, inside the policy bounds. */
export function clampToPolicy(current: number, target: number, pol?: Policy): number {
  if (!pol) return current;
  let next = target;
  if (next > current + pol.maxStep) next = current + pol.maxStep;
  if (next < current - pol.maxStep) next = current - pol.maxStep;
  return Math.min(pol.max, Math.max(pol.min, next));
}

export function analyze(x: Inputs): RiskReport {
  const p = x.params;
  if (x.dailyCloses.length < 60) throw new Error('need at least 60 daily closes');
  const rets = logReturns(x.dailyCloses);
  const sigma = ewmaVol(rets);
  const hLiq = x.liquidationHorizonDays ?? 1;
  const hSafe = x.safetyHorizonDays ?? 3;
  const v1 = var99(x.dailyCloses, sigma, 1);
  const vLiq = var99(x.dailyCloses, sigma, hLiq);
  const vSafe = var99(x.dailyCloses, sigma, hSafe);
  const last30 = x.dailyCloses.slice(-31);

  const active = x.vaults.filter((v) => v.debt > 0);
  const totalDebt = active.reduce((a, v) => a + v.debt, 0);
  const totalCollUsd = active.reduce((a, v) => a + v.collateral * x.price, 0);
  const ratios = active.map((v) => (v.collateral * x.price) / v.debt);
  const weightedRatio = totalDebt ? active.reduce((a, v) => a + ((v.collateral * x.price) / v.debt) * v.debt, 0) / totalDebt : 0;

  // A vault crossing the liquidation line must still cover debt * (1 + bonus) after a 99%
  // move during the liquidation horizon: LR * (1 - VaR_liq) >= 1 + bonus.
  const bonus = p.liquidationBonusBps / 10_000;
  const lrFloor = (1 + bonus) / (1 - vLiq);
  // A vault opened at the minimum must survive the safety horizon above the liquidation line:
  // MCR * (1 - VaR_safe) >= LR.
  const lr = Math.max(p.liquidationRatioBps / 10_000, lrFloor);
  const mcrFloor = lr / (1 - vSafe);

  const shocks = [-0.1, -0.2, -0.3, -0.4, -0.5];
  const scenarios = shocks.map((s) => stress(x.vaults, x.price, p, s, x.surplus));

  const recs: Recommendation[] = [];
  const push = (param: ParamName, current: number, target: number, reason: string) => {
    if (target === current) return;
    const proposed = clampToPolicy(current, target, x.policies[param]);
    if (proposed !== current) recs.push({ param, current, target, proposed, reason });
  };

  const lrTarget = roundUp(lrFloor * 10_000, 100);
  if (lrTarget > p.liquidationRatioBps) {
    push('LiquidationRatio', p.liquidationRatioBps, lrTarget,
      `A ${(vLiq * 100).toFixed(1)}% 99% move within the ${hLiq}-day liquidation horizon needs a liquidation line of at least ${(lrFloor * 100).toFixed(1)}% to pay the ${(bonus * 100).toFixed(0)}% bonus without bad debt.`);
  }

  // Minimum ratio: raise when below the floor; lower only with a wide margin (hysteresis),
  // so the parameter does not oscillate with every volatility update.
  const mcrTarget = roundUp(mcrFloor * 10_000 + 500, 100); // floor plus a 5-point buffer
  const mcr = p.minCollateralRatioBps;
  if (mcrTarget > mcr) {
    push('MinCollateralRatio', mcr, mcrTarget,
      `3-day 99% loss is ${(vSafe * 100).toFixed(1)}%: a vault opened at the minimum must hold ${(mcrFloor * 100).toFixed(1)}% to stay above the ${(lr * 100).toFixed(0)}% liquidation line; target adds a 5-point buffer.`);
  } else if (mcrTarget + 1_500 < mcr) {
    push('MinCollateralRatio', mcr, mcrTarget + 1_000,
      `Volatility has fallen: the floor is ${(mcrFloor * 100).toFixed(1)}%, well below the current ${(mcr / 100).toFixed(0)}%; easing carefully, keeping a 10-point margin.`);
  }

  // Debt ceiling: losses in the -40% scenario must stay within 2% of debt after surplus.
  const s40 = scenarios.find((s) => s.shock === -0.4)!;
  const utilization = p.debtCeiling ? totalDebt / p.debtCeiling : 0;
  if (s40.badDebtAfterSurplus > 0.02 * Math.max(totalDebt, 1)) {
    push('DebtCeiling', p.debtCeiling, Math.max(roundUp(totalDebt, 100_000), 0),
      `A 40% crash leaves ${s40.badDebtAfterSurplus.toFixed(0)} qUSD of uncovered bad debt (> 2% of debt): stop new exposure at the current level.`);
  } else if (utilization > 0.8) {
    push('DebtCeiling', p.debtCeiling, p.debtCeiling * 1.5,
      `Utilization is ${(utilization * 100).toFixed(0)}% and a 40% crash stays covered: room to grow.`);
  }

  // Stability fee follows the peg: below $0.995 raise it (makes holding debt dearer, pulls
  // qUSD back to repay), above $1.005 lower it.
  if (x.pegPrice !== undefined) {
    const f = p.stabilityFeeApr;
    if (x.pegPrice < 0.995) push('StabilityFee', f, f + 0.02, `qUSD trades at $${x.pegPrice.toFixed(4)}, below peg: raise the fee to pull supply back.`);
    else if (x.pegPrice > 1.005 && f > 0) push('StabilityFee', f, Math.max(0, f - 0.02), `qUSD trades at $${x.pegPrice.toFixed(4)}, above peg: lower the fee to invite minting.`);
  }

  const worst = scenarios[scenarios.length - 1]!;
  const summary =
    `${x.asset} at $${x.price.toFixed(2)}, annualized vol ${(sigma * Math.sqrt(365) * 100).toFixed(0)}%. ` +
    `${active.length} vaults, ${totalDebt.toFixed(0)} qUSD debt, system ratio ${totalDebt ? ((totalCollUsd / totalDebt) * 100).toFixed(0) : '-'}%. ` +
    `A 50% crash would leave ${worst.badDebtAfterSurplus.toFixed(0)} qUSD uncovered. ` +
    (recs.length ? `${recs.length} change(s) recommended.` : 'Parameters are adequate; no change recommended.');

  return {
    version: 1,
    asset: x.asset,
    price: x.price,
    market: {
      observations: x.dailyCloses.length,
      ewmaDailyVol: sigma,
      annualizedVol: sigma * Math.sqrt(365),
      var99_1d: v1,
      var99_liq: vLiq,
      var99_safety: vSafe,
      es99_1d: expectedShortfall99(rets),
      worstDay: Math.max(0, -Math.min(...rets.map((r) => Math.exp(r) - 1))),
      maxDrawdown30d: maxDrawdown(last30),
    },
    exposure: {
      totalDebt,
      totalCollateralUsd: totalCollUsd,
      systemRatio: totalDebt ? totalCollUsd / totalDebt : 0,
      utilization,
      weightedRatio,
      vaultsBelowMin: ratios.filter((r) => r * 10_000 < p.minCollateralRatioBps).length,
      smallestRatio: ratios.length ? Math.min(...ratios) : 0,
    },
    requirements: { liquidationRatioFloor: lrFloor, minCollateralRatioFloor: mcrFloor },
    scenarios,
    recommendations: recs,
    summary,
  };
}

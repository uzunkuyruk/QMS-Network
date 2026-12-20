import { describe, expect, it } from 'vitest';
import { analyze, clampToPolicy, ewmaVol, logReturns, stress, type Inputs } from '../src/agent/risk.js';

/** Deterministic geometric Brownian motion with daily vol `sigma`. */
function gbm(n: number, sigma: number, seed = 42, start = 3000): number[] {
  let s = seed >>> 0;
  const rnd = () => ((s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32);
  const out = [start];
  for (let i = 1; i < n; i++) {
    const z = Math.sqrt(-2 * Math.log(rnd() + 1e-12)) * Math.cos(2 * Math.PI * rnd());
    out.push(out[i - 1]! * Math.exp(sigma * z - (sigma * sigma) / 2));
  }
  return out;
}

const base = (closes: number[]): Inputs => ({
  asset: 'ETH',
  price: closes[closes.length - 1]!,
  dailyCloses: closes,
  vaults: [
    { owner: 'a', collateral: 10, debt: 15_000 },
    { owner: 'b', collateral: 1, debt: 1_900 },
  ],
  params: {
    minCollateralRatioBps: 15_000,
    liquidationRatioBps: 13_000,
    liquidationBonusBps: 1_000,
    debtCeiling: 1_000_000,
    minDebt: 100,
    stabilityFeeApr: 0.02,
  },
  surplus: 0,
  policies: {
    MinCollateralRatio: { min: 13_500, max: 30_000, maxStep: 1_000 },
    LiquidationRatio: { min: 11_500, max: 20_000, maxStep: 500 },
    DebtCeiling: { min: 0, max: 50_000_000, maxStep: 1_000_000 },
  },
});

describe('risk model', () => {
  it('recovers the volatility of a known process', () => {
    const v = ewmaVol(logReturns(gbm(400, 0.03)));
    expect(v).toBeGreaterThan(0.02);
    expect(v).toBeLessThan(0.04);
  });

  it('calm market: current parameters hold', () => {
    const r = analyze(base(gbm(120, 0.01)));
    expect(r.recommendations.find((x) => x.param === 'MinCollateralRatio' && x.proposed > 15_000)).toBeUndefined();
    expect(r.requirements.minCollateralRatioFloor).toBeLessThan(1.5);
  });

  it('turbulent market: raises the minimum ratio, one policy step at a time', () => {
    const r = analyze(base(gbm(120, 0.07)));
    const mcr = r.recommendations.find((x) => x.param === 'MinCollateralRatio');
    expect(mcr).toBeDefined();
    expect(mcr!.target).toBeGreaterThan(16_000);
    expect(mcr!.proposed).toBe(16_000); // capped by maxStep 1000
    const lr = r.recommendations.find((x) => x.param === 'LiquidationRatio')!;
    expect(lr.proposed).toBe(Math.min(lr.target, 13_500));
    expect(lr.proposed).toBeGreaterThan(13_000);
  });

  it('stress: bad debt is what collateral cannot cover at the bonus price', () => {
    const s = stress([{ owner: 'x', collateral: 1, debt: 2_000 }], 3_000, base([1]).params, -0.5, 100);
    // 1 ETH at 1500, liquidators need a 10% premium: covers 1363.6 of 2000
    expect(s.badDebt).toBeCloseTo(2_000 - 1_500 / 1.1, 6);
    expect(s.badDebtAfterSurplus).toBeCloseTo(s.badDebt - 100, 6);
    expect(s.liquidatableVaults).toBe(1);
  });

  it('policy clamp: step and bounds', () => {
    const pol = { min: 13_500, max: 30_000, maxStep: 1_000 };
    expect(clampToPolicy(15_000, 19_000, pol)).toBe(16_000);
    expect(clampToPolicy(14_000, 10_000, pol)).toBe(13_500);
    expect(clampToPolicy(15_000, 15_500, pol)).toBe(15_500);
    expect(clampToPolicy(15_000, 19_000, undefined)).toBe(15_000);
  });

  it('is deterministic', () => {
    const c = gbm(90, 0.04);
    expect(JSON.stringify(analyze(base(c)))).toBe(JSON.stringify(analyze(base(c))));
  });
});

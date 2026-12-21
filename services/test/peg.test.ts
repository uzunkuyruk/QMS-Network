import { describe, expect, it } from 'vitest';
import { amountOut, poolPrice, sizeTrade } from '../src/keeper/peg.js';

const WAD = 10n ** 18n;
const eth = 1461n * WAD;
// The testnet pool when it drifted to $0.988: 2,957 qUSD against 2 tWETH.
const rQ = 2957n * WAD;
const rW = 2n * WAD;

describe('peg arbitrage sizing', () => {
  it('matches the pool formula', () => {
    expect(amountOut(WAD, 1000n * WAD, 1000n * WAD)).toBe((WAD * 9970n * 1000n * WAD) / (1000n * WAD * 10_000n + WAD * 9970n));
  });

  it('below $1: buys qUSD with tWETH up to, not past, $1', () => {
    expect(poolPrice(rQ, rW, eth)).toBeLessThan(WAD);
    const x = sizeTrade(rQ, rW, eth, true, 100n * WAD);
    const out = amountOut(x, rW, rQ);
    const after = poolPrice(rQ - out, rW + x, eth);
    expect(after).toBeLessThanOrEqual(WAD);
    expect(WAD - after).toBeLessThan(WAD / 10_000n); // within 0.01%
  });

  it('above $1: sells qUSD down to, not past, $1', () => {
    const rq = 2800n * WAD;
    expect(poolPrice(rq, rW, eth)).toBeGreaterThan(WAD);
    const x = sizeTrade(rq, rW, eth, false, 10_000n * WAD);
    const after = poolPrice(rq + x, rW - amountOut(x, rq, rW), eth);
    expect(after).toBeGreaterThanOrEqual(WAD);
    expect(after - WAD).toBeLessThan(WAD / 10_000n);
  });

  it('respects the cap', () => {
    expect(sizeTrade(rQ, rW, eth, true, 10n ** 15n)).toBe(10n ** 15n);
  });
});

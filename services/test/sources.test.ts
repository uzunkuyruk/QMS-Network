import { describe, expect, it } from 'vitest';
import { aggregate, median, toWad } from '../src/oracle/sources.js';

describe('price aggregation', () => {
  it('takes the median of agreeing sources', () => {
    const a = aggregate([
      { source: 'a', price: 3000 },
      { source: 'b', price: 3001 },
      { source: 'c', price: 2999.5 },
      { source: 'd', price: 3002 },
    ]);
    expect(a.price).toBe(3000.5);
    expect(a.rejected).toHaveLength(0);
  });

  it('drops an outlier and keeps going', () => {
    const a = aggregate([
      { source: 'a', price: 3000 },
      { source: 'b', price: 3001 },
      { source: 'c', price: 3002 },
      { source: 'evil', price: 4000 },
    ]);
    expect(a.rejected.map((q) => q.source)).toEqual(['evil']);
    expect(a.price).toBe(3001);
  });

  it('refuses when too few sources agree', () => {
    expect(() =>
      aggregate([
        { source: 'a', price: 3000 },
        { source: 'b', price: 3500 },
        { source: 'c', price: 4000 },
      ]),
    ).toThrow(/agree/);
    expect(() => aggregate([{ source: 'a', price: 3000 }])).toThrow(/need 3/);
  });

  it('converts to wad exactly', () => {
    expect(toWad(3000.5)).toBe(3_000_500_000_000_000_000_000n);
    expect(toWad(0.12345678)).toBe(123_456_780_000_000_000n);
    expect(median([5, 1, 3])).toBe(3);
  });
});

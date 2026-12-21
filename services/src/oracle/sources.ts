/** One exchange quote for an asset against USD. */
export interface Quote {
  source: string;
  price: number;
}

export type Source = { name: string; fetch: (signal: AbortSignal) => Promise<number> };

async function json(url: string, signal: AbortSignal): Promise<any> {
  const r = await fetch(url, { signal, headers: { accept: 'application/json' } });
  if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
  return r.json();
}

const num = (x: unknown): number => {
  const n = typeof x === 'string' ? Number(x) : (x as number);
  if (!Number.isFinite(n) || n <= 0) throw new Error(`bad price ${String(x)}`);
  return n;
};

/** Public spot endpoints quoting an asset against USD (not a stablecoin). */
export function spotSources(asset: 'ETH' | 'BTC'): Source[] {
  const lower = asset.toLowerCase();
  const kraken = asset === 'ETH' ? { pair: 'ETHUSD', key: 'XETHZUSD' } : { pair: 'XBTUSD', key: 'XXBTZUSD' };
  return [
    {
      name: 'coinbase',
      fetch: async (s) => num((await json(`https://api.coinbase.com/v2/prices/${asset}-USD/spot`, s)).data.amount),
    },
    {
      name: 'kraken',
      fetch: async (s) =>
        num((await json(`https://api.kraken.com/0/public/Ticker?pair=${kraken.pair}`, s)).result[kraken.key].c[0]),
    },
    {
      name: 'bitstamp',
      fetch: async (s) => num((await json(`https://www.bitstamp.net/api/v2/ticker/${lower}usd/`, s)).last),
    },
    {
      name: 'gemini',
      fetch: async (s) => num((await json(`https://api.gemini.com/v1/pubticker/${lower}usd`, s)).last),
    },
  ];
}

export const ETH_USD_SOURCES: Source[] = spotSources('ETH');
export const BTC_USD_SOURCES: Source[] = spotSources('BTC');

export async function collect(sources: Source[], timeoutMs = 5_000): Promise<{ quotes: Quote[]; errors: string[] }> {
  const results = await Promise.allSettled(
    sources.map(async (src) => ({ source: src.name, price: await src.fetch(AbortSignal.timeout(timeoutMs)) })),
  );
  const quotes: Quote[] = [];
  const errors: string[] = [];
  results.forEach((r, i) => {
    if (r.status === 'fulfilled') quotes.push(r.value);
    else errors.push(`${sources[i]!.name}: ${String(r.reason)}`);
  });
  return { quotes, errors };
}

export function median(xs: number[]): number {
  if (xs.length === 0) throw new Error('median of nothing');
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
}

export interface Aggregate {
  price: number;
  used: Quote[];
  rejected: Quote[];
}

/**
 * Median of the quotes after dropping any further than `maxSpreadBps` from the raw median.
 * Refuses to produce a price unless at least `minSources` independent quotes agree: the
 * signer would rather publish nothing (the chain then fails closed on staleness) than a
 * price that one exchange could move.
 */
export function aggregate(quotes: Quote[], minSources = 3, maxSpreadBps = 100): Aggregate {
  if (quotes.length < minSources) throw new Error(`only ${quotes.length} quotes, need ${minSources}`);
  const raw = median(quotes.map((q) => q.price));
  const used: Quote[] = [];
  const rejected: Quote[] = [];
  for (const q of quotes) (Math.abs(q.price - raw) * 10_000 <= raw * maxSpreadBps ? used : rejected).push(q);
  if (used.length < minSources) throw new Error(`only ${used.length} quotes agree within ${maxSpreadBps} bps`);
  return { price: median(used.map((q) => q.price)), used, rejected };
}

/** USD float to the 18-decimal integer the contracts use, without float rounding noise. */
export function toWad(price: number): bigint {
  const [i, f = ''] = price.toFixed(8).split('.');
  return BigInt(i!) * 10n ** 18n + BigInt(f.padEnd(18, '0'));
}

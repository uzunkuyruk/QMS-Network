import type { Address } from 'viem';

/** Public usage of the deployment, from the explorer's (Blockscout) API. */
export interface Activity {
  wallets: number;
  transactions: number;
  holders: number;
}

const json = async (url: string) => {
  const r = await fetch(url, { signal: AbortSignal.timeout(15_000) });
  if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
  return r.json();
};

/** Every address that sent a transaction to `contract`, up to `pages` pages of 50. */
async function senders(explorer: string, contract: Address, into: Set<string>, hashes: Set<string>, pages = 10) {
  let next: Record<string, string> | null = null;
  for (let i = 0; i < pages; i++) {
    const q: string = next ? `?${new URLSearchParams(next)}` : '';
    const d = await json(`${explorer}/api/v2/addresses/${contract}/transactions${q}`);
    for (const t of d.items ?? []) {
      if (t.from?.hash) into.add(String(t.from.hash).toLowerCase());
      if (t.hash) hashes.add(String(t.hash));
    }
    next = d.next_page_params;
    if (!next) break;
  }
  return into.size;
}

export async function loadActivity(explorer: string, contracts: Address[], qusd: Address): Promise<Activity> {
  const wallets = new Set<string>();
  const hashes = new Set<string>();
  const [counts, token] = await Promise.all([
    Promise.all(contracts.map((c) => json(`${explorer}/api/v2/addresses/${c}/counters`).then((d) => Number(d.transactions_count) || 0, () => 0))),
    json(`${explorer}/api/v2/tokens/${qusd}/counters`).catch(() => ({})),
    Promise.all(contracts.map((c) => senders(explorer, c, wallets, hashes).catch(() => 0))),
  ]);
  return {
    wallets: wallets.size,
    // The explorer's counters can trail its transaction lists; take the larger.
    transactions: Math.max(counts.reduce((a, b) => a + b, 0), hashes.size),
    holders: Number((token as { token_holders_count?: string }).token_holders_count) || 0,
  };
}

import { encodeEventTopics, parseEventLogs, type AbiEvent, type Address, type Hex, type Log, type PublicClient } from 'viem';

/**
 * Event logs from `fromBlock` to the head, oldest first.
 *
 * The public QMS Testnet RPC answers eth_getLogs for at most 100 blocks, so history comes from
 * the explorer's Blockscout API when the deployment names one, and from the RPC in 100-block
 * chunks otherwise (a local devnet).
 */
export async function findLogs<const E extends AbiEvent>(
  pub: PublicClient,
  q: { address: Address; event: E; args?: Record<string, unknown>; fromBlock: bigint; explorerApi?: string },
  span = 100n,
) {
  const topics = encodeEventTopics({ abi: [q.event] as AbiEvent[], eventName: q.event.name, args: q.args as any }) as (Hex | null)[];
  const raw = q.explorerApi ? await blockscout(q.explorerApi, q.address, topics, q.fromBlock) : await chunked(pub, q, span);
  return parseEventLogs({ abi: [q.event] as AbiEvent[], logs: raw }) as unknown as (Log & { args: Record<string, any> })[];
}

async function chunked(pub: PublicClient, q: { address: Address; event: AbiEvent; args?: Record<string, unknown>; fromBlock: bigint }, span: bigint) {
  const head = await pub.getBlockNumber();
  const out: Log[] = [];
  for (let from = q.fromBlock; from <= head; from += span) {
    const to = from + span - 1n > head ? head : from + span - 1n;
    out.push(...(await pub.getLogs({ address: q.address, event: q.event, args: q.args as any, fromBlock: from, toBlock: to } as any)));
  }
  return out;
}

interface BlockscoutLog {
  address: Address;
  topics: (Hex | null)[];
  data: Hex;
  blockNumber: Hex;
  transactionHash: Hex;
  transactionIndex: Hex;
  logIndex: Hex;
  blockHash?: Hex;
}

/** Blockscout's Etherscan-compatible logs API: 1000 results per page, ascending by block. */
async function blockscout(api: string, address: Address, topics: (Hex | null)[], fromBlock: bigint): Promise<Log[]> {
  const seen = new Set<string>();
  const out: Log[] = [];
  for (let from = fromBlock; ; ) {
    const p = new URLSearchParams({ module: 'logs', action: 'getLogs', address, fromBlock: String(from), toBlock: 'latest' });
    const present = topics.map((t, i) => [t, i] as const).filter(([t]) => t !== null && !Array.isArray(t));
    for (const [t, i] of present) p.set(`topic${i}`, t as string);
    for (let a = 0; a < present.length; a++)
      for (let b = a + 1; b < present.length; b++) p.set(`topic${present[a]![1]}_${present[b]![1]}_opr`, 'and');
    const r = await fetch(`${api}?${p}`);
    if (!r.ok) throw new Error(`explorer logs: HTTP ${r.status}`);
    const j = (await r.json()) as { message: string; result: BlockscoutLog[] | null };
    const page = Array.isArray(j.result) ? j.result : [];
    for (const l of page) {
      const key = `${l.transactionHash}:${l.logIndex}`;
      if (seen.has(key)) continue;
      seen.add(key);
      out.push({
        address: l.address,
        topics: l.topics.filter((t): t is Hex => t !== null) as any,
        data: l.data,
        blockNumber: BigInt(l.blockNumber),
        transactionHash: l.transactionHash,
        transactionIndex: Number(BigInt(l.transactionIndex || '0x0')),
        logIndex: Number(BigInt(l.logIndex)),
        blockHash: l.blockHash ?? null,
        removed: false,
      } as Log);
    }
    if (page.length < 1000) return out;
    const last = BigInt(page[page.length - 1]!.blockNumber);
    if (last === from) throw new Error('explorer logs: more than 1000 events in one block');
    from = last;
  }
}

/**
 * Hybrid oracle signer. Every `HEARTBEAT` seconds, or sooner when any market moves more than
 * `DEVIATION_BPS`, it aggregates ETH/USD and BTC/USD from several exchanges and publishes one
 * batch signed with ECDSA and ML-DSA-44. A feed whose sources do not agree is left out of the
 * batch, so only that collateral goes stale (and fails closed); the others keep updating.
 *
 * Env: RPC_URL, DEPLOYMENT, ORACLE_ECDSA_KEY, ORACLE_MLDSA_SEED, [ORACLE_SIGNER_INDEX=0],
 *      [HEARTBEAT=600], [DEVIATION_BPS=50], [POLL=30], [MIN_SOURCES=3], [ONCE=0]
 *
 * With ONCE=1 it checks once, publishes if due, and exits (non-zero on failure). That suits a
 * scheduler such as cron or the `oracle` GitHub Actions workflow.
 */
import { HybridOracleAbi } from '../abi.js';
import { clients } from '../chain.js';
import { BTC_USD, env, envHex, ETH_USD, loadDeployment } from '../config.js';
import { HybridKey } from '../hybrid.js';
import { publish } from './publisher.js';
import { aggregate, BTC_USD_SOURCES, collect, ETH_USD_SOURCES, toWad, type Source } from './sources.js';

const dep = loadDeployment();
const signer = new HybridKey(envHex('ORACLE_ECDSA_KEY'), envHex('ORACLE_MLDSA_SEED'));
const { pub, wallet } = clients(signer.account);
const heartbeat = BigInt(env('HEARTBEAT', '600'));
const deviationBps = BigInt(env('DEVIATION_BPS', '50'));
const poll = Number(env('POLL', '30')) * 1000;
const minSources = Number(env('MIN_SOURCES', '3'));
const index = BigInt(env('ORACLE_SIGNER_INDEX', '0'));

const log = (msg: string, extra: Record<string, unknown> = {}) =>
  console.log(JSON.stringify({ t: new Date().toISOString(), svc: 'oracle', msg, ...extra }));

const FEEDS: { name: string; id: `0x${string}`; sources: Source[] }[] = [
  { name: 'ETH/USD', id: ETH_USD, sources: ETH_USD_SOURCES },
  { name: 'BTC/USD', id: BTC_USD, sources: BTC_USD_SOURCES },
];

async function tick() {
  const block = await pub.getBlock();
  const batch: { id: `0x${string}`; price: bigint }[] = [];
  const report: Record<string, unknown> = {};
  let due = false;
  for (const f of FEEDS) {
    const onchain = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'feed', args: [f.id] });
    if (!onchain.enabled) continue; // not configured on this deployment
    try {
      const { quotes, errors } = await collect(f.sources);
      if (errors.length) log('source errors', { feed: f.name, errors });
      const agg = aggregate(quotes, minSources);
      const price = toWad(agg.price);
      const age = block.timestamp - onchain.updatedAt;
      const last = onchain.frozen ? onchain.pendingPrice : onchain.price;
      const moved = last === 0n ? true : (price > last ? price - last : last - price) * 10_000n >= last * deviationBps;
      if (moved || age >= heartbeat) due = true;
      batch.push({ id: f.id, price });
      report[f.name] = { price: agg.price, ageSeconds: Number(age), sources: agg.used.map((q) => q.source), rejected: agg.rejected };
    } catch (e) {
      log('feed skipped', { feed: f.name, error: String(e) });
    }
  }
  if (batch.length === 0) throw new Error('no feed could be priced');
  if (!due) {
    log('not due', report);
    return;
  }

  const r = await publish({
    pub,
    wallet: wallet!,
    oracle: dep.HybridOracle,
    verifier: dep.MLDSA44Verifier,
    signer,
    signerIndex: index,
    feeds: batch,
  });
  log('published', { ...report, round: r.round.toString(), gasUsed: r.gasUsed.toString(), tx: r.hash });
}

log('starting', { signer: signer.address, oracle: dep.HybridOracle });
if (env('ONCE', '0') === '1') {
  try {
    await tick();
    process.exit(0);
  } catch (e) {
    log('tick failed', { error: String(e) });
    process.exit(1);
  }
}
for (;;) {
  try {
    await tick();
  } catch (e) {
    log('tick failed', { error: String(e) });
  }
  await new Promise((r) => setTimeout(r, poll));
}

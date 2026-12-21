/**
 * Hybrid oracle signer. Every `HEARTBEAT` seconds, or sooner when the market moves more than
 * `DEVIATION_BPS`, it aggregates ETH/USD from several exchanges and publishes a batch signed
 * with ECDSA and ML-DSA-44.
 *
 * Env: RPC_URL, DEPLOYMENT, ORACLE_ECDSA_KEY, ORACLE_MLDSA_SEED, [ORACLE_SIGNER_INDEX=0],
 *      [HEARTBEAT=600], [DEVIATION_BPS=50], [POLL=30], [MIN_SOURCES=3], [ONCE=0]
 *
 * With ONCE=1 it checks once, publishes if due, and exits (non-zero on failure). That suits a
 * scheduler such as cron or the `oracle` GitHub Actions workflow.
 */
import { HybridOracleAbi } from '../abi.js';
import { clients } from '../chain.js';
import { env, envHex, ETH_USD, loadDeployment } from '../config.js';
import { HybridKey } from '../hybrid.js';
import { publish } from './publisher.js';
import { aggregate, collect, ETH_USD_SOURCES, toWad } from './sources.js';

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

async function tick() {
  const { quotes, errors } = await collect(ETH_USD_SOURCES);
  if (errors.length) log('source errors', { errors });
  const agg = aggregate(quotes, minSources);
  const price = toWad(agg.price);

  const feed = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'feed', args: [ETH_USD] });
  const block = await pub.getBlock();
  const age = block.timestamp - feed.updatedAt;
  const last = feed.frozen ? feed.pendingPrice : feed.price;
  const moved = last === 0n ? true : (price > last ? price - last : last - price) * 10_000n >= last * deviationBps;
  if (!moved && age < heartbeat) {
    log('not due', { ageSeconds: Number(age), price: agg.price });
    return;
  }

  const r = await publish({
    pub,
    wallet: wallet!,
    oracle: dep.HybridOracle,
    verifier: dep.MLDSA44Verifier,
    signer,
    signerIndex: index,
    feeds: [{ id: ETH_USD, price }],
  });
  log('published', {
    price: agg.price,
    sources: agg.used.map((q) => q.source),
    rejected: agg.rejected,
    round: r.round.toString(),
    gasUsed: r.gasUsed.toString(),
    tx: r.hash,
  });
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

/**
 * Health check of the live deployment. Reads the chain and the site, prints one line per check,
 * and exits with 1 if anything is wrong. It needs no key and changes nothing.
 *
 * Env: RPC_URL, DEPLOYMENT, [SITE_URL],
 *      [MIN_DAYS=7] days of gas the oracle signer must still have.
 */
import { appendFileSync } from 'node:fs';
import { formatEther } from 'viem';
import { ConstantProductPoolAbi, HybridOracleAbi, QUSDAbi, RiskGovernorAbi, VaultEngineAbi } from './abi.js';
import { clients } from './chain.js';
import { BTC_USD, env, ETH_USD, loadDeployment } from './config.js';
import { poolPrice } from './keeper/peg.js';

const DAY = 86_400;
/** Gas of one price update, and updates a day: the 10-minute heartbeat plus price moves. */
const UPDATE_GAS = 1_690_000n;
const UPDATES_PER_DAY = 175n;

const dep = loadDeployment();
const { pub } = clients();
const site = env('SITE_URL', 'https://qms-network-eight.vercel.app/');
const minDays = Number(env('MIN_DAYS', '7'));
const engine = { address: dep.VaultEngine, abi: VaultEngineAbi } as const;
const oracle = { address: dep.HybridOracle, abi: HybridOracleAbi } as const;
const gov = { address: dep.RiskGovernor, abi: RiskGovernorAbi } as const;
const amount = (x: bigint) => Number(formatEther(x)).toLocaleString('en-US', { maximumFractionDigits: 2 });

const lines: string[] = [];
let failed = 0;
const print = (line: string) => {
  lines.push(line);
  console.log(line);
};

async function check(name: string, run: () => Promise<[ok: boolean, detail: string]>) {
  let ok = false;
  let detail: string;
  try {
    [ok, detail] = await run();
  } catch (e) {
    detail = String((e as Error).message ?? e).split('\n')[0]!;
  }
  print(`${ok ? 'ok  ' : 'FAIL'}  ${name}: ${detail}`);
  if (ok) return;
  failed++;
  if (process.env.GITHUB_ACTIONS) console.log(`::error title=${name}::${detail}`);
}

const block = await pub.getBlock();
const now = Number(block.timestamp);

await check('chain', async () => {
  const lag = Math.round(Date.now() / 1000 - now);
  return [lag < 300, `last block ${lag} s ago`];
});

const feeds = [
  ['ETH price', ETH_USD],
  ['BTC price', BTC_USD],
] as const;
for (const [name, id] of feeds) {
  await check(name, async () => {
    const f = await pub.readContract({ ...oracle, functionName: 'feed', args: [id] });
    const age = Math.round((now - Number(f.updatedAt)) / 60);
    return [!f.frozen && age < 30, `$${amount(f.price)}, ${age} min old${f.frozen ? ', frozen' : ''}`];
  });
}

await check('oracle gas', async () => {
  const { ecdsa } = await pub.readContract({ ...oracle, functionName: 'signer', args: [0n] });
  const [balance, gasPrice] = await Promise.all([pub.getBalance({ address: ecdsa }), pub.getGasPrice()]);
  const days = Number(balance / (gasPrice * UPDATE_GAS * UPDATES_PER_DAY));
  return [days >= minDays, `${amount(balance)} QMS, enough for about ${days} days`];
});

await check('accounting', async () => {
  const n = await pub.readContract({ ...engine, functionName: 'collateralCount' });
  let debt = 0n;
  for (let i = 0n; i < n; i++) {
    const token = await pub.readContract({ ...engine, functionName: 'collateralTokens', args: [i] });
    debt += await pub.readContract({ ...engine, functionName: 'totalDebt', args: [token] });
  }
  const [psm, bad, surplus, supply] = await Promise.all([
    pub.readContract({ ...engine, functionName: 'psmDebt' }),
    pub.readContract({ ...engine, functionName: 'badDebt' }),
    pub.readContract({ ...engine, functionName: 'surplus' }),
    pub.readContract({ address: dep.QUSD!, abi: QUSDAbi, functionName: 'totalSupply' }),
  ]);
  // Fees that accrued since the last call are in the debt but not yet in the surplus.
  const backed = debt + psm + bad >= supply + surplus;
  return [backed && bad === 0n, `supply ${amount(supply)}, vault debt ${amount(debt)}, PSM ${amount(psm)}, bad debt ${amount(bad)}`];
});

await check('peg', async () => {
  const pool = { address: dep.Market!, abi: ConstantProductPoolAbi } as const;
  const [token0, r0, r1, feed] = await Promise.all([
    pub.readContract({ ...pool, functionName: 'token0' }),
    pub.readContract({ ...pool, functionName: 'reserve0' }),
    pub.readContract({ ...pool, functionName: 'reserve1' }),
    pub.readContract({ ...oracle, functionName: 'feed', args: [ETH_USD] }),
  ]);
  const [rQ, rW] = token0.toLowerCase() === dep.QUSD!.toLowerCase() ? [r0, r1] : [r1, r0];
  const p = Number(formatEther(poolPrice(rQ, rW, feed.price)));
  return [Math.abs(p - 1) < 0.02, `qUSD at $${p.toFixed(4)} on the market pool`];
});

await check('site', async () => {
  const [page, book] = await Promise.all([fetch(site), fetch(new URL('deployment.json', site))]);
  const served = (await book.json()) as { VaultEngine?: string };
  const current = served.VaultEngine?.toLowerCase() === dep.VaultEngine.toLowerCase();
  return [page.ok && current, `HTTP ${page.status}, ${current ? 'current' : 'wrong'} contract addresses`];
});

// Not failures: decisions that wait for the council.
const count = await pub.readContract({ ...gov, functionName: 'proposalCount' });
for (let id = count > 10n ? count - 10n : 0n; id < count; id++) {
  const p = await pub.readContract({ ...gov, functionName: 'proposal', args: [id] });
  if (p.status === 1 && now < Number(p.createdAt) + 3 * DAY) print(`note  proposal #${id} waits for the council`);
  if (p.status === 2 && now >= Number(p.eta) && now < Number(p.eta) + 7 * DAY) print(`note  proposal #${id} can be executed`);
}

if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.map((l) => `    ${l}\n`).join(''));
if (failed) {
  console.log(`${failed} check(s) failed`);
  process.exit(1);
}

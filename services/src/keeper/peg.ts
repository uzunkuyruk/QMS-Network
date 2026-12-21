/**
 * Peg arbitrage for the qUSD/tWETH market pool, the trade any arbitrageur would make:
 *  - qUSD below $1 in the pool: buy qUSD with tWETH until the pool is back at $1, then redeem
 *    that qUSD at face value against the riskiest healthy vault (the redemption floor), which
 *    returns more tWETH than the trade cost;
 *  - qUSD above $1: mint qUSD 1:1 through the PSM with tUSDC and sell it into the pool until
 *    the pool is back at $1.
 * Each trade is sized off-chain with the pool's own formula and sent with a slippage bound.
 * On testnet the keeper tops up tWETH and tUSDC from the faucets when it runs low.
 *
 * Env: [PEG_BAND_BPS=30] act only outside this band around $1,
 *      [PEG_MAX_USD=5000] largest trade, [PEG_REDEEM=1] close below-peg trades by redemption.
 */
import { maxUint256, type Account, type Address, type PublicClient, type WalletClient } from 'viem';
import {
  ConstantProductPoolAbi,
  HybridOracleAbi,
  QUSDAbi,
  TestTokenAbi,
  TestWETHAbi,
  VaultEngineAbi,
} from '../abi.js';
import { env, ETH_USD, type Deployment } from '../config.js';
import { vaultOwners, vaultStates } from './scan.js';

const WAD = 10n ** 18n;
const BPS = 10_000n;
const POOL_FEE_BPS = 30n;

type Send = (address: Address, abi: any, fn: string, args: readonly unknown[]) => Promise<{ result: any; hash: string; status: string }>;
type Log = (msg: string, extra?: Record<string, unknown>) => void;

export interface PegCtx {
  pub: PublicClient;
  wallet: WalletClient;
  account: Account;
  dep: Deployment;
  send: Send;
  log: Log;
  fromBlock: bigint;
}

/** Output of the pool for `amountIn`, exactly as ConstantProductPool.getAmountOut. */
export function amountOut(amountIn: bigint, rIn: bigint, rOut: bigint): bigint {
  const inWithFee = amountIn * (BPS - POOL_FEE_BPS);
  return (inWithFee * rOut) / (rIn * BPS + inWithFee);
}

/** qUSD price in USD (WAD) implied by the reserves and the ETH price. */
export const poolPrice = (rQ: bigint, rW: bigint, eth: bigint) => (rW * eth) / rQ;

/**
 * The input that brings the pool price as close to $1 as possible without crossing it.
 * `wethIn` true: tWETH in, qUSD out (raises the price); false: qUSD in (lowers it).
 */
export function sizeTrade(rQ: bigint, rW: bigint, eth: bigint, wethIn: boolean, cap: bigint): bigint {
  const after = (x: bigint) => {
    if (wethIn) {
      const out = amountOut(x, rW, rQ);
      return poolPrice(rQ - out, rW + x, eth);
    }
    const out = amountOut(x, rQ, rW);
    return poolPrice(rQ + x, rW - out, eth);
  };
  const ok = (x: bigint) => (wethIn ? after(x) <= WAD : after(x) >= WAD);
  let lo = 0n;
  let hi = cap;
  if (ok(hi)) return hi;
  for (let i = 0; i < 128 && hi - lo > 1n; i++) {
    const mid = (lo + hi) / 2n;
    if (ok(mid)) lo = mid;
    else hi = mid;
  }
  return lo;
}

async function balance(ctx: PegCtx, token: Address) {
  return ctx.pub.readContract({ address: token, abi: QUSDAbi, functionName: 'balanceOf', args: [ctx.account.address] }) as Promise<bigint>;
}

async function approve(ctx: PegCtx, token: Address, spender: Address, amount: bigint) {
  const a = (await ctx.pub.readContract({
    address: token,
    abi: QUSDAbi,
    functionName: 'allowance',
    args: [ctx.account.address, spender],
  })) as bigint;
  if (a < amount) await ctx.send(token, QUSDAbi, 'approve', [spender, maxUint256]);
}

/** Draws from a testnet faucet; false while its daily limit applies. */
async function drip(ctx: PegCtx, token: Address, abi: any): Promise<boolean> {
  try {
    const r = await ctx.send(token, abi, 'faucet', []);
    ctx.log('faucet', { token, tx: r.hash });
    return true;
  } catch {
    return false;
  }
}

/** Redeems `amount` qUSD against the lowest-ratio healthy vault other than the keeper's. */
async function redeem(ctx: PegCtx, amount: bigint) {
  const { pub, dep, account } = ctx;
  const engine = dep.VaultEngine;
  const token = dep.TestWETH;
  const c = (await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'collateral', args: [token] })) as any;
  const owners = (await vaultOwners(pub, engine, token, ctx.fromBlock, dep.explorerApi)).filter(
    (o) => o.toLowerCase() !== account.address.toLowerCase(),
  );
  const targets = (await vaultStates(pub, engine, token, owners))
    .filter((v) => v.debt > 0n && v.ratioBps >= BigInt(c.liquidationRatioBps))
    .sort((a, b) => (a.ratioBps < b.ratioBps ? -1 : 1));
  const minDebt = BigInt(c.minDebt);
  for (const v of targets) {
    // A partial redemption must leave at least the minimum debt in the vault.
    const amt = amount >= v.debt ? v.debt : v.debt - amount >= minDebt ? amount : v.debt - minDebt;
    if (amt <= 0n) continue;
    try {
      const r = await ctx.send(engine, VaultEngineAbi, 'redeem', [token, v.owner, amt, 0n, account.address]);
      ctx.log('peg: redeemed', { owner: v.owner, ratioBps: v.ratioBps, qusd: r.result[0], tWETH: r.result[1], tx: r.hash });
      amount -= r.result[0] as bigint;
      if (amount <= 0n) return;
    } catch (e) {
      ctx.log('peg: redemption skipped', { owner: v.owner, error: String(e).slice(0, 200) });
    }
  }
}

export async function peg(ctx: PegCtx) {
  const { pub, dep } = ctx;
  if (!dep.Market || !dep.QUSD) return;
  const band = BigInt(env('PEG_BAND_BPS', '30'));
  const maxUsd = BigInt(env('PEG_MAX_USD', '5000')) * WAD;

  const f = (await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'feed', args: [ETH_USD] })) as any;
  const now = BigInt(Math.floor(Date.now() / 1000));
  if (f.frozen || f.price === 0n || now > BigInt(f.updatedAt) + BigInt(f.maxAge)) {
    ctx.log('peg: no fresh ETH price, skipping');
    return;
  }
  const eth = BigInt(f.price);
  const [t0, r0, r1] = await Promise.all([
    pub.readContract({ address: dep.Market, abi: ConstantProductPoolAbi, functionName: 'token0' }) as Promise<Address>,
    pub.readContract({ address: dep.Market, abi: ConstantProductPoolAbi, functionName: 'reserve0' }) as Promise<bigint>,
    pub.readContract({ address: dep.Market, abi: ConstantProductPoolAbi, functionName: 'reserve1' }) as Promise<bigint>,
  ]);
  const qIs0 = t0.toLowerCase() === dep.QUSD.toLowerCase();
  const [rQ, rW] = qIs0 ? [r0, r1] : [r1, r0];
  const p = poolPrice(rQ, rW, eth);
  const dev = p > WAD ? p - WAD : WAD - p;
  if (dev * BPS <= band * WAD) return;

  if (p < WAD) {
    // Below the peg: tWETH in, qUSD out.
    let have = await balance(ctx, dep.TestWETH);
    const cap = (maxUsd * WAD) / eth;
    let x = sizeTrade(rQ, rW, eth, true, cap);
    if (have < x && (await drip(ctx, dep.TestWETH, TestWETHAbi))) have = await balance(ctx, dep.TestWETH);
    if (have < x) x = have;
    if (x === 0n) return void ctx.log('peg: below $1 but no tWETH to trade', { price: p });
    const out = amountOut(x, rW, rQ);
    await approve(ctx, dep.TestWETH, dep.Market, x);
    const r = await ctx.send(dep.Market, ConstantProductPoolAbi, 'swap', [dep.TestWETH, x, (out * 995n) / 1000n, ctx.account.address]);
    ctx.log('peg: bought qUSD below $1', { priceBefore: p, tWETHIn: x, qusdOut: r.result, tx: r.hash });
    if (env('PEG_REDEEM', '1') !== '0') await redeem(ctx, r.result as bigint);
  } else {
    // Above the peg: qUSD in, tWETH out. qUSD comes from the PSM at 1:1.
    const cap = maxUsd;
    const x = sizeTrade(rQ, rW, eth, false, cap);
    let have = await balance(ctx, dep.QUSD);
    if (have < x && dep.TestUSDC) {
      const dec = Number(await pub.readContract({ address: dep.TestUSDC, abi: TestTokenAbi, functionName: 'decimals' }));
      const scale = 10n ** BigInt(18 - dec);
      const fee = BigInt((await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'psmFeeBps' })) as number);
      const need = x - have;
      let gem = ((need * BPS) / (BPS - fee) + scale - 1n) / scale + 1n;
      let usdc = await balance(ctx, dep.TestUSDC);
      if (usdc < gem && (await drip(ctx, dep.TestUSDC, TestTokenAbi))) usdc = await balance(ctx, dep.TestUSDC);
      if (usdc < gem) gem = usdc;
      if (gem > 0n) {
        await approve(ctx, dep.TestUSDC, dep.VaultEngine, gem);
        const m = await ctx.send(dep.VaultEngine, VaultEngineAbi, 'psmSell', [gem, ctx.account.address]);
        ctx.log('peg: minted qUSD through the PSM', { tUSDC: gem, qusd: m.result, tx: m.hash });
      }
      have = await balance(ctx, dep.QUSD);
    }
    const amt = have < x ? have : x;
    if (amt === 0n) return void ctx.log('peg: above $1 but no qUSD to sell', { price: p });
    const out = amountOut(amt, rQ, rW);
    await approve(ctx, dep.QUSD, dep.Market, amt);
    const r = await ctx.send(dep.Market, ConstantProductPoolAbi, 'swap', [dep.QUSD, amt, (out * 995n) / 1000n, ctx.account.address]);
    ctx.log('peg: sold qUSD above $1', { priceBefore: p, qusdIn: amt, tWETHOut: r.result, tx: r.hash });
  }
  const [a0, a1] = await Promise.all([
    pub.readContract({ address: dep.Market, abi: ConstantProductPoolAbi, functionName: 'reserve0' }) as Promise<bigint>,
    pub.readContract({ address: dep.Market, abi: ConstantProductPoolAbi, functionName: 'reserve1' }) as Promise<bigint>,
  ]);
  const [q, w] = qIs0 ? [a0, a1] : [a1, a0];
  ctx.log('peg: pool price now', { price: poolPrice(q, w, eth) });
}

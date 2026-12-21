/**
 * Keeper. For every collateral it watches each vault and:
 *  - liquidates vaults below the liquidation ratio, with its own qUSD first and otherwise
 *    through the StabilityPool (anyone may trigger a pool liquidation; the bonus goes to the
 *    pool's depositors);
 *  - keeps the market pool at $1 by arbitrage (see peg.ts);
 *  - after a global shutdown, settles every vault at the final price and then fixes the cash
 *    ratio, so qUSD holders can cash out.
 *
 * Env: RPC_URL, DEPLOYMENT, KEEPER_KEY, [POLL=15], [FROM_BLOCK=0], [PEG=1], [ONCE=0] (one pass, then exit), and peg.ts's
 */
import { maxUint256, type Address } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { QUSDAbi, StabilityPoolAbi, VaultEngineAbi } from '../abi.js';
import { clients, withHeadroom } from '../chain.js';
import { env, envHex, loadDeployment } from '../config.js';
import { peg } from './peg.js';
import { vaultOwners, vaultStates } from './scan.js';

const dep = loadDeployment();
const account = privateKeyToAccount(envHex('KEEPER_KEY'));
const { pub, wallet } = clients(account);
const poll = Number(env('POLL', '15')) * 1000;
const fromBlock = BigInt(env('FROM_BLOCK', String(dep.fromBlock ?? 0)));
const engine = dep.VaultEngine;

const log = (msg: string, extra: Record<string, unknown> = {}) =>
  console.log(JSON.stringify({ t: new Date().toISOString(), svc: 'keeper', msg, ...extra }, (_, v) => (typeof v === 'bigint' ? v.toString() : v)));

async function send(address: Address, abi: any, functionName: string, args: readonly unknown[]) {
  const { request, result } = await pub.simulateContract({ account, address, abi, functionName, args } as any);
  const gas = withHeadroom(await pub.estimateContractGas({ account, address, abi, functionName, args } as any));
  const hash = await wallet!.writeContract({ ...(request as any), gas });
  const rc = await pub.waitForTransactionReceipt({ hash });
  return { result: result as any, hash, status: rc.status };
}

async function collaterals(): Promise<Address[]> {
  const n = await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'collateralCount' });
  return Promise.all(
    Array.from({ length: Number(n) }, (_, i) =>
      pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'collateralTokens', args: [BigInt(i)] }),
    ),
  );
}

async function liquidations(token: Address, qusd: Address) {
  const c = await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'collateral', args: [token] });
  const owners = await vaultOwners(pub, engine, token, fromBlock, dep.explorerApi);
  const states = await vaultStates(pub, engine, token, owners);
  const unsafe = states
    .filter((s) => s.debt > 0n && s.ratioBps < BigInt(c.liquidationRatioBps))
    .sort((a, b) => (b.debt > a.debt ? 1 : -1)); // largest first
  for (const v of unsafe) {
    const own = await pub.readContract({ address: qusd, abi: QUSDAbi, functionName: 'balanceOf', args: [account.address] });
    try {
      if (own > 0n) {
        const r = await send(engine, VaultEngineAbi, 'liquidate', [token, v.owner, own < maxUint256 ? own : maxUint256, account.address]);
        log('liquidated', { token, owner: v.owner, ratioBps: v.ratioBps, repaid: r.result[0], seized: r.result[1], tx: r.hash, status: r.status });
      } else if (dep.StabilityPool) {
        const r = await send(dep.StabilityPool, StabilityPoolAbi, 'liquidate', [token, v.owner]);
        log('pool liquidated', { token, owner: v.owner, ratioBps: v.ratioBps, repaid: r.result[0], seized: r.result[1], tx: r.hash, status: r.status });
      } else {
        log('no qUSD to liquidate with', { token, owner: v.owner });
      }
    } catch (e) {
      log('liquidation skipped', { token, owner: v.owner, error: String(e).slice(0, 300) });
    }
  }
}

async function windDown(tokens: Address[]) {
  if (await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'cashReady' })) return;
  let open = 0;
  for (const token of tokens) {
    if ((await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'finalPrice', args: [token] })) === 0n) {
      try {
        const r = await send(engine, VaultEngineAbi, 'fixPrice', [token]);
        log('final price fixed', { token, tx: r.hash });
      } catch (e) {
        log('final price not available yet', { token, error: String(e).slice(0, 200) });
        open++;
        continue;
      }
    }
    const owners = await vaultOwners(pub, engine, token, fromBlock, dep.explorerApi);
    for (const owner of owners) {
      const [, norm] = await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'vaults', args: [token, owner] });
      if (norm === 0n) continue;
      try {
        const r = await send(engine, VaultEngineAbi, 'settleVault', [token, owner]);
        log('vault settled', { token, owner, tx: r.hash });
      } catch (e) {
        open++;
        log('settle failed', { token, owner, error: String(e).slice(0, 200) });
      }
    }
  }
  if (open === 0) {
    const r = await send(engine, VaultEngineAbi, 'fixCash', []);
    log('cash ready', { tx: r.hash });
  }
}

async function tick() {
  const tokens = await collaterals();
  if ((await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'shutdownAt' })) !== 0n) {
    await windDown(tokens);
    return;
  }
  const qusd = dep.QUSD ?? (await pub.readContract({ address: engine, abi: VaultEngineAbi, functionName: 'qusd' }));
  for (const token of tokens) await liquidations(token, qusd);
  if (env('PEG', '1') !== '0') {
    try {
      await peg({ pub: pub as any, wallet: wallet!, account, dep, send, log, fromBlock });
    } catch (e) {
      log('peg failed', { error: String(e).slice(0, 300) });
    }
  }
}

log('starting', { keeper: account.address, engine });
if (env('ONCE', '0') === '1') {
  await tick();
  process.exit(0);
}
for (;;) {
  try {
    await tick();
  } catch (e) {
    log('tick failed', { error: String(e).slice(0, 300) });
  }
  await new Promise((r) => setTimeout(r, poll));
}

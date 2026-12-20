/**
 * Liquidation keeper. Watches every vault and liquidates those below the liquidation ratio,
 * paying with its own qUSD and receiving the collateral plus the bonus.
 *
 * Env: RPC_URL, DEPLOYMENT, KEEPER_KEY, [POLL=15], [FROM_BLOCK=0]
 */
import { maxUint256 } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { QUSDAbi, VaultEngineAbi } from '../abi.js';
import { clients } from '../chain.js';
import { env, envHex, loadDeployment } from '../config.js';
import { vaultOwners, vaultStates } from './scan.js';

const dep = loadDeployment();
const account = privateKeyToAccount(envHex('KEEPER_KEY'));
const { pub, wallet } = clients(account);
const poll = Number(env('POLL', '15')) * 1000;
const fromBlock = BigInt(env('FROM_BLOCK', String(dep.fromBlock ?? 0)));
const token = dep.TestWETH;

const log = (msg: string, extra: Record<string, unknown> = {}) =>
  console.log(JSON.stringify({ t: new Date().toISOString(), svc: 'keeper', msg, ...extra }, (_, v) => (typeof v === 'bigint' ? v.toString() : v)));

async function tick() {
  const qusd = dep.QUSD ?? (await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'qusd' }));
  const c = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [token] });
  const owners = await vaultOwners(pub, dep.VaultEngine, token, fromBlock, dep.explorerApi);
  const states = await vaultStates(pub, dep.VaultEngine, token, owners);
  const unsafe = states
    .filter((s) => s.debt > 0n && s.ratioBps < BigInt(c.liquidationRatioBps))
    .sort((a, b) => (b.debt > a.debt ? 1 : -1)); // largest first
  if (unsafe.length === 0) return;

  let balance = await pub.readContract({ address: qusd, abi: QUSDAbi, functionName: 'balanceOf', args: [account.address] });
  for (const v of unsafe) {
    if (balance === 0n) {
      log('out of qUSD', { pending: unsafe.length });
      return;
    }
    try {
      const { request, result } = await pub.simulateContract({
        account,
        address: dep.VaultEngine,
        abi: VaultEngineAbi,
        functionName: 'liquidate',
        args: [token, v.owner, balance < maxUint256 ? balance : maxUint256, account.address],
      });
      const hash = await wallet!.writeContract(request);
      const rc = await pub.waitForTransactionReceipt({ hash });
      balance -= result[0];
      log('liquidated', { owner: v.owner, ratioBps: v.ratioBps, repaid: result[0], seized: result[1], tx: hash, status: rc.status });
    } catch (e) {
      log('liquidation skipped', { owner: v.owner, error: String(e).slice(0, 300) });
    }
  }
}

log('starting', { keeper: account.address, engine: dep.VaultEngine });
for (;;) {
  try {
    await tick();
  } catch (e) {
    log('tick failed', { error: String(e).slice(0, 300) });
  }
  await new Promise((r) => setTimeout(r, poll));
}

import {
  createPublicClient,
  createWalletClient,
  custom,
  formatEther,
  http,
  keccak256,
  maxUint256,
  parseAbiItem,
  parseEther,
  toBytes,
  type Address,
  type EIP1193Provider,
  type PublicClient,
  type WalletClient,
} from 'viem';
import { HybridOracleAbi, QUSDAbi, RiskGovernorAbi, TestWETHAbi, VaultEngineAbi } from './abi';
import { chainOf, loadDeployment, type Deployment } from './net';
import { findLogs } from './logs';
import { verifyLatest } from './verify';

declare global {
  interface Window {
    ethereum?: EIP1193Provider;
  }
}

const ETH_USD = keccak256(toBytes('ETH/USD'));
const PARAMS = ['Min. collateral ratio', 'Liquidation ratio', 'Liquidation bonus', 'Debt ceiling', 'Min. debt', 'Stability fee'];
const STATUS = ['None', 'Proposed', 'Approved', 'Executed', 'Cancelled'];
const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;

const fmt = (x: bigint, d = 2) => Number(formatEther(x)).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
const pct = (bps: number | bigint) => `${(Number(bps) / 100).toFixed(Number(bps) % 100 ? 1 : 0)}%`;
const usd = (x: bigint) => `$${fmt(x)}`;
const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;
const feeApr = (ray: bigint) => Math.expm1(Math.log1p(Number(ray - 10n ** 27n) / 1e27) * 31_536_000);

let dep: Deployment;
let pub: PublicClient;
let wallet: WalletClient | undefined;
let me: Address | undefined;
let op: 'deposit' | 'borrow' | 'repay' | 'withdraw' = 'deposit';
let price = 0n;

function setCheck(id: string, state: 'ok' | 'fail' | 'pending', note?: string) {
  const el = $(id);
  el.className = `check ${state}`;
  if (note) el.title = note;
}

async function refreshOracle() {
  try {
    const [p, updatedAt] = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'getPrice', args: [ETH_USD] });
    price = p;
    $('price').textContent = usd(p);
    const age = Math.max(0, Math.floor(Date.now() / 1000) - Number(updatedAt));
    const [round, threshold, signers] = await Promise.all([
      pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'lastRound' }),
      pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'threshold' }),
      pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'signerCount' }),
    ]);
    $('feedline').textContent = `round ${round} · updated ${age < 120 ? `${age}s` : `${Math.round(age / 60)} min`} ago · ${threshold}-of-${signers} hybrid signers`;
  } catch (e) {
    const frozen = String(e).includes('FeedIsFrozen');
    $('price').textContent = frozen ? 'frozen' : 'unavailable';
    $('feedline').textContent = frozen
      ? 'A move larger than the band is waiting for a second, independent confirmation.'
      : 'No fresh signed price: borrowing and liquidations are paused until one arrives.';
  }
  try {
    setCheck('chk-ecdsa', 'pending');
    setCheck('chk-mldsa', 'pending');
    setCheck('chk-final', 'pending');
    const v = await verifyLatest(pub, dep.HybridOracle, ETH_USD, { deployBlock: dep.fromBlock === undefined ? undefined : BigInt(dep.fromBlock), explorerApi: dep.explorerApi });
    if (!v) return;
    const ecdsa = v.signers.every((s) => s.ecdsa);
    const mldsa = v.signers.every((s) => s.mldsa === true);
    setCheck('chk-ecdsa', ecdsa ? 'ok' : 'fail', `round ${v.round}, tx ${v.txHash}`);
    setCheck('chk-mldsa', mldsa ? 'ok' : v.signers.some((s) => s.mldsa === 'no-key') ? 'pending' : 'fail', `round ${v.round}`);
    setCheck('chk-final', v.finalized ? 'ok' : 'pending', `block ${v.block}`);
    $('verifynote').textContent = `Round ${v.round} (block ${v.block}): both signatures of ${v.signers.length} signer(s) re-verified in this browser.`;
  } catch (e) {
    $('verifynote').textContent = `Verification unavailable: ${String(e).slice(0, 120)}`;
  }
}

async function refreshSystem() {
  const c = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [dep.TestWETH] });
  const [supply, totalDebt, surplus, bad] = await Promise.all([
    pub.readContract({ address: dep.QUSD, abi: QUSDAbi, functionName: 'totalSupply' }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'totalDebt', args: [dep.TestWETH] }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'surplus' }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'badDebt' }),
  ]);
  $('s-supply').textContent = fmt(supply);
  $('s-coll').textContent = `${fmt(c.totalCollateral, 3)} tWETH`;
  $('s-ratio').textContent = totalDebt && price ? pct((c.totalCollateral * price * 10_000n) / 10n ** 18n / totalDebt) : '—';
  $('s-util').textContent = c.debtCeiling ? `${((Number(totalDebt) / Number(c.debtCeiling)) * 100).toFixed(1)}%` : '—';
  $('s-util').title = `ceiling ${fmt(c.debtCeiling, 0)} qUSD`;
  $('s-surplus').textContent = fmt(surplus);
  $('s-bad').textContent = fmt(bad);
  $('p-mcr').textContent = pct(c.minCollateralRatioBps);
  $('p-lr').textContent = pct(c.liquidationRatioBps);
  $('p-bonus').textContent = pct(c.liquidationBonusBps);
  $('p-fee').textContent = `${(feeApr(c.stabilityFee) * 100).toFixed(2)}% APR`;
  return c;
}

async function refreshVault(c: Awaited<ReturnType<typeof refreshSystem>>) {
  if (!me) return;
  const [[coll], debt, bal, qbal] = await Promise.all([
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'vaults', args: [dep.TestWETH, me] }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'debtOf', args: [dep.TestWETH, me] }),
    pub.readContract({ address: dep.TestWETH, abi: TestWETHAbi, functionName: 'balanceOf', args: [me] }),
    pub.readContract({ address: dep.QUSD, abi: QUSDAbi, functionName: 'balanceOf', args: [me] }),
  ]);
  const value = (coll * price) / 10n ** 18n;
  const ratio = debt ? (value * 10_000n) / debt : 0n;
  $('v-coll').textContent = `${fmt(coll, 4)} tWETH`;
  $('v-debt').textContent = `${fmt(debt)} qUSD`;
  $('v-ratio').textContent = debt ? pct(ratio) : '—';
  $('v-liq').textContent = debt && coll ? usd((debt * BigInt(c.liquidationRatioBps) * 10n ** 18n) / 10_000n / coll) : '—';
  const max = (value * 10_000n) / BigInt(c.minCollateralRatioBps);
  $('v-max').textContent = `${fmt(max > debt ? max - debt : 0n)} qUSD`;
  $('v-wallet').textContent = `${fmt(bal, 3)} tWETH · ${fmt(qbal)} qUSD`;
  const bar = $('v-bar');
  const r = Number(ratio);
  bar.style.width = debt ? `${Math.min(100, (r / 30_000) * 100)}%` : '0';
  bar.style.background = r < c.liquidationRatioBps ? 'var(--bad)' : r < c.minCollateralRatioBps ? 'var(--warn)' : 'var(--ok)';
}

async function refreshGovernance() {
  const n = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposalCount' });
  const event = parseAbiItem('event ParamProposed(uint256 indexed id, address indexed token, uint8 indexed param, uint256 value, bytes32 reportHash, string reportURI)');
  const logs = await findLogs(pub, { address: dep.RiskGovernor, event, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi }).catch(() => []);
  const uri = new Map(logs.map((l) => [l.args.id!, l.args.reportURI!]));
  const rows: string[] = [];
  for (let i = n; i-- > 0n && rows.length < 10; ) {
    const p = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposal', args: [i] });
    const v = p.param === 5 ? `${(feeApr(p.value) * 100).toFixed(2)}% APR` : p.param === 3 || p.param === 4 ? `${fmt(p.value, 0)} qUSD` : pct(p.value);
    const st = STATUS[p.status]!;
    const eta = p.eta ? new Date(Number(p.eta) * 1000).toLocaleString() : '—';
    const u = uri.get(i);
    const link = u && u.startsWith('http') ? `<a href="${u}" target="_blank" rel="noopener"><code>${p.reportHash.slice(0, 10)}…</code></a>` : `<code title="${u ?? ''}">${p.reportHash.slice(0, 10)}…</code>`;
    rows.push(`<tr><td class="mono">${i}</td><td>${PARAMS[p.param]}</td><td class="mono">→ ${v}</td><td><span class="st ${st}">${st}</span></td><td class="small">${eta}</td><td>${link}</td></tr>`);
  }
  $('props').innerHTML = rows.join('') || '<tr><td colspan="6" class="muted">No proposals yet.</td></tr>';
}

async function refresh() {
  await refreshOracle();
  const c = await refreshSystem();
  await refreshVault(c);
  await refreshGovernance();
}

async function connect() {
  if (!window.ethereum) {
    $('status').textContent = 'No browser wallet found.';
    return;
  }
  const chain = chainOf(dep);
  wallet = createWalletClient({ chain, transport: custom(window.ethereum) });
  [me] = await wallet.requestAddresses();
  try {
    await wallet.switchChain({ id: chain.id });
  } catch {
    await wallet.addChain({ chain });
  }
  $('connect').textContent = short(me!);
  await refresh();
}

async function tx(label: string, fn: () => Promise<`0x${string}`>) {
  const s = $('status');
  try {
    s.textContent = `${label}: confirm in your wallet…`;
    const hash = await fn();
    s.textContent = `${label}: waiting for the block…`;
    const rc = await pub.waitForTransactionReceipt({ hash });
    s.textContent = `${label}: ${rc.status === 'success' ? 'done' : 'reverted'}`;
  } catch (e) {
    s.textContent = `${label} failed: ${(e as Error).message.split('\n')[0]}`;
  } finally {
    await refresh();
  }
}

async function act(amountText: string) {
  if (!wallet || !me) return connect();
  const amount = parseEther(amountText || '0');
  if (amount === 0n) return;
  const w = { account: me, chain: chainOf(dep) } as const;
  if (op === 'deposit') {
    const allowance = await pub.readContract({ address: dep.TestWETH, abi: TestWETHAbi, functionName: 'allowance', args: [me, dep.VaultEngine] });
    if (allowance < amount) await tx('Approve', () => wallet!.writeContract({ ...w, address: dep.TestWETH, abi: TestWETHAbi, functionName: 'approve', args: [dep.VaultEngine, maxUint256] }));
    return tx('Deposit', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'deposit', args: [dep.TestWETH, amount, me!] }));
  }
  if (op === 'borrow') return tx('Borrow', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'borrow', args: [dep.TestWETH, amount, me!] }));
  if (op === 'repay') return tx('Repay', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'repay', args: [dep.TestWETH, me!, amount] }));
  return tx('Withdraw', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'withdraw', args: [dep.TestWETH, amount, me!] }));
}

async function main() {
  dep = await loadDeployment();
  const chain = chainOf(dep);
  pub = createPublicClient({ chain, transport: http(dep.rpc) });
  $('net').textContent = `${chain.name} · ${chain.id}`;

  const link = (name: string, a: Address) =>
    dep.explorer ? `<a href="${dep.explorer}/address/${a}" target="_blank" rel="noopener">${name} ${short(a)}</a>` : `<span>${name} ${short(a)}</span>`;
  $('contracts').innerHTML = [
    link('qUSD', dep.QUSD),
    link('VaultEngine', dep.VaultEngine),
    link('HybridOracle', dep.HybridOracle),
    link('RiskGovernor', dep.RiskGovernor),
    link('MLDSA44Verifier', dep.MLDSA44Verifier),
    link('tWETH', dep.TestWETH),
  ].join('');

  $('connect').onclick = () => void connect();
  $('faucet').onclick = () => {
    if (!wallet || !me) return void connect();
    void tx('Faucet', () => wallet!.writeContract({ account: me!, chain, address: dep.TestWETH, abi: TestWETHAbi, functionName: 'faucet' }));
  };
  for (const b of $('tabs').querySelectorAll('button')) {
    b.onclick = () => {
      op = b.dataset.op as typeof op;
      $('tabs').querySelectorAll('button').forEach((x) => x.classList.toggle('on', x === b));
      $('go').textContent = b.textContent;
      $('unit').textContent = op === 'deposit' || op === 'withdraw' ? 'tWETH' : 'qUSD';
    };
  }
  $<HTMLFormElement>('act').onsubmit = (e) => {
    e.preventDefault();
    void act($<HTMLInputElement>('amount').value.trim());
  };

  await refresh();
  setInterval(() => void refresh(), 20_000);
}

main().catch((e) => {
  $('feedline').textContent = String(e);
});

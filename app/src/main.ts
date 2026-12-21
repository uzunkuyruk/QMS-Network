import './style.css';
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
  type Hex,
  type PublicClient,
  type WalletClient,
} from 'viem';
import { HybridOracleAbi, QUSDAbi, RiskGovernorAbi, TestWETHAbi, VaultEngineAbi } from './abi';
import { chainOf, loadDeployment, type Deployment } from './net';
import { findLogs } from './logs';
import { latestUpdate, verifyUpdate, type UpdateRef } from './verify';

declare global {
  interface Window {
    ethereum?: EIP1193Provider & { on?: (e: string, f: (...a: unknown[]) => void) => void };
  }
}

const ETH_USD = keccak256(toBytes('ETH/USD'));
const PRICE_UPDATED = parseAbiItem('event PriceUpdated(bytes32 indexed feedId, uint256 price, uint64 timestamp, uint64 round)');
const PARAM_PROPOSED = parseAbiItem('event ParamProposed(uint256 indexed id, address indexed token, uint8 indexed param, uint256 value, bytes32 reportHash, string reportURI)');
const PARAMS = ['Min. collateral ratio', 'Liquidation ratio', 'Liquidation bonus', 'Debt ceiling', 'Min. debt', 'Stability fee'];
const STATUS = ['None', 'Proposed', 'Approved', 'Executed', 'Cancelled'];
const WAD = 10n ** 18n;

// ------------------------------------------------------------------ helpers

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;
const set = (id: string, text: string) => {
  const el = $(id);
  el.textContent = text;
  el.classList.remove('skel');
};
const num = (x: bigint, d = 2) => Number(formatEther(x)).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
const usd = (x: bigint, d = 2) => `$${num(x, d)}`;
const pct = (bps: number | bigint) => `${(Number(bps) / 100).toFixed(Number(bps) % 100 ? 1 : 0)}%`;
const short = (a: string, n = 4) => `${a.slice(0, 2 + n)}…${a.slice(-n)}`;
const feeApr = (ray: bigint) => Math.expm1(Math.log1p(Number(ray - 10n ** 27n) / 1e27) * 31_536_000);
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const nowSec = () => Math.floor(Date.now() / 1000);

function ago(sec: number) {
  if (sec < 60) return `${Math.max(0, sec)} s`;
  if (sec < 3600) return `${Math.floor(sec / 60)} min`;
  if (sec < 86400) return `${Math.floor(sec / 3600)} h ${Math.floor((sec % 3600) / 60)} min`;
  return `${Math.floor(sec / 86400)} d ${Math.floor((sec % 86400) / 3600)} h`;
}

// ------------------------------------------------------------------ state

type Op = 'deposit' | 'borrow' | 'repay' | 'withdraw';
type FeedState = 'live' | 'stale' | 'frozen' | 'unknown';
interface Round { round: bigint; price: bigint; timestamp: bigint; block: bigint; tx: Hex }

let dep: Deployment;
let pub: PublicClient;
let wallet: WalletClient | undefined;
let me: Address | undefined;
let op: Op = 'deposit';

let price = 0n; // last signed price, fresh or not
let updatedAt = 0;
let maxAge = 3600;
let feedState: FeedState = 'unknown';
let lastRound = 0n;
let verifiedRound = -1n;
let history: Round[] = [];
let coll: Awaited<ReturnType<typeof readCollateral>> | undefined;
let pos = { coll: 0n, debt: 0n, weth: 0n, qusd: 0n };

const tx = (h: string) => (dep.explorer ? `${dep.explorer}/tx/${h}` : '#');
const addr = (a: string) => (dep.explorer ? `${dep.explorer}/address/${a}` : '#');
const blockUrl = (b: bigint) => (dep.explorer ? `${dep.explorer}/block/${b}` : '#');

// ------------------------------------------------------------------ chain head

async function loadHead() {
  try {
    const [head, fin] = await Promise.all([pub.getBlockNumber(), pub.getBlock({ blockTag: 'finalized' }).catch(() => undefined)]);
    $('block').textContent = `#${head.toLocaleString('en-US')}${fin?.number ? ` · fin #${fin.number.toLocaleString('en-US')}` : ''}`;
    $('net-dot').className = 'dot live';
  } catch {
    $('net-dot').className = 'dot warn';
  }
}

// ------------------------------------------------------------------ oracle

async function loadFeed() {
  const [f, round, threshold, signers] = await Promise.all([
    pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'feed', args: [ETH_USD] }),
    pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'lastRound' }),
    pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'threshold' }),
    pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'signerCount' }),
  ]);
  price = f.price;
  updatedAt = Number(f.updatedAt);
  maxAge = Number(f.maxAge) || 3600;
  lastRound = round;
  feedState = f.frozen ? 'frozen' : price === 0n || nowSec() > updatedAt + maxAge ? 'stale' : 'live';
  set('price', price ? usd(price) : '$—');
  $('pricesub').textContent = `round ${round} · ${threshold}-of-${signers} hybrid signer${signers === 1n ? '' : 's'}${f.frozen ? ` · pending ${usd(f.pendingPrice)}` : ''}`;
  renderFreshness();
}

function renderFreshness() {
  if (!updatedAt) return;
  const age = nowSec() - updatedAt;
  if (feedState !== 'frozen') feedState = age > maxAge ? 'stale' : 'live';
  const chip = $('state');
  chip.className = `chip ${feedState}`;
  chip.textContent = feedState;
  $('price').classList.toggle('stale', feedState !== 'live');
  const left = Math.max(0, maxAge - age);
  const bar = $('fresh-bar');
  bar.style.width = `${(left / maxAge) * 100}%`;
  bar.style.background = left < maxAge * 0.25 ? 'var(--amber)' : 'var(--mint)';
  $('fresh-text').textContent =
    feedState === 'frozen'
      ? 'Frozen: a move above the 10% band is waiting for a second signed confirmation.'
      : feedState === 'stale'
        ? `Last signed ${ago(age)} ago. Borrowing and liquidations are paused until the next signed price.`
        : `Signed ${ago(age)} ago · valid for another ${ago(left)}`;
  for (const id of ['m-live', 'm-stale']) $(id).classList.toggle('now', (id === 'm-live') === (feedState === 'live'));
  renderGuard();
}

async function loadHistory() {
  const logs = await findLogs(pub, { address: dep.HybridOracle, event: PRICE_UPDATED, args: { feedId: ETH_USD }, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi });
  history = logs
    .map((l) => ({ round: l.args.round!, price: l.args.price!, timestamp: l.args.timestamp!, block: l.blockNumber!, tx: l.transactionHash! }))
    .sort((a, b) => Number(a.round - b.round));
  renderRounds();
  renderSpark();
}

function renderRounds() {
  const rows = history
    .slice(-8)
    .reverse()
    .map((r) => {
      const t = new Date(Number(r.timestamp) * 1000);
      return `<tr><td>${r.round}</td><td>${usd(r.price)}</td><td title="${t.toISOString()}">${t.toLocaleString('en-GB', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' })}</td><td><a href="${blockUrl(r.block)}" target="_blank" rel="noopener">#${r.block.toLocaleString('en-US')}</a></td><td><a href="${tx(r.tx)}" target="_blank" rel="noopener">${short(r.tx, 6)} ↗</a></td></tr>`;
    });
  $('rounds').innerHTML = rows.join('') || '<tr><td colspan="5" class="dim">No signed rounds yet.</td></tr>';
}

function renderSpark() {
  const pts = history.slice(-48).map((r) => Number(formatEther(r.price)));
  const svg = $('spark');
  if (pts.length < 2) return void (svg.innerHTML = '');
  const lo = Math.min(...pts);
  const hi = Math.max(...pts);
  const pad = (hi - lo || hi * 0.001) * 0.15;
  const y = (v: number) => 60 - ((v - (lo - pad)) / (hi - lo + 2 * pad)) * 56;
  const x = (i: number) => (i / (pts.length - 1)) * 400;
  const line = pts.map((v, i) => `${i ? 'L' : 'M'}${x(i).toFixed(1)},${y(v).toFixed(1)}`).join('');
  svg.innerHTML = `
    <defs><linearGradient id="sg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#7a5cff" stop-opacity=".35"/><stop offset="1" stop-color="#7a5cff" stop-opacity="0"/></linearGradient></defs>
    <path d="${line}L400,64L0,64Z" fill="url(#sg)"/>
    <path d="${line}" fill="none" stroke="#af9dff" stroke-width="1.5" vector-effect="non-scaling-stroke"/>`;
  $('spark-range').textContent = `last ${pts.length} · $${lo.toFixed(2)} – $${hi.toFixed(2)}`;
}

function setRow(id: string, state: 'ok' | 'fail' | 'pending', detail: string) {
  $(`chk-${id}`).className = `vrow ${state}`;
  $(`d-${id}`).innerHTML = detail;
}

async function verifyLatestRound() {
  const round = lastRound;
  const fromHistory = history.find((r) => r.round === round);
  const target: UpdateRef | undefined = fromHistory
    ? { blockNumber: fromHistory.block, transactionHash: fromHistory.tx }
    : await latestUpdate(pub, dep.HybridOracle, ETH_USD).catch(() => undefined);
  if (!target) return;
  verifiedRound = round;
  for (const id of ['ecdsa', 'mldsa', 'final']) setRow(id, 'pending', 'checking…');
  try {
    const t0 = performance.now();
    const v = await verifyUpdate(pub, dep.HybridOracle, target, { deployBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi });
    const ms = Math.round(performance.now() - t0);
    if (!v) throw new Error('update not found');
    const ecdsa = v.signers.every((s) => s.ecdsa);
    const mldsa = v.signers.every((s) => s.mldsa === true);
    const signer = v.signers[0];
    setRow('ecdsa', ecdsa ? 'ok' : 'fail', signer ? `<a href="${addr(signer.address)}" target="_blank" rel="noopener">${short(signer.address)}</a>` : '—');
    setRow('mldsa', mldsa ? 'ok' : v.signers.some((s) => s.mldsa === 'no-key') ? 'pending' : 'fail', mldsa ? `valid · ${ms} ms` : 'invalid');
    setRow('final', v.finalized ? 'ok' : 'pending', `<a href="${blockUrl(v.block)}" target="_blank" rel="noopener">#${v.block.toLocaleString('en-US')}</a>${v.finalized ? '' : ' · waiting'}`);
    $('verifynote').innerHTML = `Round ${v.round} · <a href="${tx(v.txHash)}" target="_blank" rel="noopener">${short(v.txHash, 6)} ↗</a> · checked by this page at ${new Date().toLocaleTimeString('en-GB')}`;
    if (!v.finalized) setTimeout(() => { verifiedRound = -1n; }, 15_000);
  } catch (e) {
    verifiedRound = -1n;
    for (const id of ['ecdsa', 'mldsa', 'final']) setRow(id, 'pending', 'retrying…');
    $('verifynote').textContent = `Verification will retry: ${String(e).slice(0, 100)}`;
  }
}

// ------------------------------------------------------------------ system and vault

function readCollateral() {
  return pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [dep.TestWETH] });
}

async function loadSystem() {
  const [c, supply, totalDebt, surplus, bad] = await Promise.all([
    readCollateral(),
    pub.readContract({ address: dep.QUSD, abi: QUSDAbi, functionName: 'totalSupply' }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'totalDebt', args: [dep.TestWETH] }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'surplus' }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'badDebt' }),
  ]);
  coll = c;
  const approx = feedState === 'live' ? '' : '≈';
  set('s-supply', num(supply));
  set('s-coll', `${num(c.totalCollateral, 3)} tWETH`);
  $('s-coll-usd').textContent = price ? `${approx}${usd((c.totalCollateral * price) / WAD, 0)}` : '';
  set('s-ratio', totalDebt && price ? `${approx}${pct((c.totalCollateral * price * 10_000n) / WAD / totalDebt)}` : '—');
  set('s-util', c.debtCeiling ? `${((Number(totalDebt) / Number(c.debtCeiling)) * 100).toFixed(2)}%` : '—');
  $('s-ceiling').textContent = `of ${num(c.debtCeiling, 0)} qUSD`;
  set('s-bad', num(bad));
  $('s-surplus').textContent = `fee surplus ${num(surplus)}`;
  set('p-mcr', pct(c.minCollateralRatioBps));
  set('p-lr', pct(c.liquidationRatioBps));
  set('p-bonus', pct(c.liquidationBonusBps));
  set('p-fee', `${(feeApr(c.stabilityFee) * 100).toFixed(2)}%`);
  $('g-liq-t').textContent = pct(c.liquidationRatioBps);
  $('g-min-t').textContent = pct(c.minCollateralRatioBps);
  placeMark('g-liq', c.liquidationRatioBps);
  placeMark('g-min', c.minCollateralRatioBps);
  renderVault();
}

const GAUGE_MAX = 40_000; // 400% fills the bar
function placeMark(id: string, bps: number) {
  const el = $(id);
  el.style.display = 'block';
  el.style.left = `${Math.min(100, (bps / GAUGE_MAX) * 100)}%`;
}

async function loadVault() {
  if (!me) return;
  const [[c], debt, weth, qusd] = await Promise.all([
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'vaults', args: [dep.TestWETH, me] }),
    pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'debtOf', args: [dep.TestWETH, me] }),
    pub.readContract({ address: dep.TestWETH, abi: TestWETHAbi, functionName: 'balanceOf', args: [me] }),
    pub.readContract({ address: dep.QUSD, abi: QUSDAbi, functionName: 'balanceOf', args: [me] }),
  ]);
  pos = { coll: c, debt, weth, qusd };
  renderVault();
}

const ratioOf = (c: bigint, d: bigint) => (d ? (((c * price) / WAD) * 10_000n) / d : 0n);
const maxBorrow = (c: bigint, d: bigint) => {
  if (!coll) return 0n;
  const cap = (((c * price) / WAD) * 10_000n) / BigInt(coll.minCollateralRatioBps);
  return cap > d ? cap - d : 0n;
};

function renderVault() {
  if (!me || !coll) return;
  const { coll: c, debt } = pos;
  const r = ratioOf(c, debt);
  $('v-ratio').textContent = debt ? pct(r) : c ? 'no debt' : '—';
  const bar = $('v-bar');
  bar.style.width = debt ? `${Math.min(100, (Number(r) / GAUGE_MAX) * 100)}%` : '0';
  bar.style.background = Number(r) < coll.liquidationRatioBps ? 'var(--red-700)' : Number(r) < coll.minCollateralRatioBps ? 'var(--amber)' : 'var(--mint-700)';
  $('v-coll').textContent = `${num(c, 4)} tWETH${price ? ` · ${usd((c * price) / WAD, 0)}` : ''}`;
  $('v-debt').textContent = `${num(debt)} qUSD`;
  $('v-liq').textContent = debt && c ? usd((debt * BigInt(coll.liquidationRatioBps) * WAD) / 10_000n / c) : '—';
  $('v-max').textContent = `${num(maxBorrow(c, debt))} qUSD`;
  $('v-wallet').textContent = `${num(pos.weth, 3)} tWETH · ${num(pos.qusd)} qUSD`;
  renderPreview();
}

// ------------------------------------------------------------------ action form

function amountInput(): bigint | undefined {
  const t = $<HTMLInputElement>('amount').value.trim();
  if (!t) return undefined;
  try {
    return parseEther(t);
  } catch {
    return undefined;
  }
}

function renderPreview() {
  const el = $('preview');
  const a = amountInput();
  if (!me || !coll) return void (el.textContent = me ? '' : 'Connect a wallet to open a vault. Test tokens are free.');
  if (a === undefined || a === 0n) return void (el.textContent = 'Enter an amount to preview the new ratio.');
  let { coll: c, debt: d } = pos;
  if (op === 'deposit') c += a;
  if (op === 'withdraw') c = c > a ? c - a : 0n;
  if (op === 'borrow') d += a;
  if (op === 'repay') d = d > a ? d - a : 0n;
  const before = pos.debt ? pct(ratioOf(pos.coll, pos.debt)) : '—';
  const after = d ? ratioOf(c, d) : 0n;
  const tooLow = (op === 'borrow' || op === 'withdraw') && d > 0n && after < BigInt(coll.minCollateralRatioBps);
  el.innerHTML = `Collateral ratio <b>${before}</b> → <b class="${tooLow ? 'bad' : ''}">${d ? pct(after) : 'no debt'}</b>${tooLow ? ` <span class="bad">· below the ${pct(coll.minCollateralRatioBps)} minimum, this would revert</span>` : ''}`;
}

function renderGuard() {
  const g = $('guard');
  const blocked = feedState !== 'live' && (op === 'borrow' || (op === 'withdraw' && pos.debt > 0n));
  g.hidden = !blocked;
  if (blocked)
    g.textContent =
      feedState === 'frozen'
        ? 'The oracle is frozen until a second signed price confirms a large move. Deposits and repayments still work.'
        : 'No fresh signed price, so the protocol fails closed: borrowing and withdrawing from a vault with debt are paused. Deposits and repayments still work.';
  const go = $<HTMLButtonElement>('go');
  go.disabled = !!me && blocked;
  go.textContent = me ? op : 'Connect wallet';
}

function selectOp(next: Op) {
  op = next;
  for (const b of $('tabs').querySelectorAll('button')) b.classList.toggle('on', b.dataset.op === op);
  $('unit').textContent = op === 'deposit' || op === 'withdraw' ? 'tWETH' : 'qUSD';
  renderGuard();
  renderPreview();
}

function fillMax() {
  if (!me || !coll) return;
  let v = 0n;
  if (op === 'deposit') v = pos.weth;
  if (op === 'repay') v = pos.debt < pos.qusd ? pos.debt : pos.qusd;
  if (op === 'borrow') v = (maxBorrow(pos.coll, pos.debt) * 999n) / 1000n;
  if (op === 'withdraw') {
    const locked = pos.debt && price ? (pos.debt * BigInt(coll.minCollateralRatioBps) * WAD) / 10_000n / price : 0n;
    const free = pos.coll > locked ? pos.coll - locked : 0n;
    v = pos.debt ? (free * 999n) / 1000n : pos.coll;
  }
  $<HTMLInputElement>('amount').value = formatEther(v);
  renderPreview();
}

// ------------------------------------------------------------------ governance and contracts

async function loadGovernance() {
  const n = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposalCount' });
  const logs = n ? await findLogs(pub, { address: dep.RiskGovernor, event: PARAM_PROPOSED, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi }).catch(() => []) : [];
  const uri = new Map(logs.map((l) => [l.args.id!, l.args.reportURI!]));
  const rows: string[] = [];
  for (let i = n; i-- > 0n && rows.length < 10; ) {
    const p = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposal', args: [i] });
    const v = p.param === 5 ? `${(feeApr(p.value) * 100).toFixed(2)}% APR` : p.param === 3 || p.param === 4 ? `${num(p.value, 0)} qUSD` : pct(p.value);
    const st = STATUS[p.status] ?? 'None';
    const eta = p.eta ? new Date(Number(p.eta) * 1000).toLocaleString('en-GB', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—';
    const u = uri.get(i);
    const h = `${p.reportHash.slice(0, 10)}…`;
    const link = u && /^https?:\/\//.test(u) ? `<a href="${esc(u)}" target="_blank" rel="noopener">${h} ↗</a>` : `<span title="${esc(u ?? '')}">${h}</span>`;
    rows.push(`<tr><td>${i}</td><td>${PARAMS[p.param] ?? p.param}</td><td>→ ${v}</td><td><span class="pill ${st}">${st}</span></td><td>${eta}</td><td>${link}</td></tr>`);
  }
  $('props').innerHTML =
    rows.join('') ||
    '<tr><td colspan="6" class="dim">No proposals yet. The risk agent proposes only when its measured risk calls for a change; today\'s parameters are within its targets.</td></tr>';
}

function renderContracts() {
  const items: [string, string, Address][] = [
    ['qUSD', 'The stablecoin: ERC-20 with permit', dep.QUSD],
    ['VaultEngine', 'Vaults, debt, fees and liquidations', dep.VaultEngine],
    ['HybridOracle', 'Price feed with hybrid signatures', dep.HybridOracle],
    ['RiskGovernor', 'Policy bounds, council and timelock', dep.RiskGovernor],
    ['MLDSA44Verifier', 'FIPS 204 ML-DSA-44 in Solidity', dep.MLDSA44Verifier],
    ['TestWETH', 'Test collateral with a faucet', dep.TestWETH],
  ];
  $('contract-list').innerHTML = items
    .map(([name, role, a]) => `<a class="contract" href="${addr(a)}" target="_blank" rel="noopener"><span class="mono-label">${name}</span><b>${role}</b><code>${a}</code>${dep.explorer ? '<span class="ver">✓ source verified ↗</span>' : ''}</a>`)
    .join('');
  ($('oracle-link') as HTMLAnchorElement).href = addr(dep.HybridOracle);
}

// ------------------------------------------------------------------ wallet

async function connect() {
  if (!window.ethereum) {
    $('status').innerHTML = 'No browser wallet found. Install MetaMask or Rabby, then reload.';
    return;
  }
  const chain = chainOf(dep);
  wallet = createWalletClient({ chain, transport: custom(window.ethereum) });
  try {
    [me] = await wallet.requestAddresses();
  } catch {
    $('status').textContent = 'Wallet connection was declined.';
    return;
  }
  try {
    await wallet.switchChain({ id: chain.id });
  } catch {
    await wallet.addChain({ chain }).catch(() => undefined);
  }
  window.ethereum.on?.('accountsChanged', (a) => {
    me = (a as Address[])[0];
    void onAccount();
  });
  window.ethereum.on?.('chainChanged', () => location.reload());
  await onAccount();
}

async function onAccount() {
  $('connect').innerHTML = me ? `${short(me)}` : 'Connect wallet <span aria-hidden="true">→</span>';
  $('who').textContent = me ? short(me) : 'not connected';
  renderGuard();
  await loadVault().catch(() => undefined);
}

async function send(label: string, fn: () => Promise<Hex>) {
  const s = $('status');
  try {
    s.textContent = `${label}: confirm in your wallet…`;
    const hash = await fn();
    s.innerHTML = `${label}: waiting for block · <a href="${tx(hash)}" target="_blank" rel="noopener">${short(hash, 6)} ↗</a>`;
    const rc = await pub.waitForTransactionReceipt({ hash });
    s.innerHTML = `${label}: ${rc.status === 'success' ? 'done' : 'reverted'} · <a href="${tx(hash)}" target="_blank" rel="noopener">${short(hash, 6)} ↗</a>`;
    return rc.status === 'success';
  } catch (e) {
    s.textContent = `${label} failed: ${(e as Error).message.split('\n')[0]}`;
    return false;
  } finally {
    await Promise.allSettled([loadVault(), loadSystem()]);
  }
}

async function act() {
  if (!wallet || !me) return connect();
  const amount = amountInput();
  if (!amount) return;
  const w = { account: me, chain: chainOf(dep) } as const;
  if (op === 'deposit') {
    const allowance = await pub.readContract({ address: dep.TestWETH, abi: TestWETHAbi, functionName: 'allowance', args: [me, dep.VaultEngine] });
    if (allowance < amount && !(await send('Approve tWETH', () => wallet!.writeContract({ ...w, address: dep.TestWETH, abi: TestWETHAbi, functionName: 'approve', args: [dep.VaultEngine, maxUint256] })))) return;
    await send('Deposit', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'deposit', args: [dep.TestWETH, amount, me!] }));
  } else if (op === 'borrow') {
    await send('Borrow', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'borrow', args: [dep.TestWETH, amount, me!] }));
  } else if (op === 'repay') {
    await send('Repay', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'repay', args: [dep.TestWETH, me!, amount] }));
  } else {
    await send('Withdraw', () => wallet!.writeContract({ ...w, address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'withdraw', args: [dep.TestWETH, amount, me!] }));
  }
  $<HTMLInputElement>('amount').value = '';
  renderPreview();
}

async function addToken() {
  if (!window.ethereum) return void ($('status').textContent = 'No browser wallet found.');
  await window.ethereum
    .request({ method: 'wallet_watchAsset', params: { type: 'ERC20', options: { address: dep.QUSD, symbol: 'qUSD', decimals: 18 } } } as never)
    .catch(() => undefined);
}

// ------------------------------------------------------------------ boot

const settle = (...ps: Promise<unknown>[]) => Promise.allSettled(ps);

async function main() {
  dep = await loadDeployment();
  const chain = chainOf(dep);
  pub = createPublicClient({ chain, transport: http(dep.rpc) });
  $('net').textContent = chain.name.toUpperCase();
  renderContracts();

  $('connect').onclick = () => void connect();
  $('faucet').onclick = () => {
    if (!wallet || !me) return void connect();
    void send('Faucet', () => wallet!.writeContract({ account: me!, chain, address: dep.TestWETH, abi: TestWETHAbi, functionName: 'faucet' }));
  };
  $('addtoken').onclick = () => void addToken();
  $('max').onclick = fillMax;
  $('amount').oninput = renderPreview;
  for (const b of $('tabs').querySelectorAll('button')) b.onclick = () => selectOp(b.dataset.op as Op);
  $<HTMLFormElement>('act').onsubmit = (e) => {
    e.preventDefault();
    void act();
  };
  renderGuard();
  renderPreview();

  // Each part loads on its own, so a slow history scan never blanks the numbers.
  void loadHead();
  await settle(loadHistory(), loadFeed());
  void verifyLatestRound();
  void settle(loadSystem(), loadGovernance());

  setInterval(() => void loadHead(), 10_000);
  setInterval(renderFreshness, 1_000);
  setInterval(async () => {
    const before = lastRound;
    await settle(loadFeed());
    if (lastRound !== before) await settle(loadHistory());
    if (lastRound !== verifiedRound) void verifyLatestRound();
    await settle(loadSystem(), loadVault());
  }, 20_000);
  setInterval(() => void settle(loadGovernance()), 60_000);
}

main().catch((e) => {
  $('pricesub').textContent = String(e);
});

import './style.css';
import {
  BaseError,
  ContractFunctionRevertedError,
  createPublicClient,
  createWalletClient,
  custom,
  formatEther,
  formatUnits,
  http,
  keccak256,
  maxUint256,
  parseAbiItem,
  parseUnits,
  toBytes,
  type Abi,
  type Address,
  type EIP1193Provider,
  type Hex,
  type PublicClient,
  type WalletClient,
} from 'viem';
import {
  ConstantProductPoolAbi,
  HybridOracleAbi,
  QUSDAbi,
  RiskGovernorAbi,
  SavingsQUSDAbi,
  StabilityPoolAbi,
  TestTokenAbi,
  VaultEngineAbi,
} from './abi';
import { chainOf, loadDeployment, type Deployment } from './net';
import { loadActivity } from './activity';
import { findLogs } from './logs';
import { latestUpdate, verifyUpdate, type UpdateRef } from './verify';

declare global {
  interface Window {
    ethereum?: EIP1193Provider & { on?: (e: string, f: (...a: unknown[]) => void) => void };
  }
}

const ETH_USD = keccak256(toBytes('ETH/USD'));
const BTC_USD = keccak256(toBytes('BTC/USD'));
const PRICE_UPDATED = parseAbiItem('event PriceUpdated(bytes32 indexed feedId, uint256 price, uint64 timestamp, uint64 round)');
const PARAM_PROPOSED = parseAbiItem('event ParamProposed(uint256 indexed id, address indexed token, uint8 indexed param, uint256 value, bytes32 reportHash, string reportURI)');
const VAULT_DEPOSIT = parseAbiItem('event Deposit(address indexed token, address indexed owner, uint256 amount)');
const PARAMS = ['Min. collateral ratio', 'Liquidation ratio', 'Liquidation bonus', 'Debt ceiling', 'Min. debt', 'Stability fee', 'Redemption fee', 'Savings rate', 'PSM ceiling', 'PSM fee'];
const STATUS = ['None', 'Proposed', 'Approved', 'Executed', 'Cancelled'];
const WAD = 10n ** 18n;
const RAY = 10n ** 27n;

// ------------------------------------------------------------------ helpers

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;
const set = (id: string, text: string) => {
  const el = $(id);
  el.textContent = text;
  el.classList.remove('skel');
};
const fmtU = (x: bigint, dec: number, d = 2) => Number(formatUnits(x, dec)).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
const num = (x: bigint, d = 2) => fmtU(x, 18, d);
const usd = (x: bigint, d = 2) => `$${num(x, d)}`;
const pct = (bps: number | bigint) => `${(Number(bps) / 100).toFixed(Number(bps) % 100 ? 1 : 0)}%`;
const short = (a: string, n = 4) => `${a.slice(0, 2 + n)}…${a.slice(-n)}`;
const feeApr = (ray: bigint) => Math.expm1(Math.log1p(Number(ray - RAY) / 1e27) * 31_536_000);
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const nowSec = () => Math.floor(Date.now() / 1000);
const min = (a: bigint, b: bigint) => (a < b ? a : b);

function ago(sec: number) {
  if (sec < 60) return `${Math.max(0, sec)} s`;
  if (sec < 3600) return `${Math.floor(sec / 60)} min`;
  if (sec < 86400) return `${Math.floor(sec / 3600)} h ${Math.floor((sec % 3600) / 60)} min`;
  return `${Math.floor(sec / 86400)} d ${Math.floor((sec % 86400) / 3600)} h`;
}

/** Untyped read for the many small view calls below. */
function rd<T>(address: Address, abi: Abi, functionName: string, args: readonly unknown[] = []): Promise<T> {
  return pub.readContract({ address, abi, functionName, args } as never) as Promise<T>;
}

/** The custom error name when a call reverts, else viem's short message. */
/** What the contracts' errors mean for the person who sees them. */
const REVERTS: Record<string, string> = {
  DustDebt: 'the debt would be under the minimum. Use a larger amount, or repay all of it.',
  Unsafe: 'the collateral ratio would be under the minimum. Use a smaller amount or deposit more collateral.',
  InsufficientCollateral: 'the vault does not hold that much collateral.',
  ERC20InsufficientBalance: 'your wallet does not hold that much.',
  DebtCeilingExceeded: 'this collateral has reached its debt ceiling.',
  MintingPaused: 'new debt is paused for this collateral.',
  PsmCeilingExceeded: 'the peg module has reached its ceiling.',
  NotRedeemable: 'that vault cannot be redeemed against right now.',
  Slippage: 'the price moved. Try again.',
  IsShutdown: 'the system is shut down.',
};

function errText(e: unknown) {
  if (e instanceof BaseError) {
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    const name = rev?.data?.errorName;
    if (name === 'TooSoon') {
      const at = new Date(Number(rev!.data!.args![0]) * 1000);
      return `you have already claimed today. Next claim: ${at.toLocaleString('en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' })}.`;
    }
    if (name) return REVERTS[name] ?? `reverted with ${name}`;
    return e.shortMessage;
  }
  return String((e as Error)?.message ?? e).split('\n')[0];
}

// ------------------------------------------------------------------ state

type Op = 'deposit' | 'borrow' | 'repay' | 'withdraw';
type FeedState = 'live' | 'stale' | 'frozen' | 'unknown';
interface Round { round: bigint; price: bigint; timestamp: bigint; block: bigint; tx: Hex }
interface Asset { sym: string; token: Address; feed: Hex; dec: number; drip: bigint }
interface Px { price: bigint; live: boolean; frozen: boolean }

let dep: Deployment;
let pub: PublicClient;
let wallet: WalletClient | undefined;
let me: Address | undefined;
let op: Op = 'deposit';

// hero: the ETH/USD feed, re-verified in the browser
let price = 0n; // last signed ETH price, fresh or not
let updatedAt = 0;
let maxAge = 3600;
let feedState: FeedState = 'unknown';
let lastRound = 0n;
let govExecuted = 0;
let verifiedRound = -1n;
let history: Round[] = [];

// collateral assets and their feeds
let assets: Asset[] = [];
let ai = 0;
const A = () => assets[ai]!;
const px = new Map<Hex, Px>();
type Coll = Awaited<ReturnType<typeof readCollateral>>;
const colls = new Map<Address, Coll>();
let coll: Coll | undefined; // the selected asset's
let pos = { coll: 0n, debt: 0n, bal: 0n, qusd: 0n };
let posReady = false; // pos holds this wallet's numbers for the selected asset

// system-wide
const sys = {
  savingsRate: RAY,
  psmDebt: 0n,
  psmCeiling: 0n,
  psmFeeBps: 0,
  shutdownAt: 0,
  cashReady: false,
  savTotal: 0n,
  poolValue: undefined as bigint | undefined,
  poolShares: 0n,
  qusdIs0: true,
  rQ: 0n,
  rW: 0n,
};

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

// ------------------------------------------------------------------ prices and system

function readCollateral(token: Address) {
  return pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [token] });
}

const priceOf = (a: Asset) => px.get(a.feed)?.price ?? 0n;
const liveOf = (a: Asset) => px.get(a.feed)?.live ?? false;
const valueOf = (amount: bigint, a: Asset) => (amount * priceOf(a)) / 10n ** BigInt(a.dec);

async function loadPrices() {
  const fs = await Promise.all(assets.map((a) => pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'feed', args: [a.feed] })));
  assets.forEach((a, i) => {
    const f = fs[i]!;
    px.set(a.feed, { price: f.price, frozen: f.frozen, live: !f.frozen && f.price > 0n && nowSec() <= Number(f.updatedAt) + Number(f.maxAge) });
  });
}

/** qUSD in USD implied by the market pool's reserves and the signed ETH price. */
function marketPrice() {
  const eth = assets.find((a) => a.feed === ETH_USD);
  if (!eth || !sys.rQ || !sys.rW) return undefined;
  return (sys.rW * priceOf(eth)) / sys.rQ;
}

async function loadSystem() {
  await loadPrices();
  const E = dep.VaultEngine;
  const [cs, debts, supply, surplus, bad, savingsRate, psmDebt, psmCeiling, psmFeeBps, shutdownAt, cashReady] = await Promise.all([
    Promise.all(assets.map((a) => readCollateral(a.token))),
    Promise.all(assets.map((a) => rd<bigint>(E, VaultEngineAbi, 'totalDebt', [a.token]))),
    rd<bigint>(dep.QUSD, QUSDAbi, 'totalSupply'),
    rd<bigint>(E, VaultEngineAbi, 'surplus'),
    rd<bigint>(E, VaultEngineAbi, 'badDebt'),
    rd<bigint>(E, VaultEngineAbi, 'savingsRate'),
    rd<bigint>(E, VaultEngineAbi, 'psmDebt'),
    rd<bigint>(E, VaultEngineAbi, 'psmCeiling'),
    rd<number>(E, VaultEngineAbi, 'psmFeeBps'),
    rd<bigint>(E, VaultEngineAbi, 'shutdownAt'),
    rd<boolean>(E, VaultEngineAbi, 'cashReady'),
  ]);
  const [savTotal, pool, market] = await Promise.all([
    dep.SavingsQUSD ? rd<bigint>(dep.SavingsQUSD, SavingsQUSDAbi, 'totalAssets') : Promise.resolve(0n),
    dep.StabilityPool
      ? Promise.all([
          rd<bigint>(dep.StabilityPool, StabilityPoolAbi, 'totalValue').catch(() => undefined),
          rd<bigint>(dep.StabilityPool, StabilityPoolAbi, 'totalShares'),
        ])
      : Promise.resolve([undefined, 0n] as const),
    dep.Market
      ? Promise.all([
          rd<Address>(dep.Market, ConstantProductPoolAbi, 'token0'),
          rd<bigint>(dep.Market, ConstantProductPoolAbi, 'reserve0'),
          rd<bigint>(dep.Market, ConstantProductPoolAbi, 'reserve1'),
        ])
      : Promise.resolve(undefined),
  ]);
  assets.forEach((a, i) => colls.set(a.token, cs[i]!));
  coll = colls.get(A().token);
  Object.assign(sys, { savingsRate, psmDebt, psmCeiling, psmFeeBps, shutdownAt: Number(shutdownAt), cashReady, savTotal, poolValue: pool[0], poolShares: pool[1] });
  if (market) {
    sys.qusdIs0 = market[0].toLowerCase() === dep.QUSD.toLowerCase();
    [sys.rQ, sys.rW] = sys.qusdIs0 ? [market[1], market[2]] : [market[2], market[1]];
  }

  // stats band
  const allLive = assets.every(liveOf);
  const approx = allLive ? '' : '≈';
  const value = assets.reduce((s, a, i) => s + valueOf(cs[i]!.totalCollateral, a), 0n);
  const vaultDebt = debts.reduce((s, d) => s + d, 0n);
  const ceilings = cs.reduce((s, c) => s + c.debtCeiling, 0n);
  set('s-supply', num(supply));
  $('s-util').textContent = ceilings ? `${((Number(vaultDebt) / Number(ceilings)) * 100).toFixed(2)}% of vault debt ceilings` : '';
  set('s-coll', `${approx}${usd(value, 0)}`);
  $('s-coll-sub').textContent = assets.map((a, i) => `${fmtU(cs[i]!.totalCollateral, a.dec, a.dec === 8 ? 4 : 2)} ${a.sym}`).join(' · ');
  set('s-ratio', vaultDebt ? `${approx}${pct((value * 10_000n) / vaultDebt)}` : '—');
  $('s-ratio-sub').textContent = `vaults · PSM holds ${num(psmDebt, 0)} tUSDC 1:1`;
  const mp = marketPrice();
  set('s-peg', mp ? `$${(Number(mp) / 1e18).toFixed(4)}` : '—');
  $('s-peg-sub').textContent = mp ? 'market pool · PSM swaps at 1:1' : 'no market pool';
  set('s-save', `${(feeApr(savingsRate) * 100).toFixed(2)}%`);
  $('s-save-sub').textContent = `${num(savTotal, 0)} qUSD in sqUSD`;
  set('s-bad', num(bad));
  $('s-surplus').textContent = `fee surplus ${num(surplus)}`;

  // governance parameters (the selected collateral's, then the global ones)
  renderParams();
  set('p-sr', `${(feeApr(savingsRate) * 100).toFixed(2)}%`);
  set('p-psmfee', pct(psmFeeBps));
  set('p-psmcap', num(psmCeiling, 0));

  renderPeg();
  renderShutdown();
  renderVault();
  renderDesk();
}

function renderParams() {
  if (!coll) return;
  set('p-mcr', pct(coll.minCollateralRatioBps));
  set('p-lr', pct(coll.liquidationRatioBps));
  set('p-bonus', pct(coll.liquidationBonusBps));
  set('p-fee', `${(feeApr(coll.stabilityFee) * 100).toFixed(2)}%`);
  set('p-rfee', pct(coll.redemptionFeeBps));
  $('g-liq-t').textContent = pct(coll.liquidationRatioBps);
  $('g-min-t').textContent = pct(coll.minCollateralRatioBps);
  placeMark('g-liq', coll.liquidationRatioBps);
  placeMark('g-min', coll.minCollateralRatioBps);
}

const GAUGE_MAX = 40_000; // 400% fills the bar
function placeMark(id: string, bps: number) {
  const el = $(id);
  el.style.display = 'block';
  el.style.left = `${Math.min(100, (bps / GAUGE_MAX) * 100)}%`;
}

function renderPeg() {
  const mp = marketPrice();
  const pill = $('peg-pill');
  if (mp) {
    const p = Number(mp) / 1e18;
    set('m-price', `$${p.toFixed(4)}`);
    const mark = $('band-mark');
    mark.style.display = 'block';
    mark.style.left = `${Math.min(100, Math.max(0, ((p - 0.98) / 0.04) * 100))}%`;
    const dev = p - 1;
    pill.className = `pill ${Math.abs(dev) <= 0.005 ? 'ok' : 'Approved'}`;
    pill.textContent = Math.abs(dev) <= 0.005 ? 'on peg' : dev < 0 ? 'below peg' : 'above peg';
    $('m-pool').textContent = `${num(sys.rQ, 0)} qUSD · ${num(sys.rW, 3)} tWETH`;
  } else {
    pill.textContent = 'no market';
  }
  $('m-psm').textContent = `${num(sys.psmDebt, 0)} tUSDC · cap ${num(sys.psmCeiling, 0)}`;
  const fee = (assets[0] && colls.get(assets[0].token)?.redemptionFeeBps) ?? 0;
  $('m-floor').textContent = `$${(1 - fee / 10_000).toFixed(3)} of collateral per qUSD`;
  $('m-save').textContent = `${(feeApr(sys.savingsRate) * 100).toFixed(2)}% APR · ${num(sys.savTotal, 0)} qUSD`;
  $('m-sp').textContent = sys.poolValue !== undefined ? `${usd(sys.poolValue, 0)} backing liquidations` : 'needs a fresh signed price';
}

function renderShutdown() {
  const on = sys.shutdownAt > 0;
  $('shutdown').hidden = !on;
  if (!on) return;
  const when = new Date(sys.shutdownAt * 1000).toUTCString();
  $('sd-text').textContent = sys.cashReady
    ? `The system was shut down on ${when}. Every vault is settled. Each qUSD can now be cashed out for its share of the collateral and the PSM reserve.`
    : `The system was shut down on ${when}. Minting, swaps and savings deposits are closed. Keepers are settling every vault at the final prices, and cash-out opens once they finish. Vault owners can withdraw their remaining collateral after their vault is settled.`;
  $('cash').hidden = !(sys.cashReady && me);
}

// ------------------------------------------------------------------ vault

async function loadVault() {
  if (!me) return;
  const a = A();
  const [[c], debt, bal, qusd] = await Promise.all([
    rd<readonly [bigint, bigint]>(dep.VaultEngine, VaultEngineAbi, 'vaults', [a.token, me]),
    rd<bigint>(dep.VaultEngine, VaultEngineAbi, 'debtOf', [a.token, me]),
    rd<bigint>(a.token, TestTokenAbi, 'balanceOf', [me]),
    rd<bigint>(dep.QUSD, QUSDAbi, 'balanceOf', [me]),
  ]);
  if (a !== A()) return; // the user switched collateral meanwhile
  pos = { coll: c, debt, bal, qusd };
  posReady = true;
  renderVault();
}

const ratioOf = (c: bigint, d: bigint) => (d ? (valueOf(c, A()) * 10_000n) / d : 0n);
const maxBorrow = (c: bigint, d: bigint) => {
  if (!coll) return 0n;
  const cap = (valueOf(c, A()) * 10_000n) / BigInt(coll.minCollateralRatioBps);
  return cap > d ? cap - d : 0n;
};
const unitDec = () => (op === 'deposit' || op === 'withdraw' ? A().dec : 18);

function renderVault() {
  if (!me || !coll) return;
  const a = A();
  const { coll: c, debt } = pos;
  const r = ratioOf(c, debt);
  const p = priceOf(a);
  $('v-ratio').textContent = debt ? pct(r) : c ? 'no debt' : '—';
  const bar = $('v-bar');
  bar.style.width = debt ? `${Math.min(100, (Number(r) / GAUGE_MAX) * 100)}%` : '0';
  bar.style.background = Number(r) < coll.liquidationRatioBps ? 'var(--red-700)' : Number(r) < coll.minCollateralRatioBps ? 'var(--amber)' : 'var(--mint-700)';
  $('v-coll').textContent = `${fmtU(c, a.dec, 4)} ${a.sym}${p ? ` · ${usd(valueOf(c, a), 0)}` : ''}`;
  $('v-debt').textContent = `${num(debt)} qUSD`;
  $('v-liq').textContent = debt && c ? usd((debt * BigInt(coll.liquidationRatioBps) * 10n ** BigInt(a.dec)) / 10_000n / c) : '—';
  $('v-max').textContent = `${num(maxBorrow(c, debt))} qUSD`;
  $('v-wallet').textContent = `${fmtU(pos.bal, a.dec, 3)} ${a.sym} · ${num(pos.qusd)} qUSD`;
  renderPreview();
}

function amountOf(id: string, dec: number): bigint | undefined {
  const t = $<HTMLInputElement>(id).value.trim();
  if (!t) return undefined;
  try {
    return parseUnits(t, dec);
  } catch {
    return undefined;
  }
}

/** Why the selected action cannot work with this amount, in words, or undefined if it can. */
function problem(a = 0n): string | undefined {
  if (!me || !coll || !posReady) return undefined;
  const { sym, dec } = A();
  const least = `${num(coll.minDebt, 0)} qUSD`;
  if (op === 'deposit') {
    if (!pos.bal) return `Your wallet has no ${sym} yet. Get some free with the button below.`;
    if (a > pos.bal) return `Your wallet holds ${fmtU(pos.bal, dec, 4)} ${sym}.`;
  } else if (op === 'borrow') {
    if (!pos.coll) return `Deposit ${sym} first. Then you can borrow qUSD against it.`;
    if (a && pos.debt + a < coll.minDebt) return `The minimum debt is ${least}.`;
  } else if (op === 'repay') {
    if (!pos.debt) return 'This vault has no debt.';
    if (a > pos.qusd) return `Your wallet holds ${num(pos.qusd)} qUSD.`;
    if (a && a < pos.debt && pos.debt - a < coll.minDebt) return `Repay all of it, or leave at least ${least} of debt.`;
  } else {
    if (!pos.coll) return `This vault holds no ${sym}.`;
    if (a > pos.coll) return `This vault holds ${fmtU(pos.coll, dec, 4)} ${sym}.`;
  }
  return undefined;
}

function renderPreview() {
  const el = $('preview');
  const a = amountOf('amount', unitDec());
  if (!me || !coll) return void (el.textContent = me ? '' : 'Connect a wallet to open a vault. Test tokens are free.');
  const why = problem(a);
  $<HTMLButtonElement>('go').disabled = guarded || !!why;
  if (why) return void (el.innerHTML = `<span class="bad">${why}</span>`);
  if (!a) {
    el.textContent = op === 'borrow' && posReady
      ? `You can borrow up to ${num(maxBorrow(pos.coll, pos.debt))} qUSD.${pos.debt ? '' : ` The minimum is ${num(coll.minDebt, 0)}.`}`
      : 'Enter an amount to preview the new ratio.';
    return;
  }
  let { coll: c, debt: d } = pos;
  if (op === 'deposit') c += a;
  if (op === 'withdraw') c = c > a ? c - a : 0n;
  if (op === 'borrow') d += a;
  if (op === 'repay') d = d > a ? d - a : 0n;
  const before = pos.debt ? pct(ratioOf(pos.coll, pos.debt)) : '—';
  const after = d ? ratioOf(c, d) : 0n;
  const tooLow = (op === 'borrow' || op === 'withdraw') && d > 0n && after < BigInt(coll.minCollateralRatioBps);
  if (tooLow) $<HTMLButtonElement>('go').disabled = true;
  el.innerHTML = `Collateral ratio <b>${before}</b> → <b class="${tooLow ? 'bad' : ''}">${d ? pct(after) : 'no debt'}</b>${tooLow ? ` <span class="bad">· below the ${pct(coll.minCollateralRatioBps)} minimum. Use a smaller amount.</span>` : ''}`;
}

let guarded = false; // borrowing or withdrawing is paused, see #guard

function renderGuard() {
  const g = $('guard');
  const st = px.get(A().feed);
  const down = sys.shutdownAt > 0;
  const stale = !!st && !st.live && (op === 'borrow' || (op === 'withdraw' && pos.debt > 0n));
  const blocked = (down && op !== 'withdraw') || stale;
  g.hidden = !blocked;
  if (blocked)
    g.textContent = down
      ? 'The system is shut down: vaults no longer take deposits or new debt. Once a keeper has settled your vault, withdraw what remains.'
      : st!.frozen
        ? `The ${A().sym} price is frozen until a second signed price confirms a large move. Deposits and repayments still work.`
        : `No fresh signed ${A().sym} price, so the protocol fails closed: borrowing and withdrawing from a vault with debt are paused. Deposits and repayments still work.`;
  const go = $<HTMLButtonElement>('go');
  guarded = !!me && blocked;
  go.disabled = guarded || !!problem(amountOf('amount', unitDec()));
  go.textContent = me ? op : 'Connect wallet';
}

function selectOp(next: Op) {
  op = next;
  for (const b of $('tabs').querySelectorAll('button')) b.classList.toggle('on', b.dataset.op === op);
  $('unit').textContent = op === 'deposit' || op === 'withdraw' ? A().sym : 'qUSD';
  $<HTMLInputElement>('amount').value = '';
  renderGuard();
  renderPreview();
}

function selectAsset(i: number) {
  ai = i;
  const a = A();
  for (const b of $('assets').querySelectorAll('button')) b.classList.toggle('on', Number(b.dataset.i) === i);
  coll = colls.get(a.token);
  pos = { coll: 0n, debt: 0n, bal: 0n, qusd: pos.qusd };
  posReady = false;
  $('faucet').textContent = `Get ${fmtU(a.drip, a.dec, 0) === '0' ? fmtU(a.drip, a.dec, 2) : fmtU(a.drip, a.dec, 0)} test ${a.sym}`;
  renderParams();
  selectOp(op);
  renderVault();
  void loadVault().catch(() => undefined);
}

function fillMax() {
  if (!me || !coll) return;
  const a = A();
  let v = 0n;
  if (op === 'deposit') v = pos.bal;
  if (op === 'repay') v = min(pos.debt, pos.qusd);
  if (op === 'borrow') v = (maxBorrow(pos.coll, pos.debt) * 999n) / 1000n;
  if (op === 'withdraw') {
    const p = priceOf(a);
    const locked = pos.debt && p ? (pos.debt * BigInt(coll.minCollateralRatioBps) * 10n ** BigInt(a.dec)) / 10_000n / p : 0n;
    const free = pos.coll > locked ? pos.coll - locked : 0n;
    v = pos.debt ? (free * 999n) / 1000n : pos.coll;
  }
  $<HTMLInputElement>('amount').value = formatUnits(v, unitDec());
  renderPreview();
}

async function act() {
  if (!wallet || !me) return connect();
  const amount = amountOf('amount', unitDec());
  if (!amount || problem(amount)) return;
  const a = A();
  const E = dep.VaultEngine;
  if (op === 'deposit') {
    if (!(await allow(a.token, a.sym, E, amount, 'status'))) return;
    const ok = await send('Deposit', () => write(E, VaultEngineAbi, 'deposit', [a.token, amount, me]));
    if (ok && a === A() && op === 'deposit' && !pos.debt) selectOp('borrow'); // the next step for a new vault
  } else if (op === 'borrow') {
    await send('Borrow', () => write(E, VaultEngineAbi, 'borrow', [a.token, amount, me]));
  } else if (op === 'repay') {
    await send('Repay', () => write(E, VaultEngineAbi, 'repay', [a.token, me, amount]));
  } else {
    await send('Withdraw', () => write(E, VaultEngineAbi, 'withdraw', [a.token, amount, me]));
  }
  $<HTMLInputElement>('amount').value = '';
  renderPreview();
}

// ------------------------------------------------------------------ peg desk

type Tab = 'save' | 'psm' | 'redeem' | 'pool' | 'swap';
let tab: Tab = 'save';
let mode = 0;
let dw = { qusd: 0n, usdc: 0n, weth: 0n, sqAssets: 0n, spShares: 0n };
interface Target { owner: Address; coll: bigint; debt: bigint; ratio: bigint }
const targets = new Map<Address, Target | null>();
let targetsAt = 0;
let quoteSeq = 0;

const DESK: Record<Tab, { desc: string; modes: () => [string, string] }> = {
  save: {
    desc: 'Deposit qUSD to receive sqUSD, which grows at the savings rate. The rate is paid only from stability fees the protocol has already collected.',
    modes: () => ['Deposit', 'Withdraw'],
  },
  psm: {
    desc: 'Swap test USDC and qUSD at 1:1, minus the PSM fee. This keeps the market price within the fee of $1.',
    modes: () => ['tUSDC → qUSD', 'qUSD → tUSDC'],
  },
  redeem: {
    desc: 'Burn qUSD for $1 of collateral per qUSD, taken from the healthy vault with the lowest ratio. The redemption fee stays with that vault’s owner.',
    modes: () => [`for ${assets[0]?.sym ?? 'tWETH'}`, `for ${assets[1]?.sym ?? 'tWBTC'}`],
  },
  pool: {
    desc: 'Deposit qUSD to back liquidations. When the pool repays an unsafe vault, its depositors share the seized collateral and the liquidation bonus.',
    modes: () => ['Deposit', 'Withdraw'],
  },
  swap: {
    desc: 'Trade on the qUSD / tWETH market pool (x · y = k, 0.3% fee). The qUSD price in the peg monitor comes from this pool.',
    modes: () => ['qUSD → tWETH', 'tWETH → qUSD'],
  },
};

const dUnit = (): [string, number] => (tab === 'psm' ? ['tUSDC', 6] : tab === 'swap' && mode === 1 ? ['tWETH', 18] : ['qUSD', 18]);
const psmScale = () => 10n ** 12n;
const redeemAsset = () => (assets[mode] ?? assets[0])!;

function selectTab(t: Tab) {
  tab = t;
  for (const b of $('dtabs').querySelectorAll('button')) b.classList.toggle('on', b.dataset.t === t);
  $('d-desc').textContent = DESK[t].desc;
  selectMode(0);
  if (t === 'redeem') void loadTargets();
}

function selectMode(m: number) {
  mode = m;
  const labels = DESK[tab].modes();
  $('dmodes').querySelectorAll('button').forEach((b, i) => {
    b.textContent = labels[i] ?? '';
    b.classList.toggle('on', i === m);
    b.hidden = tab === 'redeem' && !assets[i];
  });
  $('d-unit').textContent = dUnit()[0];
  $<HTMLInputElement>('d-amount').value = '';
  renderDesk();
}

async function loadDesk() {
  if (!me) return;
  const [qusd, usdc, weth, sq, spShares] = await Promise.all([
    rd<bigint>(dep.QUSD, QUSDAbi, 'balanceOf', [me]),
    dep.TestUSDC ? rd<bigint>(dep.TestUSDC, TestTokenAbi, 'balanceOf', [me]) : 0n,
    rd<bigint>(dep.TestWETH, TestTokenAbi, 'balanceOf', [me]),
    dep.SavingsQUSD ? rd<bigint>(dep.SavingsQUSD, SavingsQUSDAbi, 'balanceOf', [me]) : 0n,
    dep.StabilityPool ? rd<bigint>(dep.StabilityPool, StabilityPoolAbi, 'sharesOf', [me]) : 0n,
  ]);
  const sqAssets = sq && dep.SavingsQUSD ? await rd<bigint>(dep.SavingsQUSD, SavingsQUSDAbi, 'convertToAssets', [sq]) : 0n;
  dw = { qusd, usdc, weth, sqAssets, spShares };
  renderDesk();
}

const spMine = () => (sys.poolShares && sys.poolValue !== undefined ? (dw.spShares * sys.poolValue) / sys.poolShares : 0n);

/** Debt holders of each collateral come from Deposit events; the target is the healthy vault with the lowest ratio. */
async function loadTargets(force = false) {
  if (!force && Date.now() - targetsAt < 60_000) return renderDesk();
  targetsAt = Date.now();
  await Promise.all(
    assets.map(async (a) => {
      const logs = await findLogs(pub, { address: dep.VaultEngine, event: VAULT_DEPOSIT, args: { token: a.token }, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi });
      const owners = [...new Set(logs.map((l) => (l.args.owner as Address).toLowerCase()))].filter((o) => o !== me?.toLowerCase()) as Address[];
      const c = colls.get(a.token);
      const rows = await Promise.all(
        owners.map(async (owner) => {
          const [[cl], debt] = await Promise.all([
            rd<readonly [bigint, bigint]>(dep.VaultEngine, VaultEngineAbi, 'vaults', [a.token, owner]),
            rd<bigint>(dep.VaultEngine, VaultEngineAbi, 'debtOf', [a.token, owner]),
          ]);
          return { owner, coll: cl, debt, ratio: debt ? (valueOf(cl, a) * 10_000n) / debt : 0n };
        }),
      );
      const ok = rows.filter((r) => r.debt > 0n && c && r.ratio >= BigInt(c.liquidationRatioBps)).sort((x, y) => (x.ratio < y.ratio ? -1 : 1));
      targets.set(a.token, ok[0] ?? null);
    }),
  ).catch(() => undefined);
  renderDesk();
}

function redeemQuote(amount: bigint) {
  const a = redeemAsset();
  const t = targets.get(a.token);
  const c = colls.get(a.token);
  if (!t || !c) return undefined;
  const redeemed = min(amount, t.debt);
  const dust = amount < t.debt && t.debt - amount < c.minDebt;
  const out = (((redeemed * BigInt(10_000 - c.redemptionFeeBps)) / 10_000n) * 10n ** BigInt(a.dec)) / (priceOf(a) || 1n);
  return { a, t, c, redeemed, dust, out };
}

function deskGuard(): string | undefined {
  if (sys.shutdownAt > 0) return 'The system is shut down. Use the cash-out at the top of the page once every vault is settled.';
  if (tab === 'redeem' && !liveOf(redeemAsset())) return `Redemptions need a fresh signed ${redeemAsset().sym} price.`;
  if (tab === 'pool' && sys.poolValue === undefined) return 'The pool prices its collateral with the oracle, so deposits and withdrawals wait for a fresh signed price.';
  if (tab === 'psm' && !dep.TestUSDC) return 'This deployment has no peg stability module.';
  return undefined;
}

function renderDesk() {
  const el = $('d-preview');
  const guard = deskGuard();
  $('d-guard').hidden = !guard;
  $('d-guard').textContent = guard ?? '';
  const go = $<HTMLButtonElement>('d-go');
  go.disabled = !!me && !!guard;
  const verb: Record<Tab, string> = {
    save: mode ? 'Withdraw from savings' : 'Deposit to savings',
    psm: `Swap ${DESK.psm.modes()[mode] ?? ''}`,
    redeem: `Redeem ${DESK.redeem.modes()[mode] ?? ''}`,
    pool: mode ? 'Withdraw from pool' : 'Deposit to pool',
    swap: `Swap ${DESK.swap.modes()[mode] ?? ''}`,
  };
  go.textContent = me ? verb[tab] : 'Connect wallet';
  $('d-who').textContent = me ? short(me) : 'not connected';
  $('d-bal').textContent = me ? `${num(dw.qusd)} qUSD · ${fmtU(dw.usdc, 6)} tUSDC · ${num(dw.weth, 3)} tWETH` : '';
  if (!me) return void (el.textContent = 'Connect a wallet to use the peg tools. Test tokens are free.');
  const [, dec] = dUnit();
  const amt = amountOf('d-amount', dec);
  const fee = BigInt(sys.psmFeeBps);
  if (tab === 'save') {
    el.innerHTML = `You hold <b>${num(dw.sqAssets)} qUSD</b> in savings at <b>${(feeApr(sys.savingsRate) * 100).toFixed(2)}% APR</b>.`;
  } else if (tab === 'psm') {
    if (!amt) return void (el.innerHTML = `Fee <b>${pct(fee)}</b> · reserve <b>${num(sys.psmDebt, 0)} tUSDC</b> of a <b>${num(sys.psmCeiling, 0)}</b> ceiling.`);
    const v = amt * psmScale();
    el.innerHTML = mode === 0 ? `You receive <b>${num(v - (v * fee) / 10_000n, 4)} qUSD</b>.` : `This costs <b>${num(v + (v * fee) / 10_000n, 4)} qUSD</b>.`;
  } else if (tab === 'redeem') {
    const a = redeemAsset();
    const t = targets.get(a.token);
    if (t === undefined) return void (el.textContent = 'Finding the vault with the lowest healthy ratio…');
    if (t === null) return void (el.textContent = `No other ${a.sym} vault with debt can be redeemed against right now.`);
    const head = `Target: vault <a href="${addr(t.owner)}" target="_blank" rel="noopener">${short(t.owner)}</a> at <b>${pct(t.ratio)}</b> with <b>${num(t.debt)} qUSD</b> debt.`;
    const q = amt ? redeemQuote(amt) : undefined;
    if (!q) return void (el.innerHTML = head);
    el.innerHTML = q.dust
      ? `${head} <span class="bad">That would leave less than the ${num(q.c.minDebt, 0)} qUSD minimum debt in the vault. Redeem at most ${num(q.t.debt - q.c.minDebt)} or all ${num(q.t.debt)}.</span>`
      : `${head} You burn <b>${num(q.redeemed)} qUSD</b> and receive <b>≈ ${fmtU(q.out, a.dec, a.dec === 8 ? 6 : 4)} ${a.sym}</b> (${usd(valueOf(q.out, a))}).`;
  } else if (tab === 'pool') {
    el.innerHTML =
      sys.poolValue === undefined
        ? 'Pool value unavailable until a fresh signed price.'
        : `Pool holds <b>${usd(sys.poolValue, 0)}</b>. Your share is worth <b>${usd(spMine())}</b>.`;
  } else {
    if (!amt || !dep.Market) return void (el.innerHTML = `Pool reserves: <b>${num(sys.rQ, 0)} qUSD</b> and <b>${num(sys.rW, 3)} tWETH</b>.`);
    const seq = ++quoteSeq;
    const tokenIn = mode === 0 ? dep.QUSD : dep.TestWETH;
    void rd<bigint>(dep.Market, ConstantProductPoolAbi, 'getAmountOut', [tokenIn, amt])
      .then((out) => {
        if (seq === quoteSeq) el.innerHTML = `You receive <b>≈ ${num(out, mode === 0 ? 5 : 2)} ${mode === 0 ? 'tWETH' : 'qUSD'}</b> (1% slippage limit).`;
      })
      .catch(() => undefined);
  }
}

function deskMax() {
  if (!me) return;
  const [, dec] = dUnit();
  const fee = BigInt(sys.psmFeeBps);
  let v = 0n;
  if (tab === 'save') v = mode === 0 ? dw.qusd : dw.sqAssets;
  if (tab === 'psm') v = mode === 0 ? dw.usdc : min(sys.psmDebt / psmScale(), (dw.qusd * 10_000n) / (10_000n + fee) / psmScale());
  if (tab === 'redeem') {
    const t = targets.get(redeemAsset().token);
    v = t ? min(dw.qusd, t.debt) : 0n;
  }
  if (tab === 'pool') v = mode === 0 ? dw.qusd : spMine();
  if (tab === 'swap') v = mode === 0 ? dw.qusd : dw.weth;
  $<HTMLInputElement>('d-amount').value = formatUnits(v, dec);
  renderDesk();
}

async function deskAct() {
  if (!wallet || !me) return connect();
  const [, dec] = dUnit();
  const amt = amountOf('d-amount', dec);
  if (!amt) return;
  const E = dep.VaultEngine;
  const S = 'd-status';
  if (tab === 'save' && dep.SavingsQUSD) {
    if (mode === 0) {
      if (!(await allow(dep.QUSD, 'qUSD', dep.SavingsQUSD, amt, S))) return;
      await send('Save', () => write(dep.SavingsQUSD!, SavingsQUSDAbi, 'deposit', [amt, me]), S);
    } else await send('Withdraw savings', () => write(dep.SavingsQUSD!, SavingsQUSDAbi, 'withdraw', [amt, me, me]), S);
  } else if (tab === 'psm' && dep.TestUSDC) {
    if (mode === 0) {
      if (!(await allow(dep.TestUSDC, 'tUSDC', E, amt, S))) return;
      await send('PSM swap', () => write(E, VaultEngineAbi, 'psmSell', [amt, me]), S);
    } else await send('PSM swap', () => write(E, VaultEngineAbi, 'psmBuy', [amt, me]), S);
  } else if (tab === 'redeem') {
    await loadTargets(true);
    const q = redeemQuote(amt);
    if (!q || q.dust) return renderDesk();
    await send('Redeem', () => write(E, VaultEngineAbi, 'redeem', [q.a.token, q.t.owner, q.redeemed, (q.out * 995n) / 1000n, me]), S);
    targetsAt = 0;
    void loadTargets();
  } else if (tab === 'pool' && dep.StabilityPool) {
    if (mode === 0) {
      if (!(await allow(dep.QUSD, 'qUSD', dep.StabilityPool, amt, S))) return;
      await send('Pool deposit', () => write(dep.StabilityPool!, StabilityPoolAbi, 'deposit', [amt]), S);
    } else {
      const mine = spMine();
      const shares = amt >= (mine * 999n) / 1000n || !mine ? dw.spShares : (dw.spShares * amt) / mine;
      await send('Pool withdraw', () => write(dep.StabilityPool!, StabilityPoolAbi, 'withdraw', [shares, me]), S);
    }
  } else if (tab === 'swap' && dep.Market) {
    const [tokenIn, sym] = mode === 0 ? [dep.QUSD, 'qUSD'] : [dep.TestWETH, 'tWETH'];
    const out = await rd<bigint>(dep.Market, ConstantProductPoolAbi, 'getAmountOut', [tokenIn, amt]);
    if (!(await allow(tokenIn, sym, dep.Market, amt, S))) return;
    await send('Swap', () => write(dep.Market!, ConstantProductPoolAbi, 'swap', [tokenIn, amt, (out * 99n) / 100n, me]), S);
  }
  $<HTMLInputElement>('d-amount').value = '';
  renderDesk();
}

async function cashOut() {
  if (!wallet || !me) return connect();
  const bal = await rd<bigint>(dep.QUSD, QUSDAbi, 'balanceOf', [me]);
  if (bal) await send('Cash out', () => write(dep.VaultEngine, VaultEngineAbi, 'cash', [bal, me]), 'd-status');
}

// ------------------------------------------------------------------ governance and contracts

function fmtParam(param: number, value: bigint) {
  if (param === 5 || param === 7) return `${(feeApr(value) * 100).toFixed(2)}% APR`;
  if (param === 3 || param === 4 || param === 8) return `${num(value, 0)} qUSD`;
  return pct(value);
}

async function loadGovernance() {
  const n = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposalCount' });
  const logs = n ? await findLogs(pub, { address: dep.RiskGovernor, event: PARAM_PROPOSED, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi }).catch(() => []) : [];
  const uri = new Map(logs.map((l) => [l.args.id!, l.args.reportURI!]));
  const sym = new Map(assets.map((a) => [a.token.toLowerCase(), a.sym]));
  const rows: string[] = [];
  let executed = 0;
  for (let i = n; i-- > 0n; ) {
    const p = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'proposal', args: [i] });
    const st = STATUS[p.status] ?? 'None';
    if (st === 'Executed') executed++;
    if (rows.length >= 10) continue;
    const eta = p.eta ? new Date(Number(p.eta) * 1000).toLocaleString('en-GB', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—';
    const u = uri.get(i);
    const h = `${p.reportHash.slice(0, 10)}…`;
    const link = u && /^https?:\/\//.test(u) ? `<a href="${esc(u)}" target="_blank" rel="noopener">${h} ↗</a>` : `<span title="${esc(u ?? '')}">${h}</span>`;
    const scope = sym.get(p.token.toLowerCase());
    rows.push(
      `<tr><td>${i}</td><td>${PARAMS[p.param] ?? p.param}${scope ? ` <span class="dim">· ${scope}</span>` : ''}</td><td>→ ${fmtParam(p.param, p.value)}</td><td><span class="pill ${st}">${st}</span></td><td>${eta}</td><td>${link}</td></tr>`,
    );
  }
  govExecuted = executed;
  set('a-gov', String(executed));
  $('props').innerHTML =
    rows.join('') ||
    '<tr><td colspan="6" class="dim">No proposals yet. The risk agent proposes only when its measured risk calls for a change; today\'s parameters are within its targets.</td></tr>';
}

function renderContracts() {
  const items: [string, string, Address | undefined][] = [
    ['qUSD', 'The stablecoin: ERC-20 with permit', dep.QUSD],
    ['VaultEngine', 'Vaults, fees, liquidations, redemptions, PSM and shutdown', dep.VaultEngine],
    ['HybridOracle', 'Price feeds with hybrid signatures', dep.HybridOracle],
    ['RiskGovernor', 'Policy bounds, council and timelock', dep.RiskGovernor],
    ['MLDSA44Verifier', 'FIPS 204 ML-DSA-44 in Solidity', dep.MLDSA44Verifier],
    ['SavingsQUSD', 'sqUSD: ERC-4626 savings vault', dep.SavingsQUSD],
    ['StabilityPool', 'Pooled qUSD that backs liquidations', dep.StabilityPool],
    ['Market', 'qUSD / tWETH constant-product pool', dep.Market],
    ['TestWETH', 'Test collateral with a faucet', dep.TestWETH],
    ['TestWBTC', 'Test collateral with a faucet', dep.TestWBTC],
    ['TestUSDC', 'Test stablecoin for the PSM', dep.TestUSDC],
  ];
  $('contract-list').innerHTML = items
    .filter((x): x is [string, string, Address] => !!x[2])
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
  renderShutdown();
  renderDesk();
  void renderStart();
  targetsAt = 0;
  await Promise.allSettled([loadVault(), loadDesk(), tab === 'redeem' ? loadTargets() : undefined]);
}

/**
 * QMS gas estimates are exact for calls that end in a refunded SSTORE (OpenZeppelin's
 * ReentrancyGuard), which then trip the EIP-2200 sentry; the margin avoids that. Estimating
 * here also surfaces a revert reason before the wallet opens.
 */
async function write(address: Address, abi: Abi, functionName: string, args: readonly unknown[]): Promise<Hex> {
  const req = { address, abi, functionName, args, account: me!, chain: chainOf(dep) };
  const est = await pub.estimateContractGas(req as never);
  return wallet!.writeContract({ ...req, gas: (est * 13n) / 10n + 25_000n } as never);
}

async function allow(token: Address, sym: string, spender: Address, amount: bigint, statusId: string) {
  const a = await rd<bigint>(token, TestTokenAbi, 'allowance', [me, spender]);
  return a >= amount || send(`Approve ${sym}`, () => write(token, TestTokenAbi, 'approve', [spender, maxUint256]), statusId);
}

/** Runs one action at a time, so a second click cannot send the same transaction twice. */
let busy = false;
async function once(fn: () => Promise<unknown>) {
  if (busy) return;
  busy = true;
  document.body.classList.add('busy');
  try {
    await fn();
  } finally {
    busy = false;
    document.body.classList.remove('busy');
  }
}

async function send(label: string, fn: () => Promise<Hex>, statusId = 'status') {
  const s = $(statusId);
  try {
    s.textContent = `${label}: confirm in your wallet…`;
    const hash = await fn();
    s.innerHTML = `${label}: waiting for block · <a href="${tx(hash)}" target="_blank" rel="noopener">${short(hash, 6)} ↗</a>`;
    const rc = await pub.waitForTransactionReceipt({ hash });
    s.innerHTML = `${label}: ${rc.status === 'success' ? 'done' : 'reverted'} · <a href="${tx(hash)}" target="_blank" rel="noopener">${short(hash, 6)} ↗</a>`;
    return rc.status === 'success';
  } catch (e) {
    s.textContent = `${label} failed: ${errText(e)}`;
    return false;
  } finally {
    await Promise.allSettled([loadVault(), loadDesk(), loadSystem()]);
  }
}

async function addToken() {
  if (!window.ethereum) return void ($('status').textContent = 'No browser wallet found.');
  const image = new URL('brand/qusd-256.png', document.baseURI).href;
  await window.ethereum
    .request({ method: 'wallet_watchAsset', params: { type: 'ERC20', options: { address: dep.QUSD, symbol: 'qUSD', decimals: 18, image } } } as never)
    .catch(() => undefined);
}

// ------------------------------------------------------------------ boot

const settle = (...ps: Promise<unknown>[]) => Promise.allSettled(ps);

// ------------------------------------------------------------------ start and activity

/** Marks each getting-started step done or next, from the wallet and the chain. */
async function renderStart() {
  const chainId = window.ethereum
    ? await (window.ethereum.request({ method: 'eth_chainId' }) as Promise<string>).then((h) => Number(h), () => undefined)
    : undefined;
  const onNet = chainId === dep.chainId;
  const [gas = 0n, weth = 0n, vault = 0n]: bigint[] = me && onNet
    ? await Promise.all([
        pub.getBalance({ address: me }),
        rd<bigint>(dep.TestWETH, TestTokenAbi, 'balanceOf', [me]),
        rd<readonly [bigint, bigint]>(dep.VaultEngine, VaultEngineAbi, 'vaults', [dep.TestWETH, me]).then((v) => v[0]),
      ]).catch(() => [])
    : [];
  const done = [!!me, !!me && onNet, gas > 0n, weth > 0n || vault > 0n];
  const next = done.indexOf(false);
  done.forEach((d, i) => {
    const li = $(`st-${i + 1}`);
    li.classList.toggle('done', d);
    li.classList.toggle('next', i === next);
  });
  $('st-1-sub').textContent = me ? `Connected as ${short(me)}.` : 'MetaMask, Rabby or any EVM wallet.';
  $('st-connect').textContent = me ? 'Connected' : 'Connect';
  $('st-2-sub').textContent = onNet ? 'Your wallet is on QMS Testnet.' : `Chain ${dep.chainId} · ${dep.rpc.replace(/^https?:\/\//, '')}`;
  $('st-net').textContent = onNet ? 'On QMS Testnet' : 'Add network';
  if (me && onNet) $('st-3-sub').textContent = gas > 0n ? `You have ${num(gas, 4)} QMS for gas.` : 'Your wallet has no QMS yet. Claim some, then come back.';
  if (done[3]) {
    $('st-4-sub').textContent = vault > 0n ? `Your vault holds ${num(vault, 3)} tWETH. Borrow qUSD below.` : `You have ${num(weth, 3)} tWETH. Deposit it below.`;
    $('st-weth').textContent = 'Open the vault ↓';
  } else {
    $('st-weth').textContent = 'Get 10 tWETH';
  }
}

async function addNetwork() {
  if (!window.ethereum) return void ($('st-status').textContent = 'No browser wallet found. Install MetaMask or Rabby, then reload.');
  const chain = chainOf(dep);
  const w = wallet ?? createWalletClient({ chain, transport: custom(window.ethereum) });
  try {
    await w.switchChain({ id: chain.id });
  } catch {
    await w.addChain({ chain }).catch(() => ($('st-status').textContent = 'The wallet did not add the network.'));
  }
  void renderStart();
}

async function getWeth() {
  if ($('st-4').classList.contains('done')) return void $('vault').scrollIntoView({ behavior: 'smooth' });
  if (!wallet || !me) return void connect();
  selectAsset(0);
  await once(async () => {
    await send('Get 10 tWETH', () => write(dep.TestWETH, TestTokenAbi, 'faucet', []), 'st-status');
    await renderStart();
  });
}

async function loadActivityPanel() {
  const contracts = [dep.VaultEngine, dep.Market, dep.SavingsQUSD, dep.StabilityPool, dep.TestWETH, dep.TestWBTC, dep.TestUSDC, dep.QUSD].filter(Boolean) as Address[];
  const vaults = Promise.all(
    assets.map((a) =>
      findLogs(pub, { address: dep.VaultEngine, event: VAULT_DEPOSIT, args: { token: a.token }, fromBlock: BigInt(dep.fromBlock ?? 0), explorerApi: dep.explorerApi }).then(
        (logs) => new Set(logs.map((l) => (l.args.owner as Address).toLowerCase())).size,
      ),
    ),
  ).then((n) => n.reduce((x, y) => x + y, 0));
  set('a-rounds', lastRound.toString());
  set('a-gov', String(govExecuted));
  if (dep.fromBlock) $('a-since').textContent = `since block ${dep.fromBlock.toLocaleString('en-US')}`;
  const [act, v] = await Promise.allSettled([dep.explorer ? loadActivity(dep.explorer, contracts, dep.QUSD) : Promise.reject(new Error('no explorer')), vaults]);
  if (v.status === 'fulfilled') set('a-vaults', v.value.toLocaleString('en-US'));
  if (act.status === 'fulfilled') {
    set('a-wallets', act.value.wallets.toLocaleString('en-US'));
    set('a-txs', act.value.transactions.toLocaleString('en-US'));
    set('a-holders', act.value.holders.toLocaleString('en-US'));
  }
}

async function main() {
  dep = await loadDeployment();
  const chain = chainOf(dep);
  pub = createPublicClient({ chain, transport: http(dep.rpc) });
  $('net').textContent = chain.name.toUpperCase();
  assets = [{ sym: 'tWETH', token: dep.TestWETH, feed: ETH_USD, dec: 18, drip: 10n * WAD }];
  if (dep.TestWBTC) assets.push({ sym: 'tWBTC', token: dep.TestWBTC, feed: BTC_USD, dec: 8, drip: 25_000_000n });
  renderContracts();

  $('assets').innerHTML = assets.map((a, i) => `<button type="button" data-i="${i}" role="tab">${a.sym}</button>`).join('');
  for (const b of $('assets').querySelectorAll('button')) (b as HTMLButtonElement).onclick = () => selectAsset(Number((b as HTMLButtonElement).dataset.i));
  $('connect').onclick = () => void connect();
  $('faucet').onclick = () => {
    if (!wallet || !me) return void connect();
    void once(() => send('Faucet', () => write(A().token, TestTokenAbi, 'faucet', [])));
  };
  $('faucet-usdc').onclick = () => {
    if (!wallet || !me) return void connect();
    if (dep.TestUSDC) void once(() => send('Faucet', () => write(dep.TestUSDC!, TestTokenAbi, 'faucet', []), 'd-status'));
  };
  $('addtoken').onclick = () => void addToken();
  $('st-connect').onclick = () => void (me ? undefined : connect());
  $('st-net').onclick = () => void addNetwork();
  $('st-weth').onclick = () => void getWeth();
  $('st-faucet').addEventListener('click', () => setTimeout(() => void renderStart(), 15_000));
  $('cash').onclick = () => void once(cashOut);
  $('max').onclick = fillMax;
  $('d-max').onclick = deskMax;
  $('amount').oninput = renderPreview;
  $('d-amount').oninput = renderDesk;
  for (const b of $('tabs').querySelectorAll('button')) b.onclick = () => selectOp(b.dataset.op as Op);
  for (const b of $('dtabs').querySelectorAll('button')) b.onclick = () => selectTab(b.dataset.t as Tab);
  for (const b of $('dmodes').querySelectorAll('button')) b.onclick = () => selectMode(Number(b.dataset.m));
  $<HTMLFormElement>('act').onsubmit = (e) => {
    e.preventDefault();
    void once(act);
  };
  $<HTMLFormElement>('dact').onsubmit = (e) => {
    e.preventDefault();
    void once(deskAct);
  };
  selectAsset(0);
  selectTab('save');
  if (!dep.SavingsQUSD) $('peg').hidden = true;

  // Each part loads on its own, so a slow history scan never blanks the numbers.
  void loadHead();
  await settle(loadHistory(), loadFeed());
  void verifyLatestRound();
  void settle(loadSystem(), loadGovernance()).then(() => loadActivityPanel());
  void renderStart();

  setInterval(() => void loadHead(), 10_000);
  setInterval(renderFreshness, 1_000);
  setInterval(async () => {
    const before = lastRound;
    await settle(loadFeed());
    if (lastRound !== before) await settle(loadHistory());
    if (lastRound !== verifiedRound) void verifyLatestRound();
    await settle(loadSystem(), loadVault(), loadDesk());
    if (tab === 'redeem') void loadTargets();
  }, 20_000);
  setInterval(() => void settle(loadGovernance(), renderStart()), 60_000);
  setInterval(() => void settle(loadActivityPanel()), 300_000);
}

main().catch((e) => {
  $('pricesub').textContent = String(e);
});

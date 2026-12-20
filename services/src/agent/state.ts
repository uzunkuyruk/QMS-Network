import type { Address, PublicClient } from 'viem';
import { HybridOracleAbi, RiskGovernorAbi, VaultEngineAbi } from '../abi.js';
import { ETH_USD, type Deployment } from '../config.js';
import { vaultOwners, vaultStates } from '../keeper/scan.js';
import type { Inputs, ParamName, Policy } from './risk.js';
import { PARAM_INDEX, rayToApr, wadToNum } from './units.js';

/** Converts an on-chain policy value of `param` into the risk model's units. */
function toModel(param: ParamName, v: bigint): number {
  if (param === 'DebtCeiling') return wadToNum(v);
  if (param === 'StabilityFee') return rayToApr(v);
  return Number(v);
}

/** Reads everything the risk model needs from the chain. */
export async function readState(pub: PublicClient, dep: Deployment, token: Address, fromBlock = 0n) {
  const c = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [token] });
  const [priceWad] = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'getPrice', args: [ETH_USD] });
  const surplus = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'surplus' });
  const owners = await vaultOwners(pub, dep.VaultEngine, token, fromBlock, dep.explorerApi);
  const vaults = await vaultStates(pub, dep.VaultEngine, token, owners);

  const policies: Partial<Record<ParamName, Policy>> = {};
  for (const name of ['MinCollateralRatio', 'LiquidationRatio', 'LiquidationBonus', 'DebtCeiling', 'StabilityFee'] as ParamName[]) {
    const [min, max, maxStep, , , enabled] = await pub.readContract({
      address: dep.RiskGovernor,
      abi: RiskGovernorAbi,
      functionName: 'policies',
      args: [PARAM_INDEX[name]],
    });
    if (!enabled) continue;
    if (name === 'StabilityFee') {
      // A fee step is a ray delta; express bounds and step as APR.
      policies[name] = { min: rayToApr(min), max: rayToApr(max), maxStep: rayToApr(10n ** 27n + maxStep) };
    } else {
      policies[name] = { min: toModel(name, min), max: toModel(name, max), maxStep: toModel(name, maxStep) };
    }
  }

  const base: Omit<Inputs, 'dailyCloses' | 'pegPrice'> = {
    asset: 'ETH',
    price: wadToNum(priceWad),
    vaults: vaults.map((v) => ({ owner: v.owner, collateral: wadToNum(v.collateral), debt: wadToNum(v.debt) })),
    params: {
      minCollateralRatioBps: c.minCollateralRatioBps,
      liquidationRatioBps: c.liquidationRatioBps,
      liquidationBonusBps: c.liquidationBonusBps,
      debtCeiling: wadToNum(c.debtCeiling),
      minDebt: wadToNum(c.minDebt),
      stabilityFeeApr: rayToApr(c.stabilityFee),
    },
    surplus: wadToNum(surplus),
    policies,
  };
  return base;
}

/** Daily ETH/USD closes, oldest first (Coinbase Exchange public candles). */
export async function fetchDailyCloses(days = 120): Promise<number[]> {
  const end = Math.floor(Date.now() / 1000);
  const start = end - days * 86_400;
  const url = `https://api.exchange.coinbase.com/products/ETH-USD/candles?granularity=86400&start=${new Date(start * 1000).toISOString()}&end=${new Date(end * 1000).toISOString()}`;
  const r = await fetch(url, { signal: AbortSignal.timeout(10_000), headers: { 'user-agent': 'qusd-risk-agent' } });
  if (!r.ok) throw new Error(`candles: HTTP ${r.status}`);
  const rows = (await r.json()) as [number, number, number, number, number, number][];
  return rows.sort((a, b) => a[0] - b[0]).map((row) => row[4]);
}

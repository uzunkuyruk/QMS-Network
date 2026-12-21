import { readFileSync } from 'node:fs';
import { getAddress, keccak256, toBytes, type Address, type Hex } from 'viem';

/** Contract addresses of one deployment (see deployments/<chainId>.json). */
export interface Deployment {
  chainId: number;
  MLDSA44Verifier: Address;
  HybridOracle: Address;
  VaultEngine: Address;
  RiskGovernor: Address;
  TestWETH: Address;
  QUSD?: Address;
  TestWBTC?: Address;
  TestUSDC?: Address;
  SavingsQUSD?: Address;
  StabilityPool?: Address;
  Market?: Address;
  /** Block of the first deployment transaction: where log scans start. */
  fromBlock?: number;
  /** Blockscout API of the chain's explorer, used for log history (see logs.ts). */
  explorerApi?: string;
}

export function env(name: string, fallback?: string): string {
  const v = process.env[name] ?? fallback;
  if (v === undefined || v === '') throw new Error(`missing environment variable ${name}`);
  return v;
}

export function envHex(name: string): Hex {
  const v = env(name);
  if (!/^0x[0-9a-fA-F]*$/.test(v)) throw new Error(`${name} must be 0x-prefixed hex`);
  return v as Hex;
}

export function loadDeployment(path = env('DEPLOYMENT', 'deployments/19480.json')): Deployment {
  const raw = JSON.parse(readFileSync(path, 'utf8')) as Record<string, unknown>;
  const d: Record<string, unknown> = { chainId: Number(raw.chainId ?? 19480) };
  for (const k of [
    'MLDSA44Verifier',
    'HybridOracle',
    'VaultEngine',
    'RiskGovernor',
    'TestWETH',
    'QUSD',
    'TestWBTC',
    'TestUSDC',
    'SavingsQUSD',
    'StabilityPool',
    'Market',
  ]) {
    if (typeof raw[k] === 'string') d[k] = getAddress(raw[k] as string);
  }
  if (typeof raw.fromBlock === 'number') d.fromBlock = raw.fromBlock;
  if (typeof raw.explorerApi === 'string') d.explorerApi = raw.explorerApi;
  return d as unknown as Deployment;
}

export const feedId = (symbol: string): Hex => keccak256(toBytes(symbol));
/** keccak256("ETH/USD"), the feed id used on-chain. */
export const ETH_USD = feedId('ETH/USD');
/** keccak256("BTC/USD"). */
export const BTC_USD = feedId('BTC/USD');

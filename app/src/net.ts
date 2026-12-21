import { defineChain, type Address, type Chain } from 'viem';

export interface Deployment {
  chainId: number;
  rpc: string;
  explorer?: string;
  MLDSA44Verifier: Address;
  HybridOracle: Address;
  VaultEngine: Address;
  RiskGovernor: Address;
  TestWETH: Address;
  QUSD: Address;
  /** Peg modules and extra test assets; older deployments may lack them. */
  TestWBTC?: Address;
  TestUSDC?: Address;
  SavingsQUSD?: Address;
  StabilityPool?: Address;
  Market?: Address;
  /** Block of the first deployment transaction: where log scans start. */
  fromBlock?: number;
  /** Blockscout API of the explorer, for event history. */
  explorerApi?: string;
}

/** `?net=local` reads public/deployment.local.json, otherwise public/deployment.json (QMS Testnet). */
export async function loadDeployment(): Promise<Deployment> {
  const net = new URLSearchParams(location.search).get('net');
  const file = net === 'local' ? 'deployment.local.json' : 'deployment.json';
  const r = await fetch(`${import.meta.env.BASE_URL}${file}`);
  if (!r.ok) throw new Error(`${file} not found: deploy the contracts first`);
  const d = await r.json();
  return {
    rpc: net === 'local' ? 'http://127.0.0.1:8545' : 'https://rpc.testnet.qms.finance',
    explorer: net === 'local' ? undefined : 'https://testnet.qmsscan.io',
    ...d,
  };
}

export function chainOf(d: Deployment): Chain {
  return defineChain({
    id: d.chainId,
    name: d.explorer ? 'QMS Testnet' : 'QMS Local Devnet',
    nativeCurrency: { name: 'QMS', symbol: 'QMS', decimals: 18 },
    rpcUrls: { default: { http: [d.rpc] } },
    blockExplorers: d.explorer ? { default: { name: 'QMS Scan', url: d.explorer } } : undefined,
  });
}

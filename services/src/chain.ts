import { createPublicClient, createWalletClient, defineChain, http, type Account, type Chain } from 'viem';
import { env } from './config.js';

/** QMS Testnet (Chain ID 19480). Native QMS pays for gas. */
export const qmsTestnet = defineChain({
  id: 19480,
  name: 'QMS Testnet',
  nativeCurrency: { name: 'QMS', symbol: 'QMS', decimals: 18 },
  rpcUrls: { default: { http: ['https://rpc.testnet.qms.finance'] } },
  blockExplorers: { default: { name: 'QMS Scan', url: 'https://testnet.qmsscan.io' } },
  contracts: { multicall3: { address: '0xcA11bde05977b3631167028862bE2a173976CA11' } },
  testnet: true,
});

export function chainFromEnv(): Chain {
  const rpc = env('RPC_URL', qmsTestnet.rpcUrls.default.http[0]);
  const id = Number(env('CHAIN_ID', String(qmsTestnet.id)));
  return defineChain({ ...qmsTestnet, id, rpcUrls: { default: { http: [rpc] } } });
}

export function clients(account?: Account, chain: Chain = chainFromEnv()) {
  const transport = http(chain.rpcUrls.default.http[0], { retryCount: 3, timeout: 60_000 });
  const pub = createPublicClient({ chain, transport });
  const wallet = account ? createWalletClient({ account, chain, transport }) : undefined;
  return { pub, wallet, chain };
}

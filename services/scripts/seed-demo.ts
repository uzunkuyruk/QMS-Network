/**
 * Seeds the local devnet with a realistic state for demos and screenshots: a signed price,
 * two vaults, and an AI proposal approved by the council. Uses only public anvil dev keys.
 *   scripts/devnet.sh && npx tsx scripts/seed-demo.ts
 */
import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { createPublicClient, createWalletClient, http, maxUint256, parseEther, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { TestWETHAbi, VaultEngineAbi } from '../src/abi.js';
import { qmsTestnet } from '../src/chain.js';
import { ETH_USD, loadDeployment } from '../src/config.js';
import { HybridKey } from '../src/hybrid.js';
import { publish } from '../src/oracle/publisher.js';
import { DEV, LOCAL_RPC } from '../test/dev.js';

const dep = loadDeployment('deployments/local.json');
const chain = { ...qmsTestnet, rpcUrls: { default: { http: [LOCAL_RPC] } } };
const pub = createPublicClient({ chain, transport: http(LOCAL_RPC) });
const walletOf = (k: Hex) => createWalletClient({ account: privateKeyToAccount(k), chain, transport: http(LOCAL_RPC) });

const oracle = new HybridKey(DEV.oracle, DEV.oracleSeed);
const r = await publish({ pub, wallet: walletOf(DEV.oracle), oracle: dep.HybridOracle, verifier: dep.MLDSA44Verifier, signer: oracle, signerIndex: 0n, feeds: [{ id: ETH_USD, price: parseEther('3127.42') }] });
console.log(`price published, round ${r.round}, ${r.gasUsed} gas`);

for (const [key, coll, debt] of [[DEV.alice, '2', '3200'], [DEV.keeper, '8', '9000']] as const) {
  const w = walletOf(key);
  const send = async (address: Hex, abi: any, functionName: string, args: unknown[]) =>
    pub.waitForTransactionReceipt({ hash: await w.writeContract({ address, abi, functionName, args } as any) });
  await send(dep.TestWETH, TestWETHAbi, 'faucet', []);
  await send(dep.TestWETH, TestWETHAbi, 'approve', [dep.VaultEngine, maxUint256]);
  await send(dep.VaultEngine, VaultEngineAbi, 'deposit', [dep.TestWETH, parseEther(coll), w.account.address]);
  await send(dep.VaultEngine, VaultEngineAbi, 'borrow', [dep.TestWETH, parseEther(debt), w.account.address]);
}
console.log('vaults opened');

// A turbulent 120-day history so the agent has something to say.
let s = 11;
const rnd = () => ((s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32);
const h = [2400];
for (let i = 1; i < 120; i++) h.push(h[i - 1]! * Math.exp(0.055 * Math.sqrt(-2 * Math.log(rnd() + 1e-12)) * Math.cos(2 * Math.PI * rnd())));
mkdirSync('.cache', { recursive: true });
writeFileSync('.cache/demo-history.json', JSON.stringify(h));
const env = { ...process.env, RPC_URL: LOCAL_RPC, CHAIN_ID: '19480', DEPLOYMENT: 'deployments/local.json' };
const run = (script: string, args: string[], extra: Record<string, string>) =>
  execFileSync('npx', ['tsx', script, ...args], { env: { ...env, ...extra }, encoding: 'utf8' });
const out = run('src/agent/main.ts', [], { AGENT_KEY: DEV.agent, DRY_RUN: '0', LLM: process.env.LLM ?? 'off', PRICE_HISTORY: '.cache/demo-history.json' });
console.log(out);
const id = out.match(/MinCollateralRatio[\s\S]*?proposed #(\d+)/)?.[1];
if (id) console.log(run('src/council/main.ts', ['approve', id], { COUNCIL_ECDSA_KEY: DEV.council, COUNCIL_MLDSA_SEED: DEV.councilSeed }));

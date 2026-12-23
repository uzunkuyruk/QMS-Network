/**
 * The whole off-chain stack against a local chain: the oracle signer publishes hybrid-signed
 * prices, a user borrows, the AI agent CLI proposes from its report, the council CLI checks the
 * report hash and approves with ECDSA + ML-DSA-44, the change executes after the timelock, a
 * crash is confirmed by two batches, the keeper's scanner finds the unsafe vault and it is
 * liquidated, and the council pauses minting.
 *
 * Needs `scripts/devnet.sh` to have run. Runs inside an anvil snapshot and reverts it.
 */
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { createPublicClient, createWalletClient, http, maxUint256, parseEther, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { QUSDAbi, TestWETHAbi, VaultEngineAbi } from '../src/abi.js';
import { qmsTestnet } from '../src/chain.js';
import { ETH_USD, loadDeployment } from '../src/config.js';
import { HybridKey } from '../src/hybrid.js';
import { vaultOwners, vaultStates } from '../src/keeper/scan.js';
import { publish } from '../src/oracle/publisher.js';
import { DEV, devnetUp, LOCAL_RPC } from './dev.js';

const up = await devnetUp();
const dep = loadDeployment('deployments/local.json');
const chain = { ...qmsTestnet, rpcUrls: { default: { http: [LOCAL_RPC] } } };
const pub = createPublicClient({ chain, transport: http(LOCAL_RPC) });
const walletOf = (k: Hex) => createWalletClient({ account: privateKeyToAccount(k), chain, transport: http(LOCAL_RPC) });
const rpc = (method: string, params: unknown[] = []) => pub.request({ method: method as any, params: params as any });

const oracleKey = new HybridKey(DEV.oracle, DEV.oracleSeed);
const price = (usd: number) =>
  publish({ pub, wallet: walletOf(DEV.oracle), oracle: dep.HybridOracle, verifier: dep.MLDSA44Verifier, signer: oracleKey, signerIndex: 0n, feeds: [{ id: ETH_USD, price: parseEther(String(usd)) }] });
const warp = async (s: number) => {
  await rpc('evm_increaseTime', [s]);
  await rpc('evm_mine');
};

const cliEnv = {
  ...process.env,
  RPC_URL: LOCAL_RPC,
  CHAIN_ID: '19480',
  DEPLOYMENT: 'deployments/local.json',
};
const cli = (script: string, args: string[], extra: Record<string, string> = {}) =>
  execFileSync('npx', ['tsx', script, ...args], { env: { ...cliEnv, ...extra }, encoding: 'utf8', timeout: 120_000, stdio: ['ignore', 'pipe', 'pipe'] });

async function borrowAs(key: Hex, coll: bigint, debt: bigint) {
  const w = walletOf(key);
  const send = async (address: Hex, abi: any, functionName: string, args: unknown[]) => {
    const hash = await w.writeContract({ address, abi, functionName, args } as any);
    await pub.waitForTransactionReceipt({ hash });
  };
  await send(dep.TestWETH, TestWETHAbi, 'faucet', []);
  await send(dep.TestWETH, TestWETHAbi, 'approve', [dep.VaultEngine, maxUint256]);
  await send(dep.VaultEngine, VaultEngineAbi, 'deposit', [dep.TestWETH, coll, w.account.address]);
  await send(dep.VaultEngine, VaultEngineAbi, 'borrow', [dep.TestWETH, debt, w.account.address]);
}

/** 120 days of a turbulent market (~110% annualized), deterministic. */
function turbulentHistory(): number[] {
  let s = 7;
  const rnd = () => ((s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32);
  const out = [3000];
  for (let i = 1; i < 120; i++) out.push(out[i - 1]! * Math.exp(0.058 * Math.sqrt(-2 * Math.log(rnd() + 1e-12)) * Math.cos(2 * Math.PI * rnd())));
  return out;
}

describe.skipIf(!up)('qUSD lifecycle on the local devnet', () => {
  let snap: Hex;
  beforeAll(async () => {
    snap = (await rpc('evm_snapshot')) as Hex;
  });
  afterAll(async () => {
    await rpc('evm_revert', [snap]);
  });

  it('runs end to end', async () => {
    // Oracle: first hybrid-signed price.
    await price(3000);

    // Users: Alice borrows at 200%, the keeper keeps a safe vault for liquidation capital.
    await borrowAs(DEV.testUser, parseEther('1'), parseEther('1500'));
    await borrowAs(DEV.testKeeper, parseEther('10'), parseEther('5000'));

    // AI agent: report from a turbulent history, proposals bound to the report hash.
    writeFileSync('.cache/history.json', JSON.stringify(turbulentHistory()));
    const agentOut = cli('src/agent/main.ts', [], { AGENT_KEY: DEV.agent, DRY_RUN: '0', LLM: 'off', PRICE_HISTORY: '.cache/history.json', REPORT_DIR: '.cache/reports' });
    expect(agentOut).toMatch(/MinCollateralRatio: 15000 -> 16000/);
    const id = agentOut.match(/MinCollateralRatio: 15000 -> 16000[\s\S]*?proposed #(\d+)/)![1]!;

    // Council: report verified against the chain, then a hybrid-signed approval.
    const council = { COUNCIL_ECDSA_KEY: DEV.council, COUNCIL_MLDSA_SEED: DEV.councilSeed };
    const show = cli('src/council/main.ts', ['show', id], council);
    expect(show).toMatch(/hash MATCHES/);
    // A report changed after the proposal stops the approval before anything is signed.
    const file = show.match(/report (?:file:)?(\S+)/)![1]!;
    const original = readFileSync(file, 'utf8');
    writeFileSync(file, original.replace('16000', '16001'));
    expect(() => cli('src/council/main.ts', ['approve', id], council)).toThrow(/DOES NOT MATCH/);
    writeFileSync(file, original);
    expect(cli('src/council/main.ts', ['approve', id], council)).toMatch(/approve: success/);
    expect(() => cli('src/council/main.ts', ['execute', id], council)).toThrow(); // timelocked
    await warp(3601);
    expect(cli('src/council/main.ts', ['execute', id], council)).toMatch(/execute: success/);
    const mcr = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'getParam', args: [dep.TestWETH, 0] });
    expect(mcr).toBe(16_000n);

    // Crash: one batch freezes the feed, a second one 5 minutes later confirms it.
    await price(3000);
    await warp(60);
    await price(1900);
    await warp(301);
    await price(1905);

    // Keeper: scanner finds Alice below 130%, liquidation goes through.
    const owners = await vaultOwners(pub, dep.VaultEngine, dep.TestWETH);
    const states = await vaultStates(pub, dep.VaultEngine, dep.TestWETH, owners);
    const alice = states.find((s) => s.owner === privateKeyToAccount(DEV.testUser).address)!;
    expect(alice.ratioBps).toBeLessThan(13_000n);
    const k = walletOf(DEV.testKeeper);
    const { request, result } = await pub.simulateContract({
      account: k.account,
      address: dep.VaultEngine,
      abi: VaultEngineAbi,
      functionName: 'liquidate',
      args: [dep.TestWETH, alice.owner, maxUint256, k.account.address],
    });
    await pub.waitForTransactionReceipt({ hash: await k.writeContract(request) });
    // Half the debt, which has grown by about an hour of the 2% stability fee.
    expect(result[0]).toBeGreaterThan(parseEther('750'));
    expect(result[0]).toBeLessThan(parseEther('750.01'));
    const left = await pub.readContract({ address: dep.QUSD!, abi: QUSDAbi, functionName: 'balanceOf', args: [k.account.address] });
    // (the mined call accrues a few more seconds of fee than the simulation did)
    expect(left).toBeLessThan(parseEther('4250'));
    expect(left).toBeGreaterThan(parseEther('4249.99'));

    // Emergency: the council stops new borrowing immediately.
    expect(cli('src/council/main.ts', ['pause'], council)).toMatch(/emergencyCall: success/);
    const c = await pub.readContract({ address: dep.VaultEngine, abi: VaultEngineAbi, functionName: 'collateral', args: [dep.TestWETH] });
    expect(c.mintPaused).toBe(true);
  }, 300_000);
});

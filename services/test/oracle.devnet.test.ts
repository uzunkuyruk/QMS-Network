import { createPublicClient, createWalletClient, http } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { HybridOracleAbi } from '../src/abi.js';
import { qmsTestnet } from '../src/chain.js';
import { ETH_USD, loadDeployment } from '../src/config.js';
import { HybridKey } from '../src/hybrid.js';
import { batchDigest } from '../src/oracle/digest.js';
import { publish } from '../src/oracle/publisher.js';
import { DEV, devnetUp, LOCAL_RPC } from './dev.js';

const up = await devnetUp();
const dep = loadDeployment('deployments/local.json');
const chain = { ...qmsTestnet, rpcUrls: { default: { http: [LOCAL_RPC] } } };
const pub = createPublicClient({ chain, transport: http(LOCAL_RPC) });

describe.skipIf(!up)('oracle against the local devnet', () => {
  const signer = new HybridKey(DEV.oracle, DEV.oracleSeed);
  const wallet = createWalletClient({ account: privateKeyToAccount(DEV.oracle), chain, transport: http(LOCAL_RPC) });

  let snap: unknown;
  beforeAll(async () => {
    snap = await pub.request({ method: 'evm_snapshot' as any });
    await signer.expandedKey(pub, dep.MLDSA44Verifier, '.cache/test');
  }, 60_000);
  afterAll(async () => {
    await pub.request({ method: 'evm_revert' as any, params: [snap] as any });
  });

  it('computes the same EIP-712 digest as the contract', async () => {
    const b = { round: 7n, timestamp: 1_800_000_000n, feedIds: [ETH_USD], prices: [3_000n * 10n ** 18n] };
    const onchain = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'batchDigest', args: [b] });
    expect(batchDigest(b, 19480, dep.HybridOracle)).toBe(onchain);
  });

  it('expanded key matches the registered commitment', async () => {
    const key = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'signer', args: [0n] });
    const { keccak256 } = await import('viem');
    expect(key.ecdsa).toBe(signer.address);
    expect(keccak256(await signer.expandedKey(pub, dep.MLDSA44Verifier, '.cache/test'))).toBe(key.ekHash);
  });

  it('publishes a hybrid-signed price the chain accepts', async () => {
    const price = 3_123_450_000_000_000_000_000n;
    const r = await publish({ pub, wallet, oracle: dep.HybridOracle, verifier: dep.MLDSA44Verifier, signer, signerIndex: 0n, feeds: [{ id: ETH_USD, price }] });
    console.log(`submit gas: ${r.gasUsed}`);
    const [p] = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'getPrice', args: [ETH_USD] });
    expect(p).toBe(price);
  }, 60_000);
});

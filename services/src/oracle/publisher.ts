import type { Address, Hex, PublicClient, WalletClient } from 'viem';
import { HybridOracleAbi } from '../abi.js';
import { withHeadroom } from '../chain.js';
import { HybridKey, ORACLE_CTX } from '../hybrid.js';
import { batchDigest, type Batch } from './digest.js';

export interface PublishResult {
  hash: Hex;
  round: bigint;
  digest: Hex;
  gasUsed: bigint;
}

/** Builds, signs (ECDSA + ML-DSA-44) and submits one price batch. */
export async function publish(opts: {
  pub: PublicClient;
  wallet: WalletClient;
  oracle: Address;
  verifier: Address;
  signer: HybridKey;
  signerIndex: bigint;
  feeds: { id: Hex; price: bigint }[];
  now?: bigint;
}): Promise<PublishResult> {
  const { pub, wallet, oracle, signer } = opts;
  const chainId = await pub.getChainId();
  const lastRound = await pub.readContract({ address: oracle, abi: HybridOracleAbi, functionName: 'lastRound' });
  // The observation time is now. Chain time can lag (no recent block) or lead (devnet time
  // warps); stay within the contract's window: not older than the last block, and at most
  // 45 s ahead of it (the contract allows 60 s of drift).
  const block = await pub.getBlock();
  const wall = BigInt(Math.floor(Date.now() / 1000));
  const capped = wall < block.timestamp + 45n ? wall : block.timestamp + 45n;
  const batch: Batch = {
    round: lastRound + 1n,
    timestamp: opts.now ?? (capped > block.timestamp ? capped : block.timestamp),
    feedIds: opts.feeds.map((f) => f.id),
    prices: opts.feeds.map((f) => f.price),
  };
  const digest = batchDigest(batch, chainId, oracle);
  const ek = await signer.expandedKey(pub, opts.verifier);
  const sig = await signer.sign(digest, ORACLE_CTX, ek);
  if (!signer.verifyMldsa(digest, ORACLE_CTX, sig.mldsaSig)) throw new Error('ML-DSA self-check failed');

  const { request } = await pub.simulateContract({
    account: wallet.account!,
    address: oracle,
    abi: HybridOracleAbi,
    functionName: 'submit',
    args: [batch, [opts.signerIndex], [sig]],
  });
  const hash = await wallet.writeContract({ ...request, gas: withHeadroom(await pub.estimateContractGas(request)) });
  const receipt = await pub.waitForTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new Error(`submit reverted in ${hash}`);
  return { hash, round: batch.round, digest, gasUsed: receipt.gasUsed };
}

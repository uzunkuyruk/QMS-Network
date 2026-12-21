/**
 * Independent, in-browser verification of the latest oracle update: the page re-checks both
 * halves of every hybrid signature (ECDSA and ML-DSA-44) itself, and asks the network whether
 * the block holding the update is finalized by QMS's hybrid finality.
 */
import { ml_dsa44 } from '@noble/post-quantum/ml-dsa.js';
import {
  decodeFunctionData,
  hashTypedData,
  hexToBytes,
  keccak256,
  parseAbiItem,
  recoverAddress,
  type Address,
  type Hex,
  type PublicClient,
} from 'viem';
import { HybridOracleAbi, RiskGovernorAbi } from './abi';
import { findLogs } from './logs';

export interface Verification {
  block: bigint;
  txHash: Hex;
  round: bigint;
  timestamp: bigint;
  signers: { index: bigint; ecdsa: boolean; mldsa: boolean | 'no-key'; address: Address }[];
  finalized: boolean;
}

const PRICE_UPDATED = parseAbiItem('event PriceUpdated(bytes32 indexed feedId, uint256 price, uint64 timestamp, uint64 round)');
const SIGNER_ADDED = parseAbiItem('event SignerAdded(uint256 indexed index, address ecdsa, bytes32 ekHash)');
const CALL_QUEUED = parseAbiItem('event CallQueued(uint256 indexed id, address indexed target, bytes data, uint64 eta)');
const CTX = new TextEncoder().encode('qUSD/oracle/v1');

async function recentLogs<T>(fetchRange: (from: bigint, to: bigint) => Promise<T[]>, head: bigint, span = 100n, maxSpans = 60) {
  for (let i = 0; i < maxSpans; i++) {
    const to = head - BigInt(i) * span;
    if (to < 0n) break;
    const from = to - span + 1n > 0n ? to - span + 1n : 0n;
    const logs = await fetchRange(from, to);
    if (logs.length) return logs;
  }
  return [];
}

/** The ML-DSA public key of signer `index`, recovered from the transaction that registered it. */
async function signerPublicKey(pub: PublicClient, oracle: Address, index: bigint, from: History): Promise<Hex | undefined> {
  const logs = await findLogs(pub, { address: oracle, event: SIGNER_ADDED, args: { index }, fromBlock: from.deployBlock ?? 0n, explorerApi: from.explorerApi });
  const log = logs[logs.length - 1];
  if (!log) return undefined;
  const tx = await pub.getTransaction({ hash: log.transactionHash! });
  try {
    const d = decodeFunctionData({ abi: HybridOracleAbi, data: tx.input });
    if (d.functionName === 'addSigner') return d.args[1];
  } catch {
    /* registered through the governor's timelock */
  }
  try {
    const d = decodeFunctionData({ abi: RiskGovernorAbi, data: tx.input });
    if (d.functionName === 'executeCall') {
      const q = await findLogs(pub, { address: tx.to!, event: CALL_QUEUED, args: { id: d.args[0] }, fromBlock: from.deployBlock ?? 0n, explorerApi: from.explorerApi });
      const inner = decodeFunctionData({ abi: HybridOracleAbi, data: q[0]!.args.data! });
      if (inner.functionName === 'addSigner') return inner.args[1];
    }
  } catch {
    /* unknown path */
  }
  return undefined;
}

/** Where event history starts, and the explorer API that serves it (the RPC limits log ranges). */
export interface History {
  deployBlock?: bigint;
  explorerApi?: string;
}

/** A PriceUpdated log to verify: where the update landed on-chain. */
export interface UpdateRef {
  blockNumber: bigint;
  transactionHash: Hex;
}

/** Finds the most recent update of `feedId` by scanning back from the head in 100-block steps. */
export async function latestUpdate(pub: PublicClient, oracle: Address, feedId: Hex): Promise<UpdateRef | undefined> {
  const head = await pub.getBlockNumber();
  const logs = await recentLogs(
    (fromBlock, toBlock) => pub.getLogs({ address: oracle, event: PRICE_UPDATED, args: { feedId }, fromBlock, toBlock }),
    head,
  );
  const log = logs[logs.length - 1];
  return log ? { blockNumber: log.blockNumber!, transactionHash: log.transactionHash! } : undefined;
}

export async function verifyLatest(pub: PublicClient, oracle: Address, feedId: Hex, from: History = {}): Promise<Verification | undefined> {
  const log = await latestUpdate(pub, oracle, feedId);
  return log ? verifyUpdate(pub, oracle, log, from) : undefined;
}

/** Re-verifies both signatures of every signer of the update in `log`, and checks its finality. */
export async function verifyUpdate(pub: PublicClient, oracle: Address, log: UpdateRef, from: History = {}): Promise<Verification | undefined> {
  const tx = await pub.getTransaction({ hash: log.transactionHash });
  const call = decodeFunctionData({ abi: HybridOracleAbi, data: tx.input });
  if (call.functionName !== 'submit') return undefined;
  const [batch, idx, sigs] = call.args;
  const chainId = await pub.getChainId();
  const digest = hashTypedData({
    domain: { name: 'qUSD HybridOracle', version: '1', chainId, verifyingContract: oracle },
    types: {
      PriceBatch: [
        { name: 'round', type: 'uint64' },
        { name: 'timestamp', type: 'uint64' },
        { name: 'feedIds', type: 'bytes32[]' },
        { name: 'prices', type: 'uint256[]' },
      ],
    },
    primaryType: 'PriceBatch',
    message: batch,
  });

  const signers: Verification['signers'] = [];
  for (let i = 0; i < idx.length; i++) {
    const index = idx[i]!;
    const s = sigs[i]!;
    const key = await pub.readContract({ address: oracle, abi: HybridOracleAbi, functionName: 'signer', args: [index] });
    const ecdsa = (await recoverAddress({ hash: digest, signature: s.ecdsaSig })) === key.ecdsa && keccak256(s.ek) === key.ekHash;
    const pk = await signerPublicKey(pub, oracle, index, from);
    const mldsa = pk ? ml_dsa44.verify(hexToBytes(s.mldsaSig), hexToBytes(digest), hexToBytes(pk), { context: CTX }) : ('no-key' as const);
    signers.push({ index, ecdsa, mldsa, address: key.ecdsa });
  }

  let finalized = false;
  try {
    const fin = await pub.getBlock({ blockTag: 'finalized' });
    finalized = fin.number !== null && fin.number >= log.blockNumber;
  } catch {
    finalized = false;
  }
  return { block: log.blockNumber, txHash: log.transactionHash, round: batch.round, timestamp: batch.timestamp, signers, finalized };
}

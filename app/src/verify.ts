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

async function recentLogs<T>(fetchRange: (from: bigint, to: bigint) => Promise<T[]>, head: bigint, span = 50_000n, maxSpans = 20) {
  for (let i = 0; i < maxSpans; i++) {
    const to = head - BigInt(i) * span;
    if (to < 0n) break;
    const from = to - span + 1n > 0n ? to - span + 1n : 0n;
    const logs = await fetchRange(from, to);
    if (logs.length) return logs;
  }
  return [];
}

/** All logs from `from` to `head`, fetched in spans the RPC accepts. */
export async function logsSince<T>(fetchRange: (from: bigint, to: bigint) => Promise<T[]>, from: bigint, head: bigint, span = 50_000n) {
  const out: T[] = [];
  for (let f = from; f <= head; f += span) out.push(...(await fetchRange(f, f + span - 1n < head ? f + span - 1n : head)));
  return out;
}

/** The ML-DSA public key of signer `index`, recovered from the transaction that registered it. */
async function signerPublicKey(pub: PublicClient, oracle: Address, index: bigint, head: bigint, deployBlock?: bigint): Promise<Hex | undefined> {
  const range = (fromBlock: bigint, toBlock: bigint) => pub.getLogs({ address: oracle, event: SIGNER_ADDED, args: { index }, fromBlock, toBlock });
  const logs = deployBlock === undefined ? await recentLogs(range, head) : await logsSince(range, deployBlock, head);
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
      const q = await logsSince(
        (fromBlock, toBlock) => pub.getLogs({ address: tx.to!, event: CALL_QUEUED, args: { id: d.args[0] }, fromBlock, toBlock }),
        deployBlock ?? 0n,
        tx.blockNumber!,
      );
      const inner = decodeFunctionData({ abi: HybridOracleAbi, data: q[0]!.args.data! });
      if (inner.functionName === 'addSigner') return inner.args[1];
    }
  } catch {
    /* unknown path */
  }
  return undefined;
}

export async function verifyLatest(pub: PublicClient, oracle: Address, feedId: Hex, deployBlock?: bigint): Promise<Verification | undefined> {
  const head = await pub.getBlockNumber();
  const logs = await recentLogs(
    (fromBlock, toBlock) => pub.getLogs({ address: oracle, event: PRICE_UPDATED, args: { feedId }, fromBlock, toBlock }),
    head,
  );
  const log = logs[logs.length - 1];
  if (!log) return undefined;
  const tx = await pub.getTransaction({ hash: log.transactionHash! });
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
    const pk = await signerPublicKey(pub, oracle, index, head, deployBlock);
    const mldsa = pk ? ml_dsa44.verify(hexToBytes(s.mldsaSig), hexToBytes(digest), hexToBytes(pk), { context: CTX }) : ('no-key' as const);
    signers.push({ index, ecdsa, mldsa, address: key.ecdsa });
  }

  let finalized = false;
  try {
    const fin = await pub.getBlock({ blockTag: 'finalized' });
    finalized = fin.number !== null && fin.number >= log.blockNumber!;
  } catch {
    finalized = false;
  }
  return { block: log.blockNumber!, txHash: log.transactionHash!, round: batch.round, timestamp: batch.timestamp, signers, finalized };
}

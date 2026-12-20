import { hashTypedData, type Address, type Hex } from 'viem';

export interface Batch {
  round: bigint;
  timestamp: bigint;
  feedIds: Hex[];
  prices: bigint[];
}

/** Off-chain twin of HybridOracle.batchDigest (EIP-712). Checked against the chain in tests. */
export function batchDigest(b: Batch, chainId: number, oracle: Address): Hex {
  return hashTypedData({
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
    message: b,
  });
}

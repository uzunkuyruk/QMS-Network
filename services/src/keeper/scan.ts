import { parseAbiItem, type Address, type PublicClient } from 'viem';
import { VaultEngineAbi } from '../abi.js';

export interface VaultState {
  owner: Address;
  collateral: bigint;
  debt: bigint;
  ratioBps: bigint; // 2^256-1 without debt
}

const DEPOSIT = parseAbiItem(
  'event Deposit(address indexed token, address indexed owner, uint256 amount)',
);

/** Every address that ever opened a vault for `token`, from Deposit logs. */
export async function vaultOwners(
  pub: PublicClient,
  engine: Address,
  token: Address,
  fromBlock = 0n,
  step = 50_000n,
): Promise<Address[]> {
  const head = await pub.getBlockNumber();
  const owners = new Set<Address>();
  for (let from = fromBlock; from <= head; from += step) {
    const to = from + step - 1n > head ? head : from + step - 1n;
    const logs = await pub.getLogs({ address: engine, event: DEPOSIT, args: { token }, fromBlock: from, toBlock: to });
    for (const l of logs) if (l.args.owner) owners.add(l.args.owner);
  }
  return [...owners];
}

/** Reads vault states in one multicall round trip. */
export async function vaultStates(pub: PublicClient, engine: Address, token: Address, owners: Address[]): Promise<VaultState[]> {
  if (owners.length === 0) return [];
  const calls = owners.flatMap((owner) => [
    { address: engine, abi: VaultEngineAbi, functionName: 'vaults', args: [token, owner] } as const,
    { address: engine, abi: VaultEngineAbi, functionName: 'debtOf', args: [token, owner] } as const,
    { address: engine, abi: VaultEngineAbi, functionName: 'collateralRatioBps', args: [token, owner] } as const,
  ]);
  // One multicall round trip where Multicall3 exists (QMS has it predeployed). Without it
  // viem reports every call as failed instead of throwing, so fall back to plain calls then.
  const single = () =>
    Promise.all(
      calls.map((c) =>
        pub.readContract(c as any).then(
          (result) => ({ status: 'success' as const, result }),
          (error) => ({ status: 'failure' as const, error }),
        ),
      ),
    );
  let res: { status: 'success' | 'failure'; result?: unknown }[] = await pub
    .multicall({ contracts: calls, allowFailure: true })
    .catch(single);
  if (res.every((r) => r.status === 'failure')) res = await single();
  return owners.map((owner, i) => {
    const v = res[3 * i]!;
    const d = res[3 * i + 1]!;
    const r = res[3 * i + 2]!;
    return {
      owner,
      collateral: v.status === 'success' ? (v.result as readonly [bigint, bigint])[0] : 0n,
      debt: d.status === 'success' ? (d.result as bigint) : 0n,
      ratioBps: r.status === 'success' ? (r.result as bigint) : 2n ** 256n - 1n,
    };
  });
}

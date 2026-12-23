/**
 * Tries to cheat the live oracle. Takes the newest price update from the chain and simulates it
 * again on the block before it was mined: once unchanged, then with one thing altered each time.
 * Only the unchanged one may pass. It sends nothing and needs no key.
 */
import { BaseError, ContractFunctionRevertedError, decodeFunctionData, formatEther, type AbiEvent, type Hex } from 'viem';
import { HybridOracleAbi } from './abi.js';
import { clients } from './chain.js';
import { ETH_USD, loadDeployment } from './config.js';
import { findLogs } from './logs.js';

const dep = loadDeployment();
const { pub } = clients();
const event = HybridOracleAbi.find((x) => x.type === 'event' && x.name === 'PriceUpdated') as AbiEvent;
const head = await pub.getBlockNumber();
const updates = await findLogs(pub, {
  address: dep.HybridOracle,
  event,
  args: { feedId: ETH_USD },
  fromBlock: head > 500n ? head - 500n : 0n,
  explorerApi: dep.explorerApi,
});
const last = updates.at(-1);
if (!last) throw new Error('no price update in the last 500 blocks');

const tx = await pub.getTransaction({ hash: last.transactionHash! });
const call = decodeFunctionData({ abi: HybridOracleAbi, data: tx.input });
if (call.functionName !== 'submit') throw new Error('not a price update');
const [batch, signers, sigs] = call.args;
console.log(`update ${tx.hash}\nETH/USD $${formatEther(batch.prices[0]!)}, round ${batch.round}, block ${tx.blockNumber}\n`);

/** Changes one bit in the middle of a hex string. */
function flip(h: Hex): Hex {
  const i = 2 + 2 * Math.floor((h.length - 2) / 4);
  const byte = Number.parseInt(h.slice(i, i + 2), 16) ^ 1;
  return (h.slice(0, i) + byte.toString(16).padStart(2, '0') + h.slice(i + 2)) as Hex;
}

type Args = typeof call.args;
const mined = tx.blockNumber!;
const before = mined - 1n;
const higher = { ...batch, prices: batch.prices.map((p) => (p * 101n) / 100n) };
const cases: [what: string, args: Args, block: bigint, expected: string][] = [
  ['unchanged', call.args, before, 'accepted'],
  ['price raised by 1%', [higher, signers, sigs], before, 'HybridEcdsaInvalid'],
  ['ECDSA signature altered', [batch, signers, sigs.map((s) => ({ ...s, ecdsaSig: flip(s.ecdsaSig) }))], before, 'HybridEcdsaInvalid'],
  ['ECDSA valid, ML-DSA-44 altered', [batch, signers, sigs.map((s) => ({ ...s, mldsaSig: flip(s.mldsaSig) }))], before, 'HybridMldsaInvalid'],
  ['another ML-DSA-44 key', [batch, signers, sigs.map((s) => ({ ...s, ek: flip(s.ek) }))], before, 'HybridKeyMismatch'],
  ['sent a second time', call.args, mined, 'StaleRound'],
];

async function simulate(args: Args, blockNumber: bigint): Promise<string> {
  try {
    await pub.simulateContract({
      address: dep.HybridOracle,
      abi: HybridOracleAbi,
      functionName: 'submit',
      args,
      account: tx.from,
      blockNumber,
    });
    return 'accepted';
  } catch (e) {
    const revert = e instanceof BaseError ? e.walk((x) => x instanceof ContractFunctionRevertedError) : undefined;
    if (!(revert instanceof ContractFunctionRevertedError)) throw e;
    return revert.data?.errorName ?? 'reverted';
  }
}

let wrong = 0;
for (const [what, args, block, expected] of cases) {
  const got = await simulate(args, block);
  const ok = got === expected;
  if (!ok) wrong++;
  console.log(what.padEnd(32) + (got === 'accepted' ? got : `rejected: ${got}`) + (ok ? '' : `   (expected ${expected})`));
}
if (wrong) process.exit(1);

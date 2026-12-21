/**
 * AI risk agent: reads the chain, runs the risk model, has Claude review the report for the
 * council, publishes the report, and proposes changes on-chain, each bound to the report's hash.
 *
 * Env: RPC_URL, DEPLOYMENT, AGENT_KEY, [DRY_RUN=1], [LLM=on|off], [REPORT_DIR=reports],
 *      [REPORT_BASE_URI], [PRICE_HISTORY=file.json], [PEG_PRICE], [FROM_BLOCK=0]
 * Claude credentials: `ant auth login`, or ANTHROPIC_API_KEY.
 */
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { keccak256, toBytes, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { RiskGovernorAbi } from '../abi.js';
import { clients, withHeadroom } from '../chain.js';
import { env, envHex, loadDeployment } from '../config.js';
import { reviewReport } from './llm.js';
import { analyze, type Recommendation } from './risk.js';
import { fetchDailyCloses, readState } from './state.js';
import { aprToRay, numToWad, PARAM_INDEX } from './units.js';

const dep = loadDeployment();
const account = privateKeyToAccount(envHex('AGENT_KEY'));
const { pub, wallet } = clients(account);
const dryRun = env('DRY_RUN', '1') !== '0';
const token = dep.TestWETH;

function onchainValue(r: Recommendation): bigint {
  if (r.param === 'DebtCeiling') return numToWad(r.proposed);
  if (r.param === 'StabilityFee') return aprToRay(r.proposed);
  return BigInt(Math.round(r.proposed));
}

const state = await readState(pub, dep, token, BigInt(env('FROM_BLOCK', String(dep.fromBlock ?? 0))));
const history = process.env.PRICE_HISTORY
  ? (JSON.parse(readFileSync(process.env.PRICE_HISTORY, 'utf8')) as number[])
  : await fetchDailyCloses();
const pegPrice = process.env.PEG_PRICE ? Number(process.env.PEG_PRICE) : undefined;
const report = analyze({ ...state, dailyCloses: history, pegPrice });

let llm: Awaited<ReturnType<typeof reviewReport>> | { skipped: string } = { skipped: 'LLM=off' };
if (env('LLM', 'on') !== 'off') {
  try {
    llm = await reviewReport(report);
  } catch (e) {
    llm = { skipped: `review unavailable: ${String(e).slice(0, 200)}` };
  }
}

const block = await pub.getBlockNumber();
const doc = { kind: 'qusd-risk-report', chainId: await pub.getChainId(), block: block.toString(), generatedAt: new Date().toISOString(), report, llm };
const body = JSON.stringify(doc, null, 2);
const hash = keccak256(toBytes(body)) as Hex;
const dir = env('REPORT_DIR', 'reports');
mkdirSync(dir, { recursive: true });
const file = `${dir}/${hash}.json`;
writeFileSync(file, body);
const uri = process.env.REPORT_BASE_URI ? `${process.env.REPORT_BASE_URI}/${hash}.json` : `file:${file}`;

console.log(report.summary);
if ('review' in llm) console.log(`\n[${llm.model}] ${llm.review.verdict}: ${llm.review.narrative}`);
else console.log(`\n(LLM review skipped: ${llm.skipped})`);
console.log(`\nreport ${file}\nhash   ${hash}`);

for (const r of report.recommendations) {
  const value = onchainValue(r);
  const param = PARAM_INDEX[r.param as keyof typeof PARAM_INDEX];
  const [ok, why] = await pub.readContract({ address: dep.RiskGovernor, abi: RiskGovernorAbi, functionName: 'checkPolicy', args: [token, param, value] });
  console.log(`\n${r.param}: ${r.current} -> ${r.proposed} (model target ${r.target})\n  ${r.reason}\n  on-chain policy: ${ok ? 'ok' : `rejected (${why})`}`);
  if (!ok || dryRun) continue;
  const { request, result } = await pub.simulateContract({
    account,
    address: dep.RiskGovernor,
    abi: RiskGovernorAbi,
    functionName: 'proposeParam',
    args: [token, param, value, hash, uri],
  });
  const tx = await wallet!.writeContract({ ...request, gas: withHeadroom(await pub.estimateContractGas(request)) });
  await pub.waitForTransactionReceipt({ hash: tx });
  console.log(`  proposed #${result} in ${tx}`);
}
if (dryRun) console.log('\nDRY_RUN: nothing sent. Set DRY_RUN=0 to propose.');

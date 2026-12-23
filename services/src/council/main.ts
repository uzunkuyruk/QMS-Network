/**
 * Council CLI: the human side of "AI proposes, human approves".
 *
 *   council list                 proposals and their state
 *   council show <id>            the agent's report, checked against its on-chain hash
 *   council approve <id>         hybrid-sign (ECDSA + ML-DSA-44) and start the timelock; refuses a
 *                                report that does not match its hash, or a proposal that QMS has
 *                                not finalized yet
 *   council cancel <id>          veto
 *   council execute <id>         apply an approved change after its timelock (anyone)
 *   council pause [token]        stop new borrowing immediately (emergency allowlist)
 *   council shutdown --confirm   global shutdown: stop the system for good (emergency allowlist)
 *
 * Env: RPC_URL, DEPLOYMENT, COUNCIL_ECDSA_KEY, COUNCIL_MLDSA_SEED (sender pays gas; any key
 * may relay, the signatures are what count: RELAYER_KEY optional).
 */
import { readFileSync } from 'node:fs';
import { encodeAbiParameters, encodeFunctionData, keccak256, pad, parseAbiItem, toBytes, toHex, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { RiskGovernorAbi, VaultEngineAbi } from '../abi.js';
import { clients, withHeadroom } from '../chain.js';
import { envHex, loadDeployment } from '../config.js';
import { GOVERNANCE_CTX, HybridKey } from '../hybrid.js';
import { findLogs } from '../logs.js';

const STATUS = ['None', 'Proposed', 'Approved', 'Executed', 'Cancelled'];
const PARAMS = [
  'MinCollateralRatio',
  'LiquidationRatio',
  'LiquidationBonus',
  'DebtCeiling',
  'MinDebt',
  'StabilityFee',
  'RedemptionFee',
  'SavingsRate',
  'PsmCeiling',
  'PsmFee',
];
const ACTION = { ApproveProposal: 0, CancelProposal: 1, QueueCall: 2, CancelCall: 3, EmergencyCall: 4 } as const;

const dep = loadDeployment();
const [cmd, arg] = process.argv.slice(2);
const council = () => new HybridKey(envHex('COUNCIL_ECDSA_KEY'), envHex('COUNCIL_MLDSA_SEED'));
const relayer = process.env.RELAYER_KEY ? privateKeyToAccount(process.env.RELAYER_KEY as Hex) : undefined;
const { pub, wallet, chain } = clients(relayer ?? (process.env.COUNCIL_ECDSA_KEY ? privateKeyToAccount(envHex('COUNCIL_ECDSA_KEY')) : undefined));
const gov = { address: dep.RiskGovernor, abi: RiskGovernorAbi } as const;

async function councilSig(action: number, payload: Hex) {
  const key = council();
  const [ecdsa] = await pub.readContract({ ...gov, functionName: 'council' });
  if (ecdsa !== key.address) throw new Error(`this key (${key.address}) is not the council (${ecdsa})`);
  const nonce = await pub.readContract({ ...gov, functionName: 'councilNonce' });
  const digest = await pub.readContract({ ...gov, functionName: 'councilDigest', args: [action, payload, nonce] });
  const ek = await key.expandedKey(pub, dep.MLDSA44Verifier);
  return key.sign(digest, GOVERNANCE_CTX, ek);
}

async function send(functionName: 'approve' | 'cancel' | 'execute' | 'emergencyCall', args: readonly unknown[]) {
  const { request } = await pub.simulateContract({ ...gov, account: wallet!.account!, functionName, args } as any);
  const hash = await wallet!.writeContract({ ...(request as any), gas: withHeadroom(await pub.estimateContractGas(request as any)) });
  const rc = await pub.waitForTransactionReceipt({ hash });
  console.log(`${functionName}: ${rc.status} in ${hash} (gas ${rc.gasUsed})`);
}

async function reportUri(id: bigint): Promise<string | undefined> {
  const logs = await findLogs(pub, {
    address: dep.RiskGovernor,
    event: parseAbiItem('event ParamProposed(uint256 indexed id, address indexed token, uint8 indexed param, uint256 value, bytes32 reportHash, string reportURI)'),
    args: { id },
    fromBlock: BigInt(dep.fromBlock ?? 0),
    explorerApi: dep.explorerApi,
  });
  return logs[0]?.args.reportURI as string | undefined;
}

async function loadReport(uri: string): Promise<string> {
  if (uri.startsWith('file:')) return readFileSync(uri.slice(5), 'utf8');
  // A github.com "blob" link is an HTML page; the committed bytes are on raw.githubusercontent.com.
  const m = uri.match(/^https:\/\/github\.com\/([^/]+\/[^/]+)\/blob\/(.+)$/);
  const r = await fetch(m ? `https://raw.githubusercontent.com/${m[1]}/${m[2]}` : uri);
  if (!r.ok) throw new Error(`${uri}: HTTP ${r.status}`);
  return r.text();
}

/** The agent's report for a proposal, or an error if it is not the one committed on-chain. */
async function checkedReport(id: bigint, reportHash: Hex) {
  const uri = await reportUri(id);
  if (!uri) throw new Error('no report URI on-chain');
  const body = await loadReport(uri);
  const ok = keccak256(toBytes(body)) === reportHash;
  console.log(`report ${uri}\nhash ${ok ? 'MATCHES' : 'DOES NOT MATCH'} the on-chain commitment ${reportHash}`);
  if (!ok) {
    console.error('The report DOES NOT MATCH its hash on-chain. Do not approve this proposal.');
    process.exit(2);
  }
  return JSON.parse(body);
}

/**
 * The council signs a proposal's number, not its content, so the content behind the number must be
 * final first: a reorg could otherwise put another proposal under the same number. QMS finality
 * takes about 20 seconds.
 */
async function waitUntilFinal(id: bigint) {
  if (chain.rpcUrls.default.http[0]!.includes('127.0.0.1')) return; // a local devnet has no finality
  const same = (x: unknown) => JSON.stringify(x, (_, v) => (typeof v === 'bigint' ? v.toString() : v));
  const now = await pub.readContract({ ...gov, functionName: 'proposal', args: [id] });
  for (let i = 0; i < 24; i++) {
    const final = await pub.readContract({ ...gov, functionName: 'proposal', args: [id], blockTag: 'finalized' }).catch(() => undefined);
    if (final && same(final) === same(now)) return console.log(`proposal #${id} is final on QMS`);
    await new Promise((r) => setTimeout(r, 5000));
  }
  throw new Error(`proposal #${id} is not final after two minutes; not signing`);
}

switch (cmd) {
  case 'list': {
    const n = await pub.readContract({ ...gov, functionName: 'proposalCount' });
    for (let i = 0n; i < n; i++) {
      const p = await pub.readContract({ ...gov, functionName: 'proposal', args: [i] });
      const eta = p.eta ? new Date(Number(p.eta) * 1000).toISOString() : '-';
      console.log(`#${i} ${STATUS[p.status]} ${PARAMS[p.param]} -> ${p.value} eta ${eta}`);
    }
    break;
  }
  case 'show': {
    const id = BigInt(arg!);
    const p = await pub.readContract({ ...gov, functionName: 'proposal', args: [id] });
    console.log(`#${id} ${STATUS[p.status]}: ${PARAMS[p.param]} -> ${p.value}`);
    const doc = await checkedReport(id, p.reportHash);
    console.log(`\n${doc.report.summary}`);
    for (const r of doc.report.recommendations) console.log(`- ${r.param}: ${r.current} -> ${r.proposed}. ${r.reason}`);
    if (doc.llm?.review) {
      const rv = doc.llm.review;
      console.log(`\nAI review (${doc.llm.model}): ${rv.verdict}\n${rv.narrative}`);
      for (const c of rv.concerns) console.log(`  concern: ${c}`);
      for (const q of rv.questions_for_council) console.log(`  question: ${q}`);
    } else console.log(`\nAI review: ${doc.llm?.skipped ?? 'none'}`);
    const [pok, why] = await pub.readContract({ ...gov, functionName: 'checkPolicy', args: [p.token, p.param, p.value] });
    console.log(`\non-chain policy now: ${pok ? 'ok' : `would fail (${why})`}`);
    break;
  }
  case 'approve':
  case 'cancel': {
    const id = BigInt(arg!);
    if (cmd === 'approve') {
      const p = await pub.readContract({ ...gov, functionName: 'proposal', args: [id] });
      await checkedReport(id, p.reportHash);
      await waitUntilFinal(id);
    }
    const action = cmd === 'approve' ? ACTION.ApproveProposal : ACTION.CancelProposal;
    const sig = await councilSig(action, pad(toHex(id), { size: 32 }));
    await send(cmd, [id, sig]);
    break;
  }
  case 'execute':
    await send('execute', [BigInt(arg!)]);
    break;
  case 'pause':
  case 'shutdown': {
    if (cmd === 'shutdown' && arg !== '--confirm') {
      console.log('A global shutdown cannot be undone. Run `council shutdown --confirm` to proceed.');
      process.exit(1);
    }
    const data =
      cmd === 'pause'
        ? encodeFunctionData({ abi: VaultEngineAbi, functionName: 'setMintPaused', args: [(arg as Hex) ?? dep.TestWETH, true] })
        : encodeFunctionData({ abi: VaultEngineAbi, functionName: 'shutdown' });
    const payload = keccak256(encodeAbiParameters([{ type: 'address' }, { type: 'bytes' }], [dep.VaultEngine, data]));
    const sig = await councilSig(ACTION.EmergencyCall, payload);
    await send('emergencyCall', [dep.VaultEngine, data, sig]);
    break;
  }
  default:
    console.log('usage: council <list|show|approve|cancel|execute|pause|shutdown> [id|token|--confirm]');
    process.exit(1);
}

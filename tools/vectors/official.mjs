// Fetches the published ML-DSA-44 test vectors and rewrites them, one JSON object per line, for
// contracts/test/MLDSA44Official.t.sol. Nothing is generated here: keys, messages, signatures and
// expected results are copied as published. Private keys are left out.
//
//   NIST ACVP   sigVer and sigGen, FIPS 204. The pre-hash (HashML-DSA) groups are skipped,
//               because the contract implements pure ML-DSA only.
//   Wycheproof  mldsa_44_verify: edge cases and known implementation mistakes (Apache-2.0).
//
// Usage: node official.mjs   (needs network access; the output is committed)
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ACVP = '3adf0837732eab0f801b387692b2db2166687208';
const WYCHEPROOF = 'cb2308fa39a7451e03405ef4796d62dc9924d82d';
const out = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'contracts', 'test', 'vectors');

const get = async (url) => {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`${r.status} ${url}`);
  return r.json();
};
const hex = (s) => '0x' + (s ?? '').toLowerCase();
const save = (name, rows) => {
  writeFileSync(join(out, name), rows.map((r) => JSON.stringify(r)).join('\n') + '\n');
  console.log(name, rows.length, 'cases,', rows.filter((r) => r.valid).length, 'valid');
};

// mode: "pure" (message + context), "internal" (M' given directly) or "mu" (mu given directly)
const nist = [];
for (const set of ['sigVer', 'sigGen']) {
  const file = await get(
    `https://raw.githubusercontent.com/usnistgov/ACVP-Server/${ACVP}/gen-val/json-files/ML-DSA-${set}-FIPS204/internalProjection.json`,
  );
  for (const g of file.testGroups) {
    if (g.parameterSet !== 'ML-DSA-44' || g.preHash === 'preHash') continue;
    const mode = g.signatureInterface === 'external' ? 'pure' : g.externalMu ? 'mu' : 'internal';
    for (const t of g.tests) {
      nist.push({
        id: `${set} tg${g.tgId} tc${t.tcId}: ${t.reason ?? 'signature made by NIST'}`,
        mode,
        pk: hex(t.pk),
        msg: hex(mode === 'mu' ? t.mu : t.message),
        ctx: hex(t.context),
        sig: hex(t.signature),
        valid: t.testPassed ?? true,
      });
    }
  }
}
save('nist-acvp-mldsa44.jsonl', nist);

const w = await get(
  `https://raw.githubusercontent.com/C2SP/wycheproof/${WYCHEPROOF}/testvectors_v1/mldsa_44_verify_test.json`,
);
save(
  'wycheproof-mldsa44.jsonl',
  w.testGroups.flatMap((g) =>
    g.tests.map((t) => ({
      id: `tc${t.tcId}: ${t.comment}`,
      mode: 'pure',
      pk: hex(g.publicKey),
      msg: hex(t.msg),
      ctx: hex(t.ctx),
      sig: hex(t.sig),
      valid: t.result === 'valid',
    })),
  ),
);

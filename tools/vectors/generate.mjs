// Generates test vectors for the on-chain SHAKE and ML-DSA-44 implementations.
// Reference implementation: @noble/post-quantum (FIPS 204) and @noble/hashes (FIPS 202).
// Output: contracts/test/vectors/*.json, read by the Foundry tests.
import { ml_dsa44 } from '@noble/post-quantum/ml-dsa.js';
import { shake128, shake256 } from '@noble/hashes/sha3.js';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const outDir = join(here, '..', '..', 'contracts', 'test', 'vectors');
mkdirSync(outDir, { recursive: true });

const hex = (u8) => '0x' + Buffer.from(u8).toString('hex');
// Deterministic pseudo-random bytes so the vectors are reproducible.
const det = (label, len) => shake256(new TextEncoder().encode(label), { dkLen: len });

// SHAKE vectors around the rate boundaries (168 for SHAKE128, 136 for SHAKE256).
const lengths = [0, 1, 33, 135, 136, 137, 167, 168, 169, 300, 1312];
const shake = { s128: [], s256: [] };
for (const n of lengths) {
  const input = det('shake-input-' + n, n);
  shake.s128.push({ input: hex(input), out: hex(shake128(input, { dkLen: 400 })) });
  shake.s256.push({ input: hex(input), out: hex(shake256(input, { dkLen: 300 })) });
}
writeFileSync(join(outDir, 'shake.json'), JSON.stringify(shake, null, 2));

// ML-DSA-44 vectors: several keys and messages, plus tampered cases.
const cases = [];
for (let i = 0; i < 4; i++) {
  const { publicKey, secretKey } = ml_dsa44.keygen(det('keygen-seed-' + i, 32));
  const msg = det('message-' + i, 32 + i * 50);
  const sig = ml_dsa44.sign(msg, secretKey, { extraEntropy: false });
  if (!ml_dsa44.verify(sig, msg, publicKey)) throw new Error('reference verify failed');
  cases.push({ name: `valid-${i}`, pk: hex(publicKey), msg: hex(msg), sig: hex(sig), valid: true });

  const badMsg = Uint8Array.from(msg); badMsg[0] ^= 1;
  cases.push({ name: `wrong-message-${i}`, pk: hex(publicKey), msg: hex(badMsg), sig: hex(sig), valid: false });

  const badSig = Uint8Array.from(sig); badSig[100] ^= 0x10; // inside z
  cases.push({ name: `tampered-z-${i}`, pk: hex(publicKey), msg: hex(msg), sig: hex(badSig), valid: ml_dsa44.verify(badSig, msg, publicKey) });

  const badC = Uint8Array.from(sig); badC[3] ^= 0x01; // inside c~
  cases.push({ name: `tampered-c-${i}`, pk: hex(publicKey), msg: hex(msg), sig: hex(badC), valid: false });

  const badHint = Uint8Array.from(sig); badHint[2420 - 1] = 0xff; // malformed hint counter
  cases.push({ name: `malformed-hint-${i}`, pk: hex(publicKey), msg: hex(msg), sig: hex(badHint), valid: ml_dsa44.verify(badHint, msg, publicKey) });
}
// Signature from one key checked against another key.
cases.push({ name: 'wrong-key', pk: cases[5].pk, msg: cases[0].msg, sig: cases[0].sig, valid: false });

writeFileSync(join(outDir, 'mldsa44.json'), JSON.stringify({ cases }, null, 2));
console.log(`wrote ${shake.s128.length * 2} SHAKE vectors and ${cases.length} ML-DSA-44 vectors to ${outDir}`);

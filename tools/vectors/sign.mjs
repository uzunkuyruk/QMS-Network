// Test helper for Foundry's vm.ffi: deterministic ML-DSA-44 keys and signatures.
//   node sign.mjs pk  <seed32hex>
//   node sign.mjs sig <seed32hex> <msghex> <ctxhex>
// Prints 0x-prefixed hex (Foundry decodes it to bytes).
import { ml_dsa44 } from '@noble/post-quantum/ml-dsa.js';

const hex = (s) => Uint8Array.from(Buffer.from(s.replace(/^0x/, ''), 'hex'));
const [mode, seed, msg, ctx] = process.argv.slice(2);
const { publicKey, secretKey } = ml_dsa44.keygen(hex(seed));
let out;
if (mode === 'pk') out = publicKey;
else if (mode === 'sig') out = ml_dsa44.sign(hex(msg), secretKey, { context: hex(ctx ?? ''), extraEntropy: false });
else throw new Error('mode must be pk or sig');
process.stdout.write('0x' + Buffer.from(out).toString('hex'));

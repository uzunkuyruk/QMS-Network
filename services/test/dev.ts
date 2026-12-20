// Well-known anvil development keys (public, for the local devnet ONLY) and the ML-DSA
// seeds the local deploy script registers. Never use these anywhere else.
import type { Hex } from 'viem';

export const LOCAL_RPC = process.env.LOCAL_RPC ?? 'http://127.0.0.1:8545';
export const DEV = {
  deployer: '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80' as Hex,
  oracle: '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d' as Hex,
  council: '0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a' as Hex,
  agent: '0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6' as Hex,
  alice: '0x92db14e403b83dfe3df233f83dfa3a0d7096f21ca9b0d6d6b8d88b2b4ec1564e' as Hex,
  keeper: '0x4bbbf85ce3377467afe5d46f804f221813b2bb87f24d81f60f1fcdbf7cbf4356' as Hex,
  // Accounts used only by the lifecycle test (the demo seeder uses alice and keeper).
  testUser: '0xdbda1821b80551c9d65939329250298aa3472ba22feea921c0cf5d620ea67b97' as Hex,
  testKeeper: '0x2a871d0798f97d79848a013d4936a73bf4cc922c825d33c1cf7073dff6d409c6' as Hex,
  oracleSeed: '0x0a2b0c73401bfb099896c0328553e4ff0927d89d797c216f81054232d4d0c397' as Hex,
  councilSeed: '0x738ffc505a95d086be318654cebd50df603f5fcc576385adbbbf92c7a231f5fb' as Hex,
};

export async function devnetUp(): Promise<boolean> {
  try {
    const r = await fetch(LOCAL_RPC, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_chainId', params: [] }),
      signal: AbortSignal.timeout(1000),
    });
    return r.ok;
  } catch {
    return false;
  }
}

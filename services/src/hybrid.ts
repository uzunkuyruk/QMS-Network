import { ml_dsa44 } from '@noble/post-quantum/ml-dsa.js';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { bytesToHex, decodeFunctionResult, encodeFunctionData, hexToBytes, keccak256, type Address, type Hex, type PublicClient } from 'viem';
import { privateKeyToAccount, sign, type PrivateKeyAccount } from 'viem/accounts';
import { MLDSA44VerifierAbi } from './abi.js';

/** The on-chain struct HybridAuth.Sig. */
export interface HybridSig {
  ecdsaSig: Hex;
  mldsaSig: Hex;
  ek: Hex;
}

/**
 * A hybrid signer: one secp256k1 key and one ML-DSA-44 key (from a 32-byte seed).
 * Every signature carries both halves; the chain accepts it only if both verify.
 */
export class HybridKey {
  readonly account: PrivateKeyAccount;
  readonly mldsaPublicKey: Uint8Array;
  private readonly mldsaSecretKey: Uint8Array;
  private ek?: Hex;

  constructor(
    private readonly ecdsaPrivateKey: Hex,
    mldsaSeed: Hex,
  ) {
    const seed = hexToBytes(mldsaSeed);
    if (seed.length !== 32) throw new Error('ML-DSA seed must be 32 bytes');
    this.account = privateKeyToAccount(ecdsaPrivateKey);
    const { publicKey, secretKey } = ml_dsa44.keygen(seed);
    this.mldsaPublicKey = publicKey;
    this.mldsaSecretKey = secretKey;
  }

  get address(): Address {
    return this.account.address;
  }

  get mldsaPublicKeyHex(): Hex {
    return bytesToHex(this.mldsaPublicKey);
  }

  /**
   * The expanded key the contracts verify against. Computed by the on-chain verifier itself
   * (eth_call, no gas spent), so it is byte-identical to the registered commitment.
   */
  async expandedKey(pub: PublicClient, verifier: Address, cacheDir = '.cache'): Promise<Hex> {
    if (this.ek) return this.ek;
    // The expanded format belongs to the verifier, so the cache is per verifier and key.
    const file = `${cacheDir}/ek-${verifier.slice(2, 10).toLowerCase()}-${keccak256(this.mldsaPublicKey).slice(2, 18)}.hex`;
    if (existsSync(file)) {
      this.ek = readFileSync(file, 'utf8').trim() as Hex;
    } else {
      // ~6M gas of computation: pass an explicit gas cap, some RPCs default lower.
      const { data } = await pub.call({
        to: verifier,
        data: encodeFunctionData({ abi: MLDSA44VerifierAbi, functionName: 'expandKey', args: [this.mldsaPublicKeyHex] }),
        gas: 30_000_000n,
      });
      if (!data) throw new Error('expandKey returned no data');
      this.ek = decodeFunctionResult({ abi: MLDSA44VerifierAbi, functionName: 'expandKey', data });
      mkdirSync(cacheDir, { recursive: true });
      writeFileSync(file, this.ek);
    }
    return this.ek;
  }

  /** Signs a 32-byte digest with both schemes. `ctx` is the ML-DSA context string. */
  async sign(digest: Hex, ctx: string, ek: Hex): Promise<HybridSig> {
    const ecdsaSig = await sign({ hash: digest, privateKey: this.ecdsaPrivateKey, to: 'hex' });
    const mldsaSig = ml_dsa44.sign(hexToBytes(digest), this.mldsaSecretKey, {
      context: new TextEncoder().encode(ctx),
      extraEntropy: false,
    });
    return { ecdsaSig, mldsaSig: bytesToHex(mldsaSig), ek };
  }

  /** Local self-check of the post-quantum half (the contract repeats it). */
  verifyMldsa(digest: Hex, ctx: string, sig: Hex): boolean {
    return ml_dsa44.verify(hexToBytes(sig), hexToBytes(digest), this.mldsaPublicKey, {
      context: new TextEncoder().encode(ctx),
    });
  }
}

export const ORACLE_CTX = 'qUSD/oracle/v1';
export const GOVERNANCE_CTX = 'qUSD/governance/v1';

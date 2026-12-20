// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IMLDSA44Verifier} from "../interfaces/IMLDSA44Verifier.sol";

/// @title HybridAuth
/// @notice ECDSA + ML-DSA-44 hybrid signatures, the same pairing idea QMS uses for finality
///         (classical + post-quantum). A hybrid signature is valid only if BOTH halves verify,
///         so it stays secure as long as either scheme is unbroken: ECDSA covers a flaw in the
///         young lattice scheme today, ML-DSA covers a quantum computer tomorrow.
library HybridAuth {
    /// @notice A hybrid identity: an EVM address (ECDSA) and a commitment to an expanded
    ///         ML-DSA-44 public key, keccak256(MLDSA44.expandKey(pk)).
    struct Key {
        address ecdsa;
        bytes32 ekHash;
    }

    /// @notice One hybrid signature over a 32-byte digest.
    /// @param ecdsaSig 65-byte secp256k1 signature over the digest (no EIP-191 prefix).
    /// @param mldsaSig 2420-byte ML-DSA-44 signature over the digest, with context `ctx`.
    /// @param ek The signer's expanded ML-DSA-44 key (checked against Key.ekHash).
    struct Sig {
        bytes ecdsaSig;
        bytes mldsaSig;
        bytes ek;
    }

    error HybridKeyMismatch();
    error HybridEcdsaInvalid();
    error HybridMldsaInvalid();

    /// @notice Reverts unless `s` is a valid hybrid signature by `key` over `digest`.
    function check(
        IMLDSA44Verifier verifier,
        Key memory key,
        bytes32 digest,
        bytes memory ctx,
        Sig calldata s
    ) internal view {
        if (keccak256(s.ek) != key.ekHash) revert HybridKeyMismatch();
        // OZ ECDSA rejects malleable (high-s) signatures and the zero address.
        (address rec, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, s.ecdsaSig);
        if (err != ECDSA.RecoverError.NoError || rec != key.ecdsa) revert HybridEcdsaInvalid();
        if (!verifier.verifyExpanded(s.ek, abi.encodePacked(digest), ctx, s.mldsaSig)) revert HybridMldsaInvalid();
    }
}

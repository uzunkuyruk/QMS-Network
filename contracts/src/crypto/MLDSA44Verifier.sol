// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MLDSA44} from "./MLDSA44.sol";
import {IMLDSA44Verifier} from "../interfaces/IMLDSA44Verifier.sol";

/// @title MLDSA44Verifier
/// @notice Stateless ML-DSA-44 (FIPS 204) verifier, deployed once and shared. Any contract on
///         QMS can call it to check the same post-quantum signature scheme the network uses
///         for finality.
contract MLDSA44Verifier is IMLDSA44Verifier {
    /// @notice ML-DSA.Verify(pk, message, sig, ctx), pure variant. About 15.5M gas.
    function verify(bytes calldata pk, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        pure
        override
        returns (bool)
    {
        return MLDSA44.verify(pk, message, ctx, sig);
    }

    /// @notice Precomputes everything that depends on the key alone. About 12M gas, once per key.
    function expandKey(bytes calldata pk) external pure override returns (bytes memory) {
        return MLDSA44.expandKey(pk);
    }

    /// @notice Verify against an expanded key. About 4.4M gas.
    /// @dev The caller must check `ek` against its own commitment, keccak256(expandKey(pk)).
    function verifyExpanded(bytes calldata ek, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        pure
        override
        returns (bool)
    {
        return MLDSA44.verifyExpanded(ek, message, ctx, sig);
    }
}

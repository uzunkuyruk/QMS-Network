// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";

/// @title HybridVault
/// @notice Example: tokens that leave only with a hybrid signature, using the verifier already
///         deployed on QMS Testnet. Stealing them takes a break of ECDSA and of ML-DSA-44.
contract HybridVault is EIP712 {
    using SafeERC20 for IERC20;

    bytes32 public constant SEND_TYPEHASH = keccak256("Send(address token,address to,uint256 amount,uint256 nonce)");
    bytes public constant CONTEXT = "example/hybrid-vault/v1";

    IMLDSA44Verifier public immutable verifier;
    HybridAuth.Key public owner;
    uint256 public nonce;

    /// @param mldsaPk The owner's 1312-byte ML-DSA-44 public key. It is expanded on-chain once, and
    ///        the hash of the result is what later signatures are checked against.
    constructor(IMLDSA44Verifier verifier_, address ecdsa, bytes memory mldsaPk) EIP712("HybridVault", "1") {
        verifier = verifier_;
        owner = HybridAuth.Key({ecdsa: ecdsa, ekHash: keccak256(verifier_.expandKey(mldsaPk))});
    }

    function digest(IERC20 token, address to, uint256 amount) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(SEND_TYPEHASH, address(token), to, amount, nonce)));
    }

    /// @notice Anyone may relay the call; the signature decides.
    function send(IERC20 token, address to, uint256 amount, HybridAuth.Sig calldata sig) external {
        bytes32 d = digest(token, to, amount);
        nonce++;
        HybridAuth.check(verifier, owner, d, CONTEXT, sig);
        token.safeTransfer(to, amount);
    }
}

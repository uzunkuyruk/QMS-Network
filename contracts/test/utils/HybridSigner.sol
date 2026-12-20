// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {HybridAuth} from "../../src/crypto/HybridAuth.sol";
import {IMLDSA44Verifier} from "../../src/interfaces/IMLDSA44Verifier.sol";

/// @notice Test identities with an ECDSA key (Foundry) and an ML-DSA-44 key (@noble via ffi).
abstract contract HybridSigner is Test {
    struct Identity {
        uint256 ecdsaKey;
        address ecdsa;
        bytes32 mldsaSeed;
        bytes pk;
        bytes ek;
    }

    function _identity(IMLDSA44Verifier verifier, string memory label) internal returns (Identity memory id) {
        (id.ecdsa, id.ecdsaKey) = makeAddrAndKey(label);
        id.mldsaSeed = keccak256(bytes(label));
        id.pk = _mldsaPk(id.mldsaSeed);
        id.ek = verifier.expandKey(id.pk);
    }

    function _mldsaPk(bytes32 seed) internal returns (bytes memory) {
        string[] memory cmd = new string[](4);
        cmd[0] = "node";
        cmd[1] = "../tools/vectors/sign.mjs";
        cmd[2] = "pk";
        cmd[3] = vm.toString(seed);
        return vm.ffi(cmd);
    }

    function _mldsaSign(bytes32 seed, bytes memory message, bytes memory ctx) internal returns (bytes memory) {
        string[] memory cmd = new string[](6);
        cmd[0] = "node";
        cmd[1] = "../tools/vectors/sign.mjs";
        cmd[2] = "sig";
        cmd[3] = vm.toString(seed);
        cmd[4] = vm.toString(message);
        cmd[5] = ctx.length == 0 ? "0x" : vm.toString(ctx);
        return vm.ffi(cmd);
    }

    function _sign(Identity memory id, bytes32 digest, bytes memory ctx) internal returns (HybridAuth.Sig memory s) {
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(id.ecdsaKey, digest);
        s.ecdsaSig = abi.encodePacked(r, ss, v);
        s.mldsaSig = _mldsaSign(id.mldsaSeed, abi.encodePacked(digest), ctx);
        s.ek = id.ek;
    }
}

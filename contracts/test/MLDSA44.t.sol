// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {MLDSA44} from "../src/crypto/MLDSA44.sol";

contract MLDSA44Harness {
    function verify(bytes memory pk, bytes memory message, bytes memory ctx, bytes memory sig)
        external
        pure
        returns (bool)
    {
        return MLDSA44.verify(pk, message, ctx, sig);
    }

    function expandKey(bytes memory pk) external pure returns (bytes memory) {
        return MLDSA44.expandKey(pk);
    }

    function verifyExpanded(bytes memory ek, bytes memory message, bytes memory ctx, bytes memory sig)
        external
        pure
        returns (bool)
    {
        return MLDSA44.verifyExpanded(ek, message, ctx, sig);
    }
}

/// @notice Checks the on-chain verifier against vectors from @noble/post-quantum
///         (tools/vectors/generate.mjs): valid signatures, tampered signatures, wrong
///         messages, wrong keys and malformed hint encodings.
contract MLDSA44Test is Test {
    MLDSA44Harness internal h;
    string internal json;

    function setUp() public {
        h = new MLDSA44Harness();
        json = vm.readFile("test/vectors/mldsa44.json");
    }

    function _case(uint256 i)
        internal
        view
        returns (string memory name, bytes memory pk, bytes memory message, bytes memory sig, bool valid)
    {
        string memory key = string.concat(".cases[", vm.toString(i), "]");
        name = vm.parseJsonString(json, string.concat(key, ".name"));
        pk = vm.parseJsonBytes(json, string.concat(key, ".pk"));
        message = vm.parseJsonBytes(json, string.concat(key, ".msg"));
        sig = vm.parseJsonBytes(json, string.concat(key, ".sig"));
        valid = vm.parseJsonBool(json, string.concat(key, ".valid"));
    }

    function test_AllVectors() public view {
        for (uint256 i; i < 21; ++i) {
            (string memory name, bytes memory pk, bytes memory message, bytes memory sig, bool valid) = _case(i);
            assertEq(h.verify(pk, message, "", sig), valid, name);
        }
    }

    function test_GasValidSignature() public {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        uint256 before = gasleft();
        bool ok = h.verify(pk, message, "", sig);
        uint256 used = before - gasleft();
        assertTrue(ok);
        console2.log("ML-DSA-44 verify gas (full, incl. key expansion):", used);
    }

    function test_RejectsWrongLengths() public view {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        assertFalse(h.verify(new bytes(1311), message, "", sig));
        assertFalse(h.verify(pk, message, "", new bytes(2419)));
        assertFalse(h.verify(pk, message, new bytes(256), sig));
    }

    function test_ContextStringIsBound() public view {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        // Signed with the empty context; any other context must fail.
        assertFalse(h.verify(pk, message, "qUSD", sig));
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_RandomSignatureBitFlipRejected(uint16 pos, uint8 bit) public view {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        uint256 p = uint256(pos) % sig.length;
        sig[p] = bytes1(uint8(sig[p]) ^ uint8(1 << (bit % 8)));
        assertFalse(h.verify(pk, message, "", sig));
    }

    function test_ExpandedMatchesFullOnAllVectors() public view {
        for (uint256 i; i < 21; ++i) {
            (string memory name, bytes memory pk, bytes memory message, bytes memory sig, bool valid) = _case(i);
            bytes memory ek = h.expandKey(pk);
            assertEq(ek.length, MLDSA44.EK_BYTES);
            assertEq(h.verifyExpanded(ek, message, "", sig), valid, name);
        }
    }

    function test_GasExpanded() public {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        uint256 g0 = gasleft();
        bytes memory ek = h.expandKey(pk);
        uint256 g1 = gasleft();
        bool ok = h.verifyExpanded(ek, message, "", sig);
        uint256 g2 = gasleft();
        assertTrue(ok);
        console2.log("ML-DSA-44 expandKey gas (one-off, at key registration):", g0 - g1);
        console2.log("ML-DSA-44 verifyExpanded gas:", g1 - g2);
    }

    function test_ExpandedRejectsWrongLengthsAndContext() public view {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        bytes memory ek = h.expandKey(pk);
        assertFalse(h.verifyExpanded(new bytes(ek.length - 1), message, "", sig));
        assertFalse(h.verifyExpanded(ek, message, "", new bytes(2419)));
        assertFalse(h.verifyExpanded(ek, message, "qUSD", sig));
    }

    /// forge-config: default.fuzz.runs = 32
    function testFuzz_ExpandedKeyBitFlipRejected(uint16 pos, uint8 bit) public view {
        (, bytes memory pk, bytes memory message, bytes memory sig,) = _case(0);
        bytes memory ek = h.expandKey(pk);
        uint256 p = uint256(pos) % ek.length;
        ek[p] = bytes1(uint8(ek[p]) ^ uint8(1 << (bit % 8)));
        assertFalse(h.verifyExpanded(ek, message, "", sig));
    }
}

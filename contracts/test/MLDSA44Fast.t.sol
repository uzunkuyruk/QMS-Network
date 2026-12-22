// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {MLDSA44Verifier} from "../src/crypto/MLDSA44Verifier.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";

/// @notice MLDSA44VerifierFast on the published vectors and against the original verifier.
contract MLDSA44FastTest is Test {
    MLDSA44VerifierFast v = new MLDSA44VerifierFast();
    MLDSA44Verifier old = new MLDSA44Verifier();

    function _run(string memory path, uint256 want) internal {
        uint256 n;
        while (true) {
            string memory l = vm.readLine(path);
            if (bytes(l).length == 0) break;
            if (keccak256(bytes(vm.parseJsonString(l, ".mode"))) != keccak256("pure")) continue;
            ++n;
            bytes memory pk = vm.parseJsonBytes(l, ".pk");
            bytes memory m = vm.parseJsonBytes(l, ".msg");
            bytes memory c = vm.parseJsonBytes(l, ".ctx");
            bytes memory s = vm.parseJsonBytes(l, ".sig");
            bool valid = vm.parseJsonBool(l, ".valid");
            string memory id = vm.parseJsonString(l, ".id");
            assertEq(v.verify(pk, m, c, s), valid, id);
            if (pk.length == 1312) assertEq(v.verifyExpanded(v.expandKey(pk), m, c, s), valid, id);
        }
        assertEq(n, want);
    }

    function test_FastNistAcvpVectors() public {
        _run("test/vectors/nist-acvp-mldsa44.jsonl", 45);
    }

    function test_FastWycheproofVectors() public {
        _run("test/vectors/wycheproof-mldsa44.jsonl", 180);
    }

    function test_FastRejectsWrongLengths() public {
        (bytes memory pk, bytes memory m, bytes memory s) = _case();
        bytes memory ek = v.expandKey(pk);
        assertTrue(v.verifyExpanded(ek, m, "", s));
        assertFalse(v.verifyExpanded(new bytes(ek.length - 1), m, "", s));
        assertFalse(v.verifyExpanded(ek, m, "", new bytes(2419)));
        assertFalse(v.verifyExpanded(ek, m, new bytes(256), s));
        assertFalse(v.verify(new bytes(1311), m, "", s));
        vm.expectRevert();
        v.expandKey(new bytes(1313));
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_FastMatchesOriginal(uint256 at, uint8 bit_, bool flip) public view {
        (bytes memory pk, bytes memory m, bytes memory s) = _case();
        if (flip) s[at % s.length] ^= bytes1(uint8(1 << (bit_ % 8)));
        bool got = v.verify(pk, m, "", s);
        assertEq(got, !flip);
        assertEq(got, old.verify(pk, m, "", s));
    }

    function test_FastGas() public view {
        (bytes memory pk, bytes memory m, bytes memory s) = _case();
        uint256 g0 = gasleft();
        bytes memory ek = v.expandKey(pk);
        uint256 g1 = gasleft();
        bool ok = v.verifyExpanded(ek, m, "", s);
        uint256 g2 = gasleft();
        assertTrue(ok);
        console2.log("fast expandKey gas:", g0 - g1);
        console2.log("fast verifyExpanded gas:", g1 - g2);
        assertLt(g1 - g2, 1_400_000);
    }

    function _case() internal view returns (bytes memory pk, bytes memory m, bytes memory s) {
        string memory j = vm.readFile("test/vectors/mldsa44.json");
        pk = vm.parseJsonBytes(j, ".cases[0].pk");
        m = vm.parseJsonBytes(j, ".cases[0].msg");
        s = vm.parseJsonBytes(j, ".cases[0].sig");
    }
}

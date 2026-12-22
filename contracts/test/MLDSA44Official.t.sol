// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MLDSA44} from "../src/crypto/MLDSA44.sol";
import {Shake} from "../src/crypto/Shake.sol";

contract OfficialVectorHarness {
    function verify(bytes calldata pk, bytes calldata m, bytes calldata ctx, bytes calldata sig)
        external
        pure
        returns (bool)
    {
        return MLDSA44.verify(pk, m, ctx, sig);
    }

    /// @dev The path the oracle and the governor use: expand the key once, then verify.
    function verifyExpanded(bytes calldata pk, bytes calldata m, bytes calldata ctx, bytes calldata sig)
        external
        pure
        returns (bool)
    {
        return MLDSA44.verifyExpanded(MLDSA44.expandKey(pk), m, ctx, sig);
    }

    function verifyMu(bytes calldata pk, bytes calldata mu, bytes calldata sig) external pure returns (bool) {
        return MLDSA44.verifyMu(pk, mu, sig);
    }

    /// @dev ML-DSA.Verify_internal takes the formatted message M' and computes mu = H(H(pk) || M').
    function verifyInternal(bytes calldata pk, bytes calldata mPrime, bytes calldata sig)
        external
        pure
        returns (bool)
    {
        bytes memory mu = Shake.shake256(abi.encodePacked(Shake.shake256(pk, 64), mPrime), 64);
        return MLDSA44.verifyMu(pk, mu, sig);
    }
}

/// @notice Runs the verifier against the published ML-DSA-44 vectors: NIST ACVP (FIPS 204) and
///         Wycheproof. tools/vectors/official.mjs fetches them at pinned commits.
contract MLDSA44OfficialTest is Test {
    OfficialVectorHarness internal h;

    function setUp() public {
        h = new OfficialVectorHarness();
    }

    function test_NistAcvpVectors() public {
        (uint256 total, uint256 valid) = _run("test/vectors/nist-acvp-mldsa44.jsonl");
        assertEq(total, 135);
        assertEq(valid, 99);
    }

    function test_WycheproofVectors() public {
        (uint256 total, uint256 valid) = _run("test/vectors/wycheproof-mldsa44.jsonl");
        assertEq(total, 180);
        assertEq(valid, 77);
    }

    function _run(string memory path) internal returns (uint256 total, uint256 valid) {
        while (true) {
            string memory line = vm.readLine(path);
            if (bytes(line).length == 0) break;
            bool expected = vm.parseJsonBool(line, ".valid");
            _check(line, expected);
            ++total;
            if (expected) ++valid;
        }
        vm.closeFile(path);
    }

    function _check(string memory line, bool expected) internal view {
        string memory id = vm.parseJsonString(line, ".id");
        bytes32 mode = keccak256(bytes(vm.parseJsonString(line, ".mode")));
        bytes memory pk = vm.parseJsonBytes(line, ".pk");
        bytes memory m = vm.parseJsonBytes(line, ".msg");
        bytes memory sig = vm.parseJsonBytes(line, ".sig");

        if (mode == keccak256("mu")) {
            assertEq(h.verifyMu(pk, m, sig), expected, id);
        } else if (mode == keccak256("internal")) {
            assertEq(h.verifyInternal(pk, m, sig), expected, id);
        } else {
            bytes memory ctx = vm.parseJsonBytes(line, ".ctx");
            assertEq(h.verify(pk, m, ctx, sig), expected, id);
            // A key of the wrong length cannot be expanded: that reverts, which is a rejection too.
            try h.verifyExpanded(pk, m, ctx, sig) returns (bool ok) {
                assertEq(ok, expected, string.concat("expanded: ", id));
            } catch {
                assertFalse(expected, string.concat("reverted: ", id));
                assertTrue(pk.length != MLDSA44.PK_BYTES, string.concat("unexpected revert: ", id));
            }
        }
    }
}

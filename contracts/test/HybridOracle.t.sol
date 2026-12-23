// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/Test.sol";
import {HybridSigner} from "./utils/HybridSigner.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {HybridOracle} from "../src/oracle/HybridOracle.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";

contract HybridOracleTest is HybridSigner {
    bytes32 constant ETH = keccak256("ETH/USD");
    bytes32 constant BTC = keccak256("BTC/USD");
    bytes constant CTX = "qUSD/oracle/v1";

    MLDSA44VerifierFast verifier;
    HybridOracle oracle;
    Identity alice;
    Identity bob;
    Identity mallory;
    uint64 round;

    function setUp() public {
        vm.warp(1_800_000_000);
        verifier = new MLDSA44VerifierFast();
        oracle = new HybridOracle(IMLDSA44Verifier(address(verifier)), address(this));
        alice = _identity(verifier, "alice");
        bob = _identity(verifier, "bob");
        mallory = _identity(verifier, "mallory");
        oracle.addSigner(alice.ecdsa, alice.pk);
        oracle.addSigner(bob.ecdsa, bob.pk);
        oracle.setThreshold(1);
        oracle.configureFeed(ETH, 1 hours, 1_000, 5 minutes); // 10% band
        oracle.configureFeed(BTC, 1 hours, 1_000, 5 minutes);
    }

    // ------------------------------------------------------------------ helpers

    function _batch(bytes32 id, uint256 price) internal returns (HybridOracle.Batch memory b) {
        b.round = ++round;
        b.timestamp = uint64(block.timestamp);
        b.feedIds = new bytes32[](1);
        b.feedIds[0] = id;
        b.prices = new uint256[](1);
        b.prices[0] = price;
    }

    function _signAs(HybridOracle.Batch memory b, Identity memory who, uint256 idx)
        internal
        returns (uint256[] memory ids, HybridAuth.Sig[] memory sigs)
    {
        ids = new uint256[](1);
        ids[0] = idx;
        sigs = new HybridAuth.Sig[](1);
        sigs[0] = _sign(who, oracle.batchDigest(b), CTX);
    }

    function _push(bytes32 id, uint256 price) internal {
        HybridOracle.Batch memory b = _batch(id, price);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        oracle.submit(b, ids, sigs);
    }

    // ------------------------------------------------------------------ happy path

    function test_SubmitUpdatesPrice() public {
        _push(ETH, 3_000e18);
        (uint256 p, uint256 t) = oracle.getPrice(ETH);
        assertEq(p, 3_000e18);
        assertEq(t, block.timestamp);
        assertEq(oracle.lastRound(), 1);
    }

    function test_MultiFeedBatch() public {
        HybridOracle.Batch memory b;
        b.round = 1;
        b.timestamp = uint64(block.timestamp);
        b.feedIds = new bytes32[](2);
        b.feedIds[0] = ETH;
        b.feedIds[1] = BTC;
        b.prices = new uint256[](2);
        b.prices[0] = 3_000e18;
        b.prices[1] = 90_000e18;
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, bob, 1);
        oracle.submit(b, ids, sigs);
        (uint256 p,) = oracle.getPrice(BTC);
        assertEq(p, 90_000e18);
    }

    function test_GasSubmit() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        uint256 g = gasleft();
        oracle.submit(b, ids, sigs);
        console2.log("HybridOracle.submit gas (1 signer, 1 feed):", g - gasleft());
    }

    /// @dev Five signers in one transaction: under the 2^24 gas cap (EIP-7825) with calldata
    ///      priced at 16 gas a byte, and under the 128 KB transaction size limit of most clients.
    function test_FiveSignersFitInOneTransaction() public {
        Identity[5] memory who = [alice, bob, _identity(verifier, "c"), _identity(verifier, "d"), _identity(verifier, "e")];
        for (uint256 i = 2; i < 5; ++i) oracle.addSigner(who[i].ecdsa, who[i].pk);
        oracle.setThreshold(5);
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        uint256[] memory ids = new uint256[](5);
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](5);
        for (uint256 i; i < 5; ++i) {
            ids[i] = i;
            sigs[i] = _sign(who[i], oracle.batchDigest(b), CTX);
        }
        bytes memory data = abi.encodeCall(oracle.submit, (b, ids, sigs));
        uint256 g = gasleft();
        (bool ok,) = address(oracle).call(data);
        g = g - gasleft() + 21_000 + 16 * data.length;
        assertTrue(ok);
        console2.log("5 signers: gas with calldata, calldata bytes:", g, data.length);
        assertLt(g, 1 << 24);
        assertLt(data.length, 128 * 1024 - 1024);
    }

    // ------------------------------------------------------------------ signatures

    function test_RejectsUnregisteredSigner() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, mallory, 0);
        vm.expectRevert(HybridAuth.HybridKeyMismatch.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_RejectsWrongEcdsaHalf() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(mallory.ecdsaKey, oracle.batchDigest(b));
        sigs[0].ecdsaSig = abi.encodePacked(r, s, v);
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        oracle.submit(b, ids, sigs);
    }

    /// @notice The quantum scenario: the attacker forges ECDSA (has the key) but not ML-DSA.
    function test_RejectsWhenOnlyEcdsaIsForged() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        sigs[0].mldsaSig = _mldsaSign(mallory.mldsaSeed, abi.encodePacked(oracle.batchDigest(b)), CTX);
        vm.expectRevert(HybridAuth.HybridMldsaInvalid.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_RejectsSignatureOverOtherPrice() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        b.prices[0] = 1e18; // relayer tampers with the payload
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_RejectsWrongContext() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        sigs[0].mldsaSig = _mldsaSign(alice.mldsaSeed, abi.encodePacked(oracle.batchDigest(b)), "qUSD/governance/v1");
        vm.expectRevert(HybridAuth.HybridMldsaInvalid.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_ThresholdTwoNeedsBothSigners() public {
        oracle.setThreshold(2);
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        vm.expectRevert(HybridOracle.NotEnoughSignatures.selector);
        oracle.submit(b, ids, sigs);

        bytes32 d = oracle.batchDigest(b);
        ids = new uint256[](2);
        ids[0] = 0;
        ids[1] = 1;
        sigs = new HybridAuth.Sig[](2);
        sigs[0] = _sign(alice, d, CTX);
        sigs[1] = _sign(bob, d, CTX);
        oracle.submit(b, ids, sigs);
        (uint256 p,) = oracle.getPrice(ETH);
        assertEq(p, 3_000e18);
    }

    function test_RejectsDuplicateSigner() public {
        oracle.setThreshold(2);
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        HybridAuth.Sig memory s = _sign(alice, oracle.batchDigest(b), CTX);
        uint256[] memory ids = new uint256[](2);
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](2);
        sigs[0] = s;
        sigs[1] = s;
        vm.expectRevert(HybridOracle.SignersNotAscending.selector);
        oracle.submit(b, ids, sigs);
    }

    // ------------------------------------------------------------------ freshness

    function test_RejectsReplay() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        oracle.submit(b, ids, sigs);
        vm.expectRevert(HybridOracle.StaleRound.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_RejectsOldBatch() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        vm.warp(block.timestamp + 301);
        vm.expectRevert(HybridOracle.BatchTooOld.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_RejectsFutureBatch() public {
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        b.timestamp = uint64(block.timestamp + 61);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        vm.expectRevert(HybridOracle.BatchFromFuture.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_StalePriceFailsClosed() public {
        _push(ETH, 3_000e18);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(HybridOracle.StalePrice.selector, ETH));
        oracle.getPrice(ETH);
    }

    function test_UnknownFeedRejected() public {
        HybridOracle.Batch memory b = _batch(keccak256("DOGE/USD"), 1e17);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        vm.expectRevert(abi.encodeWithSelector(HybridOracle.UnknownFeed.selector, keccak256("DOGE/USD")));
        oracle.submit(b, ids, sigs);
    }

    // ------------------------------------------------------------------ circuit breaker

    function test_LargeMoveFreezesThenConfirms() public {
        _push(ETH, 3_000e18);
        vm.warp(block.timestamp + 60);
        _push(ETH, 2_400e18); // -20%: outside the 10% band
        vm.expectRevert(abi.encodeWithSelector(HybridOracle.FeedIsFrozen.selector, ETH));
        oracle.getPrice(ETH);

        vm.warp(block.timestamp + 60);
        _push(ETH, 2_410e18); // agrees, but too soon to confirm
        assertTrue(oracle.feed(ETH).frozen);

        vm.warp(block.timestamp + 5 minutes);
        _push(ETH, 2_420e18); // independent confirmation after the delay
        (uint256 p,) = oracle.getPrice(ETH);
        assertEq(p, 2_420e18);
    }

    function test_SpikeThenRevertThaws() public {
        _push(ETH, 3_000e18);
        vm.warp(block.timestamp + 60);
        _push(ETH, 9_000e18); // glitch
        vm.warp(block.timestamp + 60);
        _push(ETH, 3_010e18); // back to normal: the spike never became the price
        (uint256 p,) = oracle.getPrice(ETH);
        assertEq(p, 3_010e18);
    }

    function test_GovernorResolvesFreeze() public {
        _push(ETH, 3_000e18);
        vm.warp(block.timestamp + 60);
        _push(ETH, 2_000e18);
        oracle.resolveFreeze(ETH, true);
        (uint256 p,) = oracle.getPrice(ETH);
        assertEq(p, 2_000e18);
    }

    // ------------------------------------------------------------------ admin

    function test_OnlyGovernor() public {
        vm.startPrank(mallory.ecdsa);
        vm.expectRevert(HybridOracle.OnlyGovernor.selector);
        oracle.setThreshold(1);
        vm.expectRevert(HybridOracle.OnlyGovernor.selector);
        oracle.addSigner(mallory.ecdsa, mallory.pk);
        vm.expectRevert(HybridOracle.OnlyGovernor.selector);
        oracle.resolveFreeze(ETH, true);
        vm.stopPrank();
    }

    function test_SignerKeyIsCommittedOnChain() public view {
        assertEq(oracle.signer(0).ekHash, keccak256(alice.ek));
        assertEq(oracle.signer(1).ecdsa, bob.ecdsa);
    }

    function test_RemoveSignerKeepsThresholdSatisfiable() public {
        oracle.setThreshold(2);
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.removeSigner(0);
        oracle.setThreshold(1);
        oracle.removeSigner(0);
        assertEq(oracle.signerCount(), 1);
        assertEq(oracle.signer(0).ecdsa, bob.ecdsa);
    }

    function test_MaxBatchAgeIsBounded() public {
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.setMaxBatchAge(0);
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.setMaxBatchAge(1 hours + 1);
        oracle.setMaxBatchAge(60);
        HybridOracle.Batch memory b = _batch(ETH, 3_000e18);
        b.timestamp = uint64(block.timestamp - 61);
        (uint256[] memory ids, HybridAuth.Sig[] memory sigs) = _signAs(b, alice, 0);
        vm.expectRevert(HybridOracle.BatchTooOld.selector);
        oracle.submit(b, ids, sigs);
    }

    function test_FeedConfigIsBounded() public {
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.configureFeed(ETH, 0, 1_000, 5 minutes);
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.configureFeed(ETH, 1 hours, 5_001, 5 minutes);
        vm.expectRevert(HybridOracle.BadConfig.selector);
        oracle.configureFeed(ETH, 1 hours, 1_000, 1 days + 1);
    }

    /// @dev Known limitation (docs/SECURITY.md): the contract does not stop the council from
    ///      registering one key twice, which would let one signer count twice.
    function test_KnownLimit_SameKeyCanBeRegisteredTwice() public {
        uint256 again = oracle.addSigner(alice.ecdsa, alice.pk);
        assertEq(oracle.signer(again).ekHash, oracle.signer(0).ekHash);
    }
}

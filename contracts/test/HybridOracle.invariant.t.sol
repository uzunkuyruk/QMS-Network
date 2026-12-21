// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {HybridOracle} from "../src/oracle/HybridOracle.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";

/// @notice Stands in for the ML-DSA verifier so these tests can drive thousands of signed
///         updates. The real verifier is covered by MLDSA44.t.sol and HybridOracle.t.sol;
///         here the ML-DSA half answers `ok`, and the ECDSA half is fully real.
contract MockMldsa is IMLDSA44Verifier {
    bool public ok = true;

    function setOk(bool v) external {
        ok = v;
    }

    function verify(bytes calldata, bytes calldata, bytes calldata, bytes calldata) external view returns (bool) {
        return ok;
    }

    function expandKey(bytes calldata pk) external pure returns (bytes memory) {
        return pk;
    }

    function verifyExpanded(bytes calldata, bytes calldata, bytes calldata, bytes calldata)
        external
        view
        returns (bool)
    {
        return ok;
    }
}

/// @dev Shared setup: one hybrid signer, threshold 1, ETH/USD with a 10% band and 5 min confirm.
abstract contract OracleFixture is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    uint16 constant BAND = 1_000;
    uint32 constant CONFIRM = 300;
    uint32 constant MAX_AGE = 3_600;
    bytes constant EK = hex"c0ffee";

    MockMldsa mldsa;
    HybridOracle oracle;
    uint256 signerKey = 0xA11CE;

    function _deploy() internal {
        vm.warp(1_800_000_000);
        mldsa = new MockMldsa();
        oracle = new HybridOracle(IMLDSA44Verifier(address(mldsa)), address(this));
        oracle.addSigner(vm.addr(signerKey), EK);
        oracle.setThreshold(1);
        oracle.configureFeed(ETH, MAX_AGE, BAND, CONFIRM);
    }
}

/// @notice Library of helpers to build and sign batches.
library Batches {
    function one(bytes32 id, uint256 price, uint64 round, uint64 ts) internal pure returns (HybridOracle.Batch memory b) {
        b.round = round;
        b.timestamp = ts;
        b.feedIds = new bytes32[](1);
        b.feedIds[0] = id;
        b.prices = new uint256[](1);
        b.prices[0] = price;
    }
}

contract OracleHandler is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    HybridOracle public oracle;
    uint256 internal key;
    bytes internal ek;

    uint256 public accepted; // successful submits
    uint256 public violations; // properties broken by a successful submit
    uint256 public priceChanges;
    uint256 public freezesSeen;
    uint256 internal reference_ = 3_000e18;

    constructor(HybridOracle o, uint256 k, bytes memory e) {
        oracle = o;
        key = k;
        ek = e;
    }

    function _sign(HybridOracle.Batch memory b) internal view returns (HybridAuth.Sig[] memory sigs) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, oracle.batchDigest(b));
        sigs = new HybridAuth.Sig[](1);
        sigs[0] = HybridAuth.Sig({ecdsaSig: abi.encodePacked(r, s, v), mldsaSig: hex"00", ek: ek});
    }

    function _within(uint256 a, uint256 b, uint256 bps) internal pure returns (bool) {
        uint256 d = a > b ? a - b : b - a;
        return d * 10_000 <= b * bps;
    }

    /// Submits a price that is a random move from the last one, or a return to the stored level.
    function submit(uint256 moveBps, uint256 back, bool returnToStored) external {
        HybridOracle.Feed memory before = oracle.feed(ETH);
        uint256 p = returnToStored && before.price != 0
            ? before.price
            : reference_ * bound(moveBps, 7_000, 14_000) / 10_000;
        p = bound(p, 1e15, 1e24);
        uint64 ts = uint64(block.timestamp - bound(back, 0, 30));
        HybridOracle.Batch memory b = Batches.one(ETH, p, oracle.lastRound() + 1, ts);
        uint256[] memory idx = new uint256[](1);

        try oracle.submit(b, idx, _sign(b)) {
            accepted++;
            reference_ = p;
            HybridOracle.Feed memory a = oracle.feed(ETH);
            if (a.frozen) freezesSeen++;
            if (a.updatedAt < before.updatedAt) violations++;
            if (a.price != before.price || a.updatedAt != before.updatedAt) {
                priceChanges++;
                // A new price leaves the feed unfrozen, at the submitted value and time.
                if (a.frozen || a.price != p || a.updatedAt != ts) violations++;
                if (before.price != 0) {
                    bool inBand = _within(p, before.price, before.maxDeviationBps);
                    bool confirmed = before.frozen && _within(p, before.pendingPrice, before.maxDeviationBps)
                        && ts >= before.pendingSince + before.confirmDelay;
                    if (!inBand && !confirmed) violations++;
                }
            }
        } catch {}
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 90 minutes));
    }
}

/// @notice The price state machine: whatever sequence of signed reports arrives, a price
///         outside the band of the last one is never accepted without a confirmation.
contract HybridOracleInvariantTest is OracleFixture {
    OracleHandler handler;

    function setUp() public {
        _deploy();
        handler = new OracleHandler(oracle, signerKey, EK);
        targetContract(address(handler));
    }

    function invariant_NoUnconfirmedJump() public view {
        assertEq(handler.violations(), 0, "accepted a price outside the band without confirmation");
    }

    function invariant_RoundsCountAcceptedReports() public view {
        assertEq(oracle.lastRound(), handler.accepted());
    }

    /// getPrice either returns the stored, fresh, unfrozen price or reverts: never anything else.
    function invariant_ReadsFailClosed() public view {
        HybridOracle.Feed memory f = oracle.feed(ETH);
        try oracle.getPrice(ETH) returns (uint256 p, uint256 t) {
            assertEq(p, f.price);
            assertEq(t, f.updatedAt);
            assertFalse(f.frozen);
            assertLe(block.timestamp, t + f.maxAge);
        } catch {
            assertTrue(f.frozen || f.price == 0 || block.timestamp > f.updatedAt + f.maxAge, "reverted on a good feed");
        }
    }
}

/// @notice The ECDSA half of the hybrid signature, fuzzed with a stand-in ML-DSA verifier.
contract HybridOracleSignatureFuzzTest is OracleFixture {
    uint256 constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function setUp() public {
        _deploy();
    }

    function _submit(HybridOracle.Batch memory b, uint256 k, bytes memory ek) internal {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(k, oracle.batchDigest(b));
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](1);
        sigs[0] = HybridAuth.Sig({ecdsaSig: abi.encodePacked(r, s, v), mldsaSig: hex"00", ek: ek});
        oracle.submit(b, new uint256[](1), sigs);
    }

    function testFuzz_RejectsAnyOtherEcdsaKey(uint256 other) public {
        other = bound(other, 1, N - 1);
        vm.assume(other != signerKey);
        HybridOracle.Batch memory b = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        this.submitAs(b, other, EK);
    }

    function testFuzz_RejectsTamperedBatch(uint256 price, uint8 field) public {
        price = bound(price, 1, type(uint128).max);
        HybridOracle.Batch memory signed = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, oracle.batchDigest(signed));
        HybridOracle.Batch memory sent = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        field %= 3;
        if (field == 0) {
            vm.assume(price != 3_000e18);
            sent.prices[0] = price;
        } else if (field == 1) {
            sent.round = 2;
        } else {
            sent.timestamp -= 1;
        }
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](1);
        sigs[0] = HybridAuth.Sig({ecdsaSig: abi.encodePacked(r, s, v), mldsaSig: hex"00", ek: EK});
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        oracle.submit(sent, new uint256[](1), sigs);
    }

    function test_RejectsMalleatedSignature() public {
        HybridOracle.Batch memory b = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, oracle.batchDigest(b));
        // (r, n - s, v ^ 1) recovers the same address but is non-canonical: it must be refused.
        bytes32 s2 = bytes32(N - uint256(s));
        uint8 v2 = v == 27 ? 28 : 27;
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](1);
        sigs[0] = HybridAuth.Sig({ecdsaSig: abi.encodePacked(r, s2, v2), mldsaSig: hex"00", ek: EK});
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        oracle.submit(b, new uint256[](1), sigs);
    }

    function testFuzz_RejectsWrongExpandedKey(bytes memory ek) public {
        vm.assume(keccak256(ek) != keccak256(EK));
        HybridOracle.Batch memory b = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        vm.expectRevert(HybridAuth.HybridKeyMismatch.selector);
        this.submitAs(b, signerKey, ek);
    }

    function test_ValidEcdsaAloneIsNotEnough() public {
        mldsa.setOk(false);
        HybridOracle.Batch memory b = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        vm.expectRevert(HybridAuth.HybridMldsaInvalid.selector);
        this.submitAs(b, signerKey, EK);
    }

    function test_ValidHybridIsAccepted() public {
        HybridOracle.Batch memory b = Batches.one(ETH, 3_000e18, 1, uint64(block.timestamp));
        this.submitAs(b, signerKey, EK);
        (uint256 p,) = oracle.getPrice(ETH);
        assertEq(p, 3_000e18);
    }

    function submitAs(HybridOracle.Batch memory b, uint256 k, bytes memory ek) external {
        _submit(b, k, ek);
    }
}

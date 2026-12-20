// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {HybridAuth} from "../crypto/HybridAuth.sol";
import {IMLDSA44Verifier} from "../interfaces/IMLDSA44Verifier.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title HybridOracle
/// @notice Price oracle whose reports must carry hybrid ECDSA + ML-DSA-44 signatures from a
///         threshold of registered signers. Anyone may relay a signed batch.
/// @dev Defences, in the order a batch meets them:
///      1. Rounds strictly increase, and a batch must be fresh (no replay of old reports).
///      2. `threshold` distinct signers, each with BOTH an ECDSA and an ML-DSA-44 signature
///         over the EIP-712 digest. ML-DSA uses the context string "qUSD/oracle/v1".
///      3. Per-feed circuit breaker: a move larger than `maxDeviationBps` freezes the feed.
///         It thaws when a later batch, at least `confirmDelay` after the jump, confirms the
///         new level (or returns to the old one), or when governance resolves it. A single
///         bad batch therefore cannot move collateral prices by more than the band.
///      4. Readers revert on stale or frozen feeds, so consumers fail closed.
contract HybridOracle is IPriceOracle, EIP712 {
    struct Feed {
        uint128 price;
        uint64 updatedAt;
        uint32 maxAge;
        uint16 maxDeviationBps;
        bool enabled;
        bool frozen;
        uint128 pendingPrice;
        uint64 pendingSince;
        uint32 confirmDelay;
    }

    bytes32 public constant BATCH_TYPEHASH =
        keccak256("PriceBatch(uint64 round,uint64 timestamp,bytes32[] feedIds,uint256[] prices)");
    bytes public constant MLDSA_CONTEXT = "qUSD/oracle/v1";
    uint256 public constant MAX_FUTURE_DRIFT = 60;
    uint256 public constant MAX_SIGNERS = 16;

    IMLDSA44Verifier public immutable verifier;
    address public governor;
    uint8 public threshold;
    uint64 public lastRound;
    /// @notice A batch older than this (by its own timestamp) is rejected.
    uint32 public maxBatchAge = 300;

    HybridAuth.Key[] internal _signers;
    mapping(bytes32 => Feed) internal _feeds;

    event SignerAdded(uint256 indexed index, address ecdsa, bytes32 ekHash);
    event SignerRemoved(uint256 indexed index, address ecdsa);
    event ThresholdSet(uint8 threshold);
    event FeedConfigured(bytes32 indexed feedId, uint32 maxAge, uint16 maxDeviationBps, uint32 confirmDelay);
    event PriceUpdated(bytes32 indexed feedId, uint256 price, uint64 timestamp, uint64 round);
    event FeedFrozen(bytes32 indexed feedId, uint256 lastPrice, uint256 pendingPrice);
    event FeedThawed(bytes32 indexed feedId, uint256 price);
    event GovernorTransferred(address indexed governor);
    event MaxBatchAgeSet(uint32 maxBatchAge);

    error OnlyGovernor();
    error BadLength();
    error StaleRound();
    error BatchTooOld();
    error BatchFromFuture();
    error NotEnoughSignatures();
    error SignersNotAscending();
    error UnknownFeed(bytes32 feedId);
    error BadPrice();
    error StalePrice(bytes32 feedId);
    error FeedIsFrozen(bytes32 feedId);
    error BadConfig();
    error NotFrozen();

    constructor(IMLDSA44Verifier verifier_, address governor_) EIP712("qUSD HybridOracle", "1") {
        verifier = verifier_;
        governor = governor_;
        emit GovernorTransferred(governor_);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert OnlyGovernor();
        _;
    }

    // ------------------------------------------------------------------ reporting

    /// @notice A price report: one observation time, many feeds.
    struct Batch {
        uint64 round;
        uint64 timestamp;
        bytes32[] feedIds;
        uint256[] prices;
    }

    /// @notice Submits a signed price batch.
    /// @param signerIdx Indices of the signing keys, strictly ascending (no double counting).
    /// @param sigs One hybrid signature per index, over `batchDigest(batch)`.
    function submit(Batch calldata batch, uint256[] calldata signerIdx, HybridAuth.Sig[] calldata sigs) external {
        uint256 n = batch.feedIds.length;
        if (n == 0 || n != batch.prices.length || signerIdx.length != sigs.length) revert BadLength();
        if (batch.round <= lastRound) revert StaleRound();
        if (batch.timestamp > block.timestamp + MAX_FUTURE_DRIFT) revert BatchFromFuture();
        if (batch.timestamp + maxBatchAge < block.timestamp) revert BatchTooOld();
        _checkSignatures(batchDigest(batch), signerIdx, sigs);

        lastRound = batch.round;
        for (uint256 i; i < n; ++i) {
            _apply(batch.feedIds[i], batch.prices[i], batch.timestamp, batch.round);
        }
    }

    function _checkSignatures(bytes32 digest, uint256[] calldata signerIdx, HybridAuth.Sig[] calldata sigs)
        internal
        view
    {
        uint256 t = threshold;
        if (t == 0 || signerIdx.length < t) revert NotEnoughSignatures();
        bytes memory ctx = MLDSA_CONTEXT;
        uint256 prev;
        for (uint256 i; i < signerIdx.length; ++i) {
            uint256 idx = signerIdx[i];
            if (i > 0 && idx <= prev) revert SignersNotAscending();
            prev = idx;
            HybridAuth.check(verifier, _signers[idx], digest, ctx, sigs[i]);
        }
    }

    /// @notice EIP-712 digest that signers sign (both halves of the hybrid signature).
    function batchDigest(Batch calldata batch) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    BATCH_TYPEHASH,
                    batch.round,
                    batch.timestamp,
                    keccak256(abi.encodePacked(batch.feedIds)),
                    keccak256(abi.encodePacked(batch.prices))
                )
            )
        );
    }

    function _apply(bytes32 id, uint256 p, uint64 ts, uint64 round) internal {
        Feed storage f = _feeds[id];
        if (!f.enabled) revert UnknownFeed(id);
        if (p == 0 || p > type(uint128).max) revert BadPrice();
        if (ts <= f.updatedAt) return; // an older observation never overwrites a newer one

        uint256 cur = f.price;
        if (cur == 0) {
            _set(f, id, p, ts, round);
            return;
        }
        uint256 band = f.maxDeviationBps;
        if (f.frozen) {
            uint256 pend = f.pendingPrice;
            if (_within(p, cur, band)) {
                // The jump was not confirmed: back to the old level.
                _thaw(f, id, p, ts, round);
            } else if (_within(p, pend, band) && ts >= f.pendingSince + f.confirmDelay) {
                // An independent later batch confirms the new level.
                _thaw(f, id, p, ts, round);
            } else if (!_within(p, pend, band)) {
                f.pendingPrice = uint128(p);
                f.pendingSince = ts;
            }
            return;
        }
        if (_within(p, cur, band)) {
            _set(f, id, p, ts, round);
        } else {
            f.frozen = true;
            f.pendingPrice = uint128(p);
            f.pendingSince = ts;
            emit FeedFrozen(id, cur, p);
        }
    }

    function _set(Feed storage f, bytes32 id, uint256 p, uint64 ts, uint64 round) private {
        f.price = uint128(p);
        f.updatedAt = ts;
        emit PriceUpdated(id, p, ts, round);
    }

    function _thaw(Feed storage f, bytes32 id, uint256 p, uint64 ts, uint64 round) private {
        f.frozen = false;
        f.pendingPrice = 0;
        f.pendingSince = 0;
        _set(f, id, p, ts, round);
        emit FeedThawed(id, p);
    }

    /// @dev |a - b| <= b * bps / 10_000
    function _within(uint256 a, uint256 b, uint256 bps) private pure returns (bool) {
        uint256 d = a > b ? a - b : b - a;
        return d * 10_000 <= b * bps;
    }

    // ------------------------------------------------------------------ reading

    function getPrice(bytes32 feedId) external view returns (uint256 price, uint256 updatedAt) {
        Feed storage f = _feeds[feedId];
        if (!f.enabled) revert UnknownFeed(feedId);
        if (f.frozen) revert FeedIsFrozen(feedId);
        price = f.price;
        updatedAt = f.updatedAt;
        if (price == 0 || block.timestamp > updatedAt + f.maxAge) revert StalePrice(feedId);
    }

    function feed(bytes32 feedId) external view returns (Feed memory) {
        return _feeds[feedId];
    }

    function signer(uint256 index) external view returns (HybridAuth.Key memory) {
        return _signers[index];
    }

    function signerCount() external view returns (uint256) {
        return _signers.length;
    }

    // ------------------------------------------------------------------ governance

    /// @notice Registers a hybrid signer. The ML-DSA key is expanded on-chain here, so the
    ///         commitment can never point at anything but a real public key.
    function addSigner(address ecdsa, bytes calldata mldsaPk) external onlyGovernor returns (uint256 index) {
        if (ecdsa == address(0) || _signers.length >= MAX_SIGNERS) revert BadConfig();
        bytes32 ekHash = keccak256(verifier.expandKey(mldsaPk));
        index = _signers.length;
        _signers.push(HybridAuth.Key({ecdsa: ecdsa, ekHash: ekHash}));
        emit SignerAdded(index, ecdsa, ekHash);
    }

    /// @notice Removes a signer; the last signer takes its index.
    function removeSigner(uint256 index) external onlyGovernor {
        uint256 last = _signers.length - 1;
        address gone = _signers[index].ecdsa;
        if (index != last) _signers[index] = _signers[last];
        _signers.pop();
        if (threshold > _signers.length) revert BadConfig();
        emit SignerRemoved(index, gone);
    }

    function setThreshold(uint8 t) external onlyGovernor {
        if (t == 0 || t > _signers.length) revert BadConfig();
        threshold = t;
        emit ThresholdSet(t);
    }

    function configureFeed(bytes32 feedId, uint32 maxAge, uint16 maxDeviationBps, uint32 confirmDelay)
        external
        onlyGovernor
    {
        if (maxAge == 0 || maxDeviationBps == 0 || maxDeviationBps > 5_000 || confirmDelay > 1 days) {
            revert BadConfig();
        }
        Feed storage f = _feeds[feedId];
        f.enabled = true;
        f.maxAge = maxAge;
        f.maxDeviationBps = maxDeviationBps;
        f.confirmDelay = confirmDelay;
        emit FeedConfigured(feedId, maxAge, maxDeviationBps, confirmDelay);
    }

    /// @notice Human resolution of a frozen feed: accept the pending price or keep the old one.
    function resolveFreeze(bytes32 feedId, bool acceptPending) external onlyGovernor {
        Feed storage f = _feeds[feedId];
        if (!f.frozen) revert NotFrozen();
        uint256 p = acceptPending ? f.pendingPrice : f.price;
        uint64 ts = acceptPending ? f.pendingSince : f.updatedAt;
        _thaw(f, feedId, p, ts, lastRound);
    }

    function setMaxBatchAge(uint32 age) external onlyGovernor {
        if (age == 0 || age > 1 hours) revert BadConfig();
        maxBatchAge = age;
        emit MaxBatchAgeSet(age);
    }

    function transferGovernor(address g) external onlyGovernor {
        if (g == address(0)) revert BadConfig();
        governor = g;
        emit GovernorTransferred(g);
    }
}

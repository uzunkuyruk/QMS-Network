// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/Test.sol";
import {HybridSigner} from "./utils/HybridSigner.sol";
import {QusdDeployer} from "../script/Deploy.s.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {HybridOracle} from "../src/oracle/HybridOracle.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {RiskGovernor} from "../src/governance/RiskGovernor.sol";
import {QUSD} from "../src/core/QUSD.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";

/// @notice The whole story on one chain: deployment, hybrid-signed prices, a borrower, a crash
///         that trips the circuit breaker, a liquidation, an AI proposal approved by a human
///         council with a post-quantum signature, and an emergency pause.
contract EndToEndTest is HybridSigner, QusdDeployer {
    System sys;
    QUSD qusd;
    Identity signer;
    Identity council;
    address agent = makeAddr("ai-agent");
    address alice = makeAddr("alice");
    address keeper = makeAddr("keeper");
    uint64 round;

    function setUp() public {
        vm.warp(1_800_000_000);
        // Identities need a verifier for expandKey; any MLDSA44VerifierFast gives the same bytes.
        MLDSA44VerifierFast tmp = new MLDSA44VerifierFast();
        signer = _identity(IMLDSA44Verifier(address(tmp)), "oracle-signer");
        council = _identity(IMLDSA44Verifier(address(tmp)), "council");
        sys = _deploy(
            Config({
                oracleSigner: signer.ecdsa,
                oracleSignerPk: signer.pk,
                council: council.ecdsa,
                councilPk: council.pk,
                agent: agent,
                guardian: makeAddr("guardian"),
                treasury: makeAddr("treasury"),
                verifier: address(0)
            }),
            address(this)
        );
        qusd = sys.engine.qusd();
    }

    function _price(uint256 p) internal {
        HybridOracle.Batch memory b;
        b.round = ++round;
        b.timestamp = uint64(block.timestamp);
        b.feedIds = new bytes32[](1);
        b.feedIds[0] = ETH_USD;
        b.prices = new uint256[](1);
        b.prices[0] = p;
        uint256[] memory ids = new uint256[](1);
        HybridAuth.Sig[] memory sigs = new HybridAuth.Sig[](1);
        sigs[0] = _sign(signer, sys.oracle.batchDigest(b), "qUSD/oracle/v1");
        sys.oracle.submit(b, ids, sigs);
    }

    function _council(RiskGovernor.Action a, bytes32 payload) internal returns (HybridAuth.Sig memory) {
        return _sign(council, sys.governor.councilDigest(a, payload, sys.governor.councilNonce()), "qUSD/governance/v1");
    }

    function test_DeployerKeepsNoPower() public view {
        assertEq(sys.engine.governor(), address(sys.governor));
        assertEq(sys.oracle.governor(), address(sys.governor));
        assertEq(sys.governor.bootstrapper(), address(0));
        assertEq(sys.oracle.signer(0).ekHash, keccak256(signer.ek));
        (address cEcdsa, bytes32 cHash) = sys.governor.council();
        assertEq(cEcdsa, council.ecdsa);
        assertEq(cHash, keccak256(council.ek));
    }

    function test_FullLifecycle() public {
        // 1. Prices arrive, hybrid-signed.
        _price(3_000e18);

        // 2. Alice borrows 1,500 qUSD against 1 tWETH (200%).
        vm.startPrank(alice);
        sys.weth.faucet();
        sys.weth.approve(address(sys.engine), type(uint256).max);
        sys.engine.deposit(address(sys.weth), 1e18, alice);
        sys.engine.borrow(address(sys.weth), 1_500e18, alice);
        vm.stopPrank();
        assertEq(qusd.balanceOf(alice), 1_500e18);

        // A keeper holds qUSD from its own safe vault.
        vm.startPrank(keeper);
        sys.weth.faucet();
        sys.weth.approve(address(sys.engine), type(uint256).max);
        sys.engine.deposit(address(sys.weth), 10e18, keeper);
        sys.engine.borrow(address(sys.weth), 5_000e18, keeper);
        vm.stopPrank();

        // 3. ETH crashes 37%. The first report freezes the feed: nothing moves on one batch.
        vm.warp(block.timestamp + 60);
        _price(1_900e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(HybridOracle.FeedIsFrozen.selector, ETH_USD));
        sys.engine.liquidate(address(sys.weth), alice, type(uint256).max, keeper);

        // 4. Five minutes later an independent report confirms the level; the feed thaws.
        vm.warp(block.timestamp + 5 minutes);
        _price(1_905e18);
        assertLt(sys.engine.collateralRatioBps(address(sys.weth), alice), 13_000);

        // 5. The keeper liquidates half the debt at a 10% bonus.
        vm.prank(keeper);
        (uint256 repaid, uint256 seized) = sys.engine.liquidate(address(sys.weth), alice, type(uint256).max, keeper);
        console2.log("liquidation: repaid qUSD", repaid / 1e18, "seized milli-tWETH", seized / 1e15);
        assertApproxEqAbs(repaid, 750e18, 1e15);
        assertGt(sys.engine.collateralRatioBps(address(sys.weth), alice), 13_000);

        // 6. The AI agent reacts: raise the minimum ratio 150% -> 160%, with its report hash.
        bytes32 report = keccak256("stress: 30d ETH vol 92%, 1-day 99% VaR 21%; raise MCR to 160%");
        vm.prank(agent);
        uint256 id = sys.governor
            .proposeParam(address(sys.weth), VaultEngine.Param.MinCollateralRatio, 16_000, report, "ipfs://report");

        // 7. The human council approves with ECDSA + ML-DSA-44. Risk-reducing: 1 hour.
        sys.governor.approve(id, _council(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        vm.warp(block.timestamp + 1 hours);
        sys.governor.execute(id);
        assertEq(sys.engine.getParam(address(sys.weth), VaultEngine.Param.MinCollateralRatio), 16_000);

        // 8. Emergency: the council stops new borrowing at once.
        bytes memory pause = abi.encodeCall(VaultEngine.setMintPaused, (address(sys.weth), true));
        sys.governor
            .emergencyCall(
                address(sys.engine),
                pause,
                _council(RiskGovernor.Action.EmergencyCall, keccak256(abi.encode(address(sys.engine), pause)))
            );
        _price(1_910e18);
        vm.prank(keeper);
        vm.expectRevert(VaultEngine.MintingPaused.selector);
        sys.engine.borrow(address(sys.weth), 100e18, keeper);

        // Accounting still balances.
        sys.engine.drip(address(sys.weth));
        uint256 lhs = sys.engine.totalDebt(address(sys.weth)) + sys.engine.badDebt();
        uint256 rhs = qusd.totalSupply() + sys.engine.surplus();
        assertGe(lhs + 1, rhs);
        assertLe(lhs - rhs, 1e9);
    }

    /// The AI agent proposes a global parameter (the savings rate), the council approves it,
    /// and later the council stops the whole system with one hybrid-signed emergency call.
    function test_SavingsRateGovernanceAndEmergencyShutdown() public {
        _price(3_000e18);
        address alice = makeAddr("alice");
        vm.startPrank(alice);
        sys.weth.faucet();
        sys.weth.approve(address(sys.engine), type(uint256).max);
        sys.engine.deposit(address(sys.weth), 10e18, alice);
        sys.engine.borrow(address(sys.weth), 10_000e18, alice);
        qusd.approve(address(sys.savings), type(uint256).max);
        sys.savings.deposit(5_000e18, alice);
        vm.stopPrank();

        // Lowering the savings rate reduces risk, so it waits only the short delay.
        vm.prank(agent);
        uint256 id =
            sys.governor.proposeParam(address(0), VaultEngine.Param.SavingsRate, 1e27, keccak256("r"), "ipfs://r");
        sys.governor.approve(id, _council(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        vm.warp(block.timestamp + 1 hours);
        _price(3_000e18);
        sys.governor.execute(id);
        assertEq(sys.engine.savingsRate(), 1e27);

        bytes memory stop = abi.encodeCall(VaultEngine.shutdown, ());
        sys.governor
            .emergencyCall(
                address(sys.engine),
                stop,
                _council(RiskGovernor.Action.EmergencyCall, keccak256(abi.encode(address(sys.engine), stop)))
            );
        assertGt(sys.engine.shutdownAt(), 0);
        assertEq(sys.engine.finalPrice(address(sys.weth)), 3_000e18);

        sys.engine.settleVault(address(sys.weth), alice);
        sys.engine.fixCash();
        uint256 shares = sys.savings.balanceOf(alice);
        vm.startPrank(alice);
        sys.savings.redeem(shares, alice, alice);
        uint256 bal = qusd.balanceOf(alice);
        sys.engine.cash(bal, alice);
        vm.stopPrank();
        // Alice holds all the qUSD, so she gets all the backing: $10,000 of ETH
        uint256 expected = uint256(10_000e18) * 1e18 / 3_000e18;
        assertApproxEqRel(sys.weth.balanceOf(alice), expected, 1e13); // plus an hour of fees
    }
}

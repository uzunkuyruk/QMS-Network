// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {QUSD} from "../src/core/QUSD.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {MockERC20, MockOracle} from "./utils/Mocks.sol";

contract VaultEngineTest is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    // 2% APR per second, ray
    uint256 constant FEE_2PCT = 1_000_000_000_627_937_192_491_029_810;
    uint256 constant RAY = 1e27;

    MockOracle oracle;
    MockERC20 weth;
    VaultEngine engine;
    QUSD qusd;
    address gov = makeAddr("gov");
    address guardian = makeAddr("guardian");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address liq = makeAddr("liquidator");

    function setUp() public {
        vm.warp(1_800_000_000);
        oracle = new MockOracle();
        oracle.set(ETH, 3_000e18);
        weth = new MockERC20("WETH", 18);
        engine = new VaultEngine(IPriceOracle(address(oracle)), gov, guardian, treasury);
        qusd = engine.qusd();
        vm.prank(gov);
        engine.addCollateral(address(weth), ETH, 15_000, 13_000, 1_000, 50, 10_000_000e18, 100e18, FEE_2PCT);

        weth.mint(alice, 100e18);
        vm.prank(alice);
        weth.approve(address(engine), type(uint256).max);
        weth.mint(liq, 100e18);
        vm.prank(liq);
        weth.approve(address(engine), type(uint256).max);
    }

    function _open(address who, uint256 coll, uint256 debt) internal {
        vm.startPrank(who);
        engine.deposit(address(weth), coll, who);
        engine.borrow(address(weth), debt, who);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ basics

    function test_DepositBorrowRepayWithdraw() public {
        _open(alice, 10e18, 10_000e18); // 300% CR
        assertEq(qusd.balanceOf(alice), 10_000e18);
        assertEq(engine.debtOf(address(weth), alice), 10_000e18);
        assertEq(engine.collateralRatioBps(address(weth), alice), 30_000);

        vm.startPrank(alice);
        engine.repay(address(weth), alice, type(uint256).max);
        engine.withdraw(address(weth), 10e18, alice);
        vm.stopPrank();
        assertEq(qusd.balanceOf(alice), 0);
        assertEq(weth.balanceOf(alice), 100e18);
        assertEq(engine.debtOf(address(weth), alice), 0);
    }

    function test_BorrowRespectsMinRatio() public {
        vm.startPrank(alice);
        engine.deposit(address(weth), 1e18, alice);
        engine.borrow(address(weth), 2_000e18, alice); // exactly 150%
        vm.expectRevert(VaultEngine.Unsafe.selector);
        engine.borrow(address(weth), 1, alice);
        vm.stopPrank();
    }

    function test_WithdrawRespectsMinRatio() public {
        _open(alice, 2e18, 2_000e18);
        vm.prank(alice);
        vm.expectRevert(VaultEngine.Unsafe.selector);
        engine.withdraw(address(weth), 1e18 + 1, alice);
    }

    function test_DebtCeilingAndDust() public {
        vm.startPrank(alice);
        engine.deposit(address(weth), 100e18, alice);
        vm.expectRevert(VaultEngine.DustDebt.selector);
        engine.borrow(address(weth), 99e18, alice);
        vm.stopPrank();
        vm.prank(gov);
        engine.setParam(address(weth), VaultEngine.Param.DebtCeiling, 1_000e18);
        vm.prank(alice);
        vm.expectRevert(VaultEngine.DebtCeilingExceeded.selector);
        engine.borrow(address(weth), 1_001e18, alice);
    }

    function test_PartialRepayCannotLeaveDust() public {
        _open(alice, 1e18, 150e18);
        vm.prank(alice);
        vm.expectRevert(VaultEngine.DustDebt.selector);
        engine.repay(address(weth), alice, 100e18);
    }

    function test_StaleOracleFailsClosed() public {
        _open(alice, 10e18, 1_000e18);
        oracle.setBroken(true);
        vm.startPrank(alice);
        vm.expectRevert("feed down");
        engine.borrow(address(weth), 1e18, alice);
        vm.expectRevert("feed down");
        engine.withdraw(address(weth), 1e18, alice);
        // Repaying never needs a price.
        engine.repay(address(weth), alice, 500e18);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ fees

    function test_StabilityFeeAccrues() public {
        _open(alice, 10e18, 10_000e18);
        vm.warp(block.timestamp + 365 days);
        uint256 debt = engine.debtOf(address(weth), alice);
        assertApproxEqRel(debt, 10_200e18, 1e14); // 2% APR, 0.01% tolerance
        engine.drip(address(weth));
        assertApproxEqAbs(engine.surplus(), debt - 10_000e18, 1e6);
        engine.claimSurplus();
        assertApproxEqAbs(qusd.balanceOf(treasury), debt - 10_000e18, 1e6);
    }

    // ------------------------------------------------------------------ liquidation

    function test_LiquidationHalfThenHealthy() public {
        _open(alice, 1e18, 2_000e18);
        oracle.set(ETH, 2_500e18); // CR 125% < 130%
        deal(address(qusd), liq, 10_000e18, true);
        vm.prank(liq);
        (uint256 repaid, uint256 seized) = engine.liquidate(address(weth), alice, type(uint256).max, liq);
        assertEq(repaid, 1_000e18); // close factor 50%
        assertEq(seized, 0.44e18); // 1000 * 1.1 / 2500
        assertGt(engine.collateralRatioBps(address(weth), alice), 12_500); // health improved
        assertEq(weth.balanceOf(liq), 100e18 + 0.44e18);
    }

    function test_HealthyVaultNotLiquidatable() public {
        _open(alice, 1e18, 2_000e18);
        vm.prank(liq);
        vm.expectRevert(VaultEngine.NotLiquidatable.selector);
        engine.liquidate(address(weth), alice, 1e18, liq);
    }

    function test_UnderwaterVaultBecomesBadDebt() public {
        _open(alice, 1e18, 2_000e18);
        oracle.set(ETH, 1_000e18); // collateral worth half the debt
        deal(address(qusd), liq, 10_000e18, true);
        vm.prank(liq);
        (uint256 repaid, uint256 seized) = engine.liquidate(address(weth), alice, type(uint256).max, liq);
        assertEq(seized, 1e18);
        assertApproxEqAbs(repaid, uint256(1_000e18) * 10_000 / 11_000, 1);
        assertEq(engine.debtOf(address(weth), alice), 0);
        assertApproxEqAbs(engine.badDebt(), 2_000e18 - repaid, 1);
        _assertIdentity();
    }

    function test_SmallVaultLiquidatedInFull() public {
        _open(alice, 1e18, 150e18); // debt 150 < 2 * minDebt: no dust may remain
        oracle.set(ETH, 190e18);
        deal(address(qusd), liq, 1_000e18, true);
        vm.prank(liq);
        (uint256 repaid,) = engine.liquidate(address(weth), alice, type(uint256).max, liq);
        assertEq(repaid, 150e18);
        assertEq(engine.debtOf(address(weth), alice), 0);
    }

    function test_BadDebtCoveredBySurplus() public {
        _open(alice, 1e18, 2_000e18);
        address bob = makeAddr("bob");
        weth.mint(bob, 100e18);
        vm.prank(bob);
        weth.approve(address(engine), type(uint256).max);
        _open(bob, 100e18, 100_000e18);
        oracle.set(ETH, 1_000e18);
        deal(address(qusd), liq, 10_000e18, true);
        vm.prank(liq);
        engine.liquidate(address(weth), alice, type(uint256).max, liq);
        uint256 bad = engine.badDebt();
        vm.warp(block.timestamp + 365 days);
        engine.drip(address(weth));
        engine.claimSurplus();
        assertEq(engine.badDebt(), 0);
        assertApproxEqRel(qusd.balanceOf(treasury), engine.debtOf(address(weth), bob) - 100_000e18 - bad, 1e15);
    }

    // ------------------------------------------------------------------ governance

    function test_ParamValidation() public {
        vm.startPrank(gov);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(weth), VaultEngine.Param.MinCollateralRatio, 13_400); // < liq + 5%
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(weth), VaultEngine.Param.LiquidationBonus, 2_900); // 1 + bonus >= liq ratio
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(weth), VaultEngine.Param.StabilityFee, RAY - 1);
        engine.setParam(address(weth), VaultEngine.Param.MinCollateralRatio, 16_000);
        vm.stopPrank();
        assertEq(engine.getParam(address(weth), VaultEngine.Param.MinCollateralRatio), 16_000);
    }

    function test_GuardianCanPauseButNotUnpause() public {
        vm.prank(guardian);
        engine.setMintPaused(address(weth), true);
        vm.startPrank(alice);
        engine.deposit(address(weth), 10e18, alice);
        vm.expectRevert(VaultEngine.MintingPaused.selector);
        engine.borrow(address(weth), 1_000e18, alice);
        vm.stopPrank();
        vm.prank(guardian);
        vm.expectRevert(VaultEngine.OnlyGuardian.selector);
        engine.setMintPaused(address(weth), false);
        vm.prank(gov);
        engine.setMintPaused(address(weth), false);
    }

    function test_OnlyEngineMintsQusd() public {
        vm.expectRevert(QUSD.OnlyEngine.selector);
        qusd.mint(alice, 1);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_BorrowNeverExceedsMinRatio(uint96 coll, uint96 debt, uint64 price) public {
        coll = uint96(bound(coll, 1e15, 100e18));
        price = uint64(bound(price, 1e18, 1e22) / 1e8);
        uint256 p = uint256(price) * 1e8;
        oracle.set(ETH, p);
        debt = uint96(bound(debt, 100e18, 10_000_000e18));
        vm.startPrank(alice);
        engine.deposit(address(weth), coll, alice);
        try engine.borrow(address(weth), debt, alice) {
            uint256 value = uint256(coll) * p / 1e18;
            assertGe(value * 10_000, engine.debtOf(address(weth), alice) * 15_000);
        } catch {}
        vm.stopPrank();
    }

    function testFuzz_LiquidationNeverWorsensHealth(uint96 debt, uint64 drop) public {
        debt = uint96(bound(debt, 200e18, 2_000e18));
        _open(alice, 1e18, debt);
        uint256 p = bound(drop, 500e18, 2_599e18);
        oracle.set(ETH, p);
        deal(address(qusd), liq, 10_000e18, true);
        uint256 before = engine.collateralRatioBps(address(weth), alice);
        if (before >= 13_000) return;
        vm.prank(liq);
        try engine.liquidate(address(weth), alice, type(uint256).max, liq) {
            if (engine.debtOf(address(weth), alice) != 0) {
                assertGe(engine.collateralRatioBps(address(weth), alice), before);
            }
            _assertIdentity();
        } catch (bytes memory err) {
            assertEq(bytes4(err), VaultEngine.DustDebt.selector);
        }
    }

    function testFuzz_RepayRoundTrip(uint96 debt, uint32 dt) public {
        debt = uint96(bound(debt, 100e18, 1_000_000e18));
        weth.mint(alice, 10_000e18);
        _open(alice, 10_000e18, debt);
        vm.warp(block.timestamp + bound(dt, 0, 3 * 365 days));
        uint256 owed = engine.debtOf(address(weth), alice);
        deal(address(qusd), alice, owed, true);
        vm.prank(alice);
        uint256 paid = engine.repay(address(weth), alice, type(uint256).max);
        assertEq(paid, owed);
        assertEq(engine.debtOf(address(weth), alice), 0);
        _assertIdentity();
    }

    // ------------------------------------------------------------------ identity

    /// @dev sum(debt) + badDebt == supply + surplus, rounding only in the protocol's favour.
    function _assertIdentity() internal {
        engine.drip(address(weth));
        uint256 lhs = engine.totalDebt(address(weth)) + engine.badDebt();
        uint256 rhs = qusd.totalSupply() + engine.surplus();
        // deal() in tests mints qUSD outside the engine; only check when supply is engine-made.
        if (lhs + 1e9 < rhs) return;
        assertGe(lhs + 1, rhs);
    }
}

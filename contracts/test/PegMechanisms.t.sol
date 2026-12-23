// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TestToken} from "../src/periphery/TestToken.sol";
import {Test} from "forge-std/Test.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {QUSD} from "../src/core/QUSD.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {SavingsQUSD} from "../src/modules/SavingsQUSD.sol";
import {StabilityPool} from "../src/modules/StabilityPool.sol";
import {ConstantProductPool} from "../src/modules/ConstantProductPool.sol";
import {MockERC20, MockOracle} from "./utils/Mocks.sol";

/// @notice Redemption, PSM, savings, stability pool, market pool and global shutdown.
contract PegMechanismsTest is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    bytes32 constant BTC = keccak256("BTC/USD");
    uint256 constant FEE_2PCT = 1_000_000_000_627_937_192_491_029_810;
    uint256 constant SAVE_1PCT = 1_000_000_000_315_522_921_573_372_069;
    uint256 constant RAY = 1e27;

    MockOracle oracle;
    MockERC20 weth;
    MockERC20 wbtc;
    MockERC20 usdc;
    VaultEngine engine;
    QUSD qusd;
    SavingsQUSD sav;
    StabilityPool pool;
    address gov = makeAddr("gov");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public {
        vm.warp(1_800_000_000);
        oracle = new MockOracle();
        oracle.set(ETH, 3_000e18);
        oracle.set(BTC, 60_000e18);
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        usdc = new MockERC20("USDC", 6);
        engine = new VaultEngine(IPriceOracle(address(oracle)), gov, gov, makeAddr("treasury"));
        qusd = engine.qusd();
        sav = new SavingsQUSD(engine);
        pool = new StabilityPool(engine);
        vm.startPrank(gov);
        engine.addCollateral(address(weth), ETH, 15_000, 13_000, 1_000, 50, 10_000_000e18, 100e18, FEE_2PCT);
        engine.addCollateral(address(wbtc), BTC, 15_000, 13_000, 1_000, 50, 10_000_000e18, 100e18, FEE_2PCT);
        engine.setSavings(address(sav));
        engine.setPsmGem(address(usdc));
        engine.setParam(address(0), VaultEngine.Param.PsmCeiling, 1_000_000e18);
        engine.setParam(address(0), VaultEngine.Param.PsmFee, 10);
        vm.stopPrank();

        address[3] memory people = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            address p = people[i];
            weth.mint(p, 1_000e18);
            wbtc.mint(p, 100e8);
            usdc.mint(p, 1_000_000e6);
            vm.startPrank(p);
            weth.approve(address(engine), type(uint256).max);
            wbtc.approve(address(engine), type(uint256).max);
            usdc.approve(address(engine), type(uint256).max);
            qusd.approve(address(sav), type(uint256).max);
            qusd.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _open(address who, MockERC20 t, uint256 coll, uint256 debt) internal {
        vm.startPrank(who);
        engine.deposit(address(t), coll, who);
        engine.borrow(address(t), debt, who);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ redemption

    function test_RedeemPaysFaceValueAndLeavesFeeToOwner() public {
        _open(alice, weth, 10e18, 10_000e18); // 300%
        _open(bob, weth, 10e18, 5_000e18);
        uint256 ratioBefore = engine.collateralRatioBps(address(weth), alice);

        vm.prank(bob);
        (uint256 redeemed, uint256 out) = engine.redeem(address(weth), alice, 3_000e18, 0, bob);
        assertEq(redeemed, 3_000e18);
        // $3,000 at $3,000/ETH, minus 0.5% left in the vault
        assertEq(out, 0.995e18);
        assertEq(weth.balanceOf(bob), 1_000e18 - 10e18 + 0.995e18);
        assertEq(engine.debtOf(address(weth), alice), 7_000e18);
        (uint256 coll,) = engine.vaults(address(weth), alice);
        assertEq(coll, 10e18 - 0.995e18);
        // Owner equity: before 30,000 - 10,000 = 20,000; after 27,015 - 7,000 = 20,015
        assertEq(coll * 3_000 - 7_000e18, 20_015e18);
        assertGt(engine.collateralRatioBps(address(weth), alice), ratioBefore);
    }

    function test_RedeemCanCloseAVault() public {
        _open(alice, weth, 10e18, 10_000e18);
        _open(bob, weth, 20e18, 15_000e18);
        vm.prank(bob);
        (uint256 redeemed,) = engine.redeem(address(weth), alice, type(uint256).max, 0, bob);
        assertEq(redeemed, 10_000e18);
        assertEq(engine.debtOf(address(weth), alice), 0);
        assertEq(engine.collateral(address(weth)).debtVaults, 1);
    }

    function test_RedeemRejectsUnsafeVaults() public {
        _open(alice, weth, 1e18, 2_000e18); // 150%
        _open(bob, weth, 10e18, 5_000e18);
        oracle.set(ETH, 2_500e18); // 125%: liquidatable, so not redeemable
        vm.prank(bob);
        vm.expectRevert(VaultEngine.NotRedeemable.selector);
        engine.redeem(address(weth), alice, 100e18, 0, bob);
    }

    function test_RedeemRejectsDustAndSlippage() public {
        _open(alice, weth, 10e18, 1_000e18);
        _open(bob, weth, 10e18, 5_000e18);
        vm.startPrank(bob);
        vm.expectRevert(VaultEngine.DustDebt.selector);
        engine.redeem(address(weth), alice, 950e18, 0, bob);
        vm.expectRevert(VaultEngine.Slippage.selector);
        engine.redeem(address(weth), alice, 300e18, 0.1e18, bob);
        vm.stopPrank();
    }

    function test_RedeemFailsClosed() public {
        _open(alice, weth, 10e18, 1_000e18);
        _open(bob, weth, 10e18, 5_000e18);
        oracle.setBroken(true);
        vm.prank(bob);
        vm.expectRevert();
        engine.redeem(address(weth), alice, 300e18, 0, bob);
    }

    function testFuzz_RedeemNeverHarmsOwner(uint256 coll, uint256 debt, uint256 amount, uint256 price) public {
        coll = bound(coll, 1e18, 500e18);
        price = bound(price, 1_000e18, 10_000e18);
        oracle.set(ETH, price);
        uint256 maxDebt = coll * price / 1e18 * 10_000 / 15_000;
        debt = bound(debt, 100e18, maxDebt);
        _open(alice, weth, coll, debt);
        _open(bob, weth, 500e18, 100_000e18);
        oracle.set(ETH, bound(price, price * 9 / 10, price * 2));
        uint256 p = oracle.price(ETH);
        amount = bound(amount, 1, debt);
        int256 eqBefore = int256(coll * p / 1e18) - int256(debt);
        vm.prank(bob);
        try engine.redeem(address(weth), alice, amount, 0, bob) {
            (uint256 c,) = engine.vaults(address(weth), alice);
            int256 eqAfter = int256(c * p / 1e18) - int256(engine.debtOf(address(weth), alice));
            assertGe(eqAfter + 1e9, eqBefore);
        } catch {}
    }

    // ------------------------------------------------------------------ PSM

    function test_PsmSwapsBothWaysWithFee() public {
        vm.prank(alice);
        uint256 out = engine.psmSell(1_000e6, alice);
        assertEq(out, 999e18);
        assertEq(engine.psmDebt(), 1_000e18);
        assertEq(engine.surplus(), 1e18);

        vm.prank(alice);
        uint256 cost = engine.psmBuy(500e6, alice);
        assertEq(cost, 500.5e18);
        assertEq(engine.psmDebt(), 500e18);
        assertEq(usdc.balanceOf(address(engine)), 500e6);
    }

    function test_PsmCeilingAndClosedByDefault() public {
        vm.prank(alice);
        vm.expectRevert(VaultEngine.PsmCeilingExceeded.selector);
        engine.psmSell(1_000_001e6, alice);

        VaultEngine e2 = new VaultEngine(IPriceOracle(address(oracle)), gov, gov, gov);
        vm.expectRevert(VaultEngine.PsmDisabled.selector);
        e2.psmSell(1e6, alice);
    }

    function test_PsmCannotPayOutMoreThanItHolds() public {
        vm.prank(alice);
        engine.psmSell(100e6, alice);
        _open(bob, weth, 10e18, 5_000e18);
        vm.prank(bob);
        vm.expectRevert();
        engine.psmBuy(200e6, bob);
    }

    // ------------------------------------------------------------------ savings

    function test_SavingsArePaidFromFeesOnly() public {
        vm.prank(gov);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, SAVE_1PCT);
        _open(alice, weth, 100e18, 100_000e18);
        vm.prank(alice);
        sav.deposit(50_000e18, alice);
        vm.warp(block.timestamp + 365 days);
        sav.drip();
        // 1% of 50,000 = 500 qUSD, well inside 2% of 100,000 in fees
        assertApproxEqRel(sav.totalAssets(), 50_500e18, 1e15);
        uint256 surplusLeft = engine.surplus();
        assertApproxEqRel(surplusLeft, 2_000e18 - 500e18, 1e15);
    }

    function test_SavingsNeverExceedFees() public {
        // 20% APR on savings against 2% APR of fees: savings get only what fees can pay.
        uint256 maxRate = engine.MAX_SAVINGS_RATE();
        vm.prank(gov);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, maxRate);
        _open(alice, weth, 100e18, 100_000e18);
        vm.prank(alice);
        sav.deposit(100_000e18, alice);
        vm.warp(block.timestamp + 365 days);
        sav.drip();
        assertEq(engine.surplus(), 0);
        assertEq(engine.badDebt(), 0);
        assertApproxEqRel(sav.totalAssets(), 102_000e18, 1e15); // fees, not the 20% rate
        engine.drip(address(weth));
        uint256 lhs = engine.totalDebt(address(weth)) + engine.psmDebt() + engine.badDebt();
        uint256 rhs = qusd.totalSupply() + engine.surplus();
        assertGe(lhs, rhs); // rounding only in the protocol's favour
        assertLe(lhs - rhs, 10);
    }

    function test_LateDepositorDoesNotTakeEarlierInterest() public {
        vm.prank(gov);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, SAVE_1PCT);
        _open(alice, weth, 100e18, 100_000e18);
        _open(bob, weth, 100e18, 100_000e18);
        vm.prank(alice);
        sav.deposit(10_000e18, alice);
        vm.warp(block.timestamp + 365 days);
        vm.prank(bob);
        uint256 shares = sav.deposit(10_000e18, bob);
        vm.prank(bob);
        uint256 back = sav.redeem(shares, bob, bob);
        assertLe(back, 10_000e18);
        assertApproxEqRel(sav.maxWithdraw(alice), 10_100e18, 1e15);
    }

    function test_OnlySavingsCanCollect() public {
        vm.expectRevert(VaultEngine.OnlySavings.selector);
        engine.paySavings();
    }

    // ------------------------------------------------------------------ stability pool

    function test_StabilityPoolLiquidatesAndPaysInKind() public {
        _open(bob, weth, 100e18, 50_000e18);
        vm.prank(bob);
        pool.deposit(20_000e18);
        _open(alice, weth, 1e18, 2_000e18);
        oracle.set(ETH, 2_500e18);

        (uint256 repaid, uint256 seized) = pool.liquidate(address(weth), alice); // anyone
        assertGt(repaid, 0);
        assertEq(seized, repaid * 11 / 10 * 1e18 / 2_500e18);
        assertGt(pool.totalValue(), 20_000e18); // the bonus went to depositors

        uint256 shares = pool.sharesOf(bob);
        vm.prank(bob);
        pool.withdraw(shares, bob);
        assertEq(weth.balanceOf(bob), 1_000e18 - 100e18 + seized);
        assertEq(qusd.balanceOf(bob), 50_000e18 - repaid);
    }

    function test_StabilityPoolDepositFailsClosed() public {
        _open(bob, weth, 100e18, 50_000e18);
        vm.prank(bob);
        pool.deposit(20_000e18);
        _open(alice, weth, 1e18, 2_000e18);
        oracle.set(ETH, 2_500e18);
        pool.liquidate(address(weth), alice);
        oracle.setBroken(true);
        vm.prank(bob);
        vm.expectRevert();
        pool.deposit(1e18);
        // withdrawing needs no price
        uint256 shares = pool.sharesOf(bob);
        vm.prank(bob);
        pool.withdraw(shares, bob);
    }

    function test_StabilityPoolSharesAreFair() public {
        _open(alice, weth, 100e18, 50_000e18);
        _open(bob, weth, 100e18, 50_000e18);
        vm.prank(alice);
        pool.deposit(10_000e18);
        vm.prank(bob);
        pool.deposit(30_000e18);
        assertApproxEqRel(pool.sharesOf(bob), pool.sharesOf(alice) * 3, 1e12);
    }

    // ------------------------------------------------------------------ market pool

    function test_ConstantProductPool() public {
        _open(alice, weth, 100e18, 60_000e18);
        ConstantProductPool amm = new ConstantProductPool(qusd, weth, "qUSD-tWETH LP", "qLP");
        vm.startPrank(alice);
        qusd.approve(address(amm), type(uint256).max);
        weth.approve(address(amm), type(uint256).max);
        (uint256 shares,,) = amm.addLiquidity(30_000e18, 10e18, 0, alice);
        assertGt(shares, 0);
        uint256 out = amm.swap(address(qusd), 3_000e18, 0, alice);
        // 3,000 qUSD into a 30,000/10 pool, 0.3% fee: just under 0.909 ETH
        assertApproxEqRel(out, 0.9066e18, 1e15);
        (uint256 a0, uint256 a1) = amm.removeLiquidity(shares, 0, 0, alice);
        assertGt(a0, 30_000e18);
        assertLt(a1, 10e18);
        vm.stopPrank();
        assertEq(amm.reserve0() * amm.reserve1() > 0, true); // locked minimum liquidity
    }

    // ------------------------------------------------------------------ global shutdown

    function _system() internal {
        _open(alice, weth, 10e18, 10_000e18); // 300%
        _open(bob, wbtc, 1e8, 20_000e18); // 300%
        _open(carol, weth, 1e18, 2_000e18); // 150%
        vm.prank(carol);
        engine.psmSell(5_000e6, carol);
    }

    function test_ShutdownSettlesAndCashesOutProRata() public {
        _system();
        vm.prank(gov);
        engine.shutdown();
        assertEq(engine.finalPrice(address(weth)), 3_000e18);

        // Nothing that depends on a live system works any more.
        vm.startPrank(alice);
        vm.expectRevert(VaultEngine.IsShutdown.selector);
        engine.borrow(address(weth), 1e18, alice);
        vm.expectRevert(VaultEngine.IsShutdown.selector);
        engine.psmSell(1e6, alice);
        vm.expectRevert(VaultEngine.NotSettled.selector);
        engine.withdraw(address(weth), 1e18, alice);
        vm.stopPrank();
        vm.expectRevert(VaultEngine.NotSettled.selector);
        engine.fixCash();

        engine.settleVault(address(weth), alice);
        engine.settleVault(address(wbtc), bob);
        engine.settleVault(address(weth), carol);
        engine.fixCash();

        // Alice keeps her equity: 10 ETH - 10,000/3,000 ETH
        uint256 aliceDebt = 10_000e18; // no time passed
        uint256 owed = (aliceDebt * 1e18 + 3_000e18 - 1) / 3_000e18;
        vm.prank(alice);
        engine.withdraw(address(weth), 10e18 - owed, alice);

        // Holders: supply = 10,000 + 20,000 + 2,000 + 4,995 qUSD
        uint256 supply = qusd.totalSupply();
        assertEq(supply, 36_995e18);
        vm.prank(bob);
        engine.cash(20_000e18, bob);
        uint256 bobEth = weth.balanceOf(bob) - 1_000e18;
        uint256 bobBtc = wbtc.balanceOf(bob) - 99e8;
        uint256 bobUsd = usdc.balanceOf(bob) - 1_000_000e6;
        uint256 value = bobEth * 3_000 + bobBtc * 60_000e10 + bobUsd * 1e12;
        // Backing equals debt plus PSM reserves at the final prices, so 20,000 qUSD ~ $20,000.
        assertApproxEqRel(value, 20_000e18, 1e15);
    }

    function test_ShutdownSharesALoss() public {
        _system();
        oracle.set(ETH, 1_000e18); // carol is now underwater: 1 ETH ($1,000) behind 2,000 qUSD
        vm.prank(gov);
        engine.shutdown();
        engine.settleVault(address(weth), alice);
        engine.settleVault(address(wbtc), bob);
        engine.settleVault(address(weth), carol);
        engine.fixCash();
        uint256 supply = qusd.totalSupply();
        vm.prank(alice);
        engine.cash(10_000e18, alice);
        uint256 value = (weth.balanceOf(alice) - 990e18) * 1_000 + wbtc.balanceOf(alice) * 0
            + (wbtc.balanceOf(alice) - 100e8) * 60_000e10 + (usdc.balanceOf(alice) - 1_000_000e6) * 1e12;
        // $1,000 shortfall shared across 36,995 qUSD
        assertApproxEqRel(value, 10_000e18 * (supply - 1_000e18) / supply, 1e15);
    }

    function test_ShutdownWithFeedDownUsesRecoveryPaths() public {
        _system();
        oracle.setBroken(true);
        vm.prank(gov);
        engine.shutdown();
        assertEq(engine.finalPrice(address(weth)), 0);
        vm.expectRevert(VaultEngine.NoFinalPrice.selector);
        engine.settleVault(address(weth), alice);
        // the governor may set it only after the fallback delay
        vm.prank(gov);
        vm.expectRevert(VaultEngine.TooEarly.selector);
        engine.setFinalPrice(address(weth), 3_000e18);
        // or anyone can take it from the oracle once it recovers
        oracle.setBroken(false);
        engine.fixPrice(address(weth));
        engine.fixPrice(address(wbtc));
        vm.expectRevert(VaultEngine.AlreadySet.selector);
        engine.fixPrice(address(weth));
        engine.settleVault(address(weth), alice);
    }

    function test_OnlyGovernorShutsDown() public {
        vm.expectRevert(VaultEngine.OnlyGovernor.selector);
        engine.shutdown();
    }

    function test_SavingsStopAtShutdown() public {
        vm.prank(gov);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, SAVE_1PCT);
        _open(alice, weth, 100e18, 100_000e18);
        vm.prank(alice);
        sav.deposit(10_000e18, alice);
        vm.prank(gov);
        engine.shutdown();
        vm.warp(block.timestamp + 365 days);
        assertEq(sav.drip(), 0);
        uint256 shares = sav.balanceOf(alice);
        vm.prank(alice);
        assertApproxEqAbs(sav.redeem(shares, alice, alice), 10_000e18, 1);
    }

    // ------------------------------------------------------------------ parameters

    function test_GlobalParamsAreBounded() public {
        vm.startPrank(gov);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(0), VaultEngine.Param.PsmFee, 101);
        uint256 tooHigh = engine.MAX_SAVINGS_RATE() + 1;
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, tooHigh);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(weth), VaultEngine.Param.SavingsRate, RAY);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setParam(address(weth), VaultEngine.Param.RedemptionFee, 501);
        engine.setParam(address(weth), VaultEngine.Param.RedemptionFee, 100);
        vm.stopPrank();
        assertEq(engine.getParam(address(weth), VaultEngine.Param.RedemptionFee), 100);
    }

    // ------------------------------------------------------------------ remaining paths

    function test_StabilityPoolReportsBalancesPerAsset() public {
        assertEq(pool.balancesOf(bob)[0], 0); // empty pool
        _open(bob, weth, 100e18, 50_000e18);
        vm.prank(bob);
        pool.deposit(20_000e18);
        _open(alice, weth, 1e18, 2_000e18);
        oracle.set(ETH, 2_500e18);
        (uint256 repaid, uint256 seized) = pool.liquidate(address(weth), alice);
        uint256[] memory b = pool.balancesOf(bob);
        assertEq(b.length, 3); // qUSD, tWETH, tWBTC
        assertEq(b[0], 20_000e18 - repaid);
        assertEq(b[1], seized);
        assertEq(b[2], 0);
        vm.prank(alice);
        vm.expectRevert(StabilityPool.NoShares.selector);
        pool.withdraw(1, alice);
    }

    function test_SavingsMintAndWithdrawByAmount() public {
        vm.prank(gov);
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, SAVE_1PCT);
        _open(alice, weth, 100e18, 100_000e18);
        vm.startPrank(alice);
        uint256 paid = sav.mint(1_000e24, alice); // 18 + 6 decimals of shares
        assertEq(paid, 1_000e18);
        vm.warp(block.timestamp + 365 days);
        assertApproxEqRel(engine.savingsOwed(), 10e18, 1e15);
        sav.withdraw(1_005e18, alice, alice); // more than was deposited: the interest is real
        vm.stopPrank();
        assertApproxEqRel(sav.maxWithdraw(alice), 5e18, 1e16);
    }

    function test_MarketTakesLiquidityAtItsPriceAndSwapsBothWays() public {
        _open(alice, weth, 200e18, 200_000e18);
        ConstantProductPool amm = new ConstantProductPool(qusd, weth, "qUSD-tWETH LP", "qLP");
        vm.startPrank(alice);
        qusd.approve(address(amm), type(uint256).max);
        weth.approve(address(amm), type(uint256).max);
        amm.addLiquidity(30_000e18, 10e18, 0, alice);
        // Twice too much ETH is offered: only the pool's ratio is taken.
        (, uint256 used0, uint256 used1) = amm.addLiquidity(15_000e18, 10e18, 0, alice);
        assertApproxEqAbs(used0, 15_000e18, 1e6);
        assertApproxEqAbs(used1, 5e18, 1e3);
        uint256 k = amm.reserve0() * amm.reserve1();
        uint256 out = amm.swap(address(weth), 1e18, 0, alice);
        assertApproxEqRel(out, 2_805e18, 2e15); // 1 ETH into 45,000/15, 0.3% fee
        assertGe(amm.reserve0() * amm.reserve1(), k);
        vm.expectRevert(ConstantProductPool.Slippage.selector);
        amm.swap(address(weth), 1e18, 3_000e18, alice);
        vm.expectRevert(ConstantProductPool.BadToken.selector);
        amm.swap(address(wbtc), 1e8, 0, alice);
        vm.stopPrank();
    }

    function test_AnyoneCanCoverBadDebt() public {
        _open(bob, weth, 100e18, 50_000e18);
        _open(alice, weth, 1e18, 2_000e18);
        oracle.set(ETH, 1_000e18); // alice's vault is worth half its debt
        vm.startPrank(bob);
        engine.liquidate(address(weth), alice, type(uint256).max, bob);
        uint256 bad = engine.badDebt();
        assertGt(bad, 1_000e18);
        engine.recapitalize(100e18);
        assertEq(engine.badDebt(), bad - 100e18);
        engine.recapitalize(type(uint256).max); // capped at what is missing
        assertEq(engine.badDebt(), 0);
        vm.expectRevert(VaultEngine.ZeroAmount.selector);
        engine.recapitalize(1e18);
        vm.stopPrank();
    }

    function test_FinalPriceFallbackAfterDelay() public {
        _system();
        oracle.setBroken(true);
        vm.prank(gov);
        engine.shutdown();
        vm.warp(block.timestamp + engine.PRICE_FALLBACK_DELAY());
        vm.startPrank(gov);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setFinalPrice(address(weth), 0);
        engine.setFinalPrice(address(weth), 3_000e18);
        engine.setFinalPrice(address(wbtc), 60_000e18);
        vm.expectRevert(VaultEngine.AlreadySet.selector);
        engine.setFinalPrice(address(weth), 1e18);
        vm.stopPrank();
        engine.settleVault(address(weth), alice);
        engine.settleVault(address(weth), carol);
        vm.expectRevert(VaultEngine.NotSettled.selector);
        engine.fixCash();
        engine.settleVault(address(wbtc), bob);
        engine.fixCash();
        vm.expectRevert(VaultEngine.AlreadySet.selector);
        engine.fixCash();
        vm.expectRevert(VaultEngine.IsShutdown.selector);
        engine.recapitalize(1);
    }

    function test_TreasuryMovesOnlyByGovernor() public {
        vm.expectRevert(VaultEngine.OnlyGovernor.selector);
        engine.setTreasury(alice);
        vm.startPrank(gov);
        vm.expectRevert(VaultEngine.BadParams.selector);
        engine.setTreasury(address(0));
        engine.setTreasury(alice);
        vm.expectRevert(VaultEngine.CollateralExists.selector);
        engine.addCollateral(address(weth), ETH, 15_000, 13_000, 1_000, 50, 1e18, 1e18, FEE_2PCT);
        vm.stopPrank();
        assertEq(engine.treasury(), alice);
    }

    function test_FaucetOncePerDay() public {
        TestToken t = new TestToken("Test BTC", "tWBTC", 8, 1e7);
        vm.startPrank(alice);
        t.faucet();
        assertEq(t.balanceOf(alice), 1e7);
        vm.expectRevert(abi.encodeWithSelector(TestToken.TooSoon.selector, block.timestamp + 1 days));
        t.faucet();
        vm.warp(block.timestamp + 1 days);
        t.faucet();
        assertEq(t.balanceOf(alice), 2e7);
        vm.stopPrank();
    }
}

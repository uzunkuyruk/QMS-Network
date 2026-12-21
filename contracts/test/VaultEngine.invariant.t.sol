// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {QUSD} from "../src/core/QUSD.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {SavingsQUSD} from "../src/modules/SavingsQUSD.sol";
import {MockERC20, MockOracle} from "./utils/Mocks.sol";

/// @notice Drives the engine with random sequences of user actions, price moves and time.
contract EngineHandler is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    VaultEngine public engine;
    QUSD public qusd;
    MockERC20 public weth;
    MockOracle public oracle;
    MockERC20 public gem;
    SavingsQUSD public sav;
    address[] public actors;
    address public keeper = makeAddr("keeper");
    uint256 public liquidations;
    // Ghost counters: each must stay zero.
    uint256 public unsafeOpens; // a borrow or withdraw that left a vault below the minimum ratio
    uint256 public healthyLiquidations; // a liquidation of a vault at or above the liquidation ratio
    uint256 public failOpen; // risk added while the price feed was down
    uint256 public harmfulRedemptions; // a redemption that lowered a vault's ratio or equity
    uint256 public redemptions;
    uint256 public savingsDeposits;
    uint256 public savingsBadDebt; // bad debt that appeared while paying savings

    modifier watchBadDebt() {
        uint256 before = engine.badDebt();
        _;
        if (engine.badDebt() > before) savingsBadDebt++;
    }

    constructor(VaultEngine e, MockERC20 w, MockOracle o, MockERC20 g, SavingsQUSD s) {
        engine = e;
        qusd = e.qusd();
        weth = w;
        oracle = o;
        gem = g;
        sav = s;
        for (uint256 i; i < 4; ++i) {
            address a = makeAddr(string.concat("actor", vm.toString(i)));
            actors.push(a);
            weth.mint(a, 1_000e18);
            gem.mint(a, 1_000_000e6);
            vm.startPrank(a);
            weth.approve(address(engine), type(uint256).max);
            gem.approve(address(engine), type(uint256).max);
            qusd.approve(address(sav), type(uint256).max);
            vm.stopPrank();
        }
        // The keeper funds liquidations from its own, very safe vault.
        weth.mint(keeper, 1_000_000e18);
        vm.startPrank(keeper);
        weth.approve(address(engine), type(uint256).max);
        engine.deposit(address(weth), 1_000_000e18, keeper);
        engine.borrow(address(weth), 5_000_000e18, keeper);
        vm.stopPrank();
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function deposit(uint256 who, uint256 amount) external {
        address a = _actor(who);
        amount = bound(amount, 1, weth.balanceOf(a) == 0 ? 1 : weth.balanceOf(a));
        if (weth.balanceOf(a) == 0) return;
        vm.prank(a);
        engine.deposit(address(weth), amount, a);
    }

    /// Borrows close to the maximum the vault allows, so price moves trigger liquidations.
    function borrow(uint256 who, uint256 amount) external {
        address a = _actor(who);
        (uint256 coll,) = engine.vaults(address(weth), a);
        uint256 maxDebt = coll * oracle.price(ETH) / 1e18 * 10_000 / 15_000;
        uint256 debt = engine.debtOf(address(weth), a);
        if (maxDebt <= debt + 100e18) return;
        amount = bound(amount, (maxDebt - debt) * 8 / 10, maxDebt - debt);
        vm.prank(a);
        try engine.borrow(address(weth), amount, a) {
            _checkOpened(a);
        } catch {}
    }

    /// After a successful borrow or withdraw, the vault must be at or above the minimum ratio,
    /// and the feed must have been up.
    function _checkOpened(address a) internal {
        if (oracle.broken()) {
            failOpen++;
            return;
        }
        if (engine.debtOf(address(weth), a) != 0 && engine.collateralRatioBps(address(weth), a) < 15_000) {
            unsafeOpens++;
        }
    }

    function repay(uint256 who, uint256 amount) external {
        address a = _actor(who);
        uint256 bal = qusd.balanceOf(a);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(a);
        try engine.repay(address(weth), a, amount) {} catch {}
    }

    function withdraw(uint256 who, uint256 amount) external {
        address a = _actor(who);
        (uint256 coll,) = engine.vaults(address(weth), a);
        if (coll == 0) return;
        amount = bound(amount, 1, coll);
        bool hadDebt = engine.debtOf(address(weth), a) != 0;
        vm.prank(a);
        try engine.withdraw(address(weth), amount, a) {
            if (hadDebt) _checkOpened(a);
        } catch {}
    }

    /// Takes the price feed down or brings it back (down about a quarter of the time).
    function toggleFeed(uint256 seed) external {
        oracle.setBroken(seed % 4 == 0);
    }

    function movePrice(uint256 bps) external {
        uint256 p = oracle.price(ETH);
        bps = bound(bps, 7_000, 13_000);
        p = p * bps / 10_000;
        if (p < 50e18) p = 50e18;
        if (p > 50_000e18) p = 50_000e18;
        oracle.set(ETH, p);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 30 days));
    }

    function liquidate(uint256 who, uint256 amount) external {
        address a = _actor(who);
        amount = bound(amount, 1, type(uint128).max);
        bool down = oracle.broken();
        bool healthy = !down && engine.collateralRatioBps(address(weth), a) >= 13_000;
        vm.prank(keeper);
        try engine.liquidate(address(weth), a, amount, keeper) {
            liquidations++;
            if (down) failOpen++;
            if (healthy) healthyLiquidations++;
        } catch {}
    }

    function claim() external {
        engine.claimSurplus();
    }

    /// The keeper redeems against an actor's vault. The owner must never be worse off.
    function redeem(uint256 who, uint256 amount) external {
        address a = _actor(who);
        if (oracle.broken()) return;
        uint256 debt = engine.debtOf(address(weth), a);
        if (debt == 0) return;
        amount = bound(amount, 1, debt);
        (uint256 coll,) = engine.vaults(address(weth), a);
        uint256 price = oracle.price(ETH);
        uint256 ratioBefore = engine.collateralRatioBps(address(weth), a);
        int256 equityBefore = int256(coll * price / 1e18) - int256(debt);
        vm.prank(keeper);
        try engine.redeem(address(weth), a, amount, 0, keeper) {
            redemptions++;
            (uint256 collAfter,) = engine.vaults(address(weth), a);
            uint256 debtAfter = engine.debtOf(address(weth), a);
            int256 equityAfter = int256(collAfter * price / 1e18) - int256(debtAfter);
            if (equityAfter + 1e9 < equityBefore) harmfulRedemptions++;
            if (debtAfter != 0 && engine.collateralRatioBps(address(weth), a) + 1 < ratioBefore) {
                harmfulRedemptions++;
            }
        } catch {}
    }

    function psmSell(uint256 who, uint256 amount) external {
        address a = _actor(who);
        amount = bound(amount, 1, gem.balanceOf(a) + 1);
        vm.prank(a);
        try engine.psmSell(amount, a) {} catch {}
    }

    function psmBuy(uint256 who, uint256 amount) external {
        address a = _actor(who);
        amount = bound(amount, 1, 1_000_000e6);
        vm.prank(a);
        try engine.psmBuy(amount, a) {} catch {}
    }

    function save(uint256 who, uint256 amount) external watchBadDebt {
        address a = _actor(who);
        uint256 bal = qusd.balanceOf(a);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(a);
        try sav.deposit(amount, a) {
            savingsDeposits++;
        } catch {}
    }

    function unsave(uint256 who, uint256 shares) external watchBadDebt {
        address a = _actor(who);
        uint256 bal = sav.balanceOf(a);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        vm.prank(a);
        try sav.redeem(shares, a, a) {} catch {}
    }

    function dripSavings() external watchBadDebt {
        sav.drip();
    }
}

contract VaultEngineInvariantTest is Test {
    bytes32 constant ETH = keccak256("ETH/USD");
    uint256 constant FEE_5PCT = 1_000_000_001_547_125_957_863_212_448;

    VaultEngine engine;
    MockERC20 weth;
    MockOracle oracle;
    MockERC20 gem;
    SavingsQUSD sav;
    EngineHandler handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        oracle = new MockOracle();
        oracle.set(ETH, 3_000e18);
        weth = new MockERC20("WETH", 18);
        engine = new VaultEngine(IPriceOracle(address(oracle)), address(this), address(this), makeAddr("treasury"));
        engine.addCollateral(address(weth), ETH, 15_000, 13_000, 1_000, 50, type(uint128).max, 100e18, FEE_5PCT);
        gem = new MockERC20("USDC", 6);
        engine.setPsmGem(address(gem));
        engine.setParam(address(0), VaultEngine.Param.PsmCeiling, 2_000_000e18);
        engine.setParam(address(0), VaultEngine.Param.PsmFee, 10);
        sav = new SavingsQUSD(engine);
        engine.setSavings(address(sav));
        // 8% APR: above what fees can pay at times, to exercise the fee cap.
        engine.setParam(address(0), VaultEngine.Param.SavingsRate, 1_000_000_002_440_418_608_258_400_030);
        handler = new EngineHandler(engine, weth, oracle, gem, sav);
        targetContract(address(handler));
    }

    /// sum(debt) + psmDebt + badDebt == qUSD supply + surplus, with rounding only in the
    /// protocol's favour. Savings interest is minted out of surplus, so it keeps this too.
    function invariant_AccountingIdentity() public {
        engine.drip(address(weth));
        uint256 lhs = engine.totalDebt(address(weth)) + engine.psmDebt() + engine.badDebt();
        uint256 rhs = engine.qusd().totalSupply() + engine.surplus();
        assertGe(lhs + 1, rhs, "system owes more than it is owed");
        assertLe(lhs - rhs, 1e12, "rounding drift");
    }

    /// The engine holds exactly the collateral it accounts for.
    function invariant_CollateralBacked() public view {
        assertEq(weth.balanceOf(address(engine)), engine.collateral(address(weth)).totalCollateral);
    }

    /// Borrowing and withdrawing never leave a vault below the minimum collateral ratio.
    function invariant_NoUnsafePositionsOpened() public view {
        assertEq(handler.unsafeOpens(), 0);
    }

    /// Only vaults below the liquidation ratio can be liquidated.
    function invariant_OnlyUnsafeVaultsLiquidated() public view {
        assertEq(handler.healthyLiquidations(), 0);
    }

    /// With the feed down, nothing that adds risk succeeds: no borrow, no withdraw from a vault
    /// with debt, no liquidation.
    function invariant_FailsClosed() public view {
        assertEq(handler.failOpen(), 0);
    }

    /// Redemptions never lower a vault's collateral ratio or its owner's equity.
    function invariant_RedemptionsNeverHarmOwners() public view {
        assertEq(handler.harmfulRedemptions(), 0);
    }

    /// The PSM holds exactly the reference stablecoin behind the qUSD it minted.
    function invariant_PsmBacked() public view {
        assertEq(gem.balanceOf(address(engine)) * 1e12, engine.psmDebt());
        assertLe(engine.psmDebt(), engine.psmCeiling());
    }

    /// Savings are paid out of fees only: bad debt can only come from liquidations, and the
    /// savings vault always holds at least what its shares were bought with.
    function invariant_SavingsNeverCreateBadDebt() public view {
        assertEq(handler.savingsBadDebt(), 0);
        assertGe(engine.qusd().balanceOf(address(sav)), sav.totalAssets());
        assertGe(sav.convertToAssets(1e24), 1e18 - 1, "share price fell");
    }

    /// The count of vaults with debt is exact (it gates the end of a shutdown).
    function invariant_DebtVaultCount() public view {
        uint256 n = engine.debtOf(address(weth), handler.keeper()) != 0 ? 1 : 0;
        for (uint256 i; i < 4; ++i) {
            if (engine.debtOf(address(weth), handler.actors(i)) != 0) n++;
        }
        assertEq(engine.collateral(address(weth)).debtVaults, n);
    }

    function afterInvariant() public {
        emit log_named_uint("redemptions", handler.redemptions());
        emit log_named_uint("liquidations", handler.liquidations());
        emit log_named_uint("savings deposits", handler.savingsDeposits());
        emit log_named_uint("psm debt", engine.psmDebt());
        emit log_named_uint("savings assets", sav.totalAssets());
    }

    /// No vault holds dust debt.
    function invariant_NoDustVaults() public view {
        for (uint256 i; i < 4; ++i) {
            uint256 d = engine.debtOf(address(weth), handler.actors(i));
            assertTrue(d == 0 || d >= 100e18 - 1, "dust");
        }
    }
}

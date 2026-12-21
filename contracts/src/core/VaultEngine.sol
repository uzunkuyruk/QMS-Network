// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {QUSD} from "./QUSD.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title VaultEngine
/// @notice Collateralized debt positions that mint qUSD.
/// @dev Accounting identity before shutdown, kept up to rounding in the protocol's favour:
///          sum(vault debt) + psmDebt + badDebt == qUSD.totalSupply() + surplus
///      Debt is stored normalized by a per-collateral rate accumulator (ray) that grows with
///      the stability fee; fees accrue to `surplus`, which first absorbs bad debt.
///      The engine never trusts a price it cannot read: a stale or frozen oracle feed makes
///      every price-dependent action revert (fail closed).
///
///      Peg mechanisms:
///      - Redemption: anyone may hand in qUSD against a healthy vault and receive $1 of its
///        collateral per qUSD at the oracle price, minus a redemption fee that stays in the
///        vault as the owner's compensation. This puts a floor under the qUSD price.
///      - PSM: a capped 1:1 swap between qUSD and a reference stablecoin.
///      - Savings: qUSD holders can earn a rate paid out of stability fees only, so savings
///        can never create bad debt.
///      - Global shutdown: the governor can stop the system; every vault is settled at a fixed
///        price and qUSD holders redeem a pro-rata share of the remaining backing.
contract VaultEngine is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Param {
        MinCollateralRatio,
        LiquidationRatio,
        LiquidationBonus,
        DebtCeiling,
        MinDebt,
        StabilityFee,
        RedemptionFee, // per collateral, bps of the redeemed amount, left to the vault owner
        SavingsRate, // global (token = 0): per-second rate, ray
        PsmCeiling, // global: max qUSD minted through the PSM
        PsmFee // global: bps charged on each PSM swap
    }

    struct Collateral {
        bytes32 feedId;
        uint8 decimals;
        bool enabled;
        bool mintPaused;
        uint16 minCollateralRatioBps; // borrowing and withdrawals must keep at least this ratio
        uint16 liquidationRatioBps; // below this a vault can be liquidated
        uint16 liquidationBonusBps; // collateral premium paid to liquidators
        uint16 redemptionFeeBps; // share of redeemed collateral left to the vault owner
        uint64 lastDrip;
        uint64 debtVaults; // vaults with non-zero debt; all must be settled after shutdown
        uint128 debtCeiling; // qUSD, 18 decimals
        uint128 minDebt; // qUSD, a vault holds 0 or at least this much debt
        uint256 stabilityFee; // per-second growth factor, ray
        uint256 rate; // accumulated, ray
        uint256 totalNormDebt;
        uint256 totalCollateral;
    }

    struct Vault {
        uint256 collateral;
        uint256 normDebt;
    }

    uint256 internal constant RAY = 1e27;
    uint256 internal constant BPS = 10_000;
    /// @notice Share of a vault's debt one liquidation may repay.
    uint256 public constant CLOSE_FACTOR_BPS = 5_000;
    /// @notice ~100% APR. Hard cap on the stability fee.
    uint256 public constant MAX_STABILITY_FEE = 1_000_000_021_979_553_151_239_153_027;
    /// @notice ~20% APR. Hard cap on the savings rate.
    uint256 public constant MAX_SAVINGS_RATE = 1_000_000_005_781_378_656_804_591_713;
    /// @notice After a shutdown, if a feed never recovers, the governor may set its final
    ///         price once this much time has passed.
    uint64 public constant PRICE_FALLBACK_DELAY = 3 days;

    QUSD public immutable qusd;
    IPriceOracle public immutable oracle;

    address public governor;
    address public guardian;
    address public treasury;

    uint256 public surplus;
    uint256 public badDebt;

    // savings
    address public savings;
    uint256 public savingsRate = RAY;
    uint64 public savingsLastPaid;

    // peg stability module
    address public psmGem;
    uint256 internal _psmScale;
    uint256 public psmDebt;
    uint256 public psmCeiling;
    uint16 public psmFeeBps;

    // global shutdown
    uint64 public shutdownAt;
    bool public cashReady;
    uint256 public cashSupply;
    mapping(address token => uint256) public finalPrice;
    mapping(address token => uint256) public backing;

    mapping(address token => Collateral) internal _collaterals;
    address[] public collateralTokens;
    mapping(address token => mapping(address owner => Vault)) public vaults;

    event CollateralAdded(address indexed token, bytes32 feedId);
    event ParamSet(address indexed token, Param indexed param, uint256 value);
    event MintPaused(address indexed token, bool paused);
    event Deposit(address indexed token, address indexed owner, uint256 amount);
    event Withdraw(address indexed token, address indexed owner, address to, uint256 amount);
    event Borrow(address indexed token, address indexed owner, address to, uint256 amount);
    event Repay(address indexed token, address indexed owner, address payer, uint256 amount);
    event Liquidate(
        address indexed token,
        address indexed owner,
        address indexed liquidator,
        uint256 repaid,
        uint256 seized,
        uint256 badDebt
    );
    event Drip(address indexed token, uint256 rate, uint256 fees);
    event Settle(uint256 amount);
    event SurplusClaimed(address indexed treasury, uint256 amount);
    event Recapitalized(address indexed payer, uint256 amount);
    event GovernorTransferred(address indexed governor);
    event GuardianSet(address indexed guardian);
    event TreasurySet(address indexed treasury);
    event Redeem(
        address indexed token, address indexed owner, address indexed redeemer, uint256 amount, uint256 collateralOut
    );
    event SavingsSet(address indexed savings);
    event SavingsPaid(uint256 paid, uint256 owed);
    event PsmGemSet(address indexed gem);
    event PsmSwap(address indexed account, bool indexed sell, uint256 gemAmount, uint256 qusdAmount, uint256 fee);
    event Shutdown(uint64 at);
    event FinalPriceSet(address indexed token, uint256 price);
    event VaultSettled(address indexed token, address indexed owner, uint256 debt, uint256 collateralTaken);
    event CashReady(uint256 supply);
    event Cash(address indexed account, uint256 amount);

    error OnlyGovernor();
    error OnlyGuardian();
    error UnknownCollateral();
    error CollateralExists();
    error BadParams();
    error ZeroAmount();
    error MintingPaused();
    error Unsafe();
    error NotLiquidatable();
    error DebtCeilingExceeded();
    error DustDebt();
    error InsufficientCollateral();
    error NotRedeemable();
    error Slippage();
    error OnlySavings();
    error AlreadySet();
    error PsmDisabled();
    error PsmCeilingExceeded();
    error IsShutdown();
    error NotShutdown();
    error NoFinalPrice();
    error TooEarly();
    error NotSettled();
    error CashNotReady();

    constructor(IPriceOracle oracle_, address governor_, address guardian_, address treasury_) {
        oracle = oracle_;
        governor = governor_;
        guardian = guardian_;
        treasury = treasury_;
        qusd = new QUSD(address(this));
        emit GovernorTransferred(governor_);
        emit GuardianSet(guardian_);
        emit TreasurySet(treasury_);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert OnlyGovernor();
        _;
    }

    modifier known(address token) {
        if (!_collaterals[token].enabled) revert UnknownCollateral();
        _;
    }

    modifier live() {
        if (shutdownAt != 0) revert IsShutdown();
        _;
    }

    // ------------------------------------------------------------------ user actions

    function deposit(address token, uint256 amount, address onBehalf) external nonReentrant live known(token) {
        if (amount == 0) revert ZeroAmount();
        vaults[token][onBehalf].collateral += amount;
        _collaterals[token].totalCollateral += amount;
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit Deposit(token, onBehalf, amount);
    }

    function withdraw(address token, uint256 amount, address to) external nonReentrant known(token) {
        if (amount == 0) revert ZeroAmount();
        Collateral storage c = _drip(token);
        Vault storage v = vaults[token][msg.sender];
        if (amount > v.collateral) revert InsufficientCollateral();
        v.collateral -= amount;
        c.totalCollateral -= amount;
        if (v.normDebt != 0) {
            // After a shutdown a vault must be settled before its collateral can leave.
            if (shutdownAt != 0) revert NotSettled();
            if (!_isSafe(c, v, c.minCollateralRatioBps)) revert Unsafe();
        }
        IERC20(token).safeTransfer(to, amount);
        emit Withdraw(token, msg.sender, to, amount);
    }

    function borrow(address token, uint256 amount, address to) external nonReentrant live known(token) {
        if (amount == 0) revert ZeroAmount();
        Collateral storage c = _drip(token);
        if (c.mintPaused) revert MintingPaused();
        Vault storage v = vaults[token][msg.sender];
        uint256 norm = Math.mulDiv(amount, RAY, c.rate, Math.Rounding.Ceil);
        _setNorm(c, v, v.normDebt + norm);
        if (_debtOf(c.totalNormDebt, c.rate) > c.debtCeiling) revert DebtCeilingExceeded();
        if (_debtOf(v.normDebt, c.rate) < c.minDebt) revert DustDebt();
        if (!_isSafe(c, v, c.minCollateralRatioBps)) revert Unsafe();
        qusd.mint(to, amount);
        emit Borrow(token, msg.sender, to, amount);
    }

    /// @notice Repays up to `amount` of `owner`'s debt with the caller's qUSD.
    /// @return paid The qUSD actually burned.
    function repay(address token, address owner, uint256 amount)
        external
        nonReentrant
        live
        known(token)
        returns (uint256 paid)
    {
        if (amount == 0) revert ZeroAmount();
        Collateral storage c = _drip(token);
        Vault storage v = vaults[token][owner];
        uint256 debt = _debtOf(v.normDebt, c.rate);
        uint256 norm;
        if (amount >= debt) {
            paid = debt;
            norm = v.normDebt;
        } else {
            paid = amount;
            norm = Math.mulDiv(amount, RAY, c.rate);
            if (_debtOf(v.normDebt - norm, c.rate) < c.minDebt) revert DustDebt();
        }
        _setNorm(c, v, v.normDebt - norm);
        qusd.burn(msg.sender, paid);
        emit Repay(token, owner, msg.sender, paid);
    }

    /// @notice Liquidates an unsafe vault: burns up to `maxRepay` of the caller's qUSD (at
    ///         most half the debt, or all of it if the rest would be dust) and pays out the
    ///         equivalent collateral plus the liquidation bonus to `to`.
    function liquidate(address token, address owner, uint256 maxRepay, address to)
        external
        nonReentrant
        live
        known(token)
        returns (uint256 repaid, uint256 seized)
    {
        Collateral storage c = _drip(token);
        Vault storage v = vaults[token][owner];
        (repaid, seized) = _liquidationAmounts(c, v, maxRepay);

        uint256 debt = _debtOf(v.normDebt, c.rate);
        uint256 norm = repaid == debt ? v.normDebt : Math.mulDiv(repaid, RAY, c.rate);
        _setNorm(c, v, v.normDebt - norm);
        v.collateral -= seized;
        c.totalCollateral -= seized;

        uint256 lost;
        if (v.collateral == 0 && v.normDebt != 0) {
            // No collateral left behind the remaining debt: write it off as bad debt.
            lost = _debtOf(v.normDebt, c.rate);
            badDebt += lost;
            _setNorm(c, v, 0);
        } else if (v.normDebt != 0 && _debtOf(v.normDebt, c.rate) < c.minDebt) {
            revert DustDebt();
        }

        if (repaid != 0) qusd.burn(msg.sender, repaid);
        IERC20(token).safeTransfer(to, seized);
        emit Liquidate(token, owner, msg.sender, repaid, seized, lost);
    }

    function _liquidationAmounts(Collateral storage c, Vault storage v, uint256 maxRepay)
        internal
        view
        returns (uint256 repaid, uint256 seized)
    {
        uint256 price = _price(c);
        uint256 debt = _debtOf(v.normDebt, c.rate);
        uint256 value = _value(c, v.collateral, price);
        if (debt == 0 || value * BPS >= debt * c.liquidationRatioBps) revert NotLiquidatable();
        uint256 bonus = BPS + c.liquidationBonusBps;
        // Below (1 + bonus) a partial liquidation would make the vault less healthy, so the
        // whole vault may be closed; likewise when the remainder would be dust.
        uint256 cap = debt * CLOSE_FACTOR_BPS / BPS;
        if (debt - cap < c.minDebt || value * BPS < debt * bonus) cap = debt;
        repaid = Math.min(maxRepay, cap);
        if (repaid == 0) revert ZeroAmount();

        seized = Math.mulDiv(repaid * bonus / BPS, 10 ** c.decimals, price);
        if (seized >= v.collateral) {
            // Not enough collateral for the full premium: take it all, repay what it covers.
            seized = v.collateral;
            repaid = Math.min(repaid, Math.mulDiv(_value(c, seized, price), BPS, bonus));
        }
    }

    // ------------------------------------------------------------------ redemption

    /// @notice Redeems qUSD at face value against `owner`'s vault: burns up to `amount` of the
    ///         caller's qUSD, cancels the same amount of the vault's debt and pays out that many
    ///         dollars of collateral at the oracle price, minus the redemption fee, which stays
    ///         in the vault. The vault must be above its liquidation ratio (unsafe vaults are
    ///         liquidated instead), so a redemption always raises its collateral ratio and the
    ///         owner's equity: the owner is paid, not harmed.
    /// @return redeemed The qUSD burned.
    /// @return out The collateral paid to `to`.
    function redeem(address token, address owner, uint256 amount, uint256 minOut, address to)
        external
        nonReentrant
        live
        known(token)
        returns (uint256 redeemed, uint256 out)
    {
        if (amount == 0) revert ZeroAmount();
        Collateral storage c = _drip(token);
        Vault storage v = vaults[token][owner];
        uint256 price = _price(c);
        uint256 debt = _debtOf(v.normDebt, c.rate);
        if (debt == 0 || _value(c, v.collateral, price) * BPS < debt * c.liquidationRatioBps) revert NotRedeemable();

        uint256 norm;
        if (amount >= debt) {
            redeemed = debt;
            norm = v.normDebt;
        } else {
            redeemed = amount;
            norm = Math.mulDiv(amount, RAY, c.rate);
            if (_debtOf(v.normDebt - norm, c.rate) < c.minDebt) revert DustDebt();
        }
        out = Math.mulDiv(redeemed * (BPS - c.redemptionFeeBps) / BPS, 10 ** c.decimals, price);
        if (out < minOut) revert Slippage();

        _setNorm(c, v, v.normDebt - norm);
        v.collateral -= out; // cannot underflow: the vault holds over 105% of its debt
        c.totalCollateral -= out;
        qusd.burn(msg.sender, redeemed);
        IERC20(token).safeTransfer(to, out);
        emit Redeem(token, owner, msg.sender, redeemed, out);
    }

    // ------------------------------------------------------------------ peg stability module

    /// @notice Sells `gemAmount` of the reference stablecoin for qUSD, 1:1 minus the PSM fee.
    function psmSell(uint256 gemAmount, address to) external nonReentrant live returns (uint256 out) {
        if (psmGem == address(0)) revert PsmDisabled();
        if (gemAmount == 0) revert ZeroAmount();
        uint256 value = gemAmount * _psmScale;
        uint256 fee = value * psmFeeBps / BPS;
        psmDebt += value;
        if (psmDebt > psmCeiling) revert PsmCeilingExceeded();
        surplus += fee;
        out = value - fee;
        IERC20(psmGem).safeTransferFrom(msg.sender, address(this), gemAmount);
        qusd.mint(to, out);
        emit PsmSwap(msg.sender, true, gemAmount, out, fee);
    }

    /// @notice Buys `gemAmount` of the reference stablecoin with qUSD, 1:1 plus the PSM fee.
    function psmBuy(uint256 gemAmount, address to) external nonReentrant live returns (uint256 cost) {
        if (psmGem == address(0)) revert PsmDisabled();
        if (gemAmount == 0) revert ZeroAmount();
        uint256 value = gemAmount * _psmScale;
        uint256 fee = value * psmFeeBps / BPS;
        psmDebt -= value; // reverts if the PSM holds less
        surplus += fee;
        cost = value + fee;
        qusd.burn(msg.sender, cost);
        IERC20(psmGem).safeTransfer(to, gemAmount);
        emit PsmSwap(msg.sender, false, gemAmount, cost, fee);
    }

    // ------------------------------------------------------------------ savings

    /// @notice Pays the savings contract its interest since the last payment, out of accrued
    ///         stability fees only. Interest the fees cannot cover is not paid, so savings can
    ///         never create bad debt.
    function paySavings() external returns (uint256 paid) {
        if (msg.sender != savings) revert OnlySavings();
        paid = _accrueSavings();
        if (paid != 0) qusd.mint(savings, paid);
    }

    /// @dev Books the savings interest due at the current rate; the caller mints it.
    function _accrueSavings() internal returns (uint256 paid) {
        uint256 dt = block.timestamp - savingsLastPaid;
        if (savings == address(0) || shutdownAt != 0 || dt == 0) return 0;
        savingsLastPaid = uint64(block.timestamp);
        uint256 owed = Math.mulDiv(qusd.balanceOf(savings), _rpow(savingsRate, dt) - RAY, RAY);
        if (owed == 0) return 0;
        uint256 n = collateralTokens.length;
        for (uint256 i; i < n; ++i) {
            _drip(collateralTokens[i]);
        }
        settle();
        paid = Math.min(owed, surplus);
        surplus -= paid;
        emit SavingsPaid(paid, owed);
    }

    // ------------------------------------------------------------------ global shutdown

    /// @notice Stops the system for good. Fees stop accruing, every price-dependent action
    ///         stops, and each collateral's final price is taken from the oracle (or later,
    ///         see `fixPrice` and `setFinalPrice`).
    function shutdown() external onlyGovernor live {
        uint256 n = collateralTokens.length;
        for (uint256 i; i < n; ++i) {
            address t = collateralTokens[i];
            Collateral storage c = _drip(t);
            try oracle.getPrice(c.feedId) returns (uint256 p, uint256) {
                if (p != 0) {
                    finalPrice[t] = p;
                    emit FinalPriceSet(t, p);
                }
            } catch {}
        }
        shutdownAt = uint64(block.timestamp);
        emit Shutdown(shutdownAt);
    }

    /// @notice Sets a final price the oracle could not provide at shutdown, once it recovers.
    function fixPrice(address token) external known(token) {
        if (shutdownAt == 0) revert NotShutdown();
        if (finalPrice[token] != 0) revert AlreadySet();
        uint256 p = _price(_collaterals[token]);
        finalPrice[token] = p;
        emit FinalPriceSet(token, p);
    }

    /// @notice Last resort if a feed never recovers after a shutdown.
    function setFinalPrice(address token, uint256 price) external onlyGovernor known(token) {
        if (shutdownAt == 0) revert NotShutdown();
        if (finalPrice[token] != 0) revert AlreadySet();
        if (block.timestamp < shutdownAt + PRICE_FALLBACK_DELAY) revert TooEarly();
        if (price == 0) revert BadParams();
        finalPrice[token] = price;
        emit FinalPriceSet(token, price);
    }

    /// @notice Settles a vault at the final price: its debt is cancelled against collateral
    ///         worth that debt (or all of it, if less), which becomes backing for qUSD holders.
    ///         The owner keeps the rest and can withdraw it. Anyone may call this.
    function settleVault(address token, address owner) external nonReentrant known(token) {
        if (shutdownAt == 0) revert NotShutdown();
        uint256 p = finalPrice[token];
        if (p == 0) revert NoFinalPrice();
        Collateral storage c = _collaterals[token];
        Vault storage v = vaults[token][owner];
        if (v.normDebt == 0) revert ZeroAmount();
        uint256 debt = _debtOf(v.normDebt, c.rate);
        uint256 take = Math.min(Math.mulDiv(debt, 10 ** c.decimals, p, Math.Rounding.Ceil), v.collateral);
        v.collateral -= take;
        c.totalCollateral -= take;
        backing[token] += take;
        _setNorm(c, v, 0);
        emit VaultSettled(token, owner, debt, take);
    }

    /// @notice Once every vault is settled, fixes the qUSD supply that shares the backing.
    function fixCash() external {
        if (shutdownAt == 0) revert NotShutdown();
        if (cashReady) revert AlreadySet();
        uint256 n = collateralTokens.length;
        for (uint256 i; i < n; ++i) {
            if (_collaterals[collateralTokens[i]].debtVaults != 0) revert NotSettled();
        }
        if (psmGem != address(0)) {
            backing[psmGem] = psmDebt / _psmScale;
            psmDebt = 0;
        }
        cashReady = true;
        cashSupply = qusd.totalSupply();
        emit CashReady(cashSupply);
    }

    /// @notice Burns `amount` qUSD for its pro-rata share of every backing asset.
    function cash(uint256 amount, address to) external nonReentrant {
        if (!cashReady) revert CashNotReady();
        if (amount == 0) revert ZeroAmount();
        qusd.burn(msg.sender, amount);
        uint256 n = collateralTokens.length;
        for (uint256 i; i <= n; ++i) {
            address t = i < n ? collateralTokens[i] : psmGem;
            if (t == address(0)) continue;
            uint256 x = Math.mulDiv(backing[t], amount, cashSupply);
            if (x != 0) IERC20(t).safeTransfer(to, x);
        }
        emit Cash(msg.sender, amount);
    }

    // ------------------------------------------------------------------ system accounting

    /// @notice Accrues stability fees for `token`.
    function drip(address token) external known(token) {
        _drip(token);
    }

    /// @notice Cancels bad debt against accrued fees.
    function settle() public {
        uint256 x = Math.min(surplus, badDebt);
        if (x == 0) return;
        surplus -= x;
        badDebt -= x;
        emit Settle(x);
    }

    /// @notice Mints accrued fees to the treasury, after covering bad debt.
    function claimSurplus() external live {
        settle();
        uint256 x = surplus;
        if (x == 0) return;
        surplus = 0;
        qusd.mint(treasury, x);
        emit SurplusClaimed(treasury, x);
    }

    /// @notice Anyone can burn qUSD to cover bad debt (a backstop of last resort).
    function recapitalize(uint256 amount) external live {
        amount = Math.min(amount, badDebt);
        if (amount == 0) revert ZeroAmount();
        badDebt -= amount;
        qusd.burn(msg.sender, amount);
        emit Recapitalized(msg.sender, amount);
    }

    function _drip(address token) internal returns (Collateral storage c) {
        c = _collaterals[token];
        uint256 dt = block.timestamp - c.lastDrip;
        if (dt == 0 || shutdownAt != 0) return c;
        uint256 old = c.rate;
        uint256 fresh = Math.mulDiv(old, _rpow(c.stabilityFee, dt), RAY);
        uint256 fees = Math.mulDiv(c.totalNormDebt, fresh - old, RAY);
        c.rate = fresh;
        c.lastDrip = uint64(block.timestamp);
        surplus += fees;
        emit Drip(token, fresh, fees);
    }

    /// @dev x^n in ray precision, by squaring.
    function _rpow(uint256 x, uint256 n) internal pure returns (uint256 z) {
        z = n % 2 != 0 ? x : RAY;
        for (n /= 2; n != 0; n /= 2) {
            x = Math.mulDiv(x, x, RAY);
            if (n % 2 != 0) z = Math.mulDiv(z, x, RAY);
        }
    }

    /// @dev The single place a vault's debt changes, so the debt-vault count stays exact.
    function _setNorm(Collateral storage c, Vault storage v, uint256 norm) internal {
        uint256 old = v.normDebt;
        if (old == 0 && norm != 0) ++c.debtVaults;
        else if (old != 0 && norm == 0) --c.debtVaults;
        c.totalNormDebt = c.totalNormDebt - old + norm;
        v.normDebt = norm;
    }

    function _price(Collateral storage c) internal view returns (uint256 price) {
        (price,) = oracle.getPrice(c.feedId);
    }

    function _value(Collateral storage c, uint256 amount, uint256 price) internal view returns (uint256) {
        return Math.mulDiv(amount, price, 10 ** c.decimals);
    }

    function _debtOf(uint256 norm, uint256 rate) internal pure returns (uint256) {
        return Math.mulDiv(norm, rate, RAY, Math.Rounding.Ceil);
    }

    function _isSafe(Collateral storage c, Vault storage v, uint256 ratioBps) internal view returns (bool) {
        uint256 debt = _debtOf(v.normDebt, c.rate);
        if (debt == 0) return true;
        return _value(c, v.collateral, _price(c)) * BPS >= debt * ratioBps;
    }

    // ------------------------------------------------------------------ views

    function collateral(address token) external view returns (Collateral memory) {
        return _collaterals[token];
    }

    function collateralCount() external view returns (uint256) {
        return collateralTokens.length;
    }

    /// @notice Current rate including fees not yet dripped.
    function currentRate(address token) public view returns (uint256) {
        Collateral storage c = _collaterals[token];
        return Math.mulDiv(c.rate, _rpow(c.stabilityFee, block.timestamp - c.lastDrip), RAY);
    }

    /// @notice A vault's debt including fees not yet dripped.
    function debtOf(address token, address owner) public view returns (uint256) {
        return _debtOf(vaults[token][owner].normDebt, currentRate(token));
    }

    /// @notice Collateral ratio in bps (type(uint256).max without debt). Reverts on a bad feed.
    function collateralRatioBps(address token, address owner) external view returns (uint256) {
        uint256 debt = debtOf(token, owner);
        if (debt == 0) return type(uint256).max;
        Collateral storage c = _collaterals[token];
        return _value(c, vaults[token][owner].collateral, _price(c)) * BPS / debt;
    }

    /// @notice Interest the savings contract would be owed now, before the fee cap.
    function savingsOwed() external view returns (uint256) {
        if (savings == address(0) || shutdownAt != 0) return 0;
        return Math.mulDiv(qusd.balanceOf(savings), _rpow(savingsRate, block.timestamp - savingsLastPaid) - RAY, RAY);
    }

    function totalDebt(address token) external view returns (uint256) {
        return _debtOf(_collaterals[token].totalNormDebt, currentRate(token));
    }

    // ------------------------------------------------------------------ governance

    function addCollateral(
        address token,
        bytes32 feedId,
        uint16 minCollateralRatioBps,
        uint16 liquidationRatioBps,
        uint16 liquidationBonusBps,
        uint16 redemptionFeeBps,
        uint128 debtCeiling,
        uint128 minDebt,
        uint256 stabilityFee
    ) external onlyGovernor live {
        Collateral storage c = _collaterals[token];
        if (c.enabled) revert CollateralExists();
        uint8 dec = IERC20Metadata(token).decimals();
        if (dec > 36) revert BadParams();
        c.feedId = feedId;
        c.decimals = dec;
        c.enabled = true;
        c.minCollateralRatioBps = minCollateralRatioBps;
        c.liquidationRatioBps = liquidationRatioBps;
        c.liquidationBonusBps = liquidationBonusBps;
        c.redemptionFeeBps = redemptionFeeBps;
        c.debtCeiling = debtCeiling;
        c.minDebt = minDebt;
        c.stabilityFee = stabilityFee;
        c.rate = RAY;
        c.lastDrip = uint64(block.timestamp);
        _validate(c);
        collateralTokens.push(token);
        emit CollateralAdded(token, feedId);
    }

    /// @notice Sets one risk parameter. The engine enforces structural sanity; the
    ///         RiskGovernor enforces how far and how often parameters may move.
    function setParam(address token, Param p, uint256 value) external onlyGovernor live {
        if (p >= Param.SavingsRate) {
            if (token != address(0)) revert BadParams();
            _setGlobal(p, value);
            emit ParamSet(token, p, value);
            return;
        }
        if (!_collaterals[token].enabled) revert UnknownCollateral();
        Collateral storage c = _drip(token);
        if (p == Param.MinCollateralRatio) c.minCollateralRatioBps = _u16(value);
        else if (p == Param.LiquidationRatio) c.liquidationRatioBps = _u16(value);
        else if (p == Param.LiquidationBonus) c.liquidationBonusBps = _u16(value);
        else if (p == Param.DebtCeiling) c.debtCeiling = _u128(value);
        else if (p == Param.MinDebt) c.minDebt = _u128(value);
        else if (p == Param.RedemptionFee) c.redemptionFeeBps = _u16(value);
        else c.stabilityFee = value;
        _validate(c);
        emit ParamSet(token, p, value);
    }

    function _setGlobal(Param p, uint256 value) internal {
        if (p == Param.SavingsRate) {
            if (value < RAY || value > MAX_SAVINGS_RATE) revert BadParams();
            uint256 paid = _accrueSavings(); // interest so far is due at the old rate
            savingsRate = value;
            if (paid != 0) qusd.mint(savings, paid);
        } else if (p == Param.PsmCeiling) {
            psmCeiling = _u128(value);
        } else {
            if (value > 100) revert BadParams(); // at most 1%
            psmFeeBps = uint16(value);
        }
    }

    function getParam(address token, Param p) external view returns (uint256) {
        if (p == Param.SavingsRate) return savingsRate;
        if (p == Param.PsmCeiling) return psmCeiling;
        if (p == Param.PsmFee) return psmFeeBps;
        Collateral storage c = _collaterals[token];
        if (p == Param.MinCollateralRatio) return c.minCollateralRatioBps;
        if (p == Param.LiquidationRatio) return c.liquidationRatioBps;
        if (p == Param.LiquidationBonus) return c.liquidationBonusBps;
        if (p == Param.DebtCeiling) return c.debtCeiling;
        if (p == Param.MinDebt) return c.minDebt;
        if (p == Param.RedemptionFee) return c.redemptionFeeBps;
        return c.stabilityFee;
    }

    /// @notice The guardian can only stop new borrowing; resuming needs the governor.
    function setMintPaused(address token, bool paused) external known(token) {
        if (paused ? (msg.sender != guardian && msg.sender != governor) : msg.sender != governor) {
            revert OnlyGuardian();
        }
        _collaterals[token].mintPaused = paused;
        emit MintPaused(token, paused);
    }

    /// @notice Wires the savings contract, once.
    function setSavings(address s) external onlyGovernor {
        if (savings != address(0)) revert AlreadySet();
        if (s == address(0)) revert BadParams();
        savings = s;
        savingsLastPaid = uint64(block.timestamp);
        emit SavingsSet(s);
    }

    /// @notice Wires the PSM's reference stablecoin, once. The PSM stays closed until the
    ///         governor raises its ceiling.
    function setPsmGem(address gem) external onlyGovernor {
        if (psmGem != address(0)) revert AlreadySet();
        uint8 dec = IERC20Metadata(gem).decimals();
        if (dec > 18 || _collaterals[gem].enabled) revert BadParams();
        psmGem = gem;
        _psmScale = 10 ** (18 - dec);
        emit PsmGemSet(gem);
    }

    function setGuardian(address g) external onlyGovernor {
        guardian = g;
        emit GuardianSet(g);
    }

    function setTreasury(address t) external onlyGovernor {
        if (t == address(0)) revert BadParams();
        treasury = t;
        emit TreasurySet(t);
    }

    function transferGovernor(address g) external onlyGovernor {
        if (g == address(0)) revert BadParams();
        governor = g;
        emit GovernorTransferred(g);
    }

    /// @dev Liquidation must improve a vault's health, which needs (1 + bonus) < liquidation
    ///      ratio; borrowing must leave headroom above the liquidation line.
    function _validate(Collateral storage c) internal view {
        uint256 liq = c.liquidationRatioBps;
        if (
            liq < 10_500 || c.minCollateralRatioBps < liq + 500 || c.minCollateralRatioBps > 50_000
                || BPS + c.liquidationBonusBps + 200 > liq || c.liquidationBonusBps > 2_000 || c.stabilityFee < RAY
                || c.stabilityFee > MAX_STABILITY_FEE || c.redemptionFeeBps < 10 || c.redemptionFeeBps > 500
        ) revert BadParams();
    }

    function _u16(uint256 x) private pure returns (uint16) {
        if (x > type(uint16).max) revert BadParams();
        return uint16(x);
    }

    function _u128(uint256 x) private pure returns (uint128) {
        if (x > type(uint128).max) revert BadParams();
        return uint128(x);
    }
}

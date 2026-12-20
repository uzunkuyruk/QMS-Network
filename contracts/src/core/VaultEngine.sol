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
/// @dev Accounting identity, kept up to rounding in the protocol's favour:
///          sum(vault debt) + badDebt == qUSD.totalSupply() + surplus
///      Debt is stored normalized by a per-collateral rate accumulator (ray) that grows with
///      the stability fee; fees accrue to `surplus`, which first absorbs bad debt.
///      The engine never trusts a price it cannot read: a stale or frozen oracle feed makes
///      every price-dependent action revert (fail closed).
contract VaultEngine is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Param {
        MinCollateralRatio,
        LiquidationRatio,
        LiquidationBonus,
        DebtCeiling,
        MinDebt,
        StabilityFee
    }

    struct Collateral {
        bytes32 feedId;
        uint8 decimals;
        bool enabled;
        bool mintPaused;
        uint16 minCollateralRatioBps; // borrowing and withdrawals must keep at least this ratio
        uint16 liquidationRatioBps; // below this a vault can be liquidated
        uint16 liquidationBonusBps; // collateral premium paid to liquidators
        uint64 lastDrip;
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

    QUSD public immutable qusd;
    IPriceOracle public immutable oracle;

    address public governor;
    address public guardian;
    address public treasury;

    uint256 public surplus;
    uint256 public badDebt;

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

    // ------------------------------------------------------------------ user actions

    function deposit(address token, uint256 amount, address onBehalf) external nonReentrant known(token) {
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
        if (v.normDebt != 0 && !_isSafe(c, v, c.minCollateralRatioBps)) revert Unsafe();
        IERC20(token).safeTransfer(to, amount);
        emit Withdraw(token, msg.sender, to, amount);
    }

    function borrow(address token, uint256 amount, address to) external nonReentrant known(token) {
        if (amount == 0) revert ZeroAmount();
        Collateral storage c = _drip(token);
        if (c.mintPaused) revert MintingPaused();
        Vault storage v = vaults[token][msg.sender];
        uint256 norm = Math.mulDiv(amount, RAY, c.rate, Math.Rounding.Ceil);
        v.normDebt += norm;
        c.totalNormDebt += norm;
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
        v.normDebt -= norm;
        c.totalNormDebt -= norm;
        qusd.burn(msg.sender, paid);
        emit Repay(token, owner, msg.sender, paid);
    }

    /// @notice Liquidates an unsafe vault: burns up to `maxRepay` of the caller's qUSD (at
    ///         most half the debt, or all of it if the rest would be dust) and pays out the
    ///         equivalent collateral plus the liquidation bonus to `to`.
    function liquidate(address token, address owner, uint256 maxRepay, address to)
        external
        nonReentrant
        known(token)
        returns (uint256 repaid, uint256 seized)
    {
        Collateral storage c = _drip(token);
        Vault storage v = vaults[token][owner];
        (repaid, seized) = _liquidationAmounts(c, v, maxRepay);

        uint256 debt = _debtOf(v.normDebt, c.rate);
        uint256 norm = repaid == debt ? v.normDebt : Math.mulDiv(repaid, RAY, c.rate);
        v.normDebt -= norm;
        c.totalNormDebt -= norm;
        v.collateral -= seized;
        c.totalCollateral -= seized;

        uint256 lost;
        if (v.collateral == 0 && v.normDebt != 0) {
            // No collateral left behind the remaining debt: write it off as bad debt.
            lost = _debtOf(v.normDebt, c.rate);
            badDebt += lost;
            c.totalNormDebt -= v.normDebt;
            v.normDebt = 0;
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
    function claimSurplus() external {
        settle();
        uint256 x = surplus;
        if (x == 0) return;
        surplus = 0;
        qusd.mint(treasury, x);
        emit SurplusClaimed(treasury, x);
    }

    /// @notice Anyone can burn qUSD to cover bad debt (a backstop of last resort).
    function recapitalize(uint256 amount) external {
        amount = Math.min(amount, badDebt);
        if (amount == 0) revert ZeroAmount();
        badDebt -= amount;
        qusd.burn(msg.sender, amount);
        emit Recapitalized(msg.sender, amount);
    }

    function _drip(address token) internal returns (Collateral storage c) {
        c = _collaterals[token];
        uint256 dt = block.timestamp - c.lastDrip;
        if (dt == 0) return c;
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
        uint128 debtCeiling,
        uint128 minDebt,
        uint256 stabilityFee
    ) external onlyGovernor {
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
    function setParam(address token, Param p, uint256 value) external onlyGovernor known(token) {
        Collateral storage c = _drip(token);
        if (p == Param.MinCollateralRatio) c.minCollateralRatioBps = _u16(value);
        else if (p == Param.LiquidationRatio) c.liquidationRatioBps = _u16(value);
        else if (p == Param.LiquidationBonus) c.liquidationBonusBps = _u16(value);
        else if (p == Param.DebtCeiling) c.debtCeiling = _u128(value);
        else if (p == Param.MinDebt) c.minDebt = _u128(value);
        else c.stabilityFee = value;
        _validate(c);
        emit ParamSet(token, p, value);
    }

    function getParam(address token, Param p) external view returns (uint256) {
        Collateral storage c = _collaterals[token];
        if (p == Param.MinCollateralRatio) return c.minCollateralRatioBps;
        if (p == Param.LiquidationRatio) return c.liquidationRatioBps;
        if (p == Param.LiquidationBonus) return c.liquidationBonusBps;
        if (p == Param.DebtCeiling) return c.debtCeiling;
        if (p == Param.MinDebt) return c.minDebt;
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
                || BPS + c.liquidationBonusBps + 200 > liq || c.liquidationBonusBps > 2_000
                || c.stabilityFee < RAY || c.stabilityFee > MAX_STABILITY_FEE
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

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {VaultEngine} from "../core/VaultEngine.sol";
import {QUSD} from "../core/QUSD.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title StabilityPool
/// @notice Pooled qUSD that liquidates unsafe vaults, so liquidations do not depend on a
///         liquidator holding qUSD. Anyone may trigger a liquidation; the seized collateral and
///         its bonus belong to the depositors.
/// @dev Shares are issued at the pool's oracle value (qUSD at $1, collateral at the oracle
///      price), which needs every held collateral's feed to be live: deposits fail closed.
///      Withdrawals are paid pro rata in kind and need no price at all, so they always work.
contract StabilityPool is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 internal constant VIRTUAL_SHARES = 1e6;

    VaultEngine public immutable engine;
    QUSD public immutable qusd;
    IPriceOracle public immutable oracle;

    uint256 public totalShares;
    mapping(address => uint256) public sharesOf;

    event Deposit(address indexed account, uint256 amount, uint256 shares);
    event Withdraw(address indexed account, address to, uint256 shares);
    event PoolLiquidation(address indexed token, address indexed owner, uint256 repaid, uint256 seized);

    error ZeroAmount();
    error NoShares();

    constructor(VaultEngine engine_) {
        engine = engine_;
        qusd = engine_.qusd();
        oracle = engine_.oracle();
    }

    /// @notice Total value of the pool in USD (18 decimals). Reverts if a needed feed is down.
    function totalValue() public view returns (uint256 v) {
        v = qusd.balanceOf(address(this));
        uint256 n = engine.collateralCount();
        for (uint256 i; i < n; ++i) {
            address t = engine.collateralTokens(i);
            uint256 bal = IERC20(t).balanceOf(address(this));
            if (bal == 0) continue;
            VaultEngine.Collateral memory c = engine.collateral(t);
            (uint256 price,) = oracle.getPrice(c.feedId);
            v += Math.mulDiv(bal, price, 10 ** c.decimals);
        }
    }

    function deposit(uint256 amount) external nonReentrant returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        shares = Math.mulDiv(amount, totalShares + VIRTUAL_SHARES, totalValue() + 1);
        if (shares == 0) revert ZeroAmount();
        totalShares += shares;
        sharesOf[msg.sender] += shares;
        IERC20(address(qusd)).safeTransferFrom(msg.sender, address(this), amount);
        emit Deposit(msg.sender, amount, shares);
    }

    /// @notice Burns `shares` for the same fraction of every asset the pool holds.
    function withdraw(uint256 shares, address to) external nonReentrant {
        if (shares == 0 || shares > sharesOf[msg.sender]) revert NoShares();
        uint256 total = totalShares;
        sharesOf[msg.sender] -= shares;
        totalShares = total - shares;
        _payOut(address(qusd), shares, total, to);
        uint256 n = engine.collateralCount();
        for (uint256 i; i < n; ++i) {
            _payOut(engine.collateralTokens(i), shares, total, to);
        }
        emit Withdraw(msg.sender, to, shares);
    }

    /// @notice Liquidates `owner`'s vault with the pool's qUSD. Anyone may call it.
    function liquidate(address token, address owner) external nonReentrant returns (uint256 repaid, uint256 seized) {
        (repaid, seized) = engine.liquidate(token, owner, qusd.balanceOf(address(this)), address(this));
        emit PoolLiquidation(token, owner, repaid, seized);
    }

    /// @notice What `account`'s shares are worth in each asset: qUSD first, then each collateral
    ///         in the engine's order.
    function balancesOf(address account) external view returns (uint256[] memory amounts) {
        uint256 n = engine.collateralCount();
        amounts = new uint256[](n + 1);
        if (totalShares == 0) return amounts;
        uint256 s = sharesOf[account];
        amounts[0] = Math.mulDiv(qusd.balanceOf(address(this)), s, totalShares);
        for (uint256 i; i < n; ++i) {
            amounts[i + 1] = Math.mulDiv(IERC20(engine.collateralTokens(i)).balanceOf(address(this)), s, totalShares);
        }
    }

    function _payOut(address token, uint256 shares, uint256 total, address to) internal {
        uint256 x = Math.mulDiv(IERC20(token).balanceOf(address(this)), shares, total);
        if (x != 0) IERC20(token).safeTransfer(to, x);
    }
}

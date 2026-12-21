// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ConstantProductPool
/// @notice A minimal x*y=k market (0.3% fee) so qUSD has a market price that can be watched
///         against $1 and arbitraged through redemptions and the PSM. The protocol never reads
///         this price: it is for markets and monitoring only.
contract ConstantProductPool is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant FEE_BPS = 30;
    uint256 public constant MIN_LIQUIDITY = 1_000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IERC20 public immutable token0;
    IERC20 public immutable token1;
    uint256 public reserve0;
    uint256 public reserve1;

    event Mint(address indexed account, uint256 amount0, uint256 amount1, uint256 shares);
    event Burn(address indexed account, uint256 amount0, uint256 amount1, uint256 shares);
    event Swap(address indexed account, address indexed tokenIn, uint256 amountIn, uint256 amountOut);

    error BadToken();
    error ZeroAmount();
    error Slippage();

    constructor(IERC20 token0_, IERC20 token1_, string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        if (address(token0_) == address(token1_)) revert BadToken();
        token0 = token0_;
        token1 = token1_;
    }

    /// @notice Adds liquidity at the current ratio, taking at most `max0` and `max1`.
    function addLiquidity(uint256 max0, uint256 max1, uint256 minShares, address to)
        external
        nonReentrant
        returns (uint256 shares, uint256 used0, uint256 used1)
    {
        uint256 ts = totalSupply();
        if (ts == 0) {
            (used0, used1) = (max0, max1);
            shares = Math.sqrt(max0 * max1);
            if (shares <= MIN_LIQUIDITY) revert ZeroAmount();
            shares -= MIN_LIQUIDITY;
            _mint(DEAD, MIN_LIQUIDITY);
        } else {
            shares = Math.min(max0 * ts / reserve0, max1 * ts / reserve1);
            used0 = Math.mulDiv(shares, reserve0, ts, Math.Rounding.Ceil);
            used1 = Math.mulDiv(shares, reserve1, ts, Math.Rounding.Ceil);
        }
        if (shares == 0 || shares < minShares) revert Slippage();
        token0.safeTransferFrom(msg.sender, address(this), used0);
        token1.safeTransferFrom(msg.sender, address(this), used1);
        reserve0 += used0;
        reserve1 += used1;
        _mint(to, shares);
        emit Mint(msg.sender, used0, used1, shares);
    }

    function removeLiquidity(uint256 shares, uint256 min0, uint256 min1, address to)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 ts = totalSupply();
        amount0 = shares * reserve0 / ts;
        amount1 = shares * reserve1 / ts;
        if (amount0 < min0 || amount1 < min1) revert Slippage();
        _burn(msg.sender, shares);
        reserve0 -= amount0;
        reserve1 -= amount1;
        token0.safeTransfer(to, amount0);
        token1.safeTransfer(to, amount1);
        emit Burn(msg.sender, amount0, amount1, shares);
    }

    function getAmountOut(address tokenIn, uint256 amountIn) public view returns (uint256) {
        (uint256 rIn, uint256 rOut) = tokenIn == address(token0)
            ? (reserve0, reserve1)
            : tokenIn == address(token1) ? (reserve1, reserve0) : (0, 0);
        if (rIn == 0) revert BadToken();
        uint256 inWithFee = amountIn * (10_000 - FEE_BPS);
        return inWithFee * rOut / (rIn * 10_000 + inWithFee);
    }

    function swap(address tokenIn, uint256 amountIn, uint256 minOut, address to)
        external
        nonReentrant
        returns (uint256 out)
    {
        if (amountIn == 0) revert ZeroAmount();
        out = getAmountOut(tokenIn, amountIn);
        if (out == 0 || out < minOut) revert Slippage();
        bool zeroIn = tokenIn == address(token0);
        (IERC20 tin, IERC20 tout) = zeroIn ? (token0, token1) : (token1, token0);
        tin.safeTransferFrom(msg.sender, address(this), amountIn);
        if (zeroIn) {
            reserve0 += amountIn;
            reserve1 -= out;
        } else {
            reserve1 += amountIn;
            reserve0 -= out;
        }
        tout.safeTransfer(to, out);
        emit Swap(msg.sender, tokenIn, amountIn, out);
    }
}

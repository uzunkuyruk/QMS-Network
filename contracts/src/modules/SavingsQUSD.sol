// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {VaultEngine} from "../core/VaultEngine.sol";

/// @title SavingsQUSD (sqUSD)
/// @notice ERC-4626 savings vault for qUSD. The engine pays it the savings rate, funded only
///         from accrued stability fees, so the share price only ever rises and savings can
///         never create bad debt. Interest is collected before every deposit and withdrawal,
///         so a late depositor cannot claim interest earned before it arrived.
contract SavingsQUSD is ERC4626 {
    VaultEngine public immutable engine;

    constructor(VaultEngine engine_) ERC20("Savings qUSD", "sqUSD") ERC4626(IERC20(address(engine_.qusd()))) {
        engine = engine_;
    }

    /// @notice Collects interest owed by the engine. Anyone may call it.
    function drip() public returns (uint256) {
        return engine.paySavings();
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256) {
        drip();
        return super.deposit(assets, receiver);
    }

    function mint(uint256 shares, address receiver) public override returns (uint256) {
        drip();
        return super.mint(shares, receiver);
    }

    function withdraw(uint256 assets, address receiver, address owner) public override returns (uint256) {
        drip();
        return super.withdraw(assets, receiver, owner);
    }

    function redeem(uint256 shares, address receiver, address owner) public override returns (uint256) {
        drip();
        return super.redeem(shares, receiver, owner);
    }

    /// @dev Virtual shares blunt the first-depositor inflation attack.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }
}

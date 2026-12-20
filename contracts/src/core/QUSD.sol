// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// @title qUSD
/// @notice Over-collateralized USD stablecoin on QMS. Only the VaultEngine, fixed at deploy
///         time, can mint or burn. There is no admin, no upgrade path and no blocklist.
contract QUSD is ERC20, ERC20Permit {
    address public immutable engine;

    error OnlyEngine();

    constructor(address engine_) ERC20("qUSD", "qUSD") ERC20Permit("qUSD") {
        engine = engine_;
    }

    modifier onlyEngine() {
        if (msg.sender != engine) revert OnlyEngine();
        _;
    }

    function mint(address to, uint256 amount) external onlyEngine {
        _mint(to, amount);
    }

    /// @dev The engine burns only from the account that initiated the call (repay, liquidate).
    function burn(address from, uint256 amount) external onlyEngine {
        _burn(from, amount);
    }
}

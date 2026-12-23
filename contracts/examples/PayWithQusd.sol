// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title PayWithQusd
/// @notice Example: a shop that takes qUSD in one transaction. The buyer signs an ERC-2612
///         permit off-chain, so there is no separate approve transaction.
contract PayWithQusd {
    using SafeERC20 for IERC20;

    IERC20 public immutable qusd;
    address public immutable shop;
    mapping(bytes32 orderId => address buyer) public paidBy;

    event Paid(bytes32 indexed orderId, address indexed buyer, uint256 amount);

    error AlreadyPaid();

    constructor(IERC20 qusd_, address shop_) {
        qusd = qusd_;
        shop = shop_;
    }

    function pay(bytes32 orderId, uint256 amount, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external {
        if (paidBy[orderId] != address(0)) revert AlreadyPaid();
        paidBy[orderId] = msg.sender;
        // If someone relayed the same permit first, the allowance is already there.
        try IERC20Permit(address(qusd)).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        qusd.safeTransferFrom(msg.sender, shop, amount);
        emit Paid(orderId, msg.sender, amount);
    }
}

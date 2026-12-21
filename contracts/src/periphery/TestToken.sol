// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestToken
/// @notice TESTNET ONLY. A stand-in for a bridged asset on QMS Testnet (wrapped BTC, a
///         reference stablecoin for the PSM). Anyone may draw a small amount once a day. It
///         has no value and is never deployed on mainnet.
contract TestToken is ERC20 {
    uint8 internal immutable _dec;
    uint256 public immutable drip;
    uint256 public constant PERIOD = 1 days;
    mapping(address => uint256) public lastDrip;

    error TooSoon(uint256 nextAt);

    constructor(string memory name_, string memory symbol_, uint8 dec, uint256 drip_) ERC20(name_, symbol_) {
        _dec = dec;
        drip = drip_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function faucet() external {
        uint256 next = lastDrip[msg.sender] + PERIOD;
        if (lastDrip[msg.sender] != 0 && block.timestamp < next) revert TooSoon(next);
        lastDrip[msg.sender] = block.timestamp;
        _mint(msg.sender, drip);
    }
}

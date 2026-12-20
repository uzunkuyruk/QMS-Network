// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestWETH
/// @notice TESTNET ONLY. A stand-in for bridged ETH on QMS Testnet, priced by the real
///         ETH/USD feed so the protocol can be exercised with market data. Anyone may draw
///         a small amount once a day. It has no value and is never deployed on mainnet.
contract TestWETH is ERC20 {
    uint256 public constant DRIP = 10 ether;
    uint256 public constant PERIOD = 1 days;
    mapping(address => uint256) public lastDrip;

    error TooSoon(uint256 nextAt);

    constructor() ERC20("Test Wrapped Ether (QMS Testnet)", "tWETH") {}

    function faucet() external {
        uint256 next = lastDrip[msg.sender] + PERIOD;
        if (lastDrip[msg.sender] != 0 && block.timestamp < next) revert TooSoon(next);
        lastDrip[msg.sender] = block.timestamp;
        _mint(msg.sender, DRIP);
    }
}

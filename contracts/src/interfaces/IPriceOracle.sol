// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IPriceOracle {
    /// @notice USD price of one whole unit of the asset, 18 decimals, and its timestamp.
    /// @dev Reverts if the feed is unknown, stale or frozen: consumers fail closed.
    function getPrice(bytes32 feedId) external view returns (uint256 price, uint256 updatedAt);
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";

/// @title PriceConsumer
/// @notice Example: reading a price that was signed with ECDSA and ML-DSA-44 and checked on-chain.
contract PriceConsumer {
    bytes32 public constant ETH_USD = keccak256("ETH/USD");
    IPriceOracle public immutable oracle;

    constructor(IPriceOracle oracle_) {
        oracle = oracle_;
    }

    /// @notice What `amount` wei of ETH is worth in USD, 18 decimals. `getPrice` reverts when the
    ///         feed is stale or frozen, so this never returns an old price.
    function ethToUsd(uint256 amount) external view returns (uint256) {
        (uint256 price,) = oracle.getPrice(ETH_USD);
        return amount * price / 1e18;
    }

    /// @notice The same check for callers that prefer a flag to a revert.
    function tryEthPrice() external view returns (bool ok, uint256 price) {
        try oracle.getPrice(ETH_USD) returns (uint256 p, uint256) {
            return (true, p);
        } catch {
            return (false, 0);
        }
    }
}

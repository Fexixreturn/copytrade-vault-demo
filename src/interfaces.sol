// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @notice Minimal price oracle. Returns a price with implementation-defined
///         precision; the vault only ever compares two readings as a ratio.
interface IOracle {
    function price() external view returns (uint256);
}

/// @notice Executes a cloned trade. In this POC a mock records the fill and
///         returns a position id; in production this routes to a perps venue.
interface IExecutor {
    function execute(uint256 market, bool isLong, uint256 size) external returns (uint256 positionId);
}

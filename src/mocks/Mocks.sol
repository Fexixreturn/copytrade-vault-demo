// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IOracle, IExecutor} from "../interfaces.sol";

/// @notice Settable price feed to drive deviation trips in tests. POC only.
contract MockOracle is IOracle {
    uint256 private _price;

    constructor(uint256 initialPrice) {
        _price = initialPrice;
    }

    function setPrice(uint256 p) external {
        _price = p;
    }

    function price() external view returns (uint256) {
        return _price;
    }
}

/// @notice Records simulated fills and hands back an incrementing position id.
///         No real venue; positions are not settled. POC only.
contract MockExecutor is IExecutor {
    uint256 public fills;

    function execute(uint256, bool, uint256) external returns (uint256 positionId) {
        positionId = ++fills;
    }
}

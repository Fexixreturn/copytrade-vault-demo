// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Clones} from "openzeppelin-contracts/proxy/Clones.sol";
import {FollowerVault} from "./FollowerVault.sol";

/// @title CopyTradeFactory
/// @author Fenix Return
/// @notice Deploys one FollowerVault per follower as an EIP-1167 minimal-proxy
///         clone of a single implementation, so onboarding a follower costs a
///         cheap clone rather than a full contract deploy.
contract CopyTradeFactory {
    using Clones for address;

    address public immutable implementation;
    address[] public vaults;

    event VaultCreated(address indexed owner, address indexed vault);

    constructor(address implementation_) {
        implementation = implementation_;
    }

    /// @notice Clones a follower vault owned by the caller and initializes it.
    function createVault(
        address master,
        address guardian,
        address oracle,
        address executor,
        uint256 maxOracleDeviationBps,
        uint256 maxDrawdownBps
    ) external returns (address vault) {
        vault = implementation.clone();
        FollowerVault(vault).initialize(
            msg.sender, master, guardian, oracle, executor, maxOracleDeviationBps, maxDrawdownBps
        );
        vaults.push(vault);
        emit VaultCreated(msg.sender, vault);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }
}

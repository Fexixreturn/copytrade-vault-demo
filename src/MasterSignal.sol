// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @title MasterSignal
/// @author Fenix Return
/// @notice EIP-712 typed-data for a master's trade signal that follower vaults
///         clone. The struct hash is domain-separated per vault, so a signature
///         is bound to one vault, one nonce and a deadline.
library MasterSignal {
    struct TradeSignal {
        address master; // the signer the vault expects
        uint256 market; // venue market id
        bool isLong; // direction
        uint256 size; // notional to clone
        uint256 nonce; // replay guard, unique per vault
        uint256 deadline; // unix seconds after which the signal is dead
    }

    /// @dev keccak256 of the TradeSignal type string, EIP-712 encoding.
    bytes32 internal constant TRADE_TYPEHASH = keccak256(
        "TradeSignal(address master,uint256 market,bool isLong,uint256 size,uint256 nonce,uint256 deadline)"
    );

    /// @notice EIP-712 struct hash of a signal.
    function hashStruct(TradeSignal memory s) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(TRADE_TYPEHASH, s.master, s.market, s.isLong, s.size, s.nonce, s.deadline)
        );
    }
}

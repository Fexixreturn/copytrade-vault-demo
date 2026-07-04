// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {ECDSA} from "openzeppelin-contracts/utils/cryptography/ECDSA.sol";
import {CircuitBreaker} from "./CircuitBreaker.sol";
import {MasterSignal} from "./MasterSignal.sol";
import {IOracle, IExecutor} from "./interfaces.sol";

/// @title FollowerVault
/// @author Fenix Return
/// @notice One follower's vault. It clones a master's EIP-712 signed trade
///         signals through an executor, but only while the CircuitBreaker is
///         armed. If the oracle gaps or the vault's equity bleeds past its
///         drawdown budget, the breaker trips and copying stops, which is the
///         liquidation-contagion guard.
/// @dev    Deployed as an EIP-1167 minimal-proxy clone by CopyTradeFactory, so
///         it has no constructor and is set up once via initialize().
contract FollowerVault is CircuitBreaker {
    // -------------------------------------------------------------- storage

    address public owner; // the follower
    address public master; // the only accepted signal signer
    IOracle public oracle;
    IExecutor public executor;

    /// @notice EIP-712 domain separator, bound to this clone's address.
    bytes32 public domainSeparator;

    /// @notice Last accepted oracle price; deviation is measured against it.
    uint256 public referencePrice;

    /// @notice Reported equity and its high-water mark; drawdown is measured
    ///         against the mark. In this POC equity is reported by the owner as
    ///         a stand-in for full on-chain P&L accounting.
    uint256 public equity;
    uint256 public highWaterMark;

    /// @notice Count of positions opened through this vault.
    uint256 public openPositions;

    bool private _initialized;
    mapping(uint256 => bool) public usedNonce;

    /// @dev Reentrancy latch. 0 = not entered, 1 = entered. Clones start at 0
    ///      without an initializer, so no __init is needed.
    uint256 private _entered;

    // --------------------------------------------------------------- events

    event PositionOpened(uint256 indexed positionId, uint256 market, bool isLong, uint256 size);
    event EquityReported(uint256 equity, uint256 highWaterMark);

    // --------------------------------------------------------------- errors

    error AlreadyInitialized();
    error NotOwner();
    error Expired();
    error BadSigner();
    error NonceUsed();
    error Reentrant();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (_entered == 1) revert Reentrant();
        _entered = 1;
        _;
        _entered = 0;
    }

    // ----------------------------------------------------------------- init

    /// @notice One-time setup for a freshly cloned vault.
    function initialize(
        address owner_,
        address master_,
        address guardian_,
        address oracle_,
        address executor_,
        uint256 maxOracleDeviationBps_,
        uint256 maxDrawdownBps_
    ) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;

        owner = owner_;
        master = master_;
        oracle = IOracle(oracle_);
        executor = IExecutor(executor_);

        __CircuitBreaker_init(guardian_, maxOracleDeviationBps_, maxDrawdownBps_);

        // Domain separator computed here (not in a constructor) because clones
        // share the implementation's code but need their own address bound in.
        domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("CopyTradeVault")),
                keccak256(bytes("1")),
                block.chainid,
                address(this)
            )
        );

        referencePrice = oracle.price();
    }

    // ------------------------------------------------- circuit breaker hooks

    function _observedDeviationBps() internal view override returns (uint256) {
        return _deviationBps(referencePrice, oracle.price());
    }

    function _observedDrawdownBps() internal view override returns (uint256) {
        return _drawdownBps(highWaterMark, equity);
    }

    /// @dev On a guardian reset, accept the current oracle price and equity as
    ///      the new baselines. Without re-baselining the price, a persistent
    ///      reprice past the deviation budget would re-trip every trade forever,
    ///      deadlocking the vault; re-baselining the high-water mark keeps reset
    ///      symmetric so a drawdown trip does not immediately re-fire either.
    ///      Resetting is the guardian explicitly acknowledging the current level.
    function _onReset() internal override {
        referencePrice = oracle.price();
        highWaterMark = equity;
    }

    // ----------------------------------------------------------------- core

    /// @notice Verifies a master signal and clones the trade, unless the breaker
    ///         is (or becomes) tripped. Order of checks: not already tripped,
    ///         signal valid, then a live breaker poke against the current oracle
    ///         so a gap at trade time is caught before any position opens.
    function copyTrade(MasterSignal.TradeSignal calldata s, bytes calldata sig)
        external
        nonReentrant
        whenNotTripped
        returns (uint256 positionId)
    {
        if (block.timestamp > s.deadline) revert Expired();
        if (usedNonce[s.nonce]) revert NonceUsed();

        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, MasterSignal.hashStruct(s)));
        address signer = ECDSA.recover(digest, sig);
        if (signer != master || s.master != master) revert BadSigner();

        // Live re-check against the current oracle: trips (and reverts) if the
        // market gapped past the deviation budget since the reference price.
        if (checkBreaker()) revert BreakerActive();

        // Effects before interaction (CEI). referencePrice is captured from the
        // oracle here, before the external executor call, so an executor that
        // moves the oracle mid-call cannot re-baseline the deviation breaker.
        usedNonce[s.nonce] = true;
        openPositions += 1;
        referencePrice = oracle.price();

        // Interaction last.
        positionId = executor.execute(s.market, s.isLong, s.size);

        emit PositionOpened(positionId, s.market, s.isLong, s.size);
    }

    /// @notice Owner reports current equity, updating the high-water mark and
    ///         poking the drawdown breaker. POC stand-in for on-chain P&L.
    function reportEquity(uint256 newEquity) external onlyOwner {
        equity = newEquity;
        if (newEquity > highWaterMark) highWaterMark = newEquity;
        emit EquityReported(newEquity, highWaterMark);
        checkBreaker();
    }
}

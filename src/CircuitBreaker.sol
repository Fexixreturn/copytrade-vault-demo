// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @title CircuitBreaker
/// @author Fenix Return
/// @notice Halts copy-trading when conditions turn dangerous for followers.
///         The goal is liquidation-contagion protection: if the master's market
///         gaps, or the follower's portfolio bleeds past its drawdown budget,
///         the breaker trips and every guarded action stops until a guardian
///         resets it after a cooldown.
///
/// @dev    Abstract module. The host contract (FollowerVault) supplies live
///         observations through two virtual hooks and guards its entry points
///         with `whenNotTripped`. Three trip conditions:
///
///         1. Oracle price deviation: the current oracle price moved more than
///            `maxOracleDeviationBps` away from the last accepted reference
///            price. Catches gaps, depegs and stale or manipulated feeds.
///         2. Portfolio drawdown: reported equity fell more than
///            `maxDrawdownBps` below its high-water mark. Caps how much of a
///            losing streak followers are allowed to copy.
///         3. Manual: the guardian trips the breaker by hand (incident
///            response, oracle outage, master gone rogue).
///
///         Reset is timelocked: even the guardian cannot reset before
///         `trippedAt + RESET_COOLDOWN`. A tripped breaker therefore
///         guarantees a minimum quiet period, it cannot be flapped off
///         in the same block it fired.
abstract contract CircuitBreaker {
    // ---------------------------------------------------------------- types

    /// @notice Why the breaker tripped. `None` means it is armed and clear.
    enum TripReason {
        None,
        OracleDeviation,
        Drawdown,
        Manual
    }

    // ------------------------------------------------------------ constants

    /// @notice Basis-point denominator (100% = 10_000 bps).
    uint256 public constant BPS = 10_000;

    /// @notice Minimum time the breaker must stay tripped before reset.
    uint256 public constant RESET_COOLDOWN = 1 hours;

    // -------------------------------------------------------------- storage

    /// @notice Address allowed to trip manually and to reset.
    address public guardian;

    /// @notice True while the breaker is tripped; guarded actions revert.
    bool public tripped;

    /// @notice Reason for the current (or last) trip.
    TripReason public tripReason;

    /// @notice Timestamp of the current trip; reset unlocks at +RESET_COOLDOWN.
    uint64 public trippedAt;

    /// @notice Max allowed oracle move vs the reference price, in bps.
    uint256 public maxOracleDeviationBps;

    /// @notice Max allowed equity drawdown vs the high-water mark, in bps.
    uint256 public maxDrawdownBps;

    // --------------------------------------------------------------- events

    /// @notice Emitted when the breaker trips.
    /// @param reason       What fired: OracleDeviation, Drawdown or Manual.
    /// @param observedBps  The observed value in bps (0 for Manual).
    /// @param thresholdBps The configured threshold in bps (0 for Manual).
    event BreakerTripped(TripReason indexed reason, uint256 observedBps, uint256 thresholdBps);

    /// @notice Emitted when the guardian resets the breaker after cooldown.
    event BreakerReset(address indexed by);

    // --------------------------------------------------------------- errors

    error BreakerActive();
    error BreakerNotTripped();
    error CooldownNotElapsed(uint256 readyAt);
    error NotGuardian();
    error ZeroGuardian();

    // ------------------------------------------------------------ modifiers

    /// @notice Blocks the guarded action while the breaker is tripped.
    modifier whenNotTripped() {
        if (tripped) revert BreakerActive();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert NotGuardian();
        _;
    }

    // ---------------------------------------------------------------- hooks

    /// @dev Host reports the current oracle deviation vs its reference price,
    ///      in bps. Return 0 when no reference exists yet.
    function _observedDeviationBps() internal view virtual returns (uint256);

    /// @dev Host reports the current equity drawdown vs its high-water mark,
    ///      in bps. Return 0 when no high-water mark exists yet.
    function _observedDrawdownBps() internal view virtual returns (uint256);

    // ----------------------------------------------------------------- init

    /// @dev Called once by the host's initializer (vaults are EIP-1167 clones,
    ///      so a constructor cannot be used).
    function __CircuitBreaker_init(address guardian_, uint256 maxOracleDeviationBps_, uint256 maxDrawdownBps_)
        internal
    {
        if (guardian_ == address(0)) revert ZeroGuardian();
        guardian = guardian_;
        maxOracleDeviationBps = maxOracleDeviationBps_;
        maxDrawdownBps = maxDrawdownBps_;
    }

    // ----------------------------------------------------------------- core

    /// @notice Evaluates both automatic trip conditions and trips the breaker
    ///         if either is breached. Permissionless by design: anyone (a
    ///         keeper, a follower, the vault itself before a trade) may poke
    ///         it, because the observations come from trusted sources via the
    ///         hooks, not from the caller.
    /// @return isTripped True if the breaker is now tripped (newly or already).
    function checkBreaker() public returns (bool isTripped) {
        if (tripped) return true;

        uint256 deviation = _observedDeviationBps();
        if (deviation > maxOracleDeviationBps) {
            _trip(TripReason.OracleDeviation, deviation, maxOracleDeviationBps);
            return true;
        }

        uint256 drawdown = _observedDrawdownBps();
        if (drawdown > maxDrawdownBps) {
            _trip(TripReason.Drawdown, drawdown, maxDrawdownBps);
            return true;
        }

        return false;
    }

    /// @notice Guardian trips the breaker manually.
    function tripBreaker() external onlyGuardian whenNotTripped {
        _trip(TripReason.Manual, 0, 0);
    }

    /// @notice Guardian resets the breaker, but only after RESET_COOLDOWN has
    ///         elapsed since the trip. The timelock guarantees followers a
    ///         minimum quiet period after every incident.
    function reset() external onlyGuardian {
        if (!tripped) revert BreakerNotTripped();
        uint256 readyAt = trippedAt + RESET_COOLDOWN;
        if (block.timestamp < readyAt) revert CooldownNotElapsed(readyAt);

        tripped = false;
        tripReason = TripReason.None;
        trippedAt = 0;
        _onReset();
        emit BreakerReset(msg.sender);
    }

    /// @dev Hook run at the end of a successful reset. The host uses it to
    ///      re-baseline its observations (for example, accept the new oracle
    ///      price as the reference) so a persistent, guardian-acknowledged
    ///      reprice does not immediately re-trip the breaker. Default no-op.
    function _onReset() internal virtual {}

    // ------------------------------------------------------------ internals

    function _trip(TripReason reason, uint256 observedBps, uint256 thresholdBps) internal {
        tripped = true;
        tripReason = reason;
        trippedAt = uint64(block.timestamp);
        emit BreakerTripped(reason, observedBps, thresholdBps);
    }

    /// @dev |current - ref| as bps of ref. 0 if no reference price yet.
    function _deviationBps(uint256 ref, uint256 current) internal pure returns (uint256) {
        if (ref == 0) return 0;
        uint256 diff = ref > current ? ref - current : current - ref;
        return diff * BPS / ref;
    }

    /// @dev (peak - current) as bps of peak. 0 if at or above the peak.
    function _drawdownBps(uint256 peak, uint256 current) internal pure returns (uint256) {
        if (peak == 0 || current >= peak) return 0;
        return (peak - current) * BPS / peak;
    }
}

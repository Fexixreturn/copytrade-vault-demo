// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {CopyTradeFactory} from "../src/CopyTradeFactory.sol";
import {FollowerVault} from "../src/FollowerVault.sol";
import {MasterSignal} from "../src/MasterSignal.sol";
import {MockOracle, MockExecutor} from "../src/mocks/Mocks.sol";

/// @notice Drives a single vault through random sequences of copies, oracle
///         moves, equity reports, manual trips and timelocked resets. It owns
///         and guards the vault so it can exercise every path. The ghost
///         `copiesWhileTripped` increments only if a copy ever succeeds while
///         the breaker was already tripped, which must never happen.
contract Handler is Test {
    FollowerVault public v;
    MockOracle oracle;
    uint256 masterPk;
    address master;
    uint256 basePrice;

    uint256 nonce;
    uint256 public copiesWhileTripped;
    uint256 public copiesDuringBreach;

    constructor(
        CopyTradeFactory factory,
        MockOracle oracle_,
        address executor,
        address master_,
        uint256 masterPk_,
        uint256 basePrice_,
        uint256 devBps,
        uint256 ddBps
    ) {
        oracle = oracle_;
        master = master_;
        masterPk = masterPk_;
        basePrice = basePrice_;
        // Handler is both owner and guardian of its vault.
        v = FollowerVault(
            factory.createVault(master_, address(this), address(oracle_), executor, devBps, ddBps)
        );
    }

    function _sign(MasterSignal.TradeSignal memory s) internal view returns (bytes memory) {
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", v.domainSeparator(), MasterSignal.hashStruct(s)));
        (uint8 vv, bytes32 r, bytes32 sc) = vm.sign(masterPk, digest);
        return abi.encodePacked(r, sc, vv);
    }

    /// @dev Current oracle deviation vs the vault's reference price, in bps.
    function _obsDeviationBps() internal view returns (uint256) {
        uint256 ref = v.referencePrice();
        if (ref == 0) return 0;
        uint256 cur = oracle.price();
        uint256 diff = ref > cur ? ref - cur : cur - ref;
        return diff * 10_000 / ref;
    }

    /// @dev Current equity drawdown vs the high-water mark, in bps.
    function _obsDrawdownBps() internal view returns (uint256) {
        uint256 peak = v.highWaterMark();
        uint256 eq = v.equity();
        if (peak == 0 || eq >= peak) return 0;
        return (peak - eq) * 10_000 / peak;
    }

    function doCopy() external {
        nonce++;
        MasterSignal.TradeSignal memory s = MasterSignal.TradeSignal({
            master: master,
            market: 1,
            isLong: true,
            size: 1e6,
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
        bool wasTripped = v.tripped();
        // Observations captured just before the call. No state changes between
        // here and copyTrade, so these are the values at execution time.
        bool devBreach = _obsDeviationBps() > v.maxOracleDeviationBps();
        bool ddBreach = _obsDrawdownBps() > v.maxDrawdownBps();
        try v.copyTrade(s, _sign(s)) {
            // A copy must never succeed while the breaker is latched...
            if (wasTripped) copiesWhileTripped++;
            // ...nor while a live deviation or drawdown breach is observable.
            if (devBreach || ddBreach) copiesDuringBreach++;
        } catch {}
    }

    /// @dev Permissionless keeper poke that latches the breaker on a live
    ///      oracle-deviation or drawdown breach. Exercises the auto-trip paths
    ///      that a reverting copyTrade rolls back and would otherwise never fuzz.
    function pokeBreaker() external {
        try v.checkBreaker() {} catch {}
    }

    function moveOracle(uint256 pct) external {
        pct = bound(pct, 80, 120);
        oracle.setPrice(basePrice * pct / 100);
    }

    function reportEquity(uint256 e) external {
        e = bound(e, 0, 2000e6);
        try v.reportEquity(e) {} catch {}
    }

    function guardianTrip() external {
        try v.tripBreaker() {} catch {}
    }

    function warpReset(uint256 dt) external {
        dt = bound(dt, 0, 2 hours);
        vm.warp(block.timestamp + dt);
        try v.reset() {} catch {}
    }
}

contract CopyTradeInvariantTest is Test {
    Handler handler;

    uint256 constant PRICE0 = 1000e8;
    uint256 constant MAX_DEV_BPS = 500;
    uint256 constant MAX_DD_BPS = 2000;

    function setUp() public {
        FollowerVault impl = new FollowerVault();
        CopyTradeFactory factory = new CopyTradeFactory(address(impl));
        MockOracle oracle = new MockOracle(PRICE0);
        MockExecutor executor = new MockExecutor();
        (address master, uint256 masterPk) = makeAddrAndKey("master");

        handler = new Handler(
            factory, oracle, address(executor), master, masterPk, PRICE0, MAX_DEV_BPS, MAX_DD_BPS
        );
        targetContract(address(handler));
    }

    /// @notice The contagion guard: no follower position can be opened while the
    ///         breaker is tripped, across any interleaving of actions.
    function invariant_noCopyWhileTripped() public view {
        assertEq(handler.copiesWhileTripped(), 0);
    }

    /// @notice Stronger contagion guard: no copy succeeds while a deviation or
    ///         drawdown breach is live, even if the breaker was not yet latched.
    ///         Removing the internal checkBreaker() in copyTrade breaks this.
    function invariant_noCopyDuringBreach() public view {
        assertEq(handler.copiesDuringBreach(), 0);
    }
}

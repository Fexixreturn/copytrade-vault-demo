// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {CopyTradeFactory} from "../src/CopyTradeFactory.sol";
import {FollowerVault} from "../src/FollowerVault.sol";
import {CircuitBreaker} from "../src/CircuitBreaker.sol";
import {MasterSignal} from "../src/MasterSignal.sol";
import {MockOracle, MockExecutor} from "../src/mocks/Mocks.sol";

contract CopyTradeTest is Test {
    CopyTradeFactory factory;
    FollowerVault impl;
    MockOracle oracle;
    MockExecutor executor;

    address follower = makeAddr("follower");
    address guardian = makeAddr("guardian");
    address master;
    uint256 masterPk;

    uint256 constant PRICE0 = 1000e8;
    uint256 constant MAX_DEV_BPS = 500; // 5%
    uint256 constant MAX_DD_BPS = 2000; // 20%

    function setUp() public {
        (master, masterPk) = makeAddrAndKey("master");
        impl = new FollowerVault();
        factory = new CopyTradeFactory(address(impl));
        oracle = new MockOracle(PRICE0);
        executor = new MockExecutor();
    }

    function _newVault() internal returns (FollowerVault v) {
        vm.prank(follower);
        v = FollowerVault(
            factory.createVault(master, guardian, address(oracle), address(executor), MAX_DEV_BPS, MAX_DD_BPS)
        );
    }

    function _signal(uint256 nonce) internal view returns (MasterSignal.TradeSignal memory s) {
        s = MasterSignal.TradeSignal({
            master: master,
            market: 1,
            isLong: true,
            size: 5000e6,
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
    }

    function _sign(FollowerVault v, MasterSignal.TradeSignal memory s, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", v.domainSeparator(), MasterSignal.hashStruct(s)));
        (uint8 vv, bytes32 r, bytes32 sc) = vm.sign(pk, digest);
        return abi.encodePacked(r, sc, vv);
    }

    // ---------------------------------------------------------------- clones

    function test_FactoryClonesDistinctVaults() public {
        FollowerVault a = _newVault();
        FollowerVault b = _newVault();
        assertTrue(address(a) != address(b));
        assertEq(factory.vaultCount(), 2);
        assertEq(a.owner(), follower);
        assertEq(a.master(), master);
        // EIP-1167 clone runtime is 45 bytes, far smaller than the impl.
        assertLt(address(a).code.length, address(impl).code.length);
    }

    function test_CloneCannotBeReinitialized() public {
        FollowerVault v = _newVault();
        vm.expectRevert(FollowerVault.AlreadyInitialized.selector);
        v.initialize(follower, master, guardian, address(oracle), address(executor), MAX_DEV_BPS, MAX_DD_BPS);
    }

    // ------------------------------------------------------------ signatures

    function test_ValidSignalOpensPosition() public {
        FollowerVault v = _newVault();
        MasterSignal.TradeSignal memory s = _signal(1);
        uint256 id = v.copyTrade(s, _sign(v, s, masterPk));
        assertEq(id, 1);
        assertEq(v.openPositions(), 1);
    }

    function test_WrongSignerRejected() public {
        FollowerVault v = _newVault();
        (, uint256 impostorPk) = makeAddrAndKey("impostor");
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, impostorPk);
        vm.expectRevert(FollowerVault.BadSigner.selector);
        v.copyTrade(s, sig);
    }

    function test_TamperedFieldRejected() public {
        FollowerVault v = _newVault();
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        s.size = s.size * 2; // tamper after signing
        vm.expectRevert(FollowerVault.BadSigner.selector);
        v.copyTrade(s, sig);
    }

    function test_ExpiredSignalRejected() public {
        FollowerVault v = _newVault();
        MasterSignal.TradeSignal memory s = _signal(1);
        s.deadline = block.timestamp - 1;
        bytes memory sig = _sign(v, s, masterPk);
        vm.expectRevert(FollowerVault.Expired.selector);
        v.copyTrade(s, sig);
    }

    function test_ReplayedNonceRejected() public {
        FollowerVault v = _newVault();
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        v.copyTrade(s, sig);
        vm.expectRevert(FollowerVault.NonceUsed.selector);
        v.copyTrade(s, sig);
    }

    // -------------------------------------------------------- circuit breaker

    function test_OracleDeviationTripsAndBlocks() public {
        FollowerVault v = _newVault();
        oracle.setPrice(PRICE0 * 110 / 100); // +10%, over the 5% budget

        // A permissionless keeper poke latches the breaker (persists because
        // this call does not revert). copyTrade's own internal check is a
        // defensive belt: it reverts the trade in the same block a gap appears.
        v.checkBreaker();
        assertTrue(v.tripped());
        assertEq(uint256(v.tripReason()), uint256(CircuitBreaker.TripReason.OracleDeviation));

        // With the breaker latched, further copies are blocked up front.
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        vm.expectRevert(CircuitBreaker.BreakerActive.selector);
        v.copyTrade(s, sig);
    }

    function test_DrawdownTripsAndBlocks() public {
        FollowerVault v = _newVault();
        vm.startPrank(follower);
        v.reportEquity(1000e6); // sets high-water mark
        v.reportEquity(700e6); // -30%, over the 20% budget
        vm.stopPrank();
        assertTrue(v.tripped());
        assertEq(uint256(v.tripReason()), uint256(CircuitBreaker.TripReason.Drawdown));

        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        vm.expectRevert(CircuitBreaker.BreakerActive.selector);
        v.copyTrade(s, sig);
    }

    function test_GuardianManualTripBlocks() public {
        FollowerVault v = _newVault();
        vm.prank(guardian);
        v.tripBreaker();
        assertTrue(v.tripped());
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        vm.expectRevert(CircuitBreaker.BreakerActive.selector);
        v.copyTrade(s, sig);
    }

    function test_NonGuardianCannotTrip() public {
        FollowerVault v = _newVault();
        vm.expectRevert(CircuitBreaker.NotGuardian.selector);
        v.tripBreaker();
    }

    function test_ResetIsTimelockedThenRestoresCopying() public {
        FollowerVault v = _newVault();
        vm.prank(guardian);
        v.tripBreaker();

        // too early
        vm.prank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(CircuitBreaker.CooldownNotElapsed.selector, block.timestamp + 1 hours)
        );
        v.reset();

        // after cooldown
        vm.warp(block.timestamp + 1 hours);
        vm.prank(guardian);
        v.reset();
        assertFalse(v.tripped());

        // copying works again
        MasterSignal.TradeSignal memory s = _signal(1);
        uint256 id = v.copyTrade(s, _sign(v, s, masterPk));
        assertEq(id, 1);
        assertEq(v.openPositions(), 1);
    }

    function test_ResetRebaselinesAfterPersistentDeviation() public {
        FollowerVault v = _newVault();
        uint256 newLevel = PRICE0 * 110 / 100; // +10%, and it stays there
        oracle.setPrice(newLevel);

        // keeper latches the deviation trip
        v.checkBreaker();
        assertTrue(v.tripped());

        // guardian resets after cooldown; reset re-baselines the reference price
        vm.warp(block.timestamp + 1 hours);
        vm.prank(guardian);
        v.reset();
        assertFalse(v.tripped());
        assertEq(v.referencePrice(), newLevel);

        // copying resumes at the new level and does NOT immediately re-trip
        MasterSignal.TradeSignal memory s = _signal(1);
        bytes memory sig = _sign(v, s, masterPk);
        uint256 id = v.copyTrade(s, sig);
        assertEq(id, 1);
        assertFalse(v.tripped());
    }

    function test_NonGuardianCannotReset() public {
        FollowerVault v = _newVault();
        vm.prank(guardian);
        v.tripBreaker();
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert(CircuitBreaker.NotGuardian.selector);
        v.reset();
    }
}

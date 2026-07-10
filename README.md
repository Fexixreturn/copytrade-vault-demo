# copytrade-vault-demo

On-chain copy-trade vault with a hard safety rail. Follower vaults clone a
master trader's EIP-712 signed signals, but only while a **CircuitBreaker** is
armed. If the oracle gaps or a vault's equity bleeds past its drawdown budget,
the breaker trips and copying stops. That is the liquidation-contagion guard:
one master going bad cannot drag its followers into a cascade.

Proof-of-concept, built with Foundry. Honest limits are listed at the bottom.

## Why this shape

A copy-trade protocol has to answer one hard question: when the thing you are
cloning blows up, what stops every follower blowing up with it? This repo makes
that answer a first-class, tested contract rather than an afterthought.

- **EIP-1167 minimal-proxy follower vaults**, one cheap clone per follower.
- **EIP-712 signed master signals**, verified on-chain, with replay and deadline
  guards.
- **CircuitBreaker** with three trip conditions and a timelocked reset.
- A **Foundry invariant** proving no follower can open a position while tripped.

## Architecture

```
                 signs TradeSignal (EIP-712)
   master  ------------------------------------.
                                               v
  CopyTradeFactory --clone (EIP-1167)--> FollowerVault
                                               |  copyTrade(signal, sig)
                                               |    1. verify signer == master
                                               |    2. deadline + nonce guards
                                               |    3. CircuitBreaker check
                                               v
                                          IExecutor (mock fill)

  CircuitBreaker trips on:  oracle deviation > budget
                            equity drawdown > budget
                            guardian manual trip
  reset(): guardian only, and only after RESET_COOLDOWN (timelock)
```

## The CircuitBreaker (the centerpiece)

`src/CircuitBreaker.sol` is an abstract module the vault inherits. Three ways to
trip:

1. **Oracle deviation** - current oracle price moved more than
   `maxOracleDeviationBps` from the last accepted reference price. Catches gaps,
   depegs, stale or manipulated feeds.
2. **Drawdown** - reported equity fell more than `maxDrawdownBps` below its
   high-water mark. Caps how much of a losing streak followers copy.
3. **Manual** - the guardian trips by hand for incident response.

`checkBreaker()` is permissionless: any keeper (or the vault itself before a
trade) can poke it, because the observations come from trusted sources through
hooks, not from the caller. Once tripped, `whenNotTripped` blocks every guarded
action, and `reset()` is timelocked: even the guardian cannot clear the breaker
before `trippedAt + RESET_COOLDOWN`, so followers always get a minimum quiet
period after an incident.

## Run it

```
forge test        # unit suite + invariant
forge test -vvv   # with traces
```

## Test output (real)

```
Ran 14 tests for test/CopyTrade.t.sol:CopyTradeTest
[PASS] test_CloneCannotBeReinitialized()
[PASS] test_DrawdownTripsAndBlocks()
[PASS] test_ExpiredSignalRejected()
[PASS] test_FactoryClonesDistinctVaults()
[PASS] test_GuardianManualTripBlocks()
[PASS] test_NonGuardianCannotReset()
[PASS] test_NonGuardianCannotTrip()
[PASS] test_OracleDeviationTripsAndBlocks()
[PASS] test_ReplayedNonceRejected()
[PASS] test_ResetIsTimelockedThenRestoresCopying()
[PASS] test_ResetRebaselinesAfterPersistentDeviation()
[PASS] test_TamperedFieldRejected()
[PASS] test_ValidSignalOpensPosition()
[PASS] test_WrongSignerRejected()
Suite result: ok. 14 passed; 0 failed; 0 skipped

Ran 2 tests for test/CopyTradeInvariant.t.sol:CopyTradeInvariantTest
[PASS] invariant_noCopyDuringBreach() (runs: 128, calls: 8192, reverts: 0)
[PASS] invariant_noCopyWhileTripped() (runs: 128, calls: 8192, reverts: 0)
Suite result: ok. 2 passed; 0 failed; 0 skipped

Ran 2 test suites: 16 tests passed, 0 failed, 0 skipped (16 total tests)
```

Both invariants run a handler that randomly interleaves copies, oracle moves,
equity reports, manual trips, permissionless breaker pokes, and timelocked
resets across 8192 calls each:

- `invariant_noCopyWhileTripped`: no copy ever succeeds while the breaker is
  already latched.
- `invariant_noCopyDuringBreach`: the stronger one. No copy succeeds while a
  deviation or drawdown breach is live, even before the breaker latches. The
  ghost reads the observed deviation and drawdown just before each attempted
  copy. Deleting the internal `checkBreaker()` in `copyTrade` makes this
  invariant fail, so it genuinely pins the guard rather than restating the
  modifier.

## Layout

```
src/
  CircuitBreaker.sol     trip conditions + timelocked reset (the centerpiece)
  FollowerVault.sol      per-follower vault, EIP-712 verify + breaker checks
  CopyTradeFactory.sol   EIP-1167 clone deployer
  MasterSignal.sol       EIP-712 typed-data for a trade signal
  interfaces.sol         IOracle, IExecutor
  mocks/Mocks.sol        settable oracle + recording executor (test doubles)
test/
  CopyTrade.t.sol            unit suite (clones, signatures, breaker)
  CopyTradeInvariant.t.sol   handler + contagion-guard invariant
```

## Honest limits

This is a POC that isolates the settlement-safety design, not a production
protocol. It went through a security review pass; the mediums found (a reset
that failed to re-baseline the reference price and would deadlock the vault, a
CEI ordering issue in `copyTrade`, and an invariant that was weaker than its
claim) are fixed and covered by tests. The remaining items below are deliberate
scope limits, not oversights:

- The oracle and executor are mocks. There is no real perps venue, no bridge,
  and positions are simulated (the executor just records a fill id).
- Equity is reported by the vault owner as a stand-in for full on-chain P&L
  accounting, so the drawdown breaker can be exercised deterministically. This
  means the drawdown leg is cooperative: an owner who never reports equity only
  removes their own protection. The oracle-deviation and manual legs cannot be
  starved that way.
- The EIP-712 domain separator is cached at init. A chain hard-fork would make
  it replayable across the fork; production would rebuild it on a chainid change
  (OZ `EIP712` pattern).
- Nonces are unordered (any unused nonce is valid) and there is no cancel, so a
  relayer holding several live signals could order or cherry-pick them within
  their deadline window. A sequential nonce or a cancel path closes this.
- The implementation behind the factory can be `initialize()`d directly. Clones
  have isolated storage so this touches no vault state and there is no
  `selfdestruct`; production would add `_disableInitializers()`.
- No cross-chain relayer, no MEV commit-reveal entry pool, no upgradeability.
  Those are the obvious next layers on top of this core.
- The deviation breaker re-baselines the reference price on every successful
  copy, so it catches a single-trade gap past the budget, not a slow bleed: a
  master trading frequently while price drifts a few bps under the budget each
  trade never trips the deviation leg. Cumulative-drift protection (an epoch
  reference re-based only on guardian reset, or a time-windowed cumulative cap)
  is the named next layer; the cooperative drawdown leg covers cumulative loss
  in the meantime.
- The oracle is trusted. `copyTrade` reads it twice in one call (once to check
  the breaker, once to re-baseline the reference price); a feed that could
  return different values within a single transaction could split those reads.
  A single cached read closes this, unnecessary under the trusted-oracle
  assumption of this POC.

Author: Fenix Return (github.com/Fexixreturn).

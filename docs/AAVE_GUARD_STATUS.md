# Aave Guard: build status (branch `aave-guard`)

Started 2026-12-04. Baseline on main: `forge test` = 101 passed, 1 skipped.

## Done
- contracts: escrow `postGuardToken` + `arm` + settle gate; reactive `ProofCondition2` mirror with topic2-pinned subscription (commit e1a2543)
- unit tests test/AaveGuard.t.sol: 15 pass; mutation controls (arm gate off, topic2 pin off, self-repay filter off) each make tests fail
- fork test test/AaveGuardFork.t.sol: 2 pass on Base mainnet fork block 65749742 (evidence/aave-guard-fork-test.txt)
- full suite: 116 passed, 1 skipped (offline; the fork suite skips itself)

## Next
- script/aave_guard_run.sh (dry-run default) + anvil-fork rehearsal; docs/AAVE_GUARD.md

## Open risks
- runway test now expects 7 live subscriptions (one new escrow mirror): an intended change to an existing assertion

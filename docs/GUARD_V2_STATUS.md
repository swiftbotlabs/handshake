# Guard v2: build status (branch `guard-v2`, from `main` ba3b970)

Started 2026-12-04T00:03Z. Local only: nothing broadcast, no keys or secrets read, no push.

## Progress
- [x] 1 README counts from real data (and script/mutants.sh repaired: it had stopped applying 2 patches since the guard commits)
- [x] 2 script/rescuer.sh + script/rescuer_rehearse.sh (REHEARSAL OK) -> evidence/rescuer-rehearsal.md
- [x] 3 20 Nov 2026 drop replay: test/AaveGuardReplay.t.sol -> evidence/eth-drop-replay.md (+ raw .txt)
- [x] 4 self-executing mode (guard v2): setAutoRepay/autoRepay + AnswerUpdated trigger; test/AaveGuardAuto.t.sol (10);
      replay position F on the real feed logs; docs/AAVE_GUARD.md "Self-executing mode". NOT deployed.

## Final verification (01:00Z, final code)
- `forge test`: 126 passed, 0 failed, 3 skipped (129). Skipped = dry-run replay + the two Base-fork suites (off a fork).
- `forge test --match-contract AaveGuardReplayTest --fork-url https://base-rpc.publicnode.com`: 1 passed.
- `forge test --match-contract AaveGuardForkTest --fork-url https://mainnet.base.org --fork-block-number 65749742`: 2 passed.
- `script/mutants.sh`: 30 of 30 killed. `script/coverage.sh`: 556/556 lines, 161/168 branches, 72/72 functions.
- `script/aave_guard_rehearse.sh`: REHEARSAL OK on the v2 code (its evidence file kept at the v1 run that matches mainnet).
- `script/rescuer_rehearse.sh`: RESCUER REHEARSAL OK (profit gate, healthy, watchdog controls).
- Live read-only dry run: `script/rescuer.sh --once` against the mainnet escrow: guard #2 HF 1.3977 vs line 1.25, healthy.

## Open risks
- Guard v2 is not deployed; the live pair is v1. Reactive mainnet delivery of Base `AnswerUpdated` logs is not proven live.
- A v2 watcher needs an event cap of ~60/h for the feed (live v1 watcher: 3/h), which raises its worst-case REACT budget.
- Aave's source lags the Chainlink event ~30 s on Base: the first auto request at a crossing is refused; the repay comes
  at the next update under the trigger (178 s after the crossing on 20 Nov). A rescuer can be faster.
- Rescuer economics: ~430k gas per rescue; tips must be sized well above gas (demo 0.02 USDC tip nets <$0.01).
- The replay mixes persistent Aave state across rollFork (documented in the evidence).


Baseline `forge test` on main: 116 passed, 0 failed, 2 skipped.

## Log
- 00:16Z item 2 done: `script/rescuer.sh` + `script/rescuer_rehearse.sh` (REHEARSAL OK), evidence/rescuer-rehearsal.md, commit 0e3496f.
  Found: at anvil's default 1 gwei gas a 2% tip on 1 USDC is unprofitable (-$0.75); at Base's live ~0.015 gwei profit is +$0.009.
- Item 3 window chosen from a scan of the Aave oracle WETH price on Base (2h samples 4 Jun-4 Dec 2026, then 30 s samples):
  20 Nov 2026, block 59972950 (14:29:25Z, $1,756.86) -> block 60059650 (19:18:25Z, $1,580.99): -10.01% in 4 h 49 min.
  Base blocks are 0.2 s in this range (2 s before ~block 53.56M).
- 00:20Z item 3 done: test/AaveGuardReplay.t.sol (1 passed on a publicnode Base archive fork, 108 s cached / 431 s cold),
  evidence/eth-drop-replay.md + .txt, commit 44396fe. A 1.40 position bottoms at HF 1.2598: never crosses 1.25 (said plainly).
- 00:30Z item 1 in progress: README counts (116 passed / 3 skipped, commits per day incl. 4 Dec, coverage 439/439 lines
  131/134 branches 62/62 functions), EVIDENCE.md coverage block refreshed.
  Found: script/mutants.sh was BROKEN on main since the aave-guard commits (2 patches no longer applied: "watcher forwards a
  front-runner's proof", "paused subscription unsubscribed again on close"), so "the suite kills all 21" was unverified.
  Fixed both patterns, added 4 guard mutants (arm HF gate, unarmed payout, owner's own repay, topic2 pin): 25 total.
- Item 4 being built in a scratch worktree (~/agent/tmp/guardv2/wt, branch guard-v2-auto, not for pushing): setAutoRepay /
  autoRepay callback in the escrow, AnswerUpdated price trigger in the reactive; 8 unit tests pass there.
- 00:45Z items 1-3 committed (2475b32): 116 passed / 3 skipped offline; 25 of 25 mutants killed; coverage 439/439 lines.
- Item 4 implemented in the main tree (from the scratch worktree): `setAutoRepay` + `autoRepay` callback in the escrow
  (HF-gated, never reverts, unused/partial/refused amounts back to the owner, returned on close), `AutoRepaySet`/`AutoRepaid`
  mirrors + Chainlink `AnswerUpdated` trigger in the reactive (own 1-min hold, metered like proofs, resumable, 700k callback
  gas). 8 unit tests, 5 more mutants (30 total), replay position F fed with the aggregator's real logs.
  Found on the replay: Aave's WETH source shows each Chainlink answer 152-155 blocks (~30 s) after `AnswerUpdated`, so the
  request for the crossing update was refused "healthy"; the 5-min guard hold would have delayed the retry, so auto-repays
  use a 1-min hold. F repaid at block 60000586, 178 s after Aave's price crossed (59999692). With the live watcher's 3/h
  event cap the feed subscription would be paused during a crash: a v2 watcher needs ~60/h (replay sets 60).
  Also: a rescuer watching at 59999692 would have beaten the auto-repay (seen in a run with the fallback rescuer on).

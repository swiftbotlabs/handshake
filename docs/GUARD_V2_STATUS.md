# Guard v2: build status (branch `guard-v2`, from `main` ba3b970)

Started 2026-12-04T00:03Z. Local only: nothing broadcast, no keys or secrets read, no push.

## Progress
- [ ] 1 README counts from real data
- [ ] 2 script/rescuer.sh + fork rehearsal (evidence/rescuer-rehearsal.md)
- [ ] 3 historical ETH drop replay (test/AaveGuardReplay.t.sol, evidence/eth-drop-replay.md)
- [ ] 4 stretch: self-executing mode (or design note)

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

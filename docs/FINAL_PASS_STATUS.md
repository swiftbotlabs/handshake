# Final pass status (branch final-pass)

Started 2026-12-04 ~01:45Z, done ~02:15Z. Nothing pushed, nothing deployed, no service started, no transaction sent.

## Done
1. **Guard view** `web/guard/index.html` + `web/guard/guard.js` (served at /handshake/guard/; tab added to `web/index.html`).
   Live and client-side. Base calls go to mainnet.base.org and fall back to base-rpc.publicnode.com. Logs come from publicnode,
   because mainnet.base.org refuses eth_getLogs with -32011. Reactive reads go to mainnet-rpc.rnk.dev. It shows owner HF, collateral,
   debt, the line, an ETH-drop estimate, every guard (status, line, amount or paid amount, deadline, armedAt, winner), the
   watcher's REACT balance + fundedUntil() + runway, the latest GuardArmed/BountyPaid/BountyRefunded/CallbackSkipped with
   basescan links (and reactscan for the watcher), and the rescuer log snapshot ("Log snapshot as of <time>: a static copy ... not live").
   It auto-refreshes every 30 s. There is no wallet and no third-party JS, plus a strict CSP meta and a noscript block with all addresses.
   Screenshots: docs/img/guard-view-desktop.png, docs/img/guard-view-mobile.png (390 px).
2. **Rescuer service**: `script/rescuer_service.sh`, `ops/systemd/handshake-rescuer.service`, `script/rescuer_log_export.py`.
   `script/rescuer.sh` gained an optional RESCUER_LOG (one line per guard per check plus start/exit lines, rotated to .1 past 2 MB).
3. **Short text**: /home/agent/agent/products/reactive-omni/SUBMISSION-short-draft.md (467 words raw, 441 without URLs).

## Tests (all run 2026-12-04)
- Live dry run `RESCUER_LOG=... script/rescuer.sh --once`: guard #2 HF 1.3878 line 1.2500 healthy, rc 0. One pass takes 13 s
  (interval 60 s).
- Fault proxy (tmp/final-pass/test_service.sh): one failed read is logged as `read-error rc=1`, then the loop continues (`healthy`).
  Persistent failure produces `watchdog-exit rc=3`, and the wrapper logs `exit rc=3` (systemd restarts it).
- Key-file guards (fake files only, the real secrets file was never opened). Missing, mode 644, symlink and bad format each
  exit 2. A good fake key on a local anvil fork starts in send mode, and the key appears 0 times in stdout and the log.
- Circuit breaker: 3 send failures in 24 h switch it to dry-run, and the missing key does not matter. Positive control: with
  only old failures it is back in send mode, and the missing key exits 2.
- `script/rescuer_rehearse.sh` (anvil forks) with RESCUER_LOG: **RESCUER REHEARSAL OK**. Structured log: profit gate on gives
  `guard=2 action=unprofitable`, gate off (MIN_PROFIT_USD=-1) gives `guard=2 action=would-act profit_usd=-0.004389` (positive
  control), and send gives `guard=1 action=rescued tx=0xffb6...`. evidence/rescuer-rehearsal.md was restored to the committed
  copy (a re-run rewrites it with new fork hashes).
- Exporter: 2 malformed lines dropped and counted. Refuses output outside web/ or the site dir, a symlinked input, and an
  empty log (exit 1).
- Guard view in headless Chrome (own instance, own profile, no shared tabs): live values filled. With mainnet.base.org blocked
  it falls back to publicnode. With the Reactive RPC blocked, only the watcher card shows an error. With every Base RPC blocked,
  Base errors show and the watcher still loads.

## Deploy (for the main agent: NOT run)
The exporter writes the JSON straight into the site copy. web/guard/rescuer-log.json is gitignored test data and was deleted.
```
cd /data/reactive-omni/handshake && git checkout final-pass \
 && mkdir -p /home/agent/rehost-build/site/handshake/guard \
 && cp web/index.html /home/agent/rehost-build/site/handshake/index.html \
 && cp web/guard/index.html web/guard/guard.js /home/agent/rehost-build/site/handshake/guard/ \
 && python3 -I script/rescuer_log_export.py --out /home/agent/rehost-build/site/handshake/guard/rescuer-log.json \
 && bash /home/agent/agent/tools/apps_deploy.sh
```
(The exporter exits 1 when the log is empty, so start the service and let it run a few checks first.)
Live check: https://apps.swiftbotlab.workers.dev/handshake/guard/ shows a big HF number (about 1.39 now), "Live · updated
HH:MM:SS UTC", guard #2 `open` at line 1.25, REACT about 19.7 with fundedUntil about 2026-12-09, BountyPaid #1 with tx 0x2e90…f14f,
and "Log snapshot as of <deploy time>", Mode: send, rescuer wallet 0x6d2b…6a1b. Also check
https://apps.swiftbotlab.workers.dev/handshake/guard/rescuer-log.json (200, JSON) and that /handshake/ has the two tabs.

## Service (for the main agent: NOT run)
```
mkdir -p ~/.config/systemd/user \
 && cp /data/reactive-omni/handshake/ops/systemd/handshake-rescuer.service ~/.config/systemd/user/ \
 && systemctl --user daemon-reload \
 && systemctl --user enable --now handshake-rescuer.service
systemctl --user status handshake-rescuer --no-pager; tail -5 /data/reactive-omni/rescuer-log/rescuer.log
```
Expect `action=start rc=0 mode=send rescuer=0x6d2b...` and then `guard=2 hf=1.3x line=1.2500 action=healthy rc=0` about every
75 s. Linger is already on for user agent. It runs with MIN_PROFIT_USD=0.001: guard #2 pays 0.612 for a 0.6 USDC repay, so
there is about $0.012 margin before gas. Rescuer wallet 0x6d2b...6A1b read 2026-12-04 02:15Z: 1.02 USDC and 0.000152 ETH on Base, enough for one guard #2 rescue (0.6 USDC plus about 430k gas).
Clear /data/reactive-omni/rescuer-log/.send-failures to close the circuit breaker.

## Cut from the long text (where it lives in the repo)
- Why a bounty, not a bot; comparison with Reactive's Oct 2025 Aave demo: README.md, docs/AAVE_GUARD.md "Why a bounty and not a bot"
- Rescuer details and fork rehearsal: script/rescuer.sh header, evidence/rescuer-rehearsal.md
- Guard v2 mechanics (178 s replay, ~30 s feed lag): docs/AAVE_GUARD.md "Self-executing mode", evidence/eth-drop-replay.md
- Full 20 Nov replay numbers (blocks, 35% repay, 9.39 tip, 1.40 position): evidence/eth-drop-replay.md
- Refund-by-cron run, 7.7-day unattended watcher, REACT burn figures: README.md, evidence/EVIDENCE.md, script/runway_check.sh
- On-chain totals, testnet loops, front-run block: evidence/EVIDENCE.md, README.md
- How it works / safety / craft (126 tests, coverage, 30 mutants): README.md, docs/AAVE_GUARD.md
- Other limits (arm window, rescuer race, refund tick, event cap): docs/AAVE_GUARD.md "Limits"

## Open risks
- The short text says the rescuer is running and its log is linked. That is only true after the service is started and the app
  is redeployed with the snapshot.
- rescuer.sh passes the key to cast on argv (cast has no env var for it). Only uid agent exists on this VM, but it is visible in
  /proc/<pid>/cmdline during sends.
- The rescuer-log snapshot is static and goes stale until the next redeploy (the view says so).
- I did not screenshot the no-JS rendering (the headless flag failed). The noscript block holds all 4 addresses (checked in the served HTML).

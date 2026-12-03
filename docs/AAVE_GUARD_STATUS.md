# Aave Guard: build status (branch `aave-guard`)

Built 2026-12-03 23:00 - 2026-12-04 UTC. Nothing was broadcast to any real chain. No keys and no secrets files were read. Local commits only.

## What changed
- `src/HandshakeEscrow.sol`: `postGuardToken(...)` (a PROOF bounty in an ERC-20 whose proof event has topic2 pinned to the
  protected owner, emitted as one `ProofCondition2` event), `arm(id)` (reads `getUserAccountData(owner).healthFactor` from the
  Aave Pool on Base and reverts unless it is below the owner's line), and a gate in `settleProof` that skips `"self repay"` and
  `"not armed"` (no arm in the last `ARM_WINDOW` = 1 h). Existing paths are unchanged.
- `src/HandshakeReactive.sol`: subscribes to `ProofCondition2` from the escrow, mirrors the topic2 pin, subscribes to the
  proof event with topic1 AND topic2 pinned, ignores the owner's own repay (`ProofIgnored`, no callback), and uses a
  5-minute in-flight hold for guards (3 h for everything else, unchanged). Subscribe and unsubscribe now go through one
  helper, `_subscription(id, on)`.
- `test/HandshakeRunway.t.sol`: one existing assertion changed from 6 to 7 live subscriptions, because there is one new
  escrow mirror. This is the only edit to an existing test.
- New: `test/AaveGuard.t.sol` (15 unit tests), `test/AaveGuardFork.t.sol` (2 Base-mainnet fork tests),
  `script/aave_guard_run.sh`, `script/aave_guard_rehearse.sh`, `docs/AAVE_GUARD.md`, `evidence/aave-guard-fork-test.txt`,
  `evidence/aave-guard-rehearsal.md`.
- `deployments-mainnet.json` is untouched. `deployments-aave-guard.json` does not exist yet: the first `--send` that saves
  something creates it, and dry runs never write it.

## What was tested
- `forge test` (offline): **116 passed, 0 failed, 2 skipped** (was 101 passed / 1 skipped; the new skip is the fork suite, which skips itself
  when it is not on a Base fork).
- `forge test --match-contract AaveGuardForkTest --fork-url https://mainnet.base.org --fork-block-number 65749742 -vv`:
  **2 passed** on the real Aave v3 Pool, USDC and WETH on Base:
  - (a) opened a position (0.003 WETH, 2 USDC borrowed, HF 2.04); arm reverted while healthy; borrowed near the limit (HF 1.063)
  - (b) a different address repaid 2.5 USDC on the owner's behalf (HF to 3.05)
  - (c) the real Repay log has topic1 = USDC, topic2 = owner (onBehalfOf), topic3 = rescuer (msg.sender), data = (2500000, false)
  - (d) the reactive side requested one callback, and the callback delivered through Base's callback proxy paid the rescuer
    2.1 USDC
  - negatives: a repay of another address's real position (armed guard) sent no callback; the owner's own repay sent no
    callback; an unarmed repay on a healthy position was refused by the escrow, and the bounty stayed open with funds in the vault.
  - The live WETH reserve config logged at that block: LTV 8100, liquidation threshold 8400, **liquidation bonus 10500 (5%)**.
- Positive controls, where the bad case passes with the guard off and fails with it on:
  - In the tests: a plain `postProofToken` with the same Repay condition but no topic2 pin pays a stranger's repay, and the
    guard ignores it. An ungated guard (`pool = 0`) pays an unarmed repay, and the gated one doesn't.
  - Mutations, each switched off in the source and then restored: the arm gate off made 3 tests fail; the topic2 pin off
    made 3 tests fail; the self-repay filter off made 1 test fail.
- `script/aave_guard_run.sh` dry runs of every step against live Base + Reactive mainnet RPCs, read-only: all exit 0 and
  print every tx with its gas and fee.
- `script/aave_guard_rehearse.sh`: the full `--send` sequence (deploy, open, post, arm, repay, status, unwind) on LOCAL anvil
  forks of Reactive mainnet and Base, using anvil's public test keys. It checks that the script refuses `repay --send` on an
  unarmed guard, the Repay log fields, a forged callback (reverts), an owner-named callback (skipped), the payout (1.02 USDC),
  and that debt is 0 after unwind. Result and gas table: `evidence/aave-guard-rehearsal.md`.

## What is NOT proven
- **Reactive mainnet filtering on topic2.** The subscription passes topic1 AND topic2 to `SYSTEM.subscribe`. That Reactive
  delivers only matching logs, and that the ReactVM runs `react()` for them, is shown only with the mock system contract and
  anvil forks, where the ReactVM never runs. The first live `post` + `repay` is the proof. Check it with `status` (`liveKeys 1`
  after the post, and `BountyPaid` after the repay).
- That any third party will rescue. No rescuer market exists. The demo uses the operator's own second wallet as the rescuer.
- The close factor (how much one liquidation may take) is taken from Aave's documentation, not read on chain.
- Base gas fees in the dry run are estimates at the live gas price. Steps that depend on an earlier one use the gas measured
  on the fork.

## What you run, in order (each step dry-runs first; add `--send` only after reading its output)
Funding needed before you start (read live 2026-12-04):
- Operator on Base: ~0.0034 ETH (~$5.5: $5 collateral + 0.0002 escrow float + fees). It holds 0.00036 ETH, so **top up about
  0.0032 ETH**. 1.1 USDC is already there (enough: the bounty uses 1.02 of the 1.5 borrowed).
- Operator on Reactive mainnet: ~20.4 REACT (it holds 22.7). Lower `RX_FUND` if you want to keep more back.
- Second wallet on Base: ~0.00005 ETH for gas plus 1 USDC to repay with (it gets 1.02 back). Put its key in
  `HS_REPAYER_KEY`, or in `/home/agent/agent/secrets/handshake_repayer.env` as `HS_REPAYER_KEY=...` (I did not create this file).

```
cd /data/reactive-omni/handshake && git checkout aave-guard
./script/aave_guard_run.sh plan                 # reserve risk params, demo HF ~2.80, line 3.0, fee 2%
./script/aave_guard_run.sh deploy               # read it; then:
./script/aave_guard_run.sh deploy --send        # -> saved reactive=0x.., escrow=0x.. to deployments-aave-guard.json; notes in demo_log.md
./script/aave_guard_run.sh open --send          # wrap ~$5 ETH, supply, borrow 1.5 USDC -> "position opened ... HF ~2.8e18"
./script/aave_guard_run.sh post --send          # runway check prints "runway ... until"; -> "guard #1 posted"
./script/aave_guard_run.sh status               # expect: reactive open 1, liveKeys 1; guard status 1, armedAt 0
./script/aave_guard_run.sh arm --send           # second wallet; -> [arm] 0x.. (reverts in the script if HF >= line)
./script/aave_guard_run.sh repay --send         # second wallet repays 1 USDC for you; waits: "guard #1 PAID to <second wallet>, N s after"
./script/aave_guard_run.sh status               # expect: guard status 2, winner = second wallet, BountyPaid tx listed
./script/aave_guard_run.sh unwind --send        # optional: repay the rest, withdraw the WETH
```
Live checks after the run:
- Basescan: the escrow's `BountyPaid` event has `winner` = the second wallet, and its `proofTx` is the repay tx.
- Reactscan: the reactive contract shows a `ProofSeen` for the guard id, followed by `Closed`.
- If `repay` prints "not paid after 180 s": run `status` and look for `CallbackSkipped`. "not armed" means the arm was more
  than 1 h old. No callback at all points at the topic2 subscription (see NOT proven above).

## Open risks
- The guard works only with a fresh deployment. The current mainnet pair cannot express a topic2 pin.
- The 1-hour arm window and the 5-minute guard in-flight hold are constants, not settings.
- A rescuer who repays without a fresh arm, or second in a race, loses the repaid amount to the owner (it pays down the
  owner's debt). This is documented in `docs/AAVE_GUARD.md` under Limits.

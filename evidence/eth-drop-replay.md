# Fork replay of a real ETH drop: 20 Nov 2026 on Base

`test/AaveGuardReplay.t.sol`, run on a Base archive fork, nothing broadcast:

```
forge test --match-contract AaveGuardReplayTest --fork-url https://base-rpc.publicnode.com -vv
```

Result (4 Dec 2026): **1 passed** (raw log: [eth-drop-replay.txt](eth-drop-replay.txt)) (`test_replay_20Nov2026EthDrop`). Without `--fork-url` it skips itself, so `forge test` stays offline.

## The drop

Picked by reading the price Aave itself uses (`AaveOracle.getAssetPrice(WETH)` at `0x2Cc0Fc26eD4563A5ce5e8bdcfe1A2878676Ae156`, the
oracle of the Aave v3 Pool `0xA238Dd80C259a72e81d7e4664a9801593F98d1c5`) at about 4,900 Base blocks from 4 Jun to 4 Dec 2026
(every 2 h, then every 30 s inside the candidate window). The largest fall within a few hours in those six months:

| | Base block | UTC | Aave oracle WETH |
|---|---|---|---|
| peak | 59972950 | 2026-11-20 14:29:25 | $1,756.86 |
| trough | 60059650 | 2026-11-20 19:18:25 | $1,580.99 |

**-10.0% in 4 h 49 min.** (Base produced 0.2 s blocks in this range.) Other windows the scan found: 3 Dec 2026 02:02-12:14Z
-10.6% in ~10 h (blocks 65365000-65548600), 5 Jun 2026 -8.2% in 12 h (blocks 46924000-46945600). The price source behind the
oracle is Chainlink ETH / USD (`0x9dA00D23465282005DB222a441a663eE7B9dfCc8`, aggregator `0xD772F6D9b7A35cb96fDdFE569964ab1C05017BF9`).

## How the replay works

At the peak block the test opens four real positions on the real Aave v3 Pool (1 WETH each, USDC debt sized to a starting
HF) and posts real guards on a fresh escrow. Then it rolls the fork **forward** (`vm.rollFork`) to 35 later blocks: every
3,000 blocks (10 min) plus each oracle update that crossed a line and the block just before it (found by bisecting the oracle
price). The Aave Pool, its WETH/USDC a- and debt tokens, USDC, WETH and our contracts are persistent across the rolls, so the
positions, their accrued interest and the guards carry over; the oracle and its Chainlink feed are not, so each checkpoint
prices the positions at what Aave really used at that block. At each checkpoint the rescuer logic of `script/rescuer.sh`
runs in Solidity: if HF < the guard's line it calls `arm(id)`, repays the guard's minimum on the owner's behalf, the real
Repay log goes through `HandshakeReactive.react()` (mock system contract) and its `settleProof` callback is delivered as
Base's callback proxy. The test asserts the exact blocks below (A 59999692, C 59989037, D 60058672, F 60000586).

| Position | Start HF (block 59972950) | Guard |
|---|---|---|
| A | 1.33 | line 1.25, pays back a repay of 30% of the debt + 2% |
| E | 1.40 | line 1.25, same terms |
| C | 1.10 | line 1.05, pays back a repay of 35% of the debt + 2% |
| D | 1.10 | none (C's twin) |
| F | 1.33 | line 1.25, same bounty as A, **plus a self-executing repay** (guard v2) of 30% of the debt, triggered by the Chainlink feed at $1,651.19 (the price where F's HF = 1.25); no rescuer watches F |

**Plainly: a position at HF 1.40 does not cross 1.25 in this drop.** E bottoms at HF 1.2598 at the trough, and `arm()` still
reverts there (asserted). A 1.40 position would need a fall of 10.7%; this one was 10.0%. So the guarded position the brief
asked for starts at **HF 1.33** instead (A), and E is kept to show the line holding.

## What happened

- **C crosses its line 1.05 at block 59989037** (15:23:03Z, oracle $1,680.37 -> $1,675.21): HF 1.0521 at block 59989036,
  1.0489 at 59989037. arm() succeeds there, the rescuer repays 469.63 USDC of C's debt and the guard pays it 479.02 USDC
  (the repay back + 9.39 USDC tip). C's HF goes to 1.6136 and is still **1.5228 at the trough**.
- **A crosses 1.25 at block 59999692** (15:58:34Z, oracle $1,653.25 -> $1,650.71): HF 1.2515 at 59999691, 1.2496 at 59999692.
  arm() succeeds, the rescuer repays 332.93 USDC and is paid 339.58 USDC. A's HF goes to 1.7852 (1.7097 at the trough).
- **Without the guard, D becomes liquidatable at block 60058672** (19:15:10Z, oracle $1,598.97 -> $1,595.99): HF 1.0011 at
  60058671, 0.9992 at 60058672. A real `liquidationCall` on the fork at that block repays all 1,341.85 USDC of D's debt and
  seizes 0.878471 WETH worth $1,402.03: the liquidator gains $60.37 (4.50%, Aave's 5% bonus less its protocol share), and D
  pays that out of its collateral. C, the same position with a guard, was rescued 3 h 52 min earlier for a 9.39 USDC tip
  and was never near liquidation.
- **F repays itself, with no rescuer (guard v2).** The aggregator's real `AnswerUpdated` logs (58 of them, from the peak until
  F's repay; the watcher then unsubscribes) go through `react()` one by one, each at its own block. The event cap is set
  to 60/h for this watcher; the feed subscription was never paused (asserted).

  | Feed log block (UTC) | Feed price | Aave oracle at that block | F HF there | escrow `autoRepay` |
  |---|---|---|---|---|
  | 59999537 (15:58:03) | $1,650.71 | $1,653.25 | 1.2515 | refused: "healthy" (171,305 gas) |
  | 60000586 (16:01:32) | $1,644.33 | $1,650.71 | 1.2496 | **repaid 332.93 USDC from the escrow; HF -> 1.7852** (359,748 gas) |

  Aave's WETH source shows each new Chainlink answer 152-155 blocks (~30 s) after the aggregator's `AnswerUpdated`
  (measured for the six updates at blocks 59996985-59999537). So the request for the update that crossed the line landed
  while Aave still read the old price and was refused; the next update below the trigger, a minute-plus later, repaid.
  **F was repaid 178 s after Aave's price crossed its line (block 59999692)**, versus 0 s for A, whose rescuer acted at
  that block. F's bounty stays open as the fallback; a rescuer watching F at 59999692 would have been paid first (seen in a
  run with the fallback rescuer switched on). At the trough F is at HF 1.7097.
- The escrow's vault equals its open USDC total at the end (asserted).

## Every checkpoint

HF values as read from `Pool.getUserAccountData` on the fork; "-" = no debt left.

| Base block | UTC (20 Nov 2026) | Aave oracle WETH | HF A (1.33, line 1.25) | HF E (1.40, line 1.25) | HF C (1.10, line 1.05) | HF D (1.10, no guard) | HF F (1.33, line 1.25, self-executing) | event |
|---|---|---|---|---|---|---|---|---|
| 59975950 | 14:39:25 | $1,744.00 | 1.3203 | 1.3897 | 1.0919 | 1.0919 | 1.3203 |  |
| 59978950 | 14:49:25 | $1,736.16 | 1.3143 | 1.3835 | 1.0870 | 1.0870 | 1.3143 |  |
| 59981950 | 14:59:25 | $1,739.27 | 1.3167 | 1.3860 | 1.0890 | 1.0890 | 1.3167 |  |
| 59984950 | 15:09:25 | $1,726.28 | 1.3068 | 1.3756 | 1.0808 | 1.0808 | 1.3068 |  |
| 59987950 | 15:19:25 | $1,689.20 | 1.2788 | 1.3461 | 1.0576 | 1.0576 | 1.2788 |  |
| 59989036 | 15:23:02 | $1,680.37 | 1.2721 | 1.3390 | 1.0521 | 1.0521 | 1.2721 |  |
| 59989037 | 15:23:03 | $1,675.21 | 1.2682 | 1.3349 | 1.0489 | 1.0489 | 1.2682 | **C under its line: arm (HF 1.0489) + repay 469.63 USDC; guard paid 479.02 USDC; HF after 1.6136** |
| 59990950 | 15:29:25 | $1,674.87 | 1.2679 | 1.3347 | 1.6133 | 1.0487 | 1.2679 |  |
| 59993950 | 15:39:25 | $1,667.16 | 1.2621 | 1.3285 | 1.6059 | 1.0438 | 1.2621 |  |
| 59996950 | 15:49:25 | $1,652.22 | 1.2508 | 1.3166 | 1.5915 | 1.0345 | 1.2508 |  |
| 59999691 | 15:58:33 | $1,653.25 | 1.2515 | 1.3174 | 1.5925 | 1.0351 | 1.2515 |  |
| 59999692 | 15:58:34 | $1,650.71 | 1.2496 | 1.3154 | 1.5900 | 1.0335 | 1.2496 | **A under its line: arm (HF 1.2496) + repay 332.93 USDC; guard paid 339.58 USDC; HF after 1.7852** |
| 59999950 | 15:59:25 | $1,650.71 | 1.7852 | 1.3154 | 1.5900 | 1.0335 | 1.2496 |  |
| 60002950 | 16:09:25 | $1,646.12 | 1.7802 | 1.3117 | 1.5856 | 1.0307 | 1.7802 |  |
| 60005950 | 16:19:25 | $1,643.60 | 1.7775 | 1.3097 | 1.5832 | 1.0291 | 1.7775 |  |
| 60008950 | 16:29:25 | $1,638.19 | 1.7716 | 1.3054 | 1.5780 | 1.0257 | 1.7716 |  |
| 60011950 | 16:39:25 | $1,644.05 | 1.7780 | 1.3101 | 1.5836 | 1.0294 | 1.7780 |  |
| 60014950 | 16:49:25 | $1,640.10 | 1.7737 | 1.3069 | 1.5798 | 1.0269 | 1.7737 |  |
| 60017950 | 16:59:25 | $1,640.17 | 1.7738 | 1.3070 | 1.5799 | 1.0269 | 1.7738 |  |
| 60020950 | 17:09:25 | $1,629.91 | 1.7627 | 1.2988 | 1.5700 | 1.0205 | 1.7627 |  |
| 60023950 | 17:19:25 | $1,627.50 | 1.7601 | 1.2969 | 1.5677 | 1.0190 | 1.7601 |  |
| 60026950 | 17:29:25 | $1,631.41 | 1.7643 | 1.3000 | 1.5714 | 1.0214 | 1.7643 |  |
| 60029950 | 17:39:25 | $1,621.75 | 1.7538 | 1.2923 | 1.5621 | 1.0154 | 1.7538 |  |
| 60032950 | 17:49:25 | $1,622.81 | 1.7550 | 1.2931 | 1.5631 | 1.0160 | 1.7550 |  |
| 60035950 | 17:59:25 | $1,625.82 | 1.7582 | 1.2955 | 1.5660 | 1.0179 | 1.7582 |  |
| 60038950 | 18:09:25 | $1,627.76 | 1.7603 | 1.2971 | 1.5679 | 1.0191 | 1.7603 |  |
| 60041950 | 18:19:25 | $1,635.95 | 1.7692 | 1.3036 | 1.5758 | 1.0243 | 1.7692 |  |
| 60044950 | 18:29:25 | $1,634.39 | 1.7675 | 1.3024 | 1.5743 | 1.0233 | 1.7675 |  |
| 60047950 | 18:39:25 | $1,638.20 | 1.7716 | 1.3054 | 1.5780 | 1.0257 | 1.7716 |  |
| 60050950 | 18:49:25 | $1,610.86 | 1.7420 | 1.2836 | 1.5516 | 1.0086 | 1.7420 |  |
| 60053950 | 18:59:25 | $1,623.12 | 1.7553 | 1.2934 | 1.5634 | 1.0162 | 1.7553 |  |
| 60056950 | 19:09:25 | $1,609.87 | 1.7410 | 1.2828 | 1.5507 | 1.0079 | 1.7410 |  |
| 60058671 | 19:15:09 | $1,598.97 | 1.7292 | 1.2741 | 1.5402 | 1.0011 | 1.7292 |  |
| 60058672 | 19:15:10 | $1,595.99 | 1.7260 | 1.2718 | 1.5373 | 0.9992 | 1.7260 | **D under 1.0 (HF 0.9992): liquidated** |
| 60059650 | 19:18:25 | $1,580.99 | 1.7097 | 1.2598 | 1.5228 | - | 1.7097 |  |

## Not proven here

- Guard v2 (F) is not deployed anywhere; the live mainnet pair runs v1. The 60/h event cap is the replay's setting; the live
  watcher's cap is 3/h, under which this feed subscription would be paused during a crash.
- The rescuer and the Reactive callback are simulated inside the test (the same logic as `script/rescuer.sh`, the real
  `react()` against a mock system contract, the callback delivered as Base's callback proxy). Nothing shows that a real
  third-party rescuer would have been watching on 20 Nov.
- Gas and L1 fees are not charged on the fork. At Base's gas price (~0.015 gwei on 4 Dec) arm + approve + repay cost about
  $0.01, small next to the 9.39 and 6.66 USDC tips here.
- Mixing persistent state across `rollFork`: the persisted Aave contracts keep the storage slots the test touched and read
  any untouched slot from the later block. Our positions' reserves are touched, so their indexes and balances carry over; the
  rest of Aave (other users, other reserves) is read as of each block.

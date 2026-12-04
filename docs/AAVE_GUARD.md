# Aave Guard: a standing rescue offer on your own Aave position

## The user story

I borrow USDC on Aave v3 on Base against some ETH. If ETH falls far enough, my health factor (HF) drops below 1 and a
liquidator repays part of my debt and takes my ETH at a discount. On Base that discount is **5%** of what they repay, and they
can take a large share of the debt in one call. To avoid that today I have to keep watching the price, or run a bot that holds
my key or an allowance over my funds, keep it online, and pay for its server.

With Aave Guard I post one standing offer and stop watching:

> **"I'll pay 1.02 USDC to whoever repays at least 1 USDC of my USDC debt on Aave v3 Base, but only while my health factor is
> below 1.2. If nobody needs to do it by the deadline, I get the money back."**

- **Who benefits:** anyone with a borrow position they don't want to babysit, such as a long-term ETH holder borrowing
  stablecoins, a DAO treasury, or a vault operator.
- **What they no longer have to do:** watch HF, wake up for price alerts, run a keeper, give any bot a key or an allowance, or
  remember to cancel the offer. The payout happens seconds after the rescue, and the refund happens on its own at the deadline.
- **What they pay:** the tip (here 0.02 USDC on a 1 USDC repay, so 2%), and only when a real repay of their debt happened while
  the position was at risk. The repaid principal is handed back to the rescuer from the escrow. The owner's debt falls by the
  same amount, so it isn't a cost.

## Why a bounty and not a bot

| | Keeper bot / automation service | Aave Guard bounty |
|---|---|---|
| Holds my key or an allowance over my wallet | yes (or a delegated allowance) | **no**: the escrow holds only the bounty I put in |
| Must stay online, funded, and maintained by me | yes | no: anyone can do the rescue; Reactive Network watches the chain |
| Pays when | it runs, whether or not it helped | **only when a repay of my debt is proven on chain** while armed |
| Who can help | my bot only | **anyone**: a friend, my own second wallet, a searcher, a liquidation bot that would rather earn a tip early |
| A copied (front-run) rescue | n/a | harmless: whoever lands the repay first gets paid, and my debt goes down either way |
| Cost vs. getting liquidated | infra + gas | tip (2% here) vs. the **5% liquidation bonus** on WETH collateral |

**Where the 5% comes from.** It was read live from the Aave v3 Pool on Base (`0xA238Dd80C259a72e81d7e4664a9801593F98d1c5`) with
`Pool.getConfiguration(WETH)`. Bits 32-47 are the liquidation bonus: **10500 = 105%**, so the liquidator gets 5% on top. The
same read gives LTV 81% and liquidation threshold 84%. Reproduce it with `script/aave_guard_run.sh plan`, which prints it, or see
`evidence/aave-guard-fork-test.txt` (Base block 65749742: `liquidation bonus bps 10500`). Aave also sends 10% of that bonus to
its treasury (bits 152-167 = 1000), but it still comes out of the borrower's collateral. One thing was not checked on chain:
how much of the debt one liquidation may take (the close factor). Aave's documentation gives 50%, and up to 100% for small or
deeply underwater positions in recent versions.

## How it works

```
 Base (8453)                                    Reactive mainnet (1597)
 ┌─────────────────────────────┐                ┌──────────────────────────────────┐
 │ HandshakeEscrow             │  GuardSet,     │ HandshakeReactive                │
 │  postGuardToken(...)  ──────┼─ProofCondition2┼─► subscribes to Aave Pool Repay   │
 │  holds 1.02 USDC            │                │   with topic1 = USDC (reserve)    │
 │                             │                │   and  topic2 = me (onBehalfOf)   │
 │  arm(id): reads my HF from  │                │                                  │
 │  the Aave Pool, must be <1.2│                │                                  │
 │                             │                │                                  │
 │ Aave v3 Pool                │  Repay(USDC,   │ react(): amount >= 1 USDC?        │
 │  repay(USDC, 1, 2, me) ─────┼──me, rescuer,──┼─► rescuer != me?                  │
 │  (sent by the rescuer)      │  1e6, false)   │   callback settleProof(rescuer)   │
 │                             │                │                                  │
 │  settleProof: armed within  │◄───callback────┤                                  │
 │  1 h? not me? -> pay rescuer│                │ Cron1000 tick: past the deadline?│
 │  expireByReactive -> refund │◄───callback────┤   -> refund the owner            │
 └─────────────────────────────┘                └──────────────────────────────────┘
```

1. **Post** (owner, once): `postGuardToken(title, deadline, condition, USDC, amount, owner, pool, maxHF)`. The condition is the
   Aave Pool's `Repay(address indexed reserve, address indexed user, address indexed repayer, uint256 amount, bool useATokens)`
   with the reserve pinned to USDC (so the minimum amount is in USDC units), the winner in topic3 (`repayer`, which is
   `msg.sender` of the repay), and `minValue` = the minimum repay. The escrow pins topic2 (`user` = `onBehalfOf`) to the owner.
   It emits the whole condition in one event, `ProofCondition2`, so the watcher can never subscribe without that pin.
2. **Watch** (Reactive mainnet, nobody acting): the reactive contract subscribes to exactly that topic pair. Reactive Network
   delivers only repays of *this owner's* USDC debt, never the pool's other repays (about 20 an hour on Base, all reserves).
3. **Arm** (anyone, when it matters): `arm(id)` reads `getUserAccountData(owner).healthFactor` from the Aave Pool *on Base* and
   reverts with `HealthyPosition` unless it is below the owner's line. An arm stays valid for 1 hour.
4. **Rescue** (anyone): `Pool.repay(USDC, amount, 2, owner)` from their own wallet. The first armed repay of at least the
   minimum is paid, within seconds of the repay (1-2 s from proof to payout on the existing mainnet runs).
5. **Refund**: if nobody rescues by the deadline, the first Cron1000 tick after it refunds the owner. That took 3.5 min on the
   1 Dec mainnet run. If Reactive is down, anyone can call `expire(id)`, and the money can only go back to the owner.

### Why the health-factor check sits on Base, not in the reactive contract

The reactive contract runs in Reactive's VM and sees only event logs. It cannot call the Aave Pool on Base, so it **cannot check
HF**. Checking only "a repay for me of at least Y" would be honest but not a guard: someone could repay at any time just to
collect the tip. The escrow does live on Base, though, and can read the pool. So the HF condition is checked there, in
`arm()`, and the payout callback pays only if an arm happened in the last hour. The trade-off: a rescuer sends two cheap
transactions (arm, then repay) instead of one. Anyone can arm, so one arm serves every rescuer for an hour. A rescuer who
skips the arm, or whose repay arrives after another rescuer was paid, gets nothing back for their repay. That is the
rescuer's risk to manage, and they can read `guards(id).armedAt` and `bounties(id).status` before sending.

Guards with `pool = 0` and `maxHF = 0` skip the arm gate, which is the plain "Repay onBehalfOf me + minimum" variant. The unit
test `test_control_ungatedGuardPaysUnarmedRepay` shows the difference.

### Safety checks that carry over, plus the guard's own

- **Your own repay never pays your own bounty.** The reactive contract drops it with no callback (`ProofIgnored`), and the
  escrow refuses it a second time (`CallbackSkipped "self repay"`). `repayWithATokens` is always a self-repay in Aave.
- **A repay of someone else's position is ignored**: it has a different topic2, so it never reaches the subscription, and
  the reactive key would not match it anyway.
- **Repays below the minimum are ignored**, so dust repays can't collect the tip.
- **Callbacks go through two checks** (callback proxy + reactive sender), as for every Handshake bounty, and every callback
  that is skipped is a no-op that never reverts.
- **A skipped guard proof holds the bounty for 5 minutes**, not the usual 3 hours. An unarmed or self repay can't park the
  guard for long, and each extra attempt costs its sender a real repay of at least the minimum.
- Guards on the same position share one subscription (reference counted). The event cap (set to 3/hour on this watcher)
  still bounds the REACT bill.

## Self-executing mode (guard v2: in the code and tests, not deployed)

A rescuer is an offer someone has to take up. In guard v2 the owner can also pre-fund the repay itself, so the chain does it:

1. `setAutoRepay(id, amount, feed, triggerPrice)` (the guard's issuer): moves `amount` of the guard's debt asset into the
   vault and emits `AutoRepaySet`. One per guard. Only health-factor-gated guards, and only in the guard's own debt reserve.
2. The reactive contract mirrors it and subscribes to the price feed's `AnswerUpdated(int256 indexed current, ...)` (Chainlink
   ETH / USD on Base: aggregator `0xD772F6D9b7A35cb96fDdFE569964ab1C05017BF9`, the source behind Aave's own WETH price).
3. When a reported price is at or under the trigger, it asks for the `autoRepay(id)` callback (at most once a minute).
4. `autoRepay` on Base reads the health factor from the Aave Pool. **The price is only the trigger: it repays only if HF is
   under the guard's line.** Then the escrow calls `Pool.repay(asset, amount, 2, owner)` itself. What the pool does not take
   (a smaller debt, or a refused repay) goes straight back to the owner; the amount repaid is counted from token balances,
   not from what the pool returns. A refused or partial repay never makes the callback revert.
5. The bounty stays open as the fallback: if the auto-repay did not lift HF above the line (or ran out), a rescuer can still
   arm and repay and be paid. The escrow's own repay names the escrow as repayer; the watcher ignores it and the escrow
   refuses to pay itself. When the guard closes (paid, refunded or cancelled) an unused auto-repay goes back to the owner.

**Shown on the real 20 Nov 2026 drop** (`evidence/eth-drop-replay.md`): position F (HF 1.33, line 1.25, trigger at the price
where HF = 1.25, no rescuer watching) was fed the aggregator's real `AnswerUpdated` logs, each at its own block. The update
that crossed the line (block 59999537, $1,650.71) made the watcher ask; Aave still read $1,653.25 there (HF 1.2515), so the
escrow refused it as "healthy". The next update under the trigger (block 60000586, $1,644.33; Aave by then at $1,650.71, HF
1.2496) repaid 332.93 USDC from the escrow, HF 1.2496 -> 1.7852, 178 s after Aave's price crossed the line. Its bounty was
never needed. The `autoRepay` callback used 359,748 gas on the real pool; v2 requests it with a 700k limit (settle and
expire keep 400k). Unit tests: `test/AaveGuardAuto.t.sol` (10). Mutants: `script/mutants.sh` plants 5 bugs in this path (HF
check off, trigger ignored, the escrow's own repay forwarded, the escrow paying itself, the unused repay kept) and the
suite kills them.

Trade-offs, measured:
- **Every price update is billed.** Reactive filters on exact topic values, not ranges, so the watcher receives every
  `AnswerUpdated` and compares the price itself. During the 20 Nov drop the aggregator emitted 10-24 updates per 30 min
  (~35/h). At the watcher's 0.0231 REACT per delivered log (its `setBurnRate` setting) that is ~0.8 REACT/h while the market moves, about $0.001/h at
  $0.0017. Cheap, but the live watcher's event cap is 3/h: a feed subscription under that cap would be paused most of a
  crash. A watcher that serves auto-repays needs a cap of ~60/h (the replay sets 60), and `fundedUntil()` then budgets every open
  subscription at that rate.
- **The feed runs ~30 s ahead of Aave.** On Base, Aave's WETH source shows each new Chainlink answer 152-155 blocks
  (30-31 s) after the aggregator's `AnswerUpdated` (measured for six updates on 20 Nov, blocks 59996985-59999537). So the
  request for the update that crosses the line lands while Aave still reads the old price, and the escrow refuses it as
  "healthy". That is why the auto-repay hold is 1 minute (not the guards' 5): the next update below the trigger retries,
  and by then Aave has the crossing price. The replay shows this exact sequence. Set the trigger at the line price
  (`price now x line / HF now`), as F does.
- **Capital.** The auto-repay amount sits in the vault until it is used or the guard closes, like the bounty.
- **Not proven live:** no v2 contract is deployed; the mainnet pair in `deployments-aave-guard.json` is the v1 code. That
  Reactive mainnet delivers Base `AnswerUpdated` logs to `react()` is shown only with the mock system contract.

## Costs

The setup is done once and can serve many guards and other bounties. Base gas is from the fork rehearsal
(`evidence/aave-guard-rehearsal.md`) priced at the live Base gas price. Reactive txs are sent at 100 gwei.

| Item | Who | Amount |
|---|---|---|
| Deploy the reactive contract | owner, once | 2.70M gas at 100 gwei = 0.27 REACT (~$0.0005) |
| REACT float sent with it | owner, once | 20 REACT (~$0.034 at $0.0017): about 15 days at the measured idle rate |
| Deploy the escrow + gas float | owner, once | 3.45M gas (~$0.03) + 0.0002 ETH float (~$0.32, it pays the callbacks) |
| Watching, per day | the REACT float | **~1.26 REACT/day** measured on the live watcher 1-3 Dec (cron ticks; this guard's pinned subscription bills only real rescues): **~$0.002/day** |
| Link + burn rate + event cap | owner, once | 239k gas on Reactive = ~0.024 REACT |
| Post a guard | owner | approve 55k + `postGuardToken` 528k gas (~$0.006 together) + 0.00002 ETH posting fee (~$0.03) + the bounty (refunded if unused) |
| Arm | rescuer | 183k gas, ~$0.002 (Aave's `getUserAccountData` loops over reserves) |
| Repay | rescuer | approve 55k + repay 158k gas, ~$0.002, plus the repaid USDC, which comes back with the tip |
| Payout callback | the escrow float | `settleProof` 93k gas, ~$0.001 |

Gas figures are measured on the fork rehearsal and priced at Base's live gas price (0.006 gwei, ETH $1,616 from Aave's
oracle, 2026-12-03). Base's L1 data fee is not included because anvil does not charge it. It adds cents at most.

The worst case (every proof subscription at its event cap, all day) is what `fundedUntil()` budgets for, and what the `post`
step's runway check enforces: with the cap at 3/hour it is about 4 REACT/day.

## Limits

- **It's an offer, not a guarantee.** Somebody has to see the risk and act on it. The offer is public on chain (`GuardSet`,
  `ProofCondition2`) and costs a rescuer only gas, but no rescuer market exists yet. **Nothing here proves that third parties
  will respond.** The owner, or anyone they trust, can always be the rescuer from a second wallet, still without a bot that
  holds the owner's key.
  A ready rescuer exists: `script/rescuer.sh` (anyone, their own key; dry run by default) reads every open guard, checks the
  owner's HF against the line and the profit after gas, then arms, repays and waits for `BountyPaid`. Rehearsed end to end
  on a Base fork with an outside wallet: `evidence/rescuer-rehearsal.md`.
- **Size the tip above gas.** A rescue (arm + approve + repay) is ~430k gas. At Base's ~0.015 gwei that is ~$0.01, so the
  demo's 0.02 USDC tip on a 1 USDC repay leaves a rescuer under one cent, and at 1 gwei it loses money (the rescuer script
  then skips it). Real guards repay hundreds of USDC, where a 2% tip is dollars (`evidence/eth-drop-replay.md`: 6.66 and
  9.39 USDC).
- **Capital sits in escrow.** The bounty holds repay-size USDC plus the tip until it is used or refunded. That money is a
  standby repayment: it buys you the option to stay leveraged until the line is crossed, instead of repaying now.
- **One debt asset per guard.** The guard pays for repays in the reserve it pins (USDC here). Debts in other assets need their
  own guards.
- **The arm window is 1 hour.** Between an arm and the payout, HF can recover through the price alone, and the owner then pays
  a tip for a repay that turned out to be unneeded. If Reactive's callback were delayed by more than 1 hour, an armed rescuer
  would not be paid. Mainnet proof-to-payout has been 1-2 s.
- **Race between rescuers.** Two rescuers repaying at the same time both reduce the owner's debt. Only the first is paid.
- **The demo line is 3.0, not 1.2.** The `aave_guard_run.sh` demo opens a ~$5 / 1.5 USDC position (HF ~2.8) and uses
  `MAX_HF=3.0`, so the full loop can be shown without waiting for a market drop. For real protection set `MAX_HF` around
  1.15-1.3 and size the minimum repay so that one rescue lifts HF clearly back above the line.
- **New contracts.** The guard needs code the live mainnet pair lacks (`postGuardToken`, `arm`, and the `ProofCondition2`
  mirror). `script/aave_guard_run.sh deploy` deploys a new pair and writes it to `deployments-aave-guard.json`. The live
  pair in `deployments-mainnet.json` is untouched.

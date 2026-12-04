# Handshake: bounties that settle themselves

Post a bounty and walk away. Handshake pays the winner the moment the chain proves the work was done, on whichever chain it
happened, and refunds you by itself if the deadline passes. No keeper bot, no server, no reminder in your calendar.

**Video (2:53):** https://youtu.be/oh5db0SGmS4 · **Guard view (live):** https://apps.swiftbotlab.workers.dev/handshake/guard/

**My own use, live on mainnet (3 Dec 2026): a guard on my own Aave v3 position on Base.** I keep a standing bounty: anyone who repays part of my USDC debt while my health factor is under my line gets that amount back plus a 2% tip, paid by the chain within a minute. No bot holds my key, I pay only for a repay that happened, and the tip is under half Aave's 5% liquidation penalty. First run: position at HF 1.40 ([borrow](https://basescan.org/tx/0x7ed401f18ee5dc438fab03bbe57f277982b4f70e91dbf573cdc823a0209f6cf4)), guard posted ([tx](https://basescan.org/tx/0x3b3aef315c8692fc97124ecb7405539b2a8436227e4acff2c41f09a7810f7d40)), armed below the line ([arm](https://basescan.org/tx/0xa1054dd06bf0bd351f01f7487c20c9afb656607591389a8bd6b6d1f48062dfca)), a second wallet repaid 1 USDC for me ([repay](https://basescan.org/tx/0x0de195fea82dcbbedbca4bd3734798e74572f588eae21ada5548dd29eed2470d)) and was paid 1.02 USDC 57 s later ([paid](https://basescan.org/tx/0x2e90e7501b2a017b9969ef7d6cf27c048d7893c50ab2150ba6513b669d15f14f)). Guard #2 (line HF 1.25) is open on the same position until 8 Dec ([post](https://basescan.org/tx/0x1f11ef2f04d12e4ca2498d12bb38cbb45ed03afae1521cf0775953b7abac58b3)). How it works and its limits: [docs/AAVE_GUARD.md](docs/AAVE_GUARD.md).
Anyone can be the rescuer with `script/rescuer.sh` and their own key: it finds open guards, checks each owner's health factor and the profit after gas, then arms, repays and waits for the payout (dry run by default; rehearsed end to end on a Base fork: [evidence/rescuer-rehearsal.md](evidence/rescuer-rehearsal.md)). Replayed on the real ETH drop of 20 Nov 2026 on Base (-10.0% in 4 h 49 min, Aave's own oracle), a guarded position was rescued at the exact oracle update that crossed its line, 3 h 52 min before its unguarded twin became liquidatable: [evidence/eth-drop-replay.md](evidence/eth-drop-replay.md). Guard v2 (in the code and tests, not deployed) adds a self-executing mode: the owner pre-funds the repay and a Chainlink price update below a trigger makes the reactive contract call it back, still only while HF is under the line; on the same replay it repaid with no rescuer, 178 s after Aave's price crossed the line ([docs](docs/AAVE_GUARD.md#self-executing-mode-guard-v2-in-the-code-and-tests-not-deployed)).

**On mainnet (26 Nov 2026): a 1 USDC bounty on Base, watched from Reactive mainnet, was paid to an outside address 69 s after it was
posted and 2 s after the proof, with nobody touching it.** On 1 Dec a second one paid another outside address 1 s after its proof, and a third refunded itself by cron. Every hash: [Mainnet runs](#mainnet-runs-26-nov-and-1-dec-2026).

**On chain so far (testnets): 9 proofs seen, 7 paid, 2 ignored by design, 4 unattended refunds, 0 stuck; median 2 s proof to payout (max 2 s).** Every loop with every hash, rebuilt from chain data by a script:
[evidence/EVIDENCE.md](evidence/EVIDENCE.md) ([CSV](evidence/triples.csv)). Replay any loop locally without sending anything:
`./script/dryrun.sh v5 2`.

Built on [Reactive Network](https://reactive.network) for the Reactive Omni Buildathon (track: Set It and Forget It).

![How Handshake works](docs/diagram.png)

## Why

I post small bounties and I claim them. Two chores eat my time:

1. **Deadlines.** A bounty nobody wins has to be cancelled and refunded by hand. Miss the date and the money stays stuck.
2. **Provable jobs.** Many jobs are on-chain facts: "run job 7", "settle order 12", "relay this message". Someone still has to
   watch for the event, check who did it and send the payment.

Handshake turns both into event-driven logic on Reactive Network, so a bounty needs no attention after it is posted.

## How it works

| Contract | Chain | Role |
|---|---|---|
| `HandshakeEscrow` + `BountyVault` | Base Sepolia | Holds bounties. Pays or refunds only through checked callbacks, or `expire(id)` by anyone after the deadline. |
| `HandshakeReactive` | Reactive Lasna | Mirrors bounties from escrow events, subscribes on the fly to each proof condition, pays the first proof, refunds on Cron1000 ticks. |
| `KeeperJobs` | Ethereum Sepolia | Tiny demo job board whose `run(job, work)` emits the proof event. Any contract's event works. |

Two kinds of bounty:

- **Proof bounty.** The issuer names an event as the condition: chain, contract, topic0, an optional pinned topic1 (for example
  the job id), where the winner's address sits (indexed topic 1-3, or non-indexed data word 0-7), and a minimum value. The data-word
  option covers events like Aave v3's `LiquidationCall`, which names the liquidator in data word 2: "pay whoever liquidates this
  position" is `winnerTopic = 6`. Example: `JobRun(jobId = 7, keeper, work >= 3)` on Ethereum
  Sepolia. The first matching log pays the address in the named topic, on Base Sepolia.
- **Judged bounty.** The issuer accepts a claim and it pays out at once. If nobody is accepted by the deadline, the issuer is
  refunded automatically.

Subscriptions are dynamic: bounties that share a condition share one subscription (reference counted), and the last one to close
unsubscribes.

## Safety

- **Anti-spam:** every bounty must be at least `minBounty`, and each post pays a flat `postFee` that stays in the escrow as the gas
  float the callback proxy bills. Spam pays for the callbacks it causes, and since v5 the fee surplus above the float buys the
  reactive side's REACT too (`fundReactive()`). (Testnet: 0.0001 ETH minimum, 0.00002 ETH fee.)

- Every callback is checked twice: the callback proxy (`onlyServiceProvider`) and our reactive contract as the sender.
- The escrow re-checks everything on its own chain: still open, right kind, before or after the deadline on this chain's clock.
  Late, duplicate or forged callbacks are no-ops that emit `CallbackSkipped`. They never revert, so a failing callback can't loop
  and burn fees.
- Bounty money sits in a separate `BountyVault`. Callback gas is billed to the escrow's own float, so a fee can never touch a bounty.
- First valid proof wins. A proof after the deadline pays nothing and the bounty is refunded instead.
- **Front-running guard (v4):** an issuer can name who may be paid (`postProofFor(..., claimants)`, or `allow(id, claimants)` later).
  See [Front-running](#front-running-v4) below.
- If Reactive ever stops, anyone can call `expire(id)` on a due bounty. Funds can only go back to the issuer.

## Front-running (v4)

**The attack.** A proof bounty pays the address the proof event names, and the first valid proof wins. On a chain with a public
mempool, a bot can copy a claimant's transaction with a higher fee, land first, and be named in the event instead.

**The guard.** The issuer can restrict a proof bounty to agreed claimants: `postProofFor(title, deadline, condition, [claimants])`
(ETH) or `postProofTokenFor(...)` (ERC-20), or `allow(id, [claimants])` on an open bounty. The escrow emits `ClaimantAllowed` **before**
`ProofCondition`, so the reactive contract knows the allowlist before it subscribes to the proof event. A proof naming anyone else is
dropped on Reactive (`ProofIgnored`, no callback, so it costs no destination gas and does not block the real claimant's proof), and the
escrow refuses it a second time (`CallbackSkipped "claimant not allowed"`).

**What a front-runner can still do.** If the proof source is once-only (like `KeeperJobs.run`), a copier can do the job first: the
claimant's own transaction then reverts and the bounty refunds the issuer at the deadline. The issuer got the work done and keeps the
money, and the bot gets nothing. It can't steal the payout. Open bounties (no allowlist) stay permissionless on purpose: "pay whoever
does it first" is the point of loop C below. For those, a private mempool or an L2 sequencer (Base) reduces copying, and binding the
proof to `msg.sender` is already the norm, because the winner topic is whoever sent the job transaction.

**On chain (v4, 17 Nov, block timestamps).** A bounty restricted to our keeper, with the public WETH9 on Sepolia as the proof
("wrap at least 0.00005 ETH"):

| Step | Origin (Ethereum Sepolia) | Reactive (Lasna) | Settlement (Base Sepolia) |
|---|---|---|---|
| Posted with allowlist [keeper] | | | [postProofFor](https://sepolia.basescan.org/tx/0xdbcc68de8b2ec2c07941fe3934e336cbe46ea2bae0bc838dc09a22a6b99a2177) |
| Our test "bot" wraps first | [22:04:00](https://sepolia.etherscan.io/tx/0x0f5ebe2d9ba48f2a8320fdd08d0be59235db137108850f6893cd8a3de49ce5a4) | [ProofIgnored](https://lasna.reactscan.net/tx/0xd084bc716d15ef494d9e4dbb9b4ab888dd52669e36e2b5138405734c678cd383) | nothing sent |
| **A stranger** (`0x6acf89a6…`, not ours) wraps 0.001 ETH | [22:04:12](https://sepolia.etherscan.io/tx/0xfc895a7d50fc1444097118d9d4b2fcbdd65ed9ec60f877a4bd1104cabe5c844d) | [ProofIgnored](https://lasna.reactscan.net/tx/0x82b0a2ffec77e900abbfe88b4428b23f2c6b131b392d24925868996c7a99365b) | nothing sent |
| The keeper wraps | [22:05:00](https://sepolia.etherscan.io/tx/0x5d0ccd5452d280711cbf50fd42e1566221e72ea24ae5591380b56ce6a30d11bc) | [ProofSeen](https://lasna.reactscan.net/tx/0x3354c621e25ea847eac885d1ad697d38c58bcb3804d2df140e5cde854a8a05f4) | [BountyPaid to the keeper](https://sepolia.basescan.org/tx/0xaa5cd34e52fed32ed235e9ef8e35a051550bed39786d00cffea7bd89459ab1f3) 22:05:02, **+2 s** |

Without the allowlist, the bot's wrap would have won (that is exactly loop C). Script: `script/frontrun_demo.sh`.

## Mainnet runs (26 Nov and 1 Dec 2026)

Reactive mainnet (chain 1597) watches; Base (8453) holds the money and pays. The bounty: "first to supply USDC to Aave v3 on Base"
(the Aave Pool's `Supply` event, reserve pinned to USDC, winner = `onBehalfOf`), **1 USDC**, deadline 6 hours. After posting it, nobody on
our side did anything. Times are block timestamps (UTC).

| Step | Chain | Transaction | Time |
|---|---|---|---|
| Bounty posted (`postProofToken`, 1 USDC) | Base | [0x99ab86fb…](https://basescan.org/tx/0x99ab86fbbcefb732d98b2752bd0d4750b74c931add7e78b8a1839b82aef7f5e2) | 06:19:00 |
| The proof: an outside user's Aave v3 USDC supply | Base | [0x320a0e9f…](https://basescan.org/tx/0x320a0e9f6929e4f086580d05bcf035d3c35428875c607a03988c8f056e6078fb) | 06:20:07 |
| `react()`: ProofSeen | Reactive mainnet | [0x10e3298c…](https://reactscan.net/tx/0x10e3298cb2f9ec1aa49f85b99fd75cc7b91c85ba31fef1a84f212f15a6fac72d) | 06:20:07 |
| Callback: **BountyPaid, 1 USDC** to `0x82904927…` (proofTx = the supply above) | Base | [0xf4a203cc…](https://basescan.org/tx/0xf4a203cc56affa5f12a5bc01e6ac473bf905f005536e1818aecac91cf5241918) | 06:20:09 |
| Watch closed, subscription dropped | Reactive mainnet | [0xb372b636…](https://reactscan.net/tx/0xb372b6361087f55363ed40d44a3892f54a1f3b196ee1ab2d651584da8d6a7b64) | 06:20:09 |

**Proof to payout: 2 s (8 Base blocks). Post to payout: 69 s.** The winner `0x82904927b7F526cf21683cb616f73b4B0e30E6EC` is not ours: it is a
USDC vault contract that supplied to Aave inside its depositor's transaction (sent by `0x8aa483e6…`). Contracts like it are why the live
bounty pays in USDC: an ETH payout to a contract supplier reverted in the fork rehearsal ([evidence/mainnet-rehearsal.md](evidence/mainnet-rehearsal.md)).

Contracts: `HandshakeReactive` [0x2BF7626cfFcB1f8c3ae7feF12fE2cdF5fd770843](https://reactscan.net/address/0x2BF7626cfFcB1f8c3ae7feF12fE2cdF5fd770843)
(Reactive mainnet), `HandshakeEscrow` [0x1cf9930fbCa7F7F5D76fe99710CC2047E88e0a1e](https://basescan.org/address/0x1cf9930fbCa7F7F5D76fe99710CC2047E88e0a1e)
(Base), vault `0xefE5418466A73FD98Bdbe9B3270194117675ff03`. Setup on Reactive mainnet: [linkEscrow](https://reactscan.net/tx/0x9c6363c7b5315e77cb86f02633447b16f906bd05e914585f69b266141c29de4d),
[setBurnRate](https://reactscan.net/tx/0x2d1042589c70f9495a5be1b7bec14336cafc504104d7739e402b9f0bb7d56fc1). The watcher started with about
5 REACT (bought on Base and bridged with Reactive's bridge); at 09:01 UTC it still held 4.755 REACT with no debt, its cron still running,
and `fundedUntil()` read 29 Nov 01:22 UTC. It was topped up with 12 REACT on 29 Nov; on 1 Dec 08:3x UTC it held 10.17 REACT and
`fundedUntil()` read 7 Dec 01:50 UTC. `script/runway_check.sh` reads that (no key) and exits 1 under 48 h of runway, for a cron or CI alert. Funding the run took about $2.80 (0.001 ETH and 1.1 USDC), 1 USDC of it the bounty itself. Hashes also in
`demo_log.md` and `deployments-mainnet.json`.

**1 Dec 2026, two more on the same mainnet pair, nobody acting after posting** (block times UTC):
- **Paid to another outside address:** [posted](https://basescan.org/tx/0x6687cc3235b99abb73e74c7b6f90499bbf19d6d3ab8ad18428f32416be51d2a2) 07:22:10 →
  an outside Aave v3 USDC [supply](https://basescan.org/tx/0xc814a79686543915c985c87ccb8ff5240e2a128302376d63b4275de48df41ebd) 07:23:50 (winner `0xcff32c49…`, a contract, not ours) →
  [ProofSeen](https://reactscan.net/tx/0x7813ef4d4c773acb164e450dc43f26a01f824ebfa1accbac1fd882dcec8e4020) 07:23:50 →
  [BountyPaid, 1 USDC](https://basescan.org/tx/0x5c9fbff6b52ec5de3d8a2be1a89d210fcebc5cc8b2142b82be7dbb5e786e9352) 07:23:51: **1 s proof to payout, 101 s post to payout.**
- **Refunded itself:** an unwinnable 1 USDC bounty (`script/mainnet_run.sh refund-usdc`: a minimum no Supply can meet)
  [posted](https://basescan.org/tx/0xb37f09a14ed74d13515c1a4861a7cdff86e51af3d7abf17b6b87b68fab467f16) 07:22:43, deadline 08:07:31 →
  Cron1000 [ExpiryRequested](https://reactscan.net/tx/0x6567511242c4dee6815e5efa0be38a8c2da3b2689b2d840a679ac0610d7e9198) 08:10:59 →
  [Refunded](https://basescan.org/tx/0x51cc869a8e75fea875d678d68d3af5597b59e9fd4373c9c53f15fc352296825e) 08:11:01, **3.5 min after the deadline**.

## Event cap, live (v6 on testnets, 26 Nov 2026)

v6 (the event cap and the event-aware `fundedUntil()`, see [below](#trust-limits-and-react-runway)) is deployed on the testnets: reactive
(Lasna) `0xe24d533B062320a810c5376B4DABcE99fEE960FD`, escrow (Base Sepolia) `0x4C10cd078E0dF203d8eac468b2324a0F58f2591c`. To show the cap
on a really busy event, I posted a bounty nobody can win: "any WETH9 deposit >= 1000 ETH on Sepolia", 0.0001 ETH, deadline 08:02:53 UTC.
Its subscription receives every WETH9 `Deposit` on Sepolia, and Reactive bills each one.

| Step | Chain | Transaction | Time |
|---|---|---|---|
| Bounty posted | Base Sepolia | [0x5e92a4e8…](https://sepolia.basescan.org/tx/0x5e92a4e84db526e3e6d3c23d888c0654183abfa9e2116cb6aa378919aa273258) | 06:02:55 |
| Cap hit: `ProofThrottled` (unsubscribed, resume at 07:03:01) | Lasna | [0x0c7adda8…](https://lasna.reactscan.net/tx/0x0c7adda867c6e316b22580fa8da4c0d2cad04c62d43a20376c752141f57d8a20) | 06:03:12 |
| First cron tick after the window: `ProofResumed` | Lasna | [0xd29a093b…](https://lasna.reactscan.net/tx/0xd29a093ba8bc5049b3d45b736ba25b7db2b9864d140222ef67aef0235f7e9dca) | 07:07:40 |
| Cap hit again: `ProofThrottled` | Lasna | [0x05509026…](https://lasna.reactscan.net/tx/0x0550902669834596daa0c30543dd27c7bd7152244fb1960843dcf2d3915e59b7) | 07:08:00 |
| First tick after the deadline: `ProofResumed` + `ExpiryRequested` | Lasna | [0x8ed5345c…](https://lasna.reactscan.net/tx/0x8ed5345cf8cf143dfa6a1694e86ed5cfbff37e7b3277447c12d9419e073c01aa) | 08:20:30 |
| Watch closed | Lasna | [0x8892baed…](https://lasna.reactscan.net/tx/0x8892baed03bf9df55679bfddca738c33dda07c6f4a525e5a50b4e65f5da460de) | 08:20:31 |
| **BountyRefunded**, 0.0001 ETH back to the issuer | Base Sepolia | [0x05fb6660…](https://sepolia.basescan.org/tx/0x05fb66609724984db4544091352ed42396ddd1826b0b13114bfb7f54f12bedc2) | 08:20:32 |

Of the 2 h 18 min the bounty was open, its subscription was live for about 40 seconds; the rest of the WETH9 stream never reached the
bill. The published runway reacted the moment the busy proof opened: `fundedUntil()` read 30 Nov 14:28 UTC before the post and
27 Nov 03:44 UTC after it, because it now counts the open subscription at its full cap. Setup: [linkEscrow](https://lasna.reactscan.net/tx/0x4431d230da8513b9bbfe97b6c3ccda354dc602b2dd55c9b40680ccf04bade45a),
[setBurnRate](https://lasna.reactscan.net/tx/0x256674082e0cc9ef2edf88f0fed4a040c5e780da4ba2101db40c037cd5147e2e); addresses in `deployments-v6.json`.

## It runs (testnets, 17 Nov 2026)

**v5 (fees fund REACT, data-word winners; the app posts here because its Lasna cron is funded to 9 Dec; v6 is the newest code, live on mainnet)**: reactive (Lasna) `0xD27824e127D8615e7e24218f3F9DF163901253D0`,
escrow (Base Sepolia) `0x1cD6c715f1b5579161864361e275e250a11c8004`. Nobody touched either bounty after posting it.

| Loop | Origin | Reactive (Lasna) | Settlement (Base Sepolia) | Time |
|---|---|---|---|---|
| **Real protocol:** "first to supply WBTC to Aave v3 on Sepolia", won by a stranger (`0x7a3dB09c…`, supplied 0.01 WBTC) | [Aave Supply](https://sepolia.etherscan.io/tx/0xfed5365395b7a5cc2d0a1d027eb7f268ee9ca912901526644302c9cc6a48e725) 22:50:36 | [ProofSeen](https://lasna.reactscan.net/tx/0xac93f7450f67f31ea4a61eceee3ad18096d7577099da2719d710d6c918c97468) 22:50:36 | [BountyPaid](https://sepolia.basescan.org/tx/0xa3d235420b2711ef47e4eb30c38174cd458b93e77c636957483ff49f6f4e0be5) 22:50:38 | **2 s** |
| **Unattended refund:** judged bounty, deadline 23:10:01, nobody claims | none | [Cron1000 tick, ExpiryRequested](https://lasna.reactscan.net/tx/0xe451e8f1b7053a141395f964aeafaf2a0332231c63849ee520afcba6f1563d39) 23:17:11 | [BountyRefunded](https://sepolia.basescan.org/tx/0x04074579df25c7d9f0ccb63f27a5025e6947c9d89b1a2e7dcce4c2bcbdf28083) 23:17:14 | next tick |
| **Fees → REACT:** `fundReactive()` | | watcher +0.00381041 lREACT (exactly 100 x the swept fees) | [fundReactive](https://sepolia.basescan.org/tx/0x949f738aac196727633099a42fdd336799429b2b4b37a89b8847d261289f9fa5): 0.0000381 ETH of fee surplus to Reactive's faucet | |

The v5 cron runs unattended; `fundedUntil()` on the v5 reactive contract shows how long its REACT lasts at the idle rate. v6 (deployed on the
testnets 26 Nov, [above](#event-cap-live-v6-on-testnets-26-nov-2026)) also budgets proof events and caps their rate: see "Runway that counts events" below.

Every earlier deployment ran end to end too (v4 above, v3, v2, v1 below). Times are **block timestamps**; `./script/latency.sh <origin tx> <lasna tx> <payout tx>`
recomputes any row from public RPCs.

**v2 (the first version with the minimum and the posting fee)**: reactive (Lasna) and escrow (Base Sepolia) `0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802`
(same deployer nonce on both chains), job board (Eth Sepolia) `0xc964f01ed8087f51b6DD1F6434bd268176Fbf212`.

| Loop | Proof on the origin chain | Reactive (Lasna) | Settlement (Base Sepolia) | Latency |
|---|---|---|---|---|
| A. Our keeper runs job 1794948400 | [job tx](https://sepolia.etherscan.io/tx/0xb239357ab0ac233ddf8725033c4f794db1bc4c0bed82b93194bcec401a172824) 20:47:48 | [ProofSeen](https://lasna.reactscan.net/tx/0x36763649425b534222e2de5f99165a9ff984b1748665f59a059ed91b30ce644b) | [BountyPaid](https://sepolia.basescan.org/tx/0x8e32730b2326d68f22b3b131acf2ff3b09bb1d63b75b727f6660d77dd6f21e42) 20:47:50 | **2 s** |
| C. Third-party event: first to wrap ≥ 0.003 ETH in the public WETH9 | [a stranger's wrap](https://sepolia.etherscan.io/tx/0x8fe9b7ab8046db99e0d176d5a50e9c84df377911138cb6b957abcb1c9790d4c6) 20:57:24 | [ProofSeen](https://lasna.reactscan.net/tx/0xda9fa1b159fd63e2997e73d0adf413d3a2f1e47987193442698ca2b67873d64d) | [BountyPaid to 0x78fc1fa1…](https://sepolia.basescan.org/tx/0x0208fa60ffb87c76d481a0ee9039122bb177549154eaf474126cfa946e857df8) 20:57:26 | **2 s** |
| B. Judged bounty nobody won, deadline 21:07:51 | none | [cron tick, ExpiryRequested](https://lasna.reactscan.net/tx/0xfa378fffb04b678c88d00491d3e8252423aed778f4ec71372cfcb293bc02b09f) | [BountyRefunded](https://sepolia.basescan.org/tx/0x2bac5bea0382b20baa77302d1c1c55c6ff506a200959b798055f5166ad0bcbc6) 21:13:43 | next Cron1000 tick |

Loop C is the one that matters most: the proof came from a contract we don't own (WETH9 on Sepolia), and the winner was an
address we don't control (`0x78fc1fa18c55c42bca391bfee8b57b623e7d99aa`, which wrapped 0.0172 ETH). Nobody on our side did anything after posting.

**v3 (adds ERC-20)**: reactive `0xe3818074Ba24d7c64642D8a9607A86d514B770F1`, escrow `0xf45D582Edbf7dB418b32C6cdA13D16ff57Cae7A2`.

| Loop | Proof on the origin chain | Reactive (Lasna) | Settlement (Base Sepolia) | Latency |
|---|---|---|---|---|
| D. **5 USDC** bounty (Circle test USDC) for our keeper's job | [job tx](https://sepolia.etherscan.io/tx/0x3d368f8b9830dd38a0f509f4bfa04f7dd85222081114ef14fa8904b9beb07703) 21:45:36 | [ProofSeen](https://lasna.reactscan.net/tx/0xe7e69a803bca706b511db495481563c5ba0249a032a98b11de6b51def5acc369) | [5 USDC paid](https://sepolia.basescan.org/tx/0x1bf02decfc9892c9bea0ecd74ed5d31efaca5b6e375cc3c2f25180c5ee5a87c9) 21:45:37 | **1 s** |
| E. ETH bounty, same flow | [job tx](https://sepolia.etherscan.io/tx/0x8a575b3582899a66763c1d630ff3567a17deb4a997f0320bb6c902a7b3ff06cb) 21:44:24 | [ProofSeen](https://lasna.reactscan.net/tx/0x214e6efa1e90ed2a2ed1bf7ed9e5d5df05606068cdeba1e8749cffb952e587b0) | [BountyPaid](https://sepolia.basescan.org/tx/0xabd7d9637764a2485a051d1b8884da3d953853b2fbfd5b6397392c5b34b9337e) 21:44:26 | **2 s** |

**v1 (first run, no fee)**: reactive and escrow `0xb7B6a6E5Fc852FBcC5E62a0db92e0edb6429d769`. Proof loop: job
[0x0f250aa8…](https://sepolia.etherscan.io/tx/0x0f250aa8e33ce6de0f8319f2a6b357028c2121499b1cbaa36c769b3990105151) at 19:46:24, Lasna
[0xaf8f8513…](https://lasna.reactscan.net/tx/0xaf8f85131db7df89e3da27337dd4e78895ba28f67d99527e03a87530fb772c3b) at 19:46:24, payout
[0xdf482835…](https://sepolia.basescan.org/tx/0xdf48283586407fddb8e1c0c55aeab613dfa862a068bfaaa82f3e01ff56ce1fb7) at 19:46:26 (+2 s). Deadline refund
[0x0eec3c54…](https://sepolia.basescan.org/tx/0x0eec3c542ee34ae94c4062b80f43ddd73a9304a2bf2165880556ab4d4af60e3a). Its cron is switched off.
Every hash: `demo_log.md` (v2) and `demo_log-v1.md`. The times at the start of those log lines are when the line was written,
not chain time.

## Verified addresses

Every contract below is verified on [Sourcify](https://sourcify.dev), including the reactive contracts on Reactive Lasna and Reactive mainnet.
All are **exact matches** (creation and runtime bytecode) except where the table says otherwise.

| Version | Contract | Chain | Address | Source |
|---|---|---|---|---|
| mainnet (v6 code) | HandshakeReactive | Reactive mainnet (1597) | `0x2BF7626cfFcB1f8c3ae7feF12fE2cdF5fd770843` | [Sourcify](https://repo.sourcify.dev/1597/0x2BF7626cfFcB1f8c3ae7feF12fE2cdF5fd770843) (runtime exact match) |
| mainnet | HandshakeEscrow | Base (8453) | `0x1cf9930fbCa7F7F5D76fe99710CC2047E88e0a1e` | [Sourcify](https://repo.sourcify.dev/8453/0x1cf9930fbCa7F7F5D76fe99710CC2047E88e0a1e) |
| mainnet | BountyVault | Base (8453) | `0xefE5418466A73FD98Bdbe9B3270194117675ff03` | [Sourcify](https://repo.sourcify.dev/8453/0xefE5418466A73FD98Bdbe9B3270194117675ff03) (match; metadata differs) |
| mainnet, Aave guard (3 Dec) | HandshakeReactive | Reactive mainnet (1597) | `0xB1829f438e42A8a6Fc1a63eC01E3B035B46199eB` | [Sourcify](https://repo.sourcify.dev/1597/0xB1829f438e42A8a6Fc1a63eC01E3B035B46199eB) (exact match) |
| mainnet, Aave guard (3 Dec) | HandshakeEscrow | Base (8453) | `0x011aD6cB25774b5Ae2613E2CAc6D7E78Ca47b6D9` | [Sourcify](https://repo.sourcify.dev/8453/0x011aD6cB25774b5Ae2613E2CAc6D7E78Ca47b6D9) (exact match) |
| v5 (fees -> REACT, data-word winners) | HandshakeReactive | Reactive Lasna (5318007) | `0xD27824e127D8615e7e24218f3F9DF163901253D0` | [Sourcify](https://repo.sourcify.dev/5318007/0xD27824e127D8615e7e24218f3F9DF163901253D0) |
| v5 | HandshakeEscrow | Base Sepolia (84532) | `0x1cD6c715f1b5579161864361e275e250a11c8004` | [Sourcify](https://repo.sourcify.dev/84532/0x1cD6c715f1b5579161864361e275e250a11c8004) |
| v5 | BountyVault | Base Sepolia | `0x3B05973D540d653B2F6E05Ee351648Bc0862182c` | [Sourcify](https://repo.sourcify.dev/84532/0x3B05973D540d653B2F6E05Ee351648Bc0862182c) |
| v4 (allowlist + runway) | HandshakeReactive | Reactive Lasna (5318007) | `0x8907Bda54e22fDaC6A751e5f84DCAe95E6e4c579` | [Sourcify](https://repo.sourcify.dev/5318007/0x8907Bda54e22fDaC6A751e5f84DCAe95E6e4c579) |
| v4 | HandshakeEscrow | Base Sepolia (84532) | `0x43eE856817a3Bac8EfcCaD54355b1de9C97aeAA5` | [Sourcify](https://repo.sourcify.dev/84532/0x43eE856817a3Bac8EfcCaD54355b1de9C97aeAA5) |
| v4 | BountyVault | Base Sepolia | `0x7f219C1547c5cbF98EceFf25C0BD98746d1d24B7` | [Sourcify](https://repo.sourcify.dev/84532/0x7f219C1547c5cbF98EceFf25C0BD98746d1d24B7) |
| v3 (ETH + ERC-20) | HandshakeReactive | Reactive Lasna (5318007) | `0xe3818074Ba24d7c64642D8a9607A86d514B770F1` | [Sourcify](https://repo.sourcify.dev/5318007/0xe3818074Ba24d7c64642D8a9607A86d514B770F1) |
| v3 | HandshakeEscrow | Base Sepolia (84532) | `0xf45D582Edbf7dB418b32C6cdA13D16ff57Cae7A2` | [Sourcify](https://repo.sourcify.dev/84532/0xf45D582Edbf7dB418b32C6cdA13D16ff57Cae7A2) |
| v3 | BountyVault | Base Sepolia | `0x82d2185BB25c9c1B0F602e5D495A2DE336D27848` | [Sourcify](https://repo.sourcify.dev/84532/0x82d2185BB25c9c1B0F602e5D495A2DE336D27848) |
| v2 (ETH, the run below) | HandshakeReactive | Reactive Lasna | `0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802` | [Sourcify](https://repo.sourcify.dev/5318007/0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802) |
| v2 | HandshakeEscrow | Base Sepolia | `0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802` | [Sourcify](https://repo.sourcify.dev/84532/0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802) |
| v2 | BountyVault | Base Sepolia | `0x6165C352deEdFf147B1F938763c70F0f88dBa2f0` | [Sourcify](https://repo.sourcify.dev/84532/0x6165C352deEdFf147B1F938763c70F0f88dBa2f0) |
| all | KeeperJobs (demo job board) | Ethereum Sepolia (11155111) | `0xc964f01ed8087f51b6DD1F6434bd268176Fbf212` | [Sourcify](https://repo.sourcify.dev/11155111/0xc964f01ed8087f51b6DD1F6434bd268176Fbf212) |

v3 adds ERC-20 bounties (`postJudgedToken`, `postProofToken`; USDC on Base Sepolia is `0x036CbD53842c5426634e7929541eC2318f3dCF7e`).
The ETH flow and the reactive contract are unchanged from v2.

## USDC bounties (v3)

Approve the escrow, then `postProofToken(title, deadline, condition, token, amount)` or `postJudgedToken(...)` with `msg.value == postFee`
(the fee stays in ETH because it pays callback gas). The vault records **what actually arrived**, so fee-on-transfer tokens can't leave it
owing more than it holds; ETH and each token keep separate books (`openTotal`, `openTotalOf[token]`). Payouts and refunds go back in the
same token. Tested with a 6-decimal USDC look-alike, including a 1 % fee-on-transfer variant under the invariant suite.

## Trust limits and REACT runway

What the operator (the deployer key) can do: link the escrow once (`linkEscrow`), switch the cron on or off (`setCron`), set the measured
burn rates that `fundedUntil()` uses (`setBurnRate`), tune the event cap within fixed bounds (`setEventCap`, v6; it cannot be
switched off), and top up REACT. Anyone can top up REACT too (a plain transfer emits `Funded`).
What nobody can do: move bounty money anywhere except to the proven winner, the accepted claimant, or back to the issuer. There is no
admin withdraw, no upgrade proxy, no pause on payouts.

What happens if things fail:
- **Reactive out of REACT or down:** no automatic payouts or refunds. Bounty money stays in the vault; anyone can call `expire(id)` after the
  deadline to refund the issuer. A proof that happens while Reactive is down is not paid later (the deadline refund still works).
- **A callback fails** (e.g. a token that refuses transfers): the payout reverts as a whole and the bounty stays open; the next cron tick
  retries expiry after `RETRY_AFTER` (3 h). Use well-known tokens.
- **The cron is off:** proofs still pay; refunds need `expire(id)`.

REACT runway: measured on Lasna, 17 Nov. An idle Cron1000 tick costs the reactive contract 0.0112 REACT (balance 0.868691 -> 0.857461 across
block 8602000); ticks come every 1000 blocks (about 17.6 min at 1.06 s per block), so an idle contract burns about **0.92 REACT a day**.
A whole bounty lifecycle (posted, condition, proof, close) is a handful of `react()` calls of about 0.011-0.013 REACT each. At the REACT
price of 17 Nov (0.0022 USD) that is about **0.2 cents a day** idle plus about 0.01 cents per bounty; 10 REACT keeps a contract running
for over a week. When nothing is open the operator can switch the cron off (`setCron(false)`): proofs still pay, refunds then need
`expire(id)`. On the testnets the crons of v5, v3 and v2 run unattended (v3 and v5 topped up 17 Nov from a faucet).

**`fundedUntil()` (v4).** The reactive contract publishes its own runway: `(balance - debt) / costPerTick` ticks from now, at the measured
idle rate (`setBurnRate(0.0112 REACT, 1053 s)`). A poster compares it with the bounty deadline; past it, the refund falls back to the
public `expire()`. It returns "unbounded" while the cron is off, because nothing is billed per tick then. Measured per event: the v4
front-run run above used 0.144 lREACT for about 9 reactions (3 escrow events, 5 WETH deposits seen in the minute the wildcard subscription
was live, 1 close), about 0.016 lREACT per reaction including the callback request.

**Runway that counts events (v6, deployed on the testnets 26 Nov; [live run](#event-cap-live-v6-on-testnets-26-nov-2026)).** Reactive bills every log a subscription delivers, about 0.0125 lREACT each
on Lasna, whether or not it pays anyone. On 22 Nov a test bounty on every WETH9 `Deposit` on Sepolia drained a watcher in 2.5 hours while
the ticks-only `fundedUntil()` still showed days. An allowance alone cannot fix that, because nobody knows in advance how busy an event will
be; a cap alone leaves the published number wrong. v6 does both:
- **Event cap per subscription.** Each proof subscription may bill at most `maxEventsPerWindow` logs per `eventWindow` (default 10 per
  hour). The 11th log in a window unsubscribes it (`ProofThrottled`); the first cron tick after the window re-subscribes it with the same
  filter (`ProofResumed`). The bounty stays open and still refunds by itself at the deadline. A pinned proof ("run job 4244") sees one or
  two logs in its life and is never throttled; a busy wildcard event stops costing money within one log of the cap. The cap can be tuned
  (1-1000 logs, 1 minute to 1 day) but never switched off.
- **`fundedUntil()` at the worst case.** `burnPerPeriod()` = one idle tick + every open proof subscription at its full cap
  (`liveKeys x (cap + 1) x costPerEvent`, the +1 being the log that trips it). `fundedUntil()` = `(balance - debt) / burnPerPeriod` whole
  periods. At Lasna prices one open subscription adds about 0.040 lREACT per tick to the 0.0112 idle cost, so 1 lREACT shows about
  5.5 hours instead of 26. That is a floor, not a guess: the watcher cannot go short before it.
- **Proof:** `test/HandshakeRunway.t.sol` replays the 22 Nov incident: a busy event at 300 logs an hour against a 1 lREACT watcher,
  billed the way Reactive bills (every delivered log while subscribed, every tick). With the cap, the balance lasts at least until the
  published `fundedUntil()` and over 90 % of the logs never reach the bill. The control, with the cap loosened to its widest setting, goes
  short in under 4 hours, long before the ticks-only runway it would have shown. Five of `script/mutants.sh`'s 30 planted bugs are in this code (cap never
  pauses, `fundedUntil()` ignores events, double unsubscribe on close, early resume, uncounted subscriptions); the suite kills all 5.

**Fees to REACT, on chain (v5).** The posting fee is collected in ETH on the escrow chain. The escrow keeps a fixed `gasFloor` for callback
gas, and everything above it is fee income: `fundReactive()` (anyone may call it, and it also runs by itself once 10 fees have piled up)
sends that surplus to `reactFunder`, which credits REACT to the reactive contract's address on Reactive Network. On the testnets
`reactFunder` is Reactive's own faucet contract on Base Sepolia (`0x2afaFD298b23b62760711756088F75B7409f5967`, 1 ETH = 100 lREACT), so the
people who post bounties pay for the watcher with nobody in the loop. Bounty money can't reach it (it lives in the vault), and a failing
funder never blocks a post (the money just stays as callback gas). On mainnet `reactFunder` points at whatever ETH-to-REACT on-ramp exists;
until then it is set to zero and the operator tops up by hand. At ~0.016 REACT per reaction and about 5 reactions per pinned-topic bounty,
one 0.00002 ETH fee buys far more REACT than its bounty uses.

## Post one without writing code

`web/index.html` is a one-page template picker: "pay whoever first runs job N", "pay whoever first wraps X ETH", "any event"
(contract + event signature + winner topic), or "I judge it". It shows the exact proof condition and the fee before you sign, sends
one transaction from your browser wallet on Base Sepolia, and lists the latest bounties straight from the escrow logs. An optional
"Only pay this address" field posts with the front-running guard. The list is also written into the HTML by `script/snapshot.py`
(chain logs, no keys), so it reads without JavaScript; the live script then refreshes it.

## Run it yourself

```shell
forge test                                   # 126 passed, 3 skipped (the dry-run replay runs only from dryrun.sh; the two Base fork suites need --fork-url)
./script/mutants.sh                          # 30 planted bugs; the suite must kill every one
./script/fund.sh lreact 0.02                 # Sepolia ETH -> Lasna lREACT (Reactive's faucet contract)
./script/fund.sh base 0.01                   # Sepolia ETH -> Base Sepolia (L1StandardBridge)
RX_FUND=1.5ether ESC_FUND=0.002ether ./script/deploy.sh
./script/demo.sh                             # proof loop, a judged bounty that refunds itself, a WETH9 third-party bounty
./script/watch_events.sh <escrow> <from block> 3   # prints each BountyPaid / BountyRefunded as it lands
```

The scripts read a testnet key from an env file (`RX_TN_KEY`, `RX_TN_ADDR`; optionally a second key `RX_KEEPER_KEY` for the keeper).

Tests: `forge test` reports **126 passed, 0 failed, 3 skipped** (skipped: the dry-run replay, which `script/dryrun.sh` runs with real logs, and the two Base-fork suites below, which skip themselves off a fork); the 126 include 6 fuzz tests and the invariant campaign (7 invariants, counted by forge as 1 test); coverage of src/: 556/556 lines, 161/168 branches, 72/72 functions
(`script/coverage.sh`; the seven branches left: a vault transfer that cannot fail, a failed or empty token transfer into an auto-repay, a pool
taking more than its allowance, a failed hand-back of an unused repay, a duplicate `ProofCondition2` delivery, and a wildcard guard key that
no escrow path can post). `test/HandshakeGuards.t.sol` (16) and
`test/HandshakeCoverage.t.sol` (5): every guard branch (duplicate deliveries, malformed proof logs, retry spacing, refused ETH and
ERC-20 payouts, allowlisted token bounties, debt cover). `test/HandshakeReplay.t.sol`: the dry-run replay of a real loop (`script/dryrun.sh`). `test/HandshakeFees.t.sol` (7): fees above the floor
fund the watcher, auto every 10 fees, never bounty money, a broken funder never blocks a post. `HandshakeLiquidationTest` (3): an
Aave-style `LiquidationCall` pays the liquidator from data word 2; a small liquidation or a non-address word never pays. `test/HandshakeFrontRun.t.sol` (11): a copied job tx is ignored and the
claimant is still paid; a once-only job copied first can only refund; the escrow refuses an off-list winner even if the watcher were
wrong; the allowlist is emitted before the condition; only the issuer can restrict; `fundedUntil()` from balance, debt and rate.
`test/HandshakeRunway.t.sol` (10): the event cap and the event-aware runway (above), including the 22 Nov drain replay and its control.
- `test/Handshake.t.sol` (10): the full cross-chain flows through a mocked system contract and callback proxy: proof payout, filters,
  deadline refund, accept stops expiry, late proof refunds, forged callbacks, duplicate callback, fee isolation, shared subscription.
- `test/HandshakeMore.t.sol` (30): posting rules and the fee (minimum, exact split, fees pay callback gas, refund without fee),
  condition shape, judged-flow edges, callback edges that must be no-ops, a WETH9-style third-party source, reactive-side behaviour
  (wrong emitter, in-flight dedupe, idle cron, public expire closes the mirror), and 6 fuzz tests (512 runs each): fee split,
  refund only from the deadline, pays iff work >= minimum, duplicate callbacks in any order pay once, shared subscription lifetime,
  late proofs never pay.
- `test/HandshakeToken.t.sol` (8): USDC proof payout across chains, USDC refund by cron, exact ETH fee for token posts, missing
  allowance, bad token addresses, fee-on-transfer tokens, separate ETH/token books, and a fuzz test over amounts and transfer fees.
- `test/AaveGuard.t.sol` (15): guard bounties: the arm gate, the topic2 pin, self-repay, the minimum repay, refunds, a shared
  subscription, and positive controls (an unpinned bounty pays a stranger's repay; an ungated guard pays an unarmed repay).
- `test/AaveGuardAuto.t.sol` (10): the self-executing mode (guard v2, not deployed): a feed price under the trigger repays from
  the owner's pre-funded amount only if HF is under the line; partial and refused repays go back to the owner; the escrow's own
  repay never pays the bounty; the unused amount goes home when the guard closes; stale callbacks are no-ops; the repaid amount is counted from token
  balances, not the pool's word; the feed subscription is capped and resumes.
- `test/AaveGuardFork.t.sol` (2, on a Base fork): the guard loop on the real Aave v3 Pool, USDC and WETH ([evidence](evidence/aave-guard-fork-test.txt)).
- `test/AaveGuardReplay.t.sol` (1, on a Base archive fork): the 20 Nov 2026 ETH drop replayed block by block, including the
  aggregator's real `AnswerUpdated` logs driving a self-executing repay ([evidence](evidence/eth-drop-replay.md)).
- `test/HandshakeInvariant.t.sol` (7 invariants, 64 runs x 50 random calls: ETH and USDC posts, claims, accepts, cancels, time jumps,
  proof and expiry callbacks including duplicates and wrong ids, public expiry, gas bills): the vault always equals the open bounties;
  money is conserved; no bounty is closed twice or changes after closing; callback gas and REACT are paid only from fees; the token books balance
  even with a 1 % fee-on-transfer USDC; a restricted bounty never pays an address off its allowlist.
- `script/mutants.sh`: 30 planted bugs (a missing balance update on payout or refund, no "still open" check, paying after the deadline,
  early expiry, the fee leaking into the vault, no minimum, token books, trusting the requested token amount, no exact fee, the escrow
  or the watcher letting an off-list winner through, the allowlist emitted after the condition, a fee sweep that ignores the gas floor or credits the caller, a data-word
  winner that accepts a non-address; and in v6 a cap that never pauses, a `fundedUntil()` that ignores events, a double unsubscribe on
  close, an early resume, uncounted subscriptions; and in the Aave guard an `arm()` that ignores the health factor, a payout without
  a fresh arm, the owner's own repay paid, a subscription without the topic2 pin; and in guard v2's self-executing repay no HF
  check, an ignored trigger, the escrow's own repay forwarded, the escrow paying itself, the unused repay kept). The suite kills all 30.

## Limits

- Three mainnet bounties so far (Reactive mainnet + Base, 1 USDC each: 2 paid to outside addresses, 1 refunded itself, [above](#mainnet-runs-26-nov-and-1-dec-2026)); the event-cap run and everything else is on testnets.
- On the testnets posting fees buy the watcher's REACT on chain (Reactive's faucet contract). Mainnet has no such on-ramp contract
  today, so there `reactFunder` is zero and the operator buys and bridges REACT by hand (cents a day at 17 Nov prices).
- A wildcard proof on a busy contract (like WETH9) runs `react()` for every matching log until it pays, so keep such deadlines short.
- The deadline refund fires on the first Cron1000 tick after the deadline (about every 17 minutes), not at the exact second.
- The issuer has to describe the proof event correctly; the escrow checks the shape, not the meaning.

## When it was built

Every commit in this repository is from the event: the first on 18 Nov 2026, the latest on 4 Dec 2026 (`git log --reverse --format='%ad %h %s' --date=short`;
the dates are in the commits' own time zone, UTC+5:30, so the 4 Dec commits started at 23:22 UTC on 3 Dec).
Commits per day: 18 Nov 25, 25 Nov 7, 26 Nov 2, 28 Nov 1, 1 Dec 6, 4 Dec 15 (the Aave guard and its mainnet run, the rescuer, the 20 Nov drop
replay, the self-executing mode): 56 in all, this one included. Every on-chain transaction above is dated on its explorer.

## License

MIT

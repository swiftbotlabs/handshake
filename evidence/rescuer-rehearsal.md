# Rescuer rehearsal: an outside wallet rescues a guarded Aave position (local anvil forks)

Generated 2026-12-04T00:16:51Z by `script/rescuer_rehearse.sh` on local anvil forks of Reactive mainnet (1597) and Base (8453),
Base fork block 65764914. Nothing was sent to a real chain. Keys: anvil's public test keys (#0 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266, #2 rescuer 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC).

Setup (`aave_guard_run.sh deploy/open/post --send`): escrow 0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be; owner HF 1.4004 after open;
guard #1 = 1.02 USDC for a repay >= 1 USDC while HF < 1.25; guard #2 = 1.00 USDC for the same repay (no tip, the unprofitable control).

## 1. Healthy position: `rescuer.sh --send --once` sends nothing
```
2026-12-04T00:16:52Z skip: guard #1 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.4004 line 1.2500: healthy, nothing to do
2026-12-04T00:16:52Z skip: guard #2 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.4004 line 1.2500: healthy, nothing to do
2026-12-04T00:16:52Z check rc=0 escrow=0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be chain=8453 ids_scanned=2 actionable=0 mode=send
```

## 2. ETH falls 15% on the fork
Aave oracle WETH price 1,605.76 -> 1,364.90 USD (the oracle's WETH source 0x9dA00D23465282005DB222a441a663eE7B9dfCc8 etched with `test/mocks/MockPriceFeed.sol`, local fork only).
Owner HF 1.4004 -> 1.1903, under the 1.25 line.

## 3. Dry run (default): what it would send and the expected profit
```
2026-12-04T00:16:53Z DRY-RUN would act: guard #1 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.1903 line 1.2500: repay 1000000 units of 0x833589fcd6edb6e08f4c7c32d4f71b54bda02913 (owner debt 3000002), bounty 1020000 units of 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, arm needed yes; expected profit $0.010471 [ok bounty=$1.019738 repay=$0.999743 gas~$0.009524(427768gas@12548091wei)]
    would send: 0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be arm(1)   from 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
    would send: 0x833589fcd6edb6e08f4c7c32d4f71b54bda02913 approve(0xA238Dd80C259a72e81d7e4664a9801593F98d1c5, 1000000)   from 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
    would send: 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5 repay(0x833589fcd6edb6e08f4c7c32d4f71b54bda02913, 1000000, 2, 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266)   from 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
2026-12-04T00:16:53Z skip: guard #2 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.1903 line 1.2500: repay 1000000 units of 0x833589fcd6edb6e08f4c7c32d4f71b54bda02913 (owner debt 3000002), bounty 1000000 units of 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, arm needed yes; expected profit $-0.009524 [unprofitable bounty=$0.999743 repay=$0.999743 gas~$0.009524(427768gas@12548091wei)]
2026-12-04T00:16:53Z check rc=0 escrow=0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be chain=8453 ids_scanned=2 actionable=1 mode=dry-run
```
Profit-gate control: with the gate switched off (`MIN_PROFIT_USD=-1 --ids 2`) the dry run would act on guard #2 too:
    DRY-RUN would act: guard #2 owner 0xf39Fd6e51aad88F6F4ce6aB8...

## 4. `rescuer.sh --send --once` (rescuer = anvil key #2); the callback for its real Repay log is played as Base's callback proxy
```
2026-12-04T00:16:54Z ACT: guard #1 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.1903 line 1.2500: repay 1000000 units of 0x833589fcd6edb6e08f4c7c32d4f71b54bda02913 (owner debt 3000002), bounty 1020000 units of 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, arm needed yes; expected profit $0.010471 [ok bounty=$1.019738 repay=$0.999743 gas~$0.009524(427768gas@12548091wei)]
2026-12-04T00:16:54Z SENT [arm #1] 0x535eb5d3932eb0218a6f8cc7f48a54d6175f25453d50f272920094d378ae9482 (gas used 167768)
2026-12-04T00:16:55Z SENT [approve] 0x4f551a41d469c460324b244b5fe8fdfe444450a6896abd2594e2e4aecc3bae54 (gas used 55437)
2026-12-04T00:16:56Z SENT [repay #1] 0xaf9d4a5914165a0c05d97b9adc371fa81ce238686ec7bd6a960b8be2d3499449 (gas used 157948)
Repay log ok: user 0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266, repayer 0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc, amount 1000000
2026-12-04T00:16:56Z waiting up to 120 s for BountyPaid on guard #1 (Reactive callback)
2026-12-04T00:16:59Z PAID guard #1 to us, 3 s after the repay; token balance 5000000 -> 5020000 (repaid 1000000, received 1020000)
2026-12-04T00:16:59Z skip: guard #2 owner 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 HF 1.7855 line 1.2500: healthy, nothing to do
2026-12-04T00:16:59Z check rc=0 escrow=0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be chain=8453 ids_scanned=2 actionable=1 mode=send
```

## 5. Checks (all passed)
- Repay log of 0xaf9d4a5914165a0c05d97b9adc371fa81ce238686ec7bd6a960b8be2d3499449: reserve USDC, user = owner, repayer = rescuer, amount 1000000.
- A forged settleProof (not from the callback proxy) reverted.
- Rescuer USDC 5000000 -> 5020000 units: **+20000 net (0.02 USDC tip; the 1 USDC repay came back)**, paid in the escrow's BountyPaid.
- Guard #1 status 2 (paid, winner = rescuer). Guard #2 status 1 (open) and never armed: the unprofitable guard was left alone.
- Owner debt $2.99923211 -> $1.99948874 (USD, Aave base units); owner HF 1.1903 -> 1.7855.
- Watchdog: a looping rescuer whose RPC died logged `check rc=1` and exited 3 after MAX_FAILS=2 failed passes:
    2026-12-04T00:16:59Z check rc=0 escrow=0xaA0d99B591FFF47e52A9323C9341efEA25AA70Be chain=8453 ids_scanned=2 actionable=0 mode=dry-run
    2026-12-04T00:17:04Z check rc=1 failed pass (1/2 consecutive)
    2026-12-04T00:17:09Z check rc=1 failed pass (2/2 consecutive)
    2026-12-04T00:17:09Z watchdog: 2 failed passes in a row, exiting 3

What this does not prove: that the Reactive Network delivers the callback (played here as the proxy; the live guard #1 on
3 Dec was paid 57 s after a real repay), and that anyone besides us will run a rescuer.

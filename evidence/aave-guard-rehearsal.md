# Aave Guard rehearsal (local anvil forks of Reactive mainnet 1597 and Base 8453, Base block 65754314)
Generated 2026-12-03 23:46:08Z by `script/aave_guard_rehearse.sh`. Nothing was sent to a real chain;
keys are anvil's public test keys. Every step is `script/aave_guard_run.sh <step> --send`, the same commands the operator runs.

- HF after `open`: 2.8007. Unarmed `repay --send` refused by the script (control). `arm` then `repay`: Aave Repay log = (USDC, owner, second wallet, 1000000).
- Callback played as Base's callback proxy: forged sender reverted, owner-named callback skipped (self repay), repayer paid 1.02 USDC.
- `unwind`: operator debt back to 0, WETH withdrawn.

| Step | gas used (fork) | Base fee at live gas price |
|---|---|---|
| deploy reactive | 2,701,301 | (Reactive, 100 gwei: 0.27013 REACT) |
| deploy escrow | 3,450,147 | 0.000020701 ETH |
| linkEscrow | 118,518 | (Reactive, 100 gwei: 0.01185 REACT) |
| setBurnRate | 89,901 | (Reactive, 100 gwei: 0.00899 REACT) |
| setEventCap | 30,411 | (Reactive, 100 gwei: 0.00304 REACT) |
| wrap ETH | 44,866 | 0.000000269 ETH |
| approve WETH | 46,043 | 0.000000276 ETH |
| supply WETH | 184,757 | 0.000001109 ETH |
| borrow USDC | 277,411 | 0.000001664 ETH |
| approve USDC | 55,437 | 0.000000333 ETH |
| postGuardToken | 528,054 | 0.000003168 ETH |
| arm | 182,872 | 0.000001097 ETH |
| approve USDC | 55,437 | 0.000000333 ETH |
| repay on behalf | 157,948 | 0.000000948 ETH |
| approve USDC | 55,437 | 0.000000333 ETH |
| repay own debt | 168,394 | 0.000001010 ETH |
| withdraw WETH | 173,577 | 0.000001041 ETH |
| payout callback settleProof (billed to the escrow float) | 92,684 | 0.000000556 ETH |

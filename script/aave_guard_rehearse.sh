#!/usr/bin/env bash
# Rehearse script/aave_guard_run.sh with --send on LOCAL anvil forks of Reactive mainnet (1597) and Base (8453).
# Nothing reaches a real chain: both forks listen on 127.0.0.1, the keys are anvil's public test keys #0 (operator) and #1
# (second wallet). It runs deploy, open, post, arm, repay, unwind exactly as the operator will, then plays the callback the
# Reactive Network would send for the fork's real Aave Repay (the ReactVM does not run on a fork) and checks the payout.
# Output: evidence/aave-guard-rehearsal.md. Exit 0 only if every check passed.
set -euo pipefail
cd "$(dirname "$0")/.."
RN_UP=${RN_UP:-https://mainnet-rpc.rnk.dev/}; BASE_UP=${BASE_UP:-https://mainnet.base.org}
PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068
POOL=0xA238Dd80C259a72e81d7e4664a9801593F98d1c5
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
REPAY_T0=$(cast keccak 'Repay(address,address,address,uint256,bool)')
W=$(mktemp -d "${TMPDIR:-/tmp}/hs-guard.XXXXXX")
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$W"; }
trap cleanup EXIT
fail() { echo "REHEARSAL FAILED: $*"; exit 1; }
num() { awk '{print $1}'; }

anvil --silent --port 8571 --chain-id 1597 --fork-url $RN_UP >"$W/rn.log" 2>&1 & PIDS+=($!)
anvil --silent --port 8572 --chain-id 8453 --fork-url $BASE_UP >"$W/base.log" 2>&1 & PIDS+=($!)
for p in 8571 8572; do for i in $(seq 60); do cast chain-id --rpc-url http://127.0.0.1:$p >/dev/null 2>&1 && break; sleep 1; done; done
export LOG_BLOCKS=10 HS_REHEARSAL=1 RN_RPC=http://127.0.0.1:8571 BASE_RPC=http://127.0.0.1:8572 REHEARSAL_LOG="$W/log.md" REHEARSAL_OUT="$W/dep.json"
export HS_MAIN_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80      # anvil test key #0 (public)
export HS_REPAYER_KEY=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d   # anvil test key #1 (public)
ME=$(cast wallet address --private-key $HS_MAIN_KEY); HELPER=$(cast wallet address --private-key $HS_REPAYER_KEY)
FORK_BLOCK=$(cast block-number --rpc-url $BASE_RPC)
usdc() { cast call --rpc-url $BASE_RPC $USDC 'balanceOf(address)(uint256)' $1 | num; }
setusdc() { cast rpc --rpc-url $BASE_RPC anvil_setStorageAt $USDC "$(cast index address $1 9)" 0x$(printf '%064x' $2) >/dev/null; [ "$(usdc $1)" = $2 ] || fail "could not set USDC for $1"; }
setusdc $ME 1100000      # what the operator holds on mainnet today (1.1 USDC)
setusdc $HELPER 3000000  # the second wallet: 3 USDC to repay with
run() { echo "### $*"; ./script/aave_guard_run.sh "$@" | tee -a "$W/run.out"; }

run plan
run deploy --send
RX=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['reactive'])" "$W/dep.json")
ESC=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['escrow'])" "$W/dep.json")
[ "$(cast call --rpc-url $RN_RPC $RX 'escrow()(address)')" = "$ESC" ] || fail "reactive not linked"
[ "$(cast call --rpc-url $RN_RPC $RX 'maxEventsPerWindow()(uint256)' | num)" = 3 ] || fail "event cap not set"
run open --send
HF0=$(cast call --rpc-url $BASE_RPC $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' $ME | sed -n 6p | num)
python3 -I -c "import sys;h=int(sys.argv[1]);sys.exit(0 if 1.5e18<h<4e18 else 1)" "$HF0" || fail "unexpected HF after open: $HF0"
run post --send
ID=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['guard_id'])" "$W/dep.json")
[ "$(cast call --rpc-url $BASE_RPC $ESC 'guards(uint256)(address,address,uint256,uint256)' $ID | sed -n 2p)" = "$ME" ] || fail "guard owner mismatch"
# positive control: the repay step refuses to send while the guard is unarmed
if ./script/aave_guard_run.sh repay --send > "$W/unarmed.out" 2>&1; then fail "repay --send went ahead on an unarmed guard"; fi
grep -q "not armed" "$W/unarmed.out" || fail "unarmed repay refused for the wrong reason"
run arm --send
H_BEFORE=$(usdc $HELPER)
run repay --send
REPAY_TX=$(grep -F '[repay on behalf]' "$W/log.md" | tail -1 | grep -oE '0x[0-9a-f]{64}')
[ ${#REPAY_TX} = 66 ] || fail "no repay tx hash in the log"
# the real Aave Repay log of that tx, field by field
read -r T1 T2 T3 AMT < <(cast receipt --rpc-url $BASE_RPC $REPAY_TX --json | python3 -I -c "
import json,sys
r=json.load(sys.stdin); L=[l for l in r['logs'] if l['address'].lower()=='$POOL'.lower() and l['topics'][0]=='$REPAY_T0']
assert len(L)==1, len(L); l=L[0]
print('0x'+l['topics'][1][-40:], '0x'+l['topics'][2][-40:], '0x'+l['topics'][3][-40:], int(l['data'][2:66],16))")
[ "${T1,,}" = "${USDC,,}" ] && [ "${T2,,}" = "${ME,,}" ] && [ "${T3,,}" = "${HELPER,,}" ] && [ "$AMT" = 1000000 ] || fail "Repay fields: reserve $T1 user $T2 repayer $T3 amount $AMT"
# the callback the Reactive Network sends for it (react() -> settleProof via Base's callback proxy)
cast rpc --rpc-url $BASE_RPC anvil_impersonateAccount $PROXY >/dev/null
cast rpc --rpc-url $BASE_RPC anvil_setBalance $PROXY 0xDE0B6B3A7640000 >/dev/null
# controls first: a forged callback (not the proxy) reverts; a proxy callback naming the owner is skipped ("self repay")
if cast send --rpc-url $BASE_RPC --private-key $HS_REPAYER_KEY $ESC 'settleProof(address,uint256,address,bytes32)' $RX $ID $HELPER $REPAY_TX >/dev/null 2>&1; then fail "forged callback accepted"; fi
cast send --rpc-url $BASE_RPC --unlocked --from $PROXY $ESC 'settleProof(address,uint256,address,bytes32)' $RX $ID $ME $REPAY_TX >/dev/null
[ "$(cast call --rpc-url $BASE_RPC $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $ID | sed -n 4p)" = 1 ] || fail "self-repay callback paid"
SETTLE=$(cast send --rpc-url $BASE_RPC --unlocked --from $PROXY $ESC 'settleProof(address,uint256,address,bytes32)' $RX $ID $HELPER $REPAY_TX --json | python3 -I -c "import json,sys;print(int(json.load(sys.stdin)['gasUsed'],16))")
ST=$(cast call --rpc-url $BASE_RPC $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $ID | sed -n 4p)
PAID=$(( $(usdc $HELPER) - H_BEFORE + 1000000 ))   # + the 1 USDC it spent on the repay
[ "$ST" = 2 ] && [ "$PAID" = 1020000 ] || fail "payout: status $ST, paid $PAID"
run status
run unwind --send
DEBT=$(cast call --rpc-url $BASE_RPC $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' $ME | sed -n 2p | num)
[ "$DEBT" = 0 ] || fail "debt left after unwind: $DEBT"

# measured gas -> live cost
python3 -I - "$W/log.md" "$(cast gas-price --rpc-url $BASE_UP)" "$SETTLE" "$FORK_BLOCK" "$HF0" <<'PY'
import re, sys, datetime
log, gp, settle, blk, hf0 = open(sys.argv[1]).read(), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
rows = re.findall(r"\[([^\]]+)\] (0x[0-9a-f]{64}) \(gas used (\d+)\)", log)
if not rows: raise SystemExit("no gas rows: cost table would be blind")
md = [f"# Aave Guard rehearsal (local anvil forks of Reactive mainnet 1597 and Base 8453, Base block {blk})",
      f"Generated {datetime.datetime.now(datetime.timezone.utc):%Y-%m-%d %H:%M:%SZ} by `script/aave_guard_rehearse.sh`. Nothing was sent to a real chain;",
      "keys are anvil's public test keys. Every step is `script/aave_guard_run.sh <step> --send`, the same commands the operator runs.",
      "", f"- HF after `open`: {hf0/1e18:.4f}. Unarmed `repay --send` refused by the script (control). `arm` then `repay`: Aave Repay log = (USDC, owner, second wallet, 1000000).",
      "- Callback played as Base's callback proxy: forged sender reverted, owner-named callback skipped (self repay), repayer paid 1.02 USDC.",
      "- `unwind`: operator debt back to 0, WETH withdrawn.", "",
      "| Step | gas used (fork) | Base fee at live gas price |", "|---|---|---|"]
for label, h, g in rows:
    md.append(f"| {label} | {int(g):,} | {'(Reactive, 100 gwei: ' + format(int(g)*100e9/1e18, '.5f') + ' REACT)' if label in ('linkEscrow','setBurnRate','setEventCap','deploy reactive') else format(int(g)*gp/1e18, '.9f') + ' ETH'} |")
md.append(f"| payout callback settleProof (billed to the escrow float) | {settle:,} | {settle*gp/1e18:.9f} ETH |")
open("evidence/aave-guard-rehearsal.md", "w").write("\n".join(md) + "\n")
print("\n".join(md))
PY
echo "REHEARSAL OK"

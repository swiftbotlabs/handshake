#!/usr/bin/env bash
# Rehearse script/rescuer.sh end to end on LOCAL anvil forks of Reactive mainnet (1597) and Base (8453).
# Nothing reaches a real chain; keys are anvil's public test keys: #0 = position owner (operator), #2 = an outside rescuer
# that has never touched Handshake. Same pattern as script/aave_guard_rehearse.sh:
#   1 the operator deploys, opens a position at HF ~1.40 and posts two guards with line 1.25 through aave_guard_run.sh:
#     #1 pays 1.02 USDC for a 1 USDC repay (profitable), #2 pays 1.00 USDC for a 1 USDC repay (no tip: a control)
#   2 control: while HF > 1.25 the rescuer in --send mode sends nothing
#   3 ETH falls 15% on the fork (the Aave oracle's WETH source is etched with a mock feed; local fork only) -> HF < 1.25
#   4 the rescuer's dry run says it would act on #1 and skips #2 as unprofitable
#   5 rescuer --send --once: arm(1), approve, repay(USDC, 1, 2, owner); meanwhile this script plays the callback the
#     Reactive Network sends for that real Repay log (settleProof via Base's callback proxy) -> the rescuer sees BountyPaid
#   6 checks: rescuer USDC +0.02 net, guard #1 paid to the rescuer, guard #2 untouched and never armed, owner debt -1 USDC
#   7 watchdog control: the rescuer loop exits 3 after MAX_FAILS failed passes when its RPC dies
# Output: evidence/rescuer-rehearsal.md. Exit 0 only if every check passed.
set -euo pipefail
cd "$(dirname "$0")/.."
RN_UP=${RN_UP:-https://mainnet-rpc.rnk.dev/}; BASE_UP=${BASE_UP:-https://mainnet.base.org}
PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068
POOL=0xA238Dd80C259a72e81d7e4664a9801593F98d1c5
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
WETH=0x4200000000000000000000000000000000000006
REPAY_T0=$(cast keccak 'Repay(address,address,address,uint256,bool)')
W=$(mktemp -d "${TMPDIR:-/tmp}/hs-rescuer-reh.XXXXXX")
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$W"; }
trap cleanup EXIT
fail() { echo "RESCUER REHEARSAL FAILED: $*"; exit 1; }
num() { awk '{print $1}'; }
anvil --silent --port 8581 --chain-id 1597 --fork-url $RN_UP >"$W/rn.log" 2>&1 & PIDS+=($!)
LIVE_GP=$(cast gas-price --rpc-url $BASE_UP)   # Base's live gas price; anvil's default (~1 gwei) is ~60x it and makes a 2% tip unprofitable
anvil --silent --port 8582 --chain-id 8453 --fork-url $BASE_UP --base-fee $LIVE_GP --disable-min-priority-fee >"$W/base.log" 2>&1 & BASE_PID=$!; PIDS+=($BASE_PID)
for p in 8581 8582; do for i in $(seq 60); do cast chain-id --rpc-url http://127.0.0.1:$p >/dev/null 2>&1 && break; sleep 1; done; done
export LOG_BLOCKS=10 HS_REHEARSAL=1 RN_RPC=http://127.0.0.1:8581 BASE_RPC=http://127.0.0.1:8582 REHEARSAL_LOG="$W/log.md" REHEARSAL_OUT="$W/dep.json"
export HS_MAIN_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80   # anvil test key #0 (public)
RESCUER_KEY_PUB=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a      # anvil test key #2 (public)
ME=$(cast wallet address --private-key $HS_MAIN_KEY); RS=$(cast wallet address --private-key $RESCUER_KEY_PUB)
FORK_BLOCK=$(cast block-number --rpc-url $BASE_RPC)
usdc() { cast call --rpc-url $BASE_RPC $USDC 'balanceOf(address)(uint256)' $1 | num; }
setusdc() { cast rpc --rpc-url $BASE_RPC anvil_setStorageAt $USDC "$(cast index address $1 9)" 0x$(printf '%064x' $2) >/dev/null; [ "$(usdc $1)" = $2 ] || fail "could not set USDC for $1"; }
hf() { cast call --rpc-url $BASE_RPC $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' $1 | sed -n 6p | num; }
debt() { cast call --rpc-url $BASE_RPC $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' $1 | sed -n 2p | num; }
status_of() { cast call --rpc-url $BASE_RPC $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $1 | sed -n 4p; }
armed_of() { cast call --rpc-url $BASE_RPC $ESC 'guards(uint256)(address,address,uint256,uint256)' $1 | sed -n 4p | num; }
OUT="$W/evidence.md"; : > "$OUT"
log() { echo "$*" | tee -a "$OUT"; }
block() { log '```'; tee -a "$OUT"; log '```'; }

setusdc $ME 1100000      # as the operator held on mainnet (1.1 USDC)
setusdc $RS 5000000      # the outside rescuer: 5 USDC of its own
export MAX_HF=1250000000000000000 BORROW_UNITS=3000000   # line HF 1.25; $5 WETH against 3 USDC is HF ~1.40
./script/aave_guard_run.sh deploy --send > "$W/deploy.out"
ESC=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['escrow'])" "$W/dep.json")
./script/aave_guard_run.sh open --send > "$W/open.out"
HF0=$(hf $ME)
python3 -I -c "import sys;h=int(sys.argv[1]);sys.exit(0 if 1.3e18<h<1.5e18 else 1)" "$HF0" || fail "unexpected HF after open: $HF0"
./script/aave_guard_run.sh post --send > "$W/post1.out"
BOUNTY_UNITS=1000000 ./script/aave_guard_run.sh post --send > "$W/post2.out"
[ "$(cast call --rpc-url $BASE_RPC $ESC 'nextId()(uint256)' | num)" = 3 ] || fail "expected guards #1 and #2"

log "# Rescuer rehearsal: an outside wallet rescues a guarded Aave position (local anvil forks)"
log ""
log "Generated $(date -u +%FT%TZ) by \`script/rescuer_rehearse.sh\` on local anvil forks of Reactive mainnet (1597) and Base (8453),"
log "Base fork block $FORK_BLOCK. Nothing was sent to a real chain. Keys: anvil's public test keys (#0 owner $ME, #2 rescuer $RS)."
log ""
log "Setup (\`aave_guard_run.sh deploy/open/post --send\`): escrow $ESC; owner HF $(python3 -I -c "print(f'{$HF0/1e18:.4f}')") after open;"
log "guard #1 = 1.02 USDC for a repay >= 1 USDC while HF < 1.25; guard #2 = 1.00 USDC for the same repay (no tip, the unprofitable control)."
log ""
RUN=(./script/rescuer.sh --rpc $BASE_RPC --escrow $ESC)

# 2 control: healthy position, --send must send nothing
N0=$(cast nonce --rpc-url $BASE_RPC $RS)
log "## 1. Healthy position: \`rescuer.sh --send --once\` sends nothing"
RESCUER_KEY=$RESCUER_KEY_PUB "${RUN[@]}" --send --once 2>&1 | block
[ "$(cast nonce --rpc-url $BASE_RPC $RS)" = "$N0" ] || fail "rescuer sent a tx while the position was healthy"
grep -q "healthy, nothing to do" "$OUT" || fail "healthy control: no 'healthy' line"

# 3 ETH falls 15% on the fork
SRC=$(cast call --rpc-url $BASE_RPC "$(cast call --rpc-url $BASE_RPC "$(cast call --rpc-url $BASE_RPC $POOL 'ADDRESSES_PROVIDER()(address)')" 'getPriceOracle()(address)')" 'getSourceOfAsset(address)(address)' $WETH)
ORA=$(cast call --rpc-url $BASE_RPC "$(cast call --rpc-url $BASE_RPC $POOL 'ADDRESSES_PROVIDER()(address)')" 'getPriceOracle()(address)')
P0=$(cast call --rpc-url $BASE_RPC $ORA 'getAssetPrice(address)(uint256)' $WETH | num)
P1=$(( P0 * 85 / 100 ))
cast rpc --rpc-url $BASE_RPC anvil_setCode $SRC "$(forge inspect test/mocks/MockPriceFeed.sol:MockPriceFeed deployedBytecode)" >/dev/null
cast rpc --rpc-url $BASE_RPC anvil_setStorageAt $SRC 0x0 0x$(printf '%064x' $P1) >/dev/null
[ "$(cast call --rpc-url $BASE_RPC $ORA 'getAssetPrice(address)(uint256)' $WETH | num)" = $P1 ] || fail "price drop not applied"
HF1=$(hf $ME)
python3 -I -c "import sys;sys.exit(0 if int(sys.argv[1])<1.25e18 else 1)" "$HF1" || fail "HF not under the line after the drop: $HF1"
log ""
log "## 2. ETH falls 15% on the fork"
log "Aave oracle WETH price $(python3 -I -c "print(f'{$P0/1e8:,.2f}')") -> $(python3 -I -c "print(f'{$P1/1e8:,.2f}')") USD (the oracle's WETH source $SRC etched with \`test/mocks/MockPriceFeed.sol\`, local fork only)."
log "Owner HF $(python3 -I -c "print(f'{$HF0/1e18:.4f}')") -> $(python3 -I -c "print(f'{$HF1/1e18:.4f}')"), under the 1.25 line."

# 4 dry run
log ""
log "## 3. Dry run (default): what it would send and the expected profit"
"${RUN[@]}" --once --as $RS 2>&1 | block
grep -q "DRY-RUN would act: guard #1 " "$OUT" || fail "dry run did not plan guard #1"
grep -q "guard #2 .*unprofitable" "$OUT" || fail "dry run did not skip guard #2 as unprofitable"
[ "$(cast nonce --rpc-url $BASE_RPC $RS)" = "$N0" ] || fail "dry run sent a tx"
# positive control for the profit gate: switched off (MIN_PROFIT_USD=-1), the same dry run would also act on the no-tip guard #2
MIN_PROFIT_USD=-1 "${RUN[@]}" --once --as $RS --ids 2 > "$W/gateoff.out" 2>&1
grep -q "DRY-RUN would act: guard #2 " "$W/gateoff.out" || { cat "$W/gateoff.out"; fail "profit-gate control: gate off did not act on #2"; }
log "Profit-gate control: with the gate switched off (\`MIN_PROFIT_USD=-1 --ids 2\`) the dry run would act on guard #2 too:"
grep -o 'DRY-RUN would act: guard #2 .*' "$W/gateoff.out" | cut -c1-60 | sed 's/^/    /;s/$/.../' | tee -a "$OUT"

# 5 act, while this script plays the Reactive callback for the real Repay log
B1=$(usdc $RS); D1=$(debt $ME)
RESCUER_KEY=$RESCUER_KEY_PUB WAIT_S=120 "${RUN[@]}" --send --once > "$W/act.out" 2>&1 & ACT_PID=$!
for i in $(seq 120); do grep -q 'SENT \[repay #1\]' "$W/act.out" && break; kill -0 $ACT_PID 2>/dev/null || break; sleep 1; done
REPAY_TX=$(grep -F 'SENT [repay #1]' "$W/act.out" | grep -oE '0x[0-9a-f]{64}' | head -1) || true
[ ${#REPAY_TX} = 66 ] || { cat "$W/act.out"; fail "rescuer did not repay"; }
read -r T1 T2 T3 AMT < <(cast receipt --rpc-url $BASE_RPC $REPAY_TX --json | python3 -I -c "
import json,sys
r=json.load(sys.stdin); L=[l for l in r['logs'] if l['address'].lower()=='$POOL'.lower() and l['topics'][0]=='$REPAY_T0']
assert len(L)==1, len(L); l=L[0]
print('0x'+l['topics'][1][-40:], '0x'+l['topics'][2][-40:], '0x'+l['topics'][3][-40:], int(l['data'][2:66],16))")
[ "${T1,,}" = "${USDC,,}" ] && [ "${T2,,}" = "${ME,,}" ] && [ "${T3,,}" = "${RS,,}" ] && [ "$AMT" = 1000000 ] || fail "Repay fields: $T1 $T2 $T3 $AMT"
RX=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['reactive'])" "$W/dep.json")
cast rpc --rpc-url $BASE_RPC anvil_impersonateAccount $PROXY >/dev/null
cast rpc --rpc-url $BASE_RPC anvil_setBalance $PROXY 0xDE0B6B3A7640000 >/dev/null
# the callback the reactive contract requests for that log: settleProof(rvm, id, topic3 = repayer, txHash), via Base's proxy
if cast send --rpc-url $BASE_RPC --private-key $RESCUER_KEY_PUB $ESC 'settleProof(address,uint256,address,bytes32)' $RX 1 $RS $REPAY_TX >/dev/null 2>&1; then fail "forged callback accepted"; fi
cast send --rpc-url $BASE_RPC --unlocked --from $PROXY $ESC 'settleProof(address,uint256,address,bytes32)' $RX 1 $T3 $REPAY_TX >/dev/null
wait $ACT_PID || { cat "$W/act.out"; fail "rescuer --send exited non-zero"; }
log ""
log "## 4. \`rescuer.sh --send --once\` (rescuer = anvil key #2); the callback for its real Repay log is played as Base's callback proxy"
block < "$W/act.out"
grep -q "PAID guard #1 to us" "$W/act.out" || fail "rescuer did not see its payout"
B2=$(usdc $RS); D2=$(debt $ME)
[ $((B2 - B1)) = 20000 ] || fail "rescuer net USDC change $((B2 - B1)), expected +20000"
[ "$(status_of 1)" = 2 ] && [ "$(status_of 2)" = 1 ] && [ "$(armed_of 2)" = 0 ] || fail "guard states: #1 $(status_of 1), #2 $(status_of 2) armed $(armed_of 2)"
HF2=$(hf $ME)
log ""
log "## 5. Checks (all passed)"
log "- Repay log of $REPAY_TX: reserve USDC, user = owner, repayer = rescuer, amount 1000000."
log "- A forged settleProof (not from the callback proxy) reverted."
log "- Rescuer USDC $B1 -> $B2 units: **+$((B2 - B1)) net (0.02 USDC tip; the 1 USDC repay came back)**, paid in the escrow's BountyPaid."
log "- Guard #1 status 2 (paid, winner = rescuer). Guard #2 status 1 (open) and never armed: the unprofitable guard was left alone."
log "- Owner debt \$$(python3 -I -c "print($D1/1e8)") -> \$$(python3 -I -c "print($D2/1e8)") (USD, Aave base units); owner HF $(python3 -I -c "print(f'{$HF1/1e18:.4f}')") -> $(python3 -I -c "print(f'{$HF2/1e18:.4f}')")."

# 7 watchdog control: kill the fork under a looping rescuer; it must exit 3 after MAX_FAILS failed passes
MAX_FAILS=2 "${RUN[@]}" --interval 5 > "$W/wd.out" 2>&1 & WD=$!
for i in $(seq 30); do grep -q 'check rc=0' "$W/wd.out" && break; sleep 1; done
kill $BASE_PID; wait $BASE_PID 2>/dev/null || true
RC=0; for i in $(seq 60); do kill -0 $WD 2>/dev/null || break; sleep 1; done
wait $WD || RC=$?
[ "$RC" = 3 ] || { cat "$W/wd.out"; fail "watchdog: rescuer exit $RC, expected 3"; }
log "- Watchdog: a looping rescuer whose RPC died logged \`check rc=1\` and exited 3 after MAX_FAILS=2 failed passes:"
grep -E 'check rc=|watchdog' "$W/wd.out" | sed 's/^/    /' | tee -a "$OUT"
log ""
log "What this does not prove: that the Reactive Network delivers the callback (played here as the proxy; the live guard #1 on"
log "3 Dec was paid 57 s after a real repay), and that anyone besides us will run a rescuer."
cp "$OUT" evidence/rescuer-rehearsal.md
echo "RESCUER REHEARSAL OK"

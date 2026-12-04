#!/usr/bin/env bash
# Handshake Aave Guard RESCUER: anyone can run this with their own key and earn the guard tips.
#
# It reads every open guard bounty from a HandshakeEscrow (views only: nextId, guards, bounties, conditions, tokenOf),
# checks each protected owner's health factor on the Aave v3 Pool, and when HF < the guard's line and the bounty
# pays back more than the repay + gas, it calls arm(id), then approve + Pool.repay(reserve, R, 2, owner) from YOUR
# wallet, and waits for BountyPaid (the Reactive callback that pays you back R + the tip).
#
# DRY RUN BY DEFAULT: prints what it would send and the expected profit, sends nothing.
#   script/rescuer.sh                      dry run, loop every INTERVAL s (default 60)
#   script/rescuer.sh --once               dry run, one pass
#   script/rescuer.sh --send [--once]      act (needs a key: see below)
# Options: --escrow 0x..  --rpc URL  --interval S  --ids "1 2 3"  --wait S  --as 0x.. (dry-run wallet for balance checks)
# Env: RESCUER_ACCOUNT=<foundry keystore name> (+ ETH_PASSWORD / --password-file via RESCUER_PASSWORD_FILE), preferred;
#      or RESCUER_KEY=0x.. (passed to cast on its command line, so other local users can see it in ps: use the keystore on
#      shared machines). The key is never printed.
#      MIN_PROFIT_USD (default 0.005), REPAY_UNITS (default = the guard's minimum), MAX_IDS (default 200),
#      MAX_FAILS (default 5: consecutive failed passes before exit 3, so a supervisor can restart it), GAS_MULT (default 1.3).
#      RESCUER_LOG=/abs/path.log: also append ONE line per guard per check (UTC time, guard id, owner HF, line, action, rc),
#      plus start/exit lines; rotated to <path>.1 past RESCUER_LOG_MAX bytes (default 2000000). See script/rescuer_service.sh.
# Exit: 0 done (--once) | 2 bad input | 3 watchdog (MAX_FAILS failed passes) | 4 a send failed or reverted | 6 not paid in time
#
# Risks you take as a rescuer (read before --send): the payout comes from a Reactive Network callback a few seconds after
# your repay. If another rescuer's repay lands first, or the arm is older than 1 h when the callback lands, you are not paid
# and your repay simply reduced the owner's debt. The script re-checks status and arm freshness just before the repay.
set -euo pipefail
cd "$(dirname "$0")/.."

SEND=0; ONCE=0; INTERVAL=${INTERVAL:-60}; IDS=""; WAIT_S=${WAIT_S:-180}; AS=""
ESCROW=${ESCROW:-}; RPC=${BASE_RPC:-https://mainnet.base.org}
while [ $# -gt 0 ]; do
  case "$1" in
    --send) SEND=1;; --once) ONCE=1;;
    --escrow) ESCROW=${2:?}; shift;; --rpc) RPC=${2:?}; shift;; --interval) INTERVAL=${2:?}; shift;;
    --ids) IDS=${2:?}; shift;; --wait) WAIT_S=${2:?}; shift;; --as) AS=${2:?}; shift;;
    -h|--help) sed -n '2,29p' "$0"; exit 0;;
    *) echo "unknown option $1 (try --help)"; exit 2;;
  esac; shift
done
isaddr() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]]; }
isuint() { [[ "$1" =~ ^[0-9]{1,30}$ ]]; }
[ -n "$ESCROW" ] || ESCROW=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1])).get('escrow',''))" deployments-aave-guard.json 2>/dev/null || true)
isaddr "$ESCROW" || { echo "bad --escrow"; exit 2; }
[[ "$RPC" =~ ^https?://[A-Za-z0-9.:/_-]{1,200}$ ]] || { echo "bad --rpc"; exit 2; }
for v in "$INTERVAL" "$WAIT_S"; do isuint "$v" || { echo "bad number $v"; exit 2; }; done
[ "$INTERVAL" -ge 5 ] || { echo "--interval must be >= 5 s (be kind to public RPCs)"; exit 2; }
for i in $IDS; do isuint "$i" || { echo "bad id $i"; exit 2; }; done
MIN_PROFIT_USD=${MIN_PROFIT_USD:-0.005}; MAX_IDS=${MAX_IDS:-200}; MAX_FAILS=${MAX_FAILS:-5}; GAS_MULT=${GAS_MULT:-1.3}
[[ "$MIN_PROFIT_USD" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && [[ "$GAS_MULT" =~ ^[0-9]+(\.[0-9]+)?$ ]] && isuint "$MAX_IDS" && isuint "$MAX_FAILS" || { echo "bad numeric env"; exit 2; }
[ -z "${REPAY_UNITS:-}" ] || isuint "$REPAY_UNITS" || { echo "bad REPAY_UNITS"; exit 2; }
RLOG=${RESCUER_LOG:-}; RLOG_MAX=${RESCUER_LOG_MAX:-2000000}
if [ -n "$RLOG" ]; then
  [[ "$RLOG" =~ ^/[A-Za-z0-9._/-]{1,200}$ ]] && [[ "$RLOG" != *..* ]] && [ -d "$(dirname "$RLOG")" ] && [ ! -L "$RLOG" ] && isuint "$RLOG_MAX" \
    || { echo "bad RESCUER_LOG (absolute path in an existing directory, not a symlink) or RESCUER_LOG_MAX"; exit 2; }
fi
# one structured line per guard per check: logline <guard> <hf> <line> <action> <rc> [extra]
logline() {
  [ -n "$RLOG" ] || return 0
  [ "$(stat -c %s "$RLOG" 2>/dev/null || echo 0)" -le "$RLOG_MAX" ] || mv -f "$RLOG" "$RLOG.1" || true
  printf '%s guard=%s hf=%s line=%s action=%s rc=%s%s\n' "$(date -u +%FT%TZ)" "$1" "$2" "$3" "$4" "$5" "${6:+ $6}" >>"$RLOG" || true
}
EV_HF=-; EV_LINE=-; EV_ACTION=-; CUR_ID=-

REPAY_T0=$(cast keccak 'Repay(address,address,address,uint256,bool)')
ARM_WINDOW=3600; ARM_MARGIN=300   # re-arm when the last arm is older than 55 min (the callback must land inside 1 h)
CHAIN=$(cast chain-id --rpc-url "$RPC")
[ "$(cast code --rpc-url "$RPC" "$ESCROW")" != 0x ] || { echo "no contract at escrow $ESCROW"; exit 2; }

# ---- signer (only with --send)
SIGN=()
if [ $SEND = 1 ]; then
  if [ -n "${RESCUER_ACCOUNT:-}" ]; then
    [[ "$RESCUER_ACCOUNT" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { echo "bad RESCUER_ACCOUNT"; exit 2; }
    SIGN=(--account "$RESCUER_ACCOUNT"); [ -n "${RESCUER_PASSWORD_FILE:-}" ] && SIGN+=(--password-file "$RESCUER_PASSWORD_FILE")
    ME=$(cast wallet address "${SIGN[@]}")
  elif [ -n "${RESCUER_KEY:-}" ]; then
    [[ "$RESCUER_KEY" =~ ^0x[0-9a-fA-F]{64}$ ]] || { echo "RESCUER_KEY is not a 32-byte hex key"; exit 2; }
    SIGN=(--private-key "$RESCUER_KEY"); ME=$(cast wallet address --private-key "$RESCUER_KEY")
  else echo "--send needs RESCUER_ACCOUNT (keystore) or RESCUER_KEY"; exit 2; fi
else
  ME=${AS:-0x000000000000000000000000000000000000dEaD}
fi
isaddr "$ME" || { echo "bad rescuer address"; exit 2; }
logline - - - start 0 "mode=$([ $SEND = 1 ] && echo send || echo dry-run) rescuer=$ME escrow=$ESCROW chain=$CHAIN interval=$INTERVAL min_profit_usd=$MIN_PROFIT_USD"

ts() { date -u +%FT%TZ; }
num() { awk '{print $1}'; }   # cast prints "123 [1.23e2]"
call() { cast call --rpc-url "$RPC" "$@"; }
# one send; prints "hash gasUsed" or fails (exit 4) on a send error or a reverted receipt
send() {
  local label=$1; shift
  local r; r=$(cast send --rpc-url "$RPC" "${SIGN[@]}" "$@" --json 2>"$TMPD/err") || { echo "$(ts) STOP [$label] send failed: $(head -c 300 "$TMPD/err")"; logline "${CUR_ID:--}" "$EV_HF" "$EV_LINE" send-failed 4; exit 4; }
  read -r H ST GU < <(python3 -I -c "import json,sys;r=json.load(sys.stdin);print(r['transactionHash'], r['status'], int(r['gasUsed'],16))" <<<"$r")
  [ "$ST" = 0x1 ] || [ "$ST" = 1 ] || { echo "$(ts) STOP [$label] reverted: $H"; logline "${CUR_ID:--}" "$EV_HF" "$EV_LINE" reverted 4 "tx=$H"; exit 4; }
  echo "$(ts) SENT [$label] $H (gas used $GU)"
}
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/hs-rescuer.XXXXXX"); trap 'rm -rf "$TMPD"' EXIT

ORACLE=""
# usd8 <token>: Aave oracle price (8 decimals); empty if the token is not priced by this pool's oracle
usd8() { call "$ORACLE" 'getAssetPrice(address)(uint256)' "$1" 2>/dev/null | num || true; }

# evaluate one guard; sets PLAN (one line) and ACT=1 when it should be rescued now
evaluate() {
  local id=$1; ACT=0; NEED_ARM=0; EV_HF=-; EV_LINE=-; EV_ACTION=read-error
  local G B C
  G=$(call "$ESCROW" 'guards(uint256)(address,address,uint256,uint256)' "$id") || return 1
  POOL=$(sed -n 1p <<<"$G"); USER=$(sed -n 2p <<<"$G"); LINE=$(sed -n 3p <<<"$G" | num); ARMED=$(sed -n 4p <<<"$G" | num)
  if [ "$USER" = 0x0000000000000000000000000000000000000000 ]; then PLAN="not a guard"; EV_ACTION=not-a-guard; return 0; fi
  isuint "$LINE" && EV_LINE=$(python3 -I -c "import sys;print(f'{int(sys.argv[1])/1e18:.4f}')" "$LINE")
  if [ "$POOL" = 0x0000000000000000000000000000000000000000 ]; then PLAN="ungated guard (no health-factor line): skipped"; EV_ACTION=skip-ungated; return 0; fi
  B=$(call "$ESCROW" 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' "$id") || return 1
  local status deadline now; status=$(sed -n 4p <<<"$B"); deadline=$(sed -n 2p <<<"$B" | num); AMOUNT=$(sed -n 5p <<<"$B" | num)
  now=$(cast block --rpc-url "$RPC" latest -f timestamp) || return 1
  if [ "$status" != 1 ]; then PLAN="closed (status $status)"; EV_ACTION=closed; return 0; fi
  if [ "$deadline" -le $((now + 120)) ]; then PLAN="deadline too close"; EV_ACTION=deadline-too-close; return 0; fi
  C=$(call "$ESCROW" 'conditions(uint256)(uint256,address,uint256,bool,uint256,uint8,uint256)' "$id") || return 1
  local cchain emitter t0 m1 t1 wt; cchain=$(sed -n 1p <<<"$C" | num); emitter=$(sed -n 2p <<<"$C"); t0=$(sed -n 3p <<<"$C" | num)
  m1=$(sed -n 4p <<<"$C"); t1=$(sed -n 5p <<<"$C" | num); wt=$(sed -n 6p <<<"$C" | num); MINV=$(sed -n 7p <<<"$C" | num)
  # only guards whose proof is exactly "Aave Repay on this pool, reserve pinned, repayer = msg.sender (topic3)" are safe to act on
  if [ "$cchain" != "$CHAIN" ] || [ "${emitter,,}" != "${POOL,,}" ] || [ "$(cast to-hex "$t0")" != "$(cast to-hex "$REPAY_T0")" ] || [ "$m1" != true ] || [ "$wt" != 3 ]; then
    PLAN="condition is not 'Repay on $POOL, reserve pinned, winner = repayer': skipped"; EV_ACTION=skip-condition; return 0; fi
  RESERVE=$(python3 -I -c "import sys;v=int(sys.argv[1]);assert v>>160==0;print('0x%040x'%v)" "$t1") || { PLAN="topic1 is not an address: skipped"; EV_ACTION=skip-condition; return 0; }
  TOKEN=$(call "$ESCROW" 'tokenOf(uint256)(address)' "$id") || return 1
  [ -n "$ORACLE" ] || ORACLE=$(call "$(call "$POOL" 'ADDRESSES_PROVIDER()(address)')" 'getPriceOracle()(address)') || return 1
  local A; A=$(call "$POOL" 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' "$USER") || return 1
  HF=$(sed -n 6p <<<"$A" | num)
  local hftxt; hftxt=$(python3 -I -c "import sys;v=int(sys.argv[1]);print('none' if v>2**200 else f'{v/1e18:.4f}')" "$HF") || return 1
  EV_HF=$hftxt
  local head_="guard #$id owner $USER HF $hftxt line $EV_LINE"
  if python3 -I -c "import sys;sys.exit(0 if int(sys.argv[1])>=int(sys.argv[2]) else 1)" "$HF" "$LINE"; then PLAN="$head_: healthy, nothing to do"; EV_ACTION=healthy; return 0; fi
  R=${REPAY_UNITS:-$MINV}; [ "$R" -ge "$MINV" ] || R=$MINV
  local vdebt debt bal ptok pres peth dtok dres gp gas
  vdebt=$(call "$POOL" 'getReserveVariableDebtToken(address)(address)' "$RESERVE") || return 1
  debt=$(call "$vdebt" 'balanceOf(address)(uint256)' "$USER" | num) || return 1
  bal=$(call "$RESERVE" 'balanceOf(address)(uint256)' "$ME" | num) || return 1
  ptok=$(usd8 "$TOKEN"); pres=$(usd8 "$RESERVE"); peth=$(usd8 0x4200000000000000000000000000000000000006)
  dtok=$(call "$TOKEN" 'decimals()(uint8)' | num) || return 1; dres=$(call "$RESERVE" 'decimals()(uint8)' | num) || return 1
  gp=$(cast gas-price --rpc-url "$RPC") || return 1
  if [ $((ARMED + ARM_WINDOW - ARM_MARGIN)) -gt "$now" ]; then NEED_ARM=0; else NEED_ARM=1; fi
  # gas: arm is estimated live (it must not revert now); approve + repay use measured fork figures (repay can't be estimated before approve)
  local garm=0; if [ $NEED_ARM = 1 ]; then garm=$(cast estimate --rpc-url "$RPC" --from "$ME" "$ESCROW" 'arm(uint256)' "$id" 2>/dev/null) || { PLAN="$head_: arm() would revert now: skipped"; EV_ACTION=arm-would-revert; return 0; }; fi
  gas=$((garm + 60000 + 200000))
  # profit in USD (Aave oracle, 8 decimals): bounty - repay - gas*GAS_MULT. L2 gas only; Base's L1 data fee adds well under a cent.
  read -r OK PROFIT DETAIL < <(python3 -I - "$AMOUNT" "$dtok" "${ptok:-0}" "$R" "$dres" "${pres:-0}" "$gas" "$gp" "${peth:-0}" "$GAS_MULT" "$MIN_PROFIT_USD" "$debt" "$bal" <<'PY'
import sys
amt, dt, pt, r, dr, pr, gas, gp, pe = map(int, sys.argv[1:10]); mult, minp = float(sys.argv[10]), float(sys.argv[11]); debt, bal = int(sys.argv[12]), int(sys.argv[13])
if not (pt and pr and pe): print("0 0 no-oracle-price"); sys.exit()
earn = amt / 10**dt * pt / 1e8; cost = r / 10**dr * pr / 1e8; g = gas * mult * gp / 1e18 * pe / 1e8
p = earn - cost - g
why = "ok" if p >= minp else "unprofitable"
if debt < r: why = "owner-debt-below-repay"
elif bal < r: why = "insufficient-balance" if why == "ok" else why
print(1 if why == "ok" else 0, f"{p:.6f}", f"{why}|bounty=${earn:.6f}|repay=${cost:.6f}|gas~${g:.6f}({gas}gas@{gp}wei)")
PY
)
  PLAN="$head_: repay $R units of $RESERVE (owner debt $debt), bounty $AMOUNT units of $TOKEN, arm needed $([ $NEED_ARM = 1 ] && echo yes || echo no); expected profit \$$PROFIT [${DETAIL//|/ }]"
  EV_ACTION=${DETAIL%%|*}
  [ "$OK" = 1 ] && { ACT=1; EV_ACTION=act; }
  return 0
}

rescue() {
  local id=$1
  if [ $NEED_ARM = 1 ]; then send "arm #$id" "$ESCROW" 'arm(uint256)' "$id"; fi
  send "approve" "$RESERVE" 'approve(address,uint256)' "$POOL" "$R"
  # last look before the money moves: still open, still armed (fresh), nobody paid yet
  local st armed now
  st=$(call "$ESCROW" 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' "$id" | sed -n 4p)
  armed=$(call "$ESCROW" 'guards(uint256)(address,address,uint256,uint256)' "$id" | sed -n 4p | num)
  now=$(cast block --rpc-url "$RPC" latest -f timestamp)
  if [ "$st" != 1 ] || [ $((armed + ARM_WINDOW - ARM_MARGIN)) -le "$now" ]; then
    echo "$(ts) ABORT guard #$id before repay: status $st, armedAt $armed (someone else was faster, or the arm went stale)"
    send "approve 0" "$RESERVE" 'approve(address,uint256)' "$POOL" 0; logline "$id" "$EV_HF" "$EV_LINE" aborted 0; return 0
  fi
  local before; before=$(call "$TOKEN" 'balanceOf(address)(uint256)' "$ME" | num)
  send "repay #$id" "$POOL" 'repay(address,uint256,uint256,address)' "$RESERVE" "$R" 2 "$USER"
  local rtx=$H
  # the real Repay log of our tx must name us as repayer and the owner as user, amount >= the minimum
  cast receipt --rpc-url "$RPC" "$rtx" --json | python3 -I -c "
import json,sys
r=json.load(sys.stdin); p,u,me,t0,minv=[a.lower() for a in sys.argv[1:5]]+[int(sys.argv[5])]
L=[l for l in r['logs'] if l['address'].lower()==p and l['topics'][0].lower()==t0]
assert len(L)==1, 'no Repay log'
l=L[0]; amt=int(l['data'][2:66],16)
assert '0x'+l['topics'][2][-40:]==u and '0x'+l['topics'][3][-40:]==me, 'Repay names someone else'
assert amt>=minv, f'repaid {amt} < minimum {minv}'
print(f'Repay log ok: user {u}, repayer {me}, amount {amt}')" "$POOL" "$USER" "$ME" "$REPAY_T0" "$MINV" || { echo "$(ts) STOP Repay log check failed for $rtx"; logline "$id" "$EV_HF" "$EV_LINE" repay-log-mismatch 4 "tx=$rtx"; exit 4; }
  echo "$(ts) waiting up to $WAIT_S s for BountyPaid on guard #$id (Reactive callback)"
  local t0; t0=$(date +%s)
  while :; do
    local b; b=$(call "$ESCROW" 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' "$id") || b=""
    if [ "$(sed -n 4p <<<"$b")" = 2 ]; then
      local w after; w=$(sed -n 6p <<<"$b"); after=$(call "$TOKEN" 'balanceOf(address)(uint256)' "$ME" | num)
      if [ "${w,,}" = "${ME,,}" ]; then echo "$(ts) PAID guard #$id to us, $(( $(date +%s) - t0 )) s after the repay; token balance $before -> $after (repaid $R, received $((after - before + R)))"
        logline "$id" "$EV_HF" "$EV_LINE" rescued 0 "tx=$rtx"
      else echo "$(ts) guard #$id was paid to $w, not us: our repay $rtx only reduced the owner's debt"
        logline "$id" "$EV_HF" "$EV_LINE" paid-to-other 0 "tx=$rtx"; fi
      return 0
    fi
    [ $(( $(date +%s) - t0 )) -ge "$WAIT_S" ] && { echo "$(ts) NOT PAID within $WAIT_S s (status $(sed -n 4p <<<"$b")); repay $rtx"; logline "$id" "$EV_HF" "$EV_LINE" not-paid 6 "tx=$rtx"; exit 6; }
    sleep 3
  done
}

pass() {
  local next ids n=0 act=0 logged=0
  next=$(call "$ESCROW" 'nextId()(uint256)' | num) || { logline - - - read-error 1 "what=nextId"; return 1; }
  if [ -n "$IDS" ]; then ids=$IDS; else ids=$(seq $(( next > MAX_IDS ? next - MAX_IDS : 1 )) $((next - 1))); fi
  for id in $ids; do
    [ "$id" -lt "$next" ] || continue
    n=$((n + 1))
    CUR_ID=$id
    evaluate "$id" || { logline "$id" "$EV_HF" "$EV_LINE" read-error 1; return 1; }
    case "$PLAN" in "not a guard"|"closed (status"*) continue;; esac
    logged=$((logged + 1))
    if [ "$ACT" = 1 ]; then
      act=$((act + 1))
      echo "$(ts) $([ $SEND = 1 ] && echo ACT || echo DRY-RUN would act): $PLAN"
      if [ $SEND = 0 ]; then
        logline "$id" "$EV_HF" "$EV_LINE" would-act 0 "profit_usd=$PROFIT"
        [ $NEED_ARM = 1 ] && echo "    would send: $ESCROW arm($id)   from $ME"
        echo "    would send: $RESERVE approve($POOL, $R)   from $ME"
        echo "    would send: $POOL repay($RESERVE, $R, 2, $USER)   from $ME"
      else rescue "$id"; fi
    else echo "$(ts) skip: $PLAN"; logline "$id" "$EV_HF" "$EV_LINE" "$EV_ACTION" 0; fi
  done
  [ "$logged" -gt 0 ] || logline - - - no-open-guard 0 "next_id=$next"
  echo "$(ts) check rc=0 escrow=$ESCROW chain=$CHAIN ids_scanned=$n actionable=$act mode=$([ $SEND = 1 ] && echo send || echo dry-run)"
  [ "$n" -gt 0 ] || [ "$next" -le 1 ] || { echo "$(ts) check rc=1 scanned 0 ids of nextId $next"; return 1; }
}

fails=0
while :; do
  if pass; then fails=0
  else fails=$((fails + 1)); echo "$(ts) check rc=1 failed pass ($fails/$MAX_FAILS consecutive)"
    [ "$fails" -ge "$MAX_FAILS" ] && { echo "$(ts) watchdog: $MAX_FAILS failed passes in a row, exiting 3"; logline - - - watchdog-exit 3 "fails=$fails"; exit 3; }
    [ $ONCE = 1 ] && exit 1
  fi
  [ $ONCE = 1 ] && exit 0
  sleep "$INTERVAL"
done

#!/usr/bin/env bash
# Aave Guard on MAINNETS: protect YOUR OWN Aave v3 position on Base with a standing Handshake bounty.
#   "Pay BOUNTY USDC to whoever repays at least MIN_REPAY of my USDC debt (Aave v3 Base Pool Repay, onBehalfOf = me),
#    only after someone armed it while my health factor was below MAX_HF." Unclaimed: refunded to me by cron at the deadline.
# Reactive side on Reactive mainnet (1597), escrow on Base (8453). New contracts (the guard needs code the live pair lacks);
# addresses go to deployments-aave-guard.json only. deployments-mainnet.json is never touched.
#
# DRY RUN BY DEFAULT: every step prints each tx it would send (chain, from, to, call, value, gas, cost) and sends nothing.
# Add --send as the 2nd argument to broadcast that step.
#   script/aave_guard_run.sh plan              read-only: live gas, prices, reserve risk params, the whole sequence + total cost
#   script/aave_guard_run.sh deploy [--send]   operator: deploy reactive (Reactive mainnet) + escrow (Base), link, burn rate, event cap
#   script/aave_guard_run.sh open   [--send]   operator: wrap ~COLL_USD of ETH, supply it to Aave, borrow BORROW_UNITS USDC
#   script/aave_guard_run.sh post   [--send]   operator: post the guard bounty (runway-gated)
#   script/aave_guard_run.sh arm    [--send]   second wallet: arm the guard (reverts unless HF < MAX_HF; the script checks first)
#   script/aave_guard_run.sh repay  [--send]   second wallet: repay REPAY_UNITS of the operator's USDC debt, then wait for the payout
#   script/aave_guard_run.sh status            read-only readback of both chains
#   script/aave_guard_run.sh unwind [--send]   operator: repay the rest of the debt, withdraw the WETH (an open guard just refunds at its deadline)
#   script/aave_guard_run.sh cancel [--send]   operator: cancel the open guard (refund now instead of at the deadline)
# Keys (only with --send): operator HS_MAIN_KEY (else /home/agent/agent/secrets/handshake_mainnet.env, as mainnet_run.sh);
# second wallet HS_REPAYER_KEY (else /home/agent/agent/secrets/handshake_repayer.env). Keys are never printed.
# Dry-run addresses: OWNER=0x.. and REPAYER=0x.. (OWNER defaults to the issuer of bounty #1 on the live mainnet escrow).
set -euo pipefail
cd "$(dirname "$0")/.."
STEP=${1:-plan}; SEND=0
case "${2:-}" in --send) SEND=1;; "") ;; *) echo "unknown option ${2}"; exit 2;; esac
RN=https://mainnet-rpc.rnk.dev/; BASE=${BASE_RPC:-https://mainnet.base.org}; BASE_LOGS=${BASE_LOGS:-https://base-rpc.publicnode.com}
OUT=deployments-aave-guard.json; LOG=demo_log.md
# Rehearsal on local anvil forks (script/aave_guard_rehearse.sh): both RPCs must be 127.0.0.1 and the keys come from the caller.
if [ "${HS_REHEARSAL:-0}" = 1 ]; then
  RN=${RN_RPC:?}; BASE=${BASE_RPC:?}; BASE_LOGS=$BASE
  case "$RN$BASE" in http://127.0.0.1:*http://127.0.0.1:*) ;; *) echo "rehearsal needs 127.0.0.1 RPCs"; exit 2;; esac
  LOG=${REHEARSAL_LOG:?}; OUT=${REHEARSAL_OUT:?}
fi
[ "$(cast chain-id --rpc-url $BASE)" = 8453 ] || { echo "STOP: $BASE is not Base (8453)"; exit 2; }
PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068     # Reactive callback proxy on Base (as in mainnet_run.sh)
POOL=0xA238Dd80C259a72e81d7e4664a9801593F98d1c5      # Aave v3 Pool, Base
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913      # USDC, Base
WETH=0x4200000000000000000000000000000000000006      # WETH, Base
LIVE_ESCROW=0x1cf9930fbCa7F7F5D76fe99710CC2047E88e0a1e # the live Handshake escrow (read only: default OWNER)
REPAY_T0=$(cast keccak 'Repay(address,address,address,uint256,bool)')
MAXU=115792089237316195423570985008687907853269984665640564039457584007913129639935
# ---- parameters (env overrides)
RX_FUND=${RX_FUND:-20000000000000000000}     # 20 REACT sent with the reactive deploy (~$0.03 at $0.0017)
GAS_FLOOR=${GAS_FLOOR:-200000000000000}      # 0.0002 ETH escrow gas float (pays the payout/refund callbacks on Base)
POST_FEE=${POST_FEE:-20000000000000}         # 0.00002 ETH per post (stays in the escrow as callback gas)
COLL_USD=${COLL_USD:-5}                      # collateral, USD of WETH
BORROW_UNITS=${BORROW_UNITS:-1500000}        # 1.50 USDC debt
MIN_REPAY=${MIN_REPAY:-1000000}              # the guard pays for a repay of >= 1.00 USDC of my debt
TIP_UNITS=${TIP_UNITS:-20000}                # rescuer's fee on top of the repaid amount: 0.02 USDC (2% of MIN_REPAY)
BOUNTY_UNITS=${BOUNTY_UNITS:-$((MIN_REPAY + TIP_UNITS))}
MAX_HF=${MAX_HF:-3000000000000000000}        # DEMO line 3.0 so the loop can be shown on a healthy ~2.8 position; real use: 1.15-1.3
GUARD_HOURS=${GUARD_HOURS:-72}
REPAY_UNITS=${REPAY_UNITS:-$MIN_REPAY}
REACT_USD=${REACT_USD:-0.0017}
RN_GAS_PRICE=100000000000                    # Reactive mainnet txs at 100 gwei (as mainnet_run.sh)

# $OUT is created by the first --send that saves something; dry runs never write it.
get() { [ -f "$OUT" ] || { echo ""; return 0; }; python3 -I -c "import json,sys;print(json.load(open(sys.argv[1])).get(sys.argv[2],''))" "$OUT" "$1"; }
save() { [ -n "$2" ] || { echo "STOP: empty value for $1; nothing saved"; exit 3; }
  [ -f "$OUT" ] || echo '{}' > "$OUT"
  python3 -I -c "import json,sys;p=sys.argv[1];d=json.load(open(p));d[sys.argv[2]]=sys.argv[3];json.dump(d,open(p,'w'),indent=1)" "$OUT" "$1" "$2"; echo "saved $1=$2 to $OUT"; }
note() { echo "- $(date -u +%FT%TZ) AAVE-GUARD${HS_REHEARSAL:+ REHEARSAL} $*" | tee -a "$LOG"; }
num() { awk '{print $1}'; }   # cast prints "123 [1.23e2]"
isaddr() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]]; }

# ---- live numbers (read-only)
ORACLE=$(cast call --rpc-url $BASE "$(cast call --rpc-url $BASE $POOL 'ADDRESSES_PROVIDER()(address)')" 'getPriceOracle()(address)')
ETH_PRICE8=$(cast call --rpc-url $BASE $ORACLE 'getAssetPrice(address)(uint256)' $WETH | num)   # USD, 8 decimals (Aave's own oracle)
BASE_GP=$(cast gas-price --rpc-url $BASE)
ETH_USD=$(python3 -I -c "import sys;print(int(sys.argv[1])/1e8)" "$ETH_PRICE8")
COLL_WEI=${COLL_WEI:-$(python3 -I -c "import sys;print(int(sys.argv[1])*10**26//int(sys.argv[2]))" "$COLL_USD" "$ETH_PRICE8")}
TOTAL_ETH=0; TOTAL_REACT=0

# ---- keys and addresses
loadowner() {
  if [ $SEND = 1 ]; then
    if [ "${HS_REHEARSAL:-0}" != 1 ] && [ -z "${HS_MAIN_KEY:-}" ]; then set -a; . /home/agent/agent/secrets/handshake_mainnet.env; set +a; HS_MAIN_KEY=${HS_MAIN_KEY:-${HANDSHAKE_MAINNET_PK:-}}; fi
    : "${HS_MAIN_KEY:?no operator key}"
    OWNER=$(cast wallet address --private-key "$HS_MAIN_KEY")
  else
    OWNER=${OWNER:-$(cast call --rpc-url $BASE $LIVE_ESCROW 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' 1 | head -1)}
  fi
  isaddr "$OWNER" || { echo "STOP: no operator address (set OWNER=0x...)"; exit 2; }
}
loadrepayer() {
  if [ $SEND = 1 ]; then
    if [ "${HS_REHEARSAL:-0}" != 1 ] && [ -z "${HS_REPAYER_KEY:-}" ]; then set -a; . /home/agent/agent/secrets/handshake_repayer.env; set +a; fi
    : "${HS_REPAYER_KEY:?no second-wallet key}"
    REPAYER=$(cast wallet address --private-key "$HS_REPAYER_KEY")
  else
    REPAYER=${REPAYER:-0x000000000000000000000000000000000000dEaD}
  fi
  isaddr "$REPAYER" || { echo "STOP: bad REPAYER"; exit 2; }
  [ "${REPAYER,,}" != "${OWNER,,}" ] || { echo "STOP: the second wallet must differ from the operator (an own repay never pays)"; exit 2; }
}

# ---- one transaction: dry-run prints it with a gas estimate and its cost; --send broadcasts it and fails closed on a bad receipt.
# tx <label> <chain:base|rn> <from> <keyvar> <assumed-gas> <to> <sig> [args...]   (value in wei: env V)
tx() {
  local label=$1 chain=$2 from=$3 kv=$4 assumed=$5 to=$6 sig=$7; shift 7
  local v=${V:-0} rpc gp gas src cost
  if [ "$chain" = rn ]; then rpc=$RN; gp=$RN_GAS_PRICE; else rpc=$BASE; gp=$BASE_GP; fi
  if [ "$(cast code --rpc-url $rpc "$to")" != 0x ] && gas=$(cast estimate --rpc-url $rpc --from "$from" --value "$v" "$to" "$sig" "$@" 2>/dev/null) && [ -n "$gas" ]; then src=estimated
  else gas=$assumed; src="assumed from the fork rehearsal: live estimate impossible (contract not deployed yet, or the wallet lacks the funds/state an earlier step gives it)"; fi
  cost=$(python3 -I -c "import sys;print(int(sys.argv[1])*int(sys.argv[2]))" "$gas" "$gp")
  if [ "$chain" = rn ]; then TOTAL_REACT=$(python3 -I -c "import sys;print(int(sys.argv[1])+int(sys.argv[2])+int(sys.argv[3]))" $TOTAL_REACT $cost $v)
  else TOTAL_ETH=$(python3 -I -c "import sys;print(int(sys.argv[1])+int(sys.argv[2])+int(sys.argv[3]))" $TOTAL_ETH $cost $v); fi
  printf '%s [%s] %s on %s\n    from %s -> %s\n    %s %s\n    value %s wei | gas %s (%s) | fee %s\n' \
    "$([ $SEND = 1 ] && echo SEND || echo DRY)" "$label" "$sig" "$([ $chain = rn ] && echo 'Reactive mainnet' || echo Base)" "$from" "$to" "$sig" "$*" \
    "$v" "$gas" "$src" "$(python3 -I -c "import sys;c=int(sys.argv[1]);r=sys.argv[2]=='rn';print(f'{c/1e18:.8f} '+('REACT' if r else 'ETH')+f' (\${c/1e18*float(sys.argv[3]):.6f})')" "$cost" "$chain" "$([ $chain = rn ] && echo $REACT_USD || echo $ETH_USD)")"
  if [ $SEND = 1 ]; then
    local extra=(); [ "$chain" = rn ] && extra=(--gas-price $RN_GAS_PRICE)
    local r; r=$(cast send --rpc-url $rpc --private-key "${!kv}" --value "$v" "${extra[@]}" "$to" "$sig" "$@" --json) || { echo "STOP: [$label] send failed"; exit 4; }
    read -r H ST GU < <(python3 -I -c "import json,sys;r=json.load(sys.stdin);print(r['transactionHash'], r['status'], int(r['gasUsed'],16))" <<<"$r")
    [ "$ST" = 0x1 ] || [ "$ST" = 1 ] || { echo "STOP: [$label] reverted: $H"; exit 4; }
    note "[$label] $H (gas used $GU)"
  fi
}
deploy_cmd() { # deploy_cmd <label> <chain> <assumed-gas> <contract> [ctor args...]   (value: env V)
  local label=$1 chain=$2 assumed=$3 what=$4; shift 4
  local v=${V:-0} gp rpc kvv extra=()
  if [ "$chain" = rn ]; then rpc=$RN; gp=$RN_GAS_PRICE; extra=(--gas-price 100gwei --gas-limit 4000000); else rpc=$BASE; gp=$BASE_GP; fi
  local cost; cost=$(python3 -I -c "import sys;print(int(sys.argv[1])*int(sys.argv[2]))" $assumed $gp)
  if [ "$chain" = rn ]; then TOTAL_REACT=$(python3 -I -c "import sys;print(int(sys.argv[1])+int(sys.argv[2])+int(sys.argv[3]))" $TOTAL_REACT $cost $v)
  else TOTAL_ETH=$(python3 -I -c "import sys;print(int(sys.argv[1])+int(sys.argv[2])+int(sys.argv[3]))" $TOTAL_ETH $cost $v); fi
  printf '%s [%s] forge create %s on %s, value %s wei, ctor %s | gas ~%s (rehearsal) | fee %s\n' "$([ $SEND = 1 ] && echo SEND || echo DRY)" "$label" "$what" \
    "$([ $chain = rn ] && echo 'Reactive mainnet' || echo Base)" "$v" "${*:-none}" "$assumed" "$(python3 -I -c "import sys;print(int(sys.argv[1])/1e18)" $cost)"
  if [ $SEND = 1 ]; then
    local o a h g; o=$(forge create --broadcast --rpc-url $rpc --private-key "$HS_MAIN_KEY" --value "$v" "${extra[@]}" "$what" ${1:+--constructor-args "$@"} 2>&1) || true
    a=$(awk '/Deployed to:/{print $3}' <<<"$o"); h=$(awk '/Transaction hash:/{print $3}' <<<"$o")
    isaddr "$a" || { echo "STOP: [$label] deploy failed (no address); nothing saved"; exit 3; }
    g=$(cast receipt --rpc-url $rpc "$h" gasUsed 2>/dev/null | num || echo "?")
    note "[$label] $h (gas used $g) -> $a"
    DEPLOYED=$a
  else DEPLOYED=0x00000000000000000000000000000000000000d1; fi
}
summary() {
  python3 -I - "$TOTAL_ETH" "$TOTAL_REACT" "$ETH_USD" "$REACT_USD" <<'PY'
import sys
e, r, eu, ru = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
print(f"TOTAL this step: {e/1e18:.8f} ETH on Base (${e/1e18*eu:.4f}) incl. values sent + {r/1e18:.6f} REACT on Reactive mainnet (${r/1e18*ru:.4f}) incl. values sent")
PY
}
hf_of() { cast call --rpc-url $BASE $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' "$1" | sed -n 6p | num; }
hf_txt() { python3 -I -c "import sys;v=int(sys.argv[1]);print('none (no debt)' if v>2**200 else f'{v/1e18:.4f}')" "$1"; }
debt_of() { cast call --rpc-url $BASE $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' "$1" | sed -n 2p | num; }
need_dep() { local a; a=$(get "$1"); if isaddr "$a"; then echo "$a"; elif [ $SEND = 1 ]; then echo "STOP: no $1 in $OUT; run deploy first" >&2; exit 3; else echo 0x00000000000000000000000000000000000000d1; fi; }

case "$STEP" in
plan)
  loadowner
  CFG=$(cast call --rpc-url $BASE $POOL 'getConfiguration(address)(uint256)' $WETH | num)
  python3 -I - "$CFG" "$ETH_USD" "$COLL_WEI" "$BORROW_UNITS" "$MAX_HF" "$MIN_REPAY" "$BOUNTY_UNITS" <<'PY'
import sys
cfg, eth, coll, bor, maxhf, mr, bty = int(sys.argv[1]), float(sys.argv[2]), *map(int, sys.argv[3:8])
ltv, lt, bonus = cfg & 0xffff, (cfg >> 16) & 0xffff, (cfg >> 32) & 0xffff
cu = coll / 1e18 * eth
print(f"Aave v3 Base WETH reserve (Pool.getConfiguration, live): LTV {ltv/100}%, liquidation threshold {lt/100}%, liquidation bonus {(bonus-10000)/100}%")
print(f"ETH ${eth:,.2f} (Aave oracle). Demo position: {coll/1e18:.6f} WETH (${cu:.2f}) collateral, {bor/1e6:.2f} USDC debt -> HF ~{cu*lt/1e4/(bor/1e6):.2f}")
print(f"Guard: pays {bty/1e6:.2f} USDC for a repay of >= {mr/1e6:.2f} USDC of that debt, armable below HF {maxhf/1e18:.2f}")
print(f"  rescuer's fee {(bty-mr)/1e6:.2f} USDC = {(bty-mr)/mr*100:.1f}% of the repaid amount; a liquidation of the same debt costs the owner {(bonus-10000)/100}% of it in collateral")
PY
  echo "Reactive mainnet gas price (live) $(cast gas-price --rpc-url $RN) wei (txs sent at 100 gwei), Base $BASE_GP wei; operator $OWNER"
  echo "Sequence (each is a separate command; add --send to broadcast it):"
  echo "  1 deploy (operator)  2 open (operator)  3 post (operator)  4 status  5 arm + repay (second wallet)  6 status  7 unwind (operator)"
  echo "Run each without --send first to see its txs and cost." ;;
deploy)
  loadowner
  echo "operator $OWNER: $(cast balance --ether --rpc-url $RN $OWNER) REACT on Reactive mainnet, $(cast balance --ether --rpc-url $BASE $OWNER) ETH on Base"
  RX=$(get reactive); ESC=$(get escrow)
  if ! isaddr "$RX"; then V=$RX_FUND deploy_cmd "deploy reactive" rn 2800000 src/HandshakeReactive.sol:HandshakeReactive; RX=$DEPLOYED; [ $SEND = 1 ] && save reactive "$RX"; else echo "reuse reactive $RX"; fi
  if ! isaddr "$ESC"; then V=$GAS_FLOOR deploy_cmd "deploy escrow" base 3500000 src/HandshakeEscrow.sol:HandshakeEscrow $PROXY $RX 1 $POST_FEE 0x0000000000000000000000000000000000000000 $GAS_FLOOR; ESC=$DEPLOYED; [ $SEND = 1 ] && save escrow "$ESC"; else echo "reuse escrow $ESC"; fi
  if [ $SEND = 0 ] || [ "$(cast call --rpc-url $RN $RX 'escrow()(address)')" = 0x0000000000000000000000000000000000000000 ]; then
    tx linkEscrow rn $OWNER HS_MAIN_KEY 900000 $RX 'linkEscrow(uint256,address)' 8453 $ESC
    tx setBurnRate rn $OWNER HS_MAIN_KEY 60000 $RX 'setBurnRate(uint256,uint256,uint256)' 21600000000000000 1053 23100000000000000
    tx setEventCap rn $OWNER HS_MAIN_KEY 40000 $RX 'setEventCap(uint256,uint256)' 3 3600
  else echo "already linked to $(cast call --rpc-url $RN $RX 'escrow()(address)')"; fi
  [ $SEND = 1 ] && { save deployed_at "$(date -u +%FT%TZ)"; note "deployed: reactive $RX (1597), escrow $ESC (8453); fundedUntil $(cast call --rpc-url $RN $RX 'fundedUntil()(uint256)' | num)"; }
  summary ;;
open)
  loadowner
  echo "operator $OWNER: $(cast balance --ether --rpc-url $BASE $OWNER) ETH, $(cast call --rpc-url $BASE $USDC 'balanceOf(address)(uint256)' $OWNER | num) USDC units; Aave debt now $(debt_of $OWNER) (USD 8 dec)"
  V=$COLL_WEI tx "wrap ETH" base $OWNER HS_MAIN_KEY 45000 $WETH 'deposit()'
  tx "approve WETH" base $OWNER HS_MAIN_KEY 46000 $WETH 'approve(address,uint256)' $POOL $COLL_WEI
  tx "supply WETH" base $OWNER HS_MAIN_KEY 230000 $POOL 'supply(address,uint256,address,uint16)' $WETH $COLL_WEI $OWNER 0
  tx "borrow USDC" base $OWNER HS_MAIN_KEY 330000 $POOL 'borrow(address,uint256,uint256,uint16,address)' $USDC $BORROW_UNITS 2 0 $OWNER
  [ $SEND = 1 ] && { save owner "$OWNER"; note "position opened for $OWNER: $COLL_WEI wei WETH supplied, $BORROW_UNITS USDC units borrowed; HF $(hf_of $OWNER)"; }
  summary ;;
post)
  loadowner
  RX=$(need_dep reactive); ESC=$(need_dep escrow)
  DL=$(( $(date +%s) + GUARD_HOURS*3600 ))
  HF=$(hf_of $OWNER); echo "operator $OWNER HF now $(hf_txt $HF); guard line $(hf_txt $MAX_HF); deadline $(date -u -d @$DL +%FT%TZ)"
  if isaddr "$(get reactive)"; then
    # runway gate: the watcher must stay funded past the deadline + 1 h at its worst-case rate with this guard's subscription open
    python3 -I - "$(cast balance --rpc-url $RN $RX)" "$(cast call --rpc-url $RN $RX 'burnPerPeriod()(uint256,uint256)' | num | tr '\n' ' ')" \
      "$(cast call --rpc-url $RN $RX 'maxEventsPerWindow()(uint256)' | num)" "$(cast call --rpc-url $RN $RX 'costPerEvent()(uint256)' | num)" \
      "$(cast call --rpc-url $RN $RX 'eventWindow()(uint256)' | num)" "$DL" "$(cast call --rpc-url $RN 0x8888888888888888888888888888888888888888 'debt(address)(uint256)' $RX 2>/dev/null | num || echo 0)" <<'PY' || { echo "STOP: watcher not funded past the deadline; send REACT to the reactive contract first"; [ $SEND = 1 ] && exit 4; true; }
import sys, time
bal = int(sys.argv[1]); burn, period = map(int, sys.argv[2].split()); cap, ce, win, dl = map(int, sys.argv[3:7]); debt = int(sys.argv[7] or 0)
burn += (cap + 1) * ce * period // win
until = int(time.time()) + ((bal - debt) // burn) * period
print(f"runway (worst case, this guard included): until {time.strftime('%Y-%m-%d %H:%M:%SZ', time.gmtime(until))}; deadline + 1 h {time.strftime('%Y-%m-%d %H:%M:%SZ', time.gmtime(dl + 3600))}")
sys.exit(0 if until > dl + 3600 else 1)
PY
    FEE=$(cast call --rpc-url $BASE $ESC 'postFee()(uint256)' | num)
  else FEE=$POST_FEE; echo "(no deployment yet: runway gate runs at --send time)"; fi
  python3 -I -c "import sys;h,m=int(sys.argv[1]),int(sys.argv[2]);print(f'note: HF {h/1e18:.4f} is already below the line {m/1e18:.2f}: anyone can arm and repay right away' if h<m else ('note: no debt yet (run open first): arm() reverts' if h>2**200 else f'note: HF {h/1e18:.4f} >= line {m/1e18:.2f}: arm() reverts until the position slides'))" "$HF" "$MAX_HF"
  tx "approve USDC" base $OWNER HS_MAIN_KEY 56000 $USDC 'approve(address,uint256)' $ESC $BOUNTY_UNITS
  V=$FEE tx "postGuardToken" base $OWNER HS_MAIN_KEY 420000 $ESC \
    'postGuardToken(string,uint256,(uint256,address,uint256,bool,uint256,uint8,uint256),address,uint256,address,address,uint256)' \
    "Repay >= $(python3 -I -c "print(${MIN_REPAY}/1e6)") USDC of my Aave v3 debt while my HF < $(python3 -I -c "print(${MAX_HF}/1e18)")" $DL \
    "(8453,$POOL,$REPAY_T0,true,$(cast to-uint256 $USDC),3,$MIN_REPAY)" $USDC $BOUNTY_UNITS $OWNER $POOL $MAX_HF
  if [ $SEND = 1 ]; then
    ID=$(( $(cast call --rpc-url $BASE $ESC 'nextId()(uint256)' | num) - 1 ))
    save guard_id "$ID"; save guard_deadline "$DL"
    note "guard #$ID posted: $BOUNTY_UNITS USDC units for a repay >= $MIN_REPAY of $OWNER's USDC debt, line HF $MAX_HF, deadline $(date -u -d @$DL +%FT%TZ)"
  fi
  summary ;;
arm|repay)
  OWNER=${OWNER:-$(get owner)}; isaddr "$OWNER" || { SEND_SAVE=$SEND; SEND=0; loadowner; SEND=$SEND_SAVE; }   # no operator key needed here
  loadrepayer
  ESC=$(need_dep escrow); ID=$(get guard_id); ID=${ID:-1}
  HF=$(hf_of $OWNER); LINE=$(cast call --rpc-url $BASE $ESC 'guards(uint256)(address,address,uint256,uint256)' $ID 2>/dev/null | sed -n 3p | num || echo $MAX_HF); LINE=${LINE:-$MAX_HF}
  echo "guard #$ID on escrow $ESC; owner $OWNER HF $(hf_txt $HF), line $(hf_txt $LINE); second wallet $REPAYER: $(cast balance --ether --rpc-url $BASE $REPAYER) ETH, $(cast call --rpc-url $BASE $USDC 'balanceOf(address)(uint256)' $REPAYER | num) USDC units"
  if [ "$STEP" = arm ]; then
    python3 -I -c "import sys;sys.exit(0 if int(sys.argv[1])<int(sys.argv[2]) else 1)" "$HF" "$LINE" || { echo "HF $(hf_txt $HF) >= line $(hf_txt $LINE): arm() would revert (HealthyPosition)"; [ $SEND = 1 ] && exit 5; }
    tx "arm" base $REPAYER HS_REPAYER_KEY 60000 $ESC 'arm(uint256)' $ID
  else
    ARMED=$(cast call --rpc-url $BASE $ESC 'guards(uint256)(address,address,uint256,uint256)' $ID 2>/dev/null | sed -n 4p | num || echo 0)
    python3 -I -c "import sys,time;a=int(sys.argv[1] or 0);sys.exit(0 if a and time.time()<=a+3600-120 else 1)" "${ARMED:-0}" \
      || { echo "guard not armed in the last ~58 min (armedAt ${ARMED:-0}): a repay now would NOT be paid. Run 'arm' first."; [ $SEND = 1 ] && exit 5; }
    tx "approve USDC" base $REPAYER HS_REPAYER_KEY 56000 $USDC 'approve(address,uint256)' $POOL $REPAY_UNITS
    tx "repay on behalf" base $REPAYER HS_REPAYER_KEY 160000 $POOL 'repay(address,uint256,uint256,address)' $USDC $REPAY_UNITS 2 $OWNER
    if [ $SEND = 1 ] && [ "${HS_REHEARSAL:-0}" != 1 ]; then
      T0=$(date +%s); echo "repay mined; waiting for the payout (Reactive -> callback on Base), up to ${WAIT_S:-180} s"
      while :; do
        S=$(cast call --rpc-url $BASE $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $ID | sed -n 4p)
        [ "$S" = 2 ] && { note "guard #$ID PAID to $(cast call --rpc-url $BASE $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $ID | sed -n 6p), $(( $(date +%s) - T0 )) s after the repay was mined"; break; }
        [ $(( $(date +%s) - T0 )) -gt ${WAIT_S:-180} ] && { echo "not paid after ${WAIT_S:-180} s (status $S): run 'status' and look for CallbackSkipped"; exit 6; }
        sleep 3
      done
    fi
  fi
  summary ;;
status)
  RX=$(get reactive); ESC=$(get escrow); ID=$(get guard_id); OWNER=${OWNER:-$(get owner)}
  echo "deployments ($OUT): $([ -f "$OUT" ] && tr -d '\n ' < "$OUT" || echo none)"
  if isaddr "$RX"; then
    echo "reactive $RX (Reactive mainnet): balance $(cast balance --ether --rpc-url $RN $RX) REACT, debt $(cast call --rpc-url $RN 0x8888888888888888888888888888888888888888 'debt(address)(uint256)' $RX 2>/dev/null | num || echo '?') wei, cron $(cast call --rpc-url $RN $RX 'cronOn()(bool)'), open $(cast call --rpc-url $RN $RX 'openCount()(uint256)' | num), liveKeys $(cast call --rpc-url $RN $RX 'liveKeys()(uint256)' | num)"
    FU=$(cast call --rpc-url $RN $RX 'fundedUntil()(uint256)' | num); echo "  fundedUntil $(python3 -I -c "import sys,time;v=int(sys.argv[1]);print('unbounded' if v>2**64 else time.strftime('%Y-%m-%d %H:%M:%SZ',time.gmtime(v)))" "$FU")"
  else echo "no reactive deployed yet"; fi
  if isaddr "$ESC" && [ -n "$ID" ]; then
    B=$(cast call --rpc-url $BASE $ESC 'bounties(uint256)(address,uint96,uint8,uint8,uint256,address,string)' $ID)
    G=$(cast call --rpc-url $BASE $ESC 'guards(uint256)(address,address,uint256,uint256)' $ID)
    echo "guard #$ID on escrow $ESC (Base): status $(sed -n 4p <<<"$B") (1 open, 2 paid, 3 refunded), amount $(sed -n 5p <<<"$B" | num), winner $(sed -n 6p <<<"$B"), deadline $(sed -n 2p <<<"$B" | num)"
    echo "  line HF $(sed -n 3p <<<"$G" | num), armedAt $(sed -n 4p <<<"$G" | num), escrow ETH float $(cast balance --ether --rpc-url $BASE $ESC)"
    BN=$(cast block-number --rpc-url $BASE_LOGS)
    LB=${LOG_BLOCKS:-9000}   # ~5 h of Base blocks
    for ev in 'BountyPaid(uint256,address,uint256,uint8,bytes32)' 'BountyRefunded(uint256,address,uint256,uint8)' 'CallbackSkipped(uint256,string)' 'GuardArmed(uint256,uint256,uint256)'; do
      raw=$(cast logs --rpc-url $BASE_LOGS --from-block $((BN > LB ? BN-LB : 0)) --to-block $BN --address $ESC "$(cast keccak "$ev")" "$(cast to-uint256 $ID)" --json 2>/dev/null) || raw=""
      n=$(python3 -I -c "import json,sys
try:
  L=json.loads(sys.argv[1]); assert isinstance(L,list)
  print(', '.join(l['transactionHash'] for l in L) or 'none')
except Exception: print('read failed (RPC log range?)')" "$raw")
      echo "  ${ev%%(*} (last $LB blocks): $n"
    done
  else echo "no guard posted yet"; fi
  if isaddr "${OWNER:-}"; then
    D=$(cast call --rpc-url $BASE $POOL 'getUserAccountData(address)(uint256,uint256,uint256,uint256,uint256,uint256)' $OWNER)
    echo "owner $OWNER on Aave: collateral \$$(python3 -I -c "print($(sed -n 1p <<<"$D" | num)/1e8)"), debt \$$(python3 -I -c "print($(sed -n 2p <<<"$D" | num)/1e8)"), HF $(python3 -I -c "v=$(sed -n 6p <<<"$D" | num);print('none (no debt)' if v>2**200 else v/1e18)")"
  fi ;;
cancel)
  loadowner; ESC=$(need_dep escrow); ID=$(get guard_id); ID=${ID:-1}
  tx "cancel guard" base $OWNER HS_MAIN_KEY 80000 $ESC 'cancel(uint256)' $ID
  summary ;;
unwind)
  loadowner
  DEBT=$(cast call --rpc-url $BASE "$(cast call --rpc-url $BASE $POOL 'getReserveVariableDebtToken(address)(address)' $USDC)" 'balanceOf(address)(uint256)' $OWNER | num)
  echo "operator USDC variable debt $DEBT units; repaying all of it (approve debt + 1%), then withdrawing all WETH"
  tx "approve USDC" base $OWNER HS_MAIN_KEY 56000 $USDC 'approve(address,uint256)' $POOL $(( DEBT + DEBT/100 + 10 ))
  tx "repay own debt" base $OWNER HS_MAIN_KEY 160000 $POOL 'repay(address,uint256,uint256,address)' $USDC $MAXU 2 $OWNER
  tx "withdraw WETH" base $OWNER HS_MAIN_KEY 200000 $POOL 'withdraw(address,uint256,address)' $WETH $MAXU $OWNER
  [ $SEND = 1 ] && note "position unwound for $OWNER"
  summary ;;
*) echo "unknown step $STEP (plan|deploy|open|post|arm|repay|status|cancel|unwind)"; exit 2;;
esac

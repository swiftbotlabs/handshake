#!/usr/bin/env bash
# Unattended rescuer: runs script/rescuer.sh in its loop mode against the live guard escrow (deployments-aave-guard.json),
# under systemd --user (ops/systemd/handshake-rescuer.service, Restart=on-failure).
#
# - Key: read at runtime from SECRETS_FILE (default /home/agent/agent/secrets/handshake_repayer.env, variable
#   HS_REPAYER_KEY), only in send mode, only from a regular file owned by this user with mode 600. Never printed.
# - Log: one line per guard per check (UTC time, guard id, owner HF, line, action, rc) in $LOG_DIR/rescuer.log, rotated to
#   rescuer.log.1 past 2 MB; plus start/exit lines. script/rescuer_log_export.py turns it into web/guard/rescuer-log.json.
# - RPC: the first of BASE_RPCS that answers is used for this run; a restart re-picks. ETH_RPC_TIMEOUT bounds every call.
# - Failures: one failed read = a logged failed pass (rescuer.sh keeps looping); MAX_FAILS failed passes in a row = exit 3
#   and systemd restarts it. A failed or unpaid send (exit 4/6) waits COOLDOWN_S before exiting, and after
#   MAX_SEND_FAILS such exits in 24 h the wrapper drops to dry-run (circuit open) until the state file is cleared.
# Env: MODE=send|dry-run (default send), INTERVAL (60), MIN_PROFIT_USD (0.001), MAX_FAILS (5), COOLDOWN_S (900),
#      MAX_SEND_FAILS (3), LOG_DIR (/data/reactive-omni/rescuer-log), SECRETS_FILE, BASE_RPCS (space separated).
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P); cd "$REPO" || exit 2
MODE=${MODE:-send}; INTERVAL=${INTERVAL:-60}; MAX_FAILS=${MAX_FAILS:-5}; COOLDOWN_S=${COOLDOWN_S:-900}
MAX_SEND_FAILS=${MAX_SEND_FAILS:-3}; MIN_PROFIT_USD=${MIN_PROFIT_USD:-0.001}
LOG_DIR=${LOG_DIR:-/data/reactive-omni/rescuer-log}
SECRETS_FILE=${SECRETS_FILE:-/home/agent/agent/secrets/handshake_repayer.env}
BASE_RPCS=${BASE_RPCS:-https://mainnet.base.org https://base-rpc.publicnode.com}
export ETH_RPC_TIMEOUT=${ETH_RPC_TIMEOUT:-15}

die() { echo "rescuer_service: $*" >&2; exit 2; }
[[ "$MODE" =~ ^(send|dry-run)$ ]] || die "MODE must be send or dry-run"
for v in "$INTERVAL" "$MAX_FAILS" "$COOLDOWN_S" "$MAX_SEND_FAILS" "$ETH_RPC_TIMEOUT"; do [[ "$v" =~ ^[0-9]{1,7}$ ]] || die "bad number $v"; done
[[ "$MIN_PROFIT_USD" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "MIN_PROFIT_USD must be >= 0 (the profit gate cannot be switched off here)"
[[ "$LOG_DIR" =~ ^/[A-Za-z0-9._/-]{1,150}$ ]] && [[ "$LOG_DIR" != *..* ]] || die "bad LOG_DIR"
mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
[ ! -L "$LOG_DIR" ] || die "LOG_DIR is a symlink"
LOG=$LOG_DIR/rescuer.log; STATE=$LOG_DIR/.send-failures
wlog() { printf '%s guard=- hf=- line=- action=%s rc=%s%s\n' "$(date -u +%FT%TZ)" "$1" "$2" "${3:+ $3}" >>"$LOG"; echo "$(date -u +%FT%TZ) $1 rc=$2 $3"; }

ESCROW=$(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))['escrow'])" "$REPO/deployments-aave-guard.json") || die "no escrow in deployments-aave-guard.json"
[[ "$ESCROW" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "bad escrow address"

# pick the first Base RPC that answers with chain id 8453
RPC=""
for u in $BASE_RPCS; do
  [[ "$u" =~ ^https://[A-Za-z0-9.:/_-]{1,200}$ ]] || [[ "$u" =~ ^http://127\.0\.0\.1:[0-9]{2,5}/?$ ]] || continue  # http: local test proxy only
  if [ "$(cast chain-id --rpc-url "$u" 2>/dev/null)" = 8453 ]; then RPC=$u; break; fi
done
if [ -z "$RPC" ]; then wlog rpc-unreachable 1 "tried=$(echo "$BASE_RPCS" | tr ' ' ',')"; sleep 30; exit 1; fi

# circuit breaker: too many failed/unpaid sends in the last 24 h -> dry-run only
now=$(date +%s); recent=0
if [ -f "$STATE" ] && [ ! -L "$STATE" ]; then recent=$(awk -v c=$((now - 86400)) '$1 ~ /^[0-9]+$/ && $1 > c' "$STATE" | wc -l); fi
EFFECTIVE=$MODE
if [ "$MODE" = send ] && [ "$recent" -ge "$MAX_SEND_FAILS" ]; then
  EFFECTIVE=dry-run; wlog circuit-open 0 "send_failures_24h=$recent mode=dry-run"
  echo "circuit open: $recent failed or unpaid sends in 24 h; running dry-run. Clear $STATE to re-enable sends."
fi

ARGS=(--escrow "$ESCROW" --rpc "$RPC" --interval "$INTERVAL")
if [ "$EFFECTIVE" = send ]; then
  # the key file: regular, ours, mode 600, not a symlink, outside the repo; checked before it is read
  real=$(realpath -e "$SECRETS_FILE" 2>/dev/null) || die "secrets file missing"
  [ ! -L "$SECRETS_FILE" ] && [ -f "$real" ] || die "secrets file must be a regular file, not a symlink"
  [ "$(stat -c '%u %a' "$real")" = "$(id -u) 600" ] || die "secrets file must be owned by $(id -un) with mode 600"
  HS_REPAYER_KEY=$(set -a; . "$real" >/dev/null 2>&1; printf '%s' "${HS_REPAYER_KEY:-}")
  [[ "$HS_REPAYER_KEY" =~ ^0x[0-9a-fA-F]{64}$ ]] || die "HS_REPAYER_KEY missing or not a 32-byte hex key (value not shown)"
  export RESCUER_KEY=$HS_REPAYER_KEY; unset HS_REPAYER_KEY
  ARGS+=(--send)
fi

export RESCUER_LOG=$LOG MIN_PROFIT_USD MAX_FAILS
"$REPO/script/rescuer.sh" "${ARGS[@]}"; rc=$?
unset RESCUER_KEY
wlog exit "$rc" "mode=$EFFECTIVE rpc=$RPC"
if [ "$rc" = 4 ] || [ "$rc" = 6 ]; then
  echo "$(date +%s) rc=$rc" >>"$STATE"
  wlog cooldown "$rc" "seconds=$COOLDOWN_S"; sleep "$COOLDOWN_S"
fi
exit "$rc"

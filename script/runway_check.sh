#!/usr/bin/env bash
# Low-REACT alert for the mainnet watcher (read-only, no key): prints its balance, debt and fundedUntil(), and exits 1 when the runway
# is under MIN_HOURS (default 48). Run it from cron or CI and alert on exit 1; then top up: buy REACT on Base and bridge it with
# Reactive's bridge to the watcher address (a plain transfer emits Funded). Testnets: same script with RN_RPC=https://lasna-rpc.rnk.dev/ WATCHER=<v5/v6 reactive>.
set -euo pipefail
cd "$(dirname "$0")/.."
RN=${RN_RPC:-https://mainnet-rpc.rnk.dev/}
W=${WATCHER:-$(python3 -I -c "import json;print(json.load(open('deployments-mainnet.json'))['reactive'])")}
MIN=${MIN_HOURS:-48}
BAL=$(cast balance --ether --rpc-url "$RN" "$W"); UNTIL=$(cast call --rpc-url "$RN" "$W" 'fundedUntil()(uint256)' | awk '{print $1}')
NOW=$(date +%s); LEFT=$(( (UNTIL - NOW) / 3600 ))
echo "watcher $W: $BAL REACT, fundedUntil $(date -u -d @"$UNTIL" +%FT%TZ) (${LEFT} h left)"
if [ "$LEFT" -lt "$MIN" ]; then echo "ALERT: under ${MIN} h of REACT runway: top up now"; exit 1; fi
echo "OK: runway above ${MIN} h"

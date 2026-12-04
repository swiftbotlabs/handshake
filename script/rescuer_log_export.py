#!/usr/bin/env python3
"""Turn the rescuer's log into a static JSON snapshot for the web app's Guard view (web/guard/rescuer-log.json).

    python3 -I script/rescuer_log_export.py [--log /data/reactive-omni/rescuer-log/rescuer.log] [--out web/guard/rescuer-log.json] [--n 200]

Reads only the tail of rescuer.log (and rescuer.log.1 when the current file is short), keeps the latest N lines that match
the strict line format written by script/rescuer.sh (RESCUER_LOG), drops anything else (counted), and writes the JSON
atomically. Only whitelisted fields are published: time, guard id, HF, line, action, rc, and a tx hash / expected profit.
The snapshot is static: it changes only when it is re-exported and the app is redeployed. Exit 1 if no line matched.
"""
import argparse, json, os, re, sys, tempfile, time

REPO = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
ALLOWED_OUT_DIRS = [os.path.join(REPO, 'web'), '/home/agent/rehost-build/site/handshake']
MAX_TAIL = 512 * 1024  # bytes read from the end of each file
LINE = re.compile(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) guard=(-|\d{1,6}) hf=(-|none|\d{1,6}\.\d{4}) line=(-|\d{1,6}\.\d{4}) '
                  r'action=([a-z][a-z-]{0,39}) rc=(\d{1,3})((?: [a-z_0-9]{1,24}=[A-Za-z0-9.,:/_-]{0,200})*)$')
KV = re.compile(r' ([a-z_0-9]{1,24})=([A-Za-z0-9.,:/_-]{0,200})')
ADDR = re.compile(r'^0x[0-9a-fA-F]{40}$'); TX = re.compile(r'^0x[0-9a-fA-F]{64}$'); NUM = re.compile(r'^-?\d{1,9}(\.\d{1,9})?$')


def tail_lines(path):
    if not os.path.exists(path):
        return []
    if os.path.islink(path) or not os.path.isfile(path):
        sys.exit(f'refusing {path}: not a regular file')
    with open(path, 'rb') as f:
        f.seek(0, os.SEEK_END); size = f.tell(); f.seek(max(0, size - MAX_TAIL))
        data = f.read(MAX_TAIL)
    lines = data.decode('utf-8', 'replace').splitlines()
    if size > MAX_TAIL and lines:
        lines = lines[1:]  # first line may be cut
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--log', default='/data/reactive-omni/rescuer-log/rescuer.log')
    ap.add_argument('--out', default=os.path.join(REPO, 'web', 'guard', 'rescuer-log.json'))
    ap.add_argument('--n', type=int, default=200)
    a = ap.parse_args()
    if not 1 <= a.n <= 1000:
        sys.exit('--n must be 1..1000')
    out_dir = os.path.realpath(os.path.dirname(os.path.abspath(a.out)))
    if os.path.islink(a.out) or not any(out_dir == d or out_dir.startswith(d + os.sep) for d in ALLOWED_OUT_DIRS):
        sys.exit(f'refusing --out {a.out}: must be a non-symlink path under {ALLOWED_OUT_DIRS}')

    raw = tail_lines(a.log)
    if len(raw) < a.n:
        raw = tail_lines(a.log + '.1') + raw
    rows, dropped, header = [], 0, {}
    for s in raw:
        m = LINE.match(s.strip())
        if not m:
            dropped += 1; continue
        t, guard, hf, line, action, rc, extra = m.groups()
        kv = dict(KV.findall(extra or ''))
        if action == 'start':
            header = {'at': t, 'mode': kv.get('mode') if kv.get('mode') in ('send', 'dry-run') else None,
                      'rescuer': kv.get('rescuer') if ADDR.match(kv.get('rescuer', '')) else None,
                      'escrow': kv.get('escrow') if ADDR.match(kv.get('escrow', '')) else None,
                      'interval_s': int(kv['interval']) if kv.get('interval', '').isdigit() else None,
                      'min_profit_usd': kv.get('min_profit_usd') if NUM.match(kv.get('min_profit_usd', '')) else None}
        r = {'t': t, 'guard': None if guard == '-' else int(guard), 'hf': None if hf == '-' else hf,
             'line': None if line == '-' else line, 'action': action, 'rc': int(rc)}
        if TX.match(kv.get('tx', '')): r['tx'] = kv['tx']
        if NUM.match(kv.get('profit_usd', '')): r['profit_usd'] = kv['profit_usd']
        rows.append(r)
    rows = rows[-a.n:]
    if not rows:
        print(f'no valid log lines in {a.log} ({dropped} dropped)'); return 1
    meta = {'start', 'exit', 'cooldown', 'circuit-open', 'watchdog-exit', 'rpc-unreachable'}
    checks = [r for r in rows if r['action'] not in meta]
    actions = {}
    for r in rows:
        actions[r['action']] = actions.get(r['action'], 0) + 1
    doc = {
        'generated_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        'note': 'Static snapshot of the rescuer log, copied when the app was last deployed. It is not live.',
        'first_at': rows[0]['t'], 'last_at': rows[-1]['t'], 'last_start': header or None,
        'counts': {'lines': len(rows), 'checks': len(checks), 'failed': sum(1 for r in rows if r['rc'] != 0),
                   'dropped_unparsed': dropped, 'actions': actions},
        'lines': rows,
    }
    os.makedirs(out_dir, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.rescuer-log.', suffix='.json', dir=out_dir)
    with os.fdopen(fd, 'w') as f:
        json.dump(doc, f, separators=(',', ':'))
    os.chmod(tmp, 0o644); os.replace(tmp, a.out)
    print(f'wrote {a.out}: {len(rows)} lines ({len(checks)} checks, {doc["counts"]["failed"]} rc!=0, {dropped} dropped), '
          f'{rows[0]["t"]} .. {rows[-1]["t"]}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

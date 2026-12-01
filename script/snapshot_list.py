#!/usr/bin/env python3
"""Rebuild the bounty list snapshot embedded in web/index.html from chain logs (Base Sepolia, escrows v2-v6).

The page shows this snapshot without JavaScript; with JavaScript it reads only the blocks AFTER the snapshot and applies them on top,
so the live list appears in a few seconds instead of re-scanning every block since v2. Run: python3 script/snapshot_list.py
"""
import json, re, subprocess, time, urllib.request, html, datetime as dt

RPC = "https://base-sepolia-rpc.publicnode.com"
ALL = [("v6", "0x4C10cd078E0dF203d8eac468b2324a0F58f2591c", 63755301), ("v5", "0x1cD6c715f1b5579161864361e275e250a11c8004", 60157500),
       ("v4", "0x43eE856817a3Bac8EfcCaD54355b1de9C97aeAA5", 60155400), ("v3", "0xf45D582Edbf7dB418b32C6cdA13D16ff57Cae7A2", 60146500),
       ("v2", "0x24F1134538a06a63AE49Ed9f3bFA47fabD67c802", 60125000)]
USDC = "0x036cbd53842c5426634e7929541ec2318f3dcf7e"
k = lambda s: subprocess.run(["cast", "keccak", s], capture_output=True, text=True, check=True).stdout.strip()
TOP = {"posted": k("BountyPosted(uint256,address,uint8,uint256,uint256,string)"), "token": k("BountyToken(uint256,address)"),
       "allowed": k("ClaimantAllowed(uint256,address)"), "paid": k("BountyPaid(uint256,address,uint256,uint8,bytes32)"),
       "refunded": k("BountyRefunded(uint256,address,uint256,uint8)"),
       "cond": k("ProofCondition(uint256,uint256,address,uint256,bool,uint256,uint8,uint256)")}


def rpc(m, p):
    for i in range(5):
        try:
            r = json.loads(urllib.request.urlopen(urllib.request.Request(RPC, json.dumps({"jsonrpc": "2.0", "id": 1, "method": m, "params": p}).encode(),
                                                                          {"Content-Type": "application/json", "User-Agent": "curl/8"}), timeout=40).read())
            if "error" in r: raise RuntimeError(r["error"])
            return r["result"]
        except Exception as e:
            err = e; time.sleep(2 + 3 * i)
    raise SystemExit(f"FAIL {m}: {err}")


words = lambda d: [int(d[2 + 64 * i: 2 + 64 * (i + 1)], 16) for i in range((len(d) - 2) // 64)]
addr = lambda t: "0x" + t[-40:]
latest = int(rpc("eth_blockNumber", []), 16) - 5
rows = []
for ver, a, start in ALL:
    logs = []
    for f in range(start, latest + 1, 50000):
        logs += rpc("eth_getLogs", [{"address": a, "fromBlock": hex(f), "toBlock": hex(min(latest, f + 49999))}])
    b, toks = {}, {}
    for l in logs:
        t = l["topics"][0]; i = int(l["topics"][1], 16) if len(l["topics"]) > 1 else 0
        if t == TOP["posted"]:
            w = words(l["data"]); off = w[2]; ln = int(l["data"][2 + off * 2: 2 + off * 2 + 64], 16)
            title = bytes.fromhex(l["data"][2 + off * 2 + 64: 2 + off * 2 + 64 + ln * 2]).decode("utf-8", "replace")
            b[i] = dict(id=i, ver=ver, title=title, amt=str(w[0]), dl=str(w[1]), kind=int(l["topics"][3], 16), st="open", tok=None, only=[], tx=None, win=None, cond=None)
        elif t == TOP["token"]: toks[i] = addr(l["topics"][2])
        elif i not in b: continue
        elif t == TOP["allowed"]: b[i]["only"].append(addr(l["topics"][2]))
        elif t == TOP["paid"]: b[i].update(st="paid", win=addr(l["topics"][2]), tx=l["transactionHash"])
        elif t == TOP["refunded"]: b[i].update(st="refunded", tx=l["transactionHash"])
        elif t == TOP["cond"]:
            w = words(l["data"]); b[i]["cond"] = dict(chainId=str(w[0]), emitter="0x%040x" % w[1], topic0=str(w[2]), pinned=bool(w[3]), topic1=str(w[4]), min=str(w[6]))
    for x in sorted(b.values(), key=lambda x: -x["id"]):
        x["tok"] = toks.get(x["id"]); rows.append(x)
when = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime())
n = {s: sum(1 for r in rows if r["st"] == s) for s in ("paid", "refunded", "open")}


def static(x):
    isu = x["tok"] and x["tok"].lower() == USDC
    reward = (f"{int(x['amt'])/1e6:g} USDC" if isu else f"{x['amt']} units of {x['tok']}") if x["tok"] else f"{int(x['amt'])/1e18:g} ETH"
    m = [f"{x['ver']} · {'proof' if x['kind'] else 'judged'} · Reward {reward} · deadline {dt.datetime.utcfromtimestamp(int(x['dl'])):%Y-%m-%d %H:%M} UTC"]
    if x["win"]: m.append(f'<span class="mono">winner {x["win"]}</span>')
    if x["tx"]: m.append(f'<a href="https://sepolia.basescan.org/tx/{x["tx"]}">{"payout" if x["st"] == "paid" else "refund"} tx</a>')
    return f'<div class="b"><span class="n">{x["ver"]}·{x["id"]}</span><span class="t">{html.escape(x["title"] or "(untitled)")}</span><span class="pill {x["st"]}">{x["st"]}</span><span class="m">{" · ".join(m)}</span></div>'


p = "web/index.html"; s = open(p).read()
i = s.index('<p class="hint">Snapshot from chain logs'); j = s.index('<p class="hint">v5 watcher on Reactive Lasna')
snap_html = (f'<p class="hint">Snapshot from chain logs, {when} (no JavaScript needed; the live list updates it). {n["paid"]} paid · '
             f'{n["refunded"]} refunded · {n["open"]} open, across escrow versions v2-v6.</p>\n' + "\n".join(static(x) for x in rows) + "\n")
s = s[:i] + snap_html + s[j:]
s = re.sub(r"const SNAP=\{.*?\};\n", "", s, flags=re.S)
s = s.replace("const CFG={", "const SNAP=" + json.dumps({"block": latest, "at": when, "rows": rows}, separators=(",", ":")) + ";\nconst CFG={", 1)
open(p, "w").write(s)
print(f"snapshot at block {latest}: {len(rows)} bounties, {n}")

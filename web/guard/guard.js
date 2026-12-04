// Handshake Guard view: live, read-only, client-side. No wallet, no keys, no third-party code.
// Reads Base (Aave v3 Pool, guard escrow) and Reactive mainnet (watcher) over public JSON-RPC, every 30 s.
'use strict';
(function () {
const CFG = {
  owner: '0xb1B705981CDFfA4C3F5611A0F08318906A5D2Cc2',
  escrow: '0x011aD6cB25774b5Ae2613E2CAc6D7E78Ca47b6D9',
  reactive: '0xB1829f438e42A8a6Fc1a63eC01E3B035B46199eB',
  pool: '0xA238Dd80C259a72e81d7e4664a9801593F98d1c5',
  weth: '0x4200000000000000000000000000000000000006',
  deployBlock: 65757300,                // the escrow's first log is in block 65757332
  base: { calls: ['https://mainnet.base.org', 'https://base-rpc.publicnode.com'],
          logs: ['https://base-rpc.publicnode.com', 'https://mainnet.base.org'] },  // mainnet.base.org refuses eth_getLogs
  rn: { calls: ['https://mainnet-rpc.rnk.dev/'] },
  tokens: { '0x833589fcd6edb6e08f4c7c32d4f71b54bda02913': { sym: 'USDC', dec: 6 } },
  refreshMs: 30000, logSpan: 49000, maxLogChunks: 12, maxIds: 50, maxEvents: 12,
  basescan: 'https://basescan.org', reactscan: 'https://reactscan.net'
};
const SEL = { nextId: '0x61b8ce8c', guards: '0xc74fc077', bounties: '0xdc2f8744', tokenOf: '0xea78803f',
  account: '0xbf92857c', fundedUntil: '0xcb4e0cba', price: '0xb3596f07', provider: '0x0542975c', oracle: '0xfca513a8',
  decimals: '0x313ce567' };
const T = { paid: '0x7f5c2802eb5abec30315eb54848f59204c4148630127ad4617baca3071c3be20',
  armed: '0x2776035d28871159c9e6a10be5f3a7648770849836d2bcdcc9365c41a95bbb8a',
  refunded: '0xa048ab9526b8a0d469235f373642049b058182196d66879e75dc7beaf7dc292c',
  skipped: '0x4309ee753a32840f26f1b21ab53edefe872706b7cf830763c59c55e38906d08e' };
const STATUS = ['none', 'open', 'paid', 'refunded'];
const $ = id => document.getElementById(id);
const HEX = /^0x[0-9a-fA-F]*$/, H32 = /^0x[0-9a-fA-F]{64}$/;

// ---------- JSON-RPC with fallback ----------
async function post(url, body) {
  const ctl = new AbortController(); const tm = setTimeout(() => ctl.abort(), 12000);
  try {
    const r = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
      signal: ctl.signal, cache: 'no-store', credentials: 'omit', referrerPolicy: 'no-referrer' });
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const txt = await r.text(); if (txt.length > 3e6) throw new Error('reply too large');
    return JSON.parse(txt);
  } finally { clearTimeout(tm); }
}
// reqs: [[method, params], ...] -> results, from the first endpoint that answers every item
async function batch(urls, reqs) {
  if (!reqs.length) return [];
  let last = new Error('no endpoint');
  for (const u of urls) {
    try {
      const res = await post(u, reqs.map((r, i) => ({ jsonrpc: '2.0', id: i + 1, method: r[0], params: r[1] })));
      if (!Array.isArray(res)) throw new Error((res && res.error && res.error.message) || 'bad reply');
      const out = new Array(reqs.length);
      for (const x of res) {
        if (!x || typeof x.id !== 'number' || x.id < 1 || x.id > reqs.length) continue;
        if (x.error) throw new Error(String(x.error.message || 'rpc error').slice(0, 120));
        out[x.id - 1] = x.result;
      }
      if (out.some(v => v === undefined)) throw new Error('missing results');
      return out;
    } catch (e) { last = new Error(new URL(u).host + ': ' + (e.name === 'AbortError' ? 'timeout' : e.message)); }
  }
  throw last;
}
const call = (to, data) => ['eth_call', [{ to, data }, 'latest']];
const u256 = n => BigInt(n).toString(16).padStart(64, '0');
const addrArg = a => a.toLowerCase().replace(/^0x/, '').padStart(64, '0');
function words(hex) {
  if (typeof hex !== 'string' || !HEX.test(hex) || (hex.length - 2) % 64) throw new Error('bad call result');
  const w = []; for (let i = 2; i < hex.length; i += 64) w.push(BigInt('0x' + hex.slice(i, i + 64))); return w;
}
const toAddr = w => '0x' + w.toString(16).padStart(40, '0').slice(-40);
function abiString(hex, wordIndex) {
  const w = words(hex); const off = Number(w[wordIndex]) / 32; if (!Number.isInteger(off) || off >= w.length) return '';
  const len = Math.min(Number(w[off]), 400); const start = 2 + (off + 1) * 64;
  const h = hex.slice(start, start + len * 2); const b = new Uint8Array(h.length / 2);
  for (let i = 0; i < b.length; i++) b[i] = parseInt(h.substr(i * 2, 2), 16);
  return new TextDecoder('utf-8', { fatal: false }).decode(b).replace(/[\u0000-\u001f\u007f]/g, ' ').slice(0, 160);
}

// ---------- formatting ----------
const short = a => a.slice(0, 6) + '…' + a.slice(-4);
function fmtUnits(v, dec, dp) { const s = Number(v) / 10 ** dec; return s.toLocaleString('en-US', { maximumFractionDigits: dp, minimumFractionDigits: Math.min(dp, 2) }); }
const usd = x => x.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const fmtHF = v => v > 10n ** 30n ? '∞' : (Number(v) / 1e18).toFixed(4);
const pad = n => String(n).padStart(2, '0');
function utc(ts) { const d = new Date(Number(ts) * 1000); return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}`; }
function dur(s) { s = Math.max(0, Math.floor(s)); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return d ? `${d} d ${h} h` : h ? `${h} h ${m} min` : `${m} min`; }
function el(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) { if (k === 'class') e.className = v; else e.setAttribute(k, v); }
  for (const k of kids) if (k !== null && k !== undefined) e.append(k instanceof Node ? k : String(k));
  return e;
}
const link = (href, text, cls) => el('a', { href, class: cls === undefined ? 'mono sa' : cls, rel: 'noopener' }, text);
const txLink = h => H32.test(h) ? link(`${CFG.basescan}/tx/${h}`, short(h)) : '';
const addrLink = a => link(`${CFG.basescan}/address/${a}`, short(a));
function showErr(id, msg) { const e = $(id); if (!msg) { e.hidden = true; e.textContent = ''; return; } e.hidden = false; e.textContent = msg; }

// ---------- state ----------
const S = { outcome: new Map(), oracle: null, scannedTo: null, events: new Map(), blockTs: new Map(), dec: new Map(), lastOk: null, busy: false, next: 0 };

async function refresh() {
  if (S.busy) return; S.busy = true; let errs = 0;
  // watcher on Reactive mainnet: independent of Base, so one chain's outage never blanks the other
  const watcher = batch(CFG.rn.calls, [['eth_getBalance', [CFG.reactive, 'latest']], call(CFG.reactive, SEL.fundedUntil)])
    .then(r3 => { renderWatcher(BigInt(r3[0]), Number(words(r3[1])[0])); showErr('wErr'); })
    .catch(e => { errs++; showErr('wErr', 'Could not read the watcher on Reactive mainnet (' + e.message + '). Retrying in 30 s.'); });
  try {
    // 1. Base: block, nextId, the owner's account data (and the oracle address once)
    const r1 = await batch(CFG.base.calls, [['eth_getBlockByNumber', ['latest', false]], call(CFG.escrow, SEL.nextId),
      call(CFG.pool, SEL.account + addrArg(CFG.owner)), ...(S.oracle ? [] : [call(CFG.pool, SEL.provider)])]);
    const blk = r1[0]; const head = Number(BigInt(blk.number)); const now = Number(BigInt(blk.timestamp));
    const nextId = Number(words(r1[1])[0]); const acct = words(r1[2]);
    if (!S.oracle) { const ap = toAddr(words(r1[3])[0]); S.oracle = toAddr(words((await batch(CFG.base.calls, [call(ap, SEL.oracle)]))[0])[0]); }
    // 2. guards, bounties, tokens, ETH price
    const first = Math.max(1, nextId - CFG.maxIds); const ids = []; for (let i = nextId - 1; i >= first; i--) ids.push(i);
    const reqs = [call(S.oracle, SEL.price + addrArg(CFG.weth))];
    for (const id of ids) reqs.push(call(CFG.escrow, SEL.guards + u256(id)), call(CFG.escrow, SEL.bounties + u256(id)), call(CFG.escrow, SEL.tokenOf + u256(id)));
    const r2 = await batch(CFG.base.calls, reqs);
    const ethPrice = words(r2[0])[0];
    const guards = [];
    ids.forEach((id, k) => {
      const g = words(r2[1 + k * 3]), b = r2[2 + k * 3], t = words(r2[3 + k * 3]);
      const user = toAddr(g[1]); if (BigInt(user) === 0n) return;   // not a guard
      const bw = words(b);
      guards.push({ id, pool: toAddr(g[0]), user, line: g[2], armedAt: Number(g[3]), issuer: toAddr(bw[0]), deadline: Number(bw[1]),
        status: STATUS[Number(bw[3])] || 'unknown', amount: bw[4], winner: toAddr(bw[5]), title: abiString(b, 6), token: toAddr(t[0]) });
    });
    for (const g of guards) if (!S.dec.has(g.token) && !CFG.tokens[g.token]) {
      try { S.dec.set(g.token, Number(words((await batch(CFG.base.calls, [call(g.token, SEL.decimals)]))[0])[0])); } catch (e) { S.dec.set(g.token, 18); }
    }
    renderPosition(acct, guards, ethPrice, now); showErr('posErr');
    // 3. events (incremental scan); a failure here leaves the guard list up
    try { await scanLogs(head); renderEvents(); showErr('eErr'); }
    catch (e) { errs++; showErr('eErr', 'Could not read escrow logs (' + e.message + '). Showing what was read before; retrying in 30 s.'); }
    renderGuards(guards, now); showErr('gErr');
    S.lastOk = new Date();
  } catch (e) {
    errs++;
    const snap = Number(document.querySelector('main').dataset.snap || 0);
    const msg = 'Could not read Base (' + e.message + ').' + (S.lastOk ? ' Values below are from ' + S.lastOk.toISOString().slice(11, 19) + ' UTC.'
      : snap ? ' Values below are the server snapshot of ' + new Date(snap * 1000).toISOString().slice(11, 19) + ' UTC.' : '') + ' Retrying in 30 s.';
    showErr('posErr', msg); showErr('gErr', msg);
  } finally {
    await watcher;
    S.busy = false; S.next = Date.now() + CFG.refreshMs;
    $('dot').className = 'dot ' + (errs ? 'err' : 'live');
    const snap = Number(document.querySelector('main').dataset.snap || 0);   // set by the server-side snapshot (ops/apps-worker)
    $('upd').textContent = S.lastOk ? `${errs ? 'Partly updated' : 'Live'} · updated ${S.lastOk.toISOString().slice(11, 19)} UTC`
      : snap ? `Showing the server snapshot of ${new Date(snap * 1000).toISOString().slice(11, 19)} UTC; the RPCs did not answer your browser yet` : 'Could not reach the RPCs yet';
  }
}

async function scanLogs(head) {
  let from = S.scannedTo === null ? Math.max(CFG.deployBlock, head - CFG.logSpan * CFG.maxLogChunks) : S.scannedTo + 1;
  if (S.scannedTo === null && from > CFG.deployBlock) S.olderSkipped = true;
  for (let c = 0; c < CFG.maxLogChunks && from <= head; c++) {
    const to = Math.min(head, from + CFG.logSpan - 1);
    const [logs] = await batch(CFG.base.logs, [['eth_getLogs', [{ address: CFG.escrow, fromBlock: '0x' + from.toString(16), toBlock: '0x' + to.toString(16),
      topics: [[T.paid, T.armed, T.refunded, T.skipped]] }]]]);
    if (!Array.isArray(logs)) throw new Error('bad logs reply');
    for (const l of logs.slice(0, 2000)) {
      if (!l || !H32.test(l.transactionHash || '') || !Array.isArray(l.topics)) continue;
      S.events.set(l.transactionHash + ':' + l.logIndex, l);
      if ((l.topics[0] === T.paid || l.topics[0] === T.refunded) && l.topics[1] && typeof l.data === 'string' && l.data.length >= 66)
        S.outcome.set(Number(BigInt(l.topics[1])), { kind: l.topics[0] === T.paid ? 'paid' : 'refunded', amount: BigInt(l.data.slice(0, 66)) });
    }
    S.scannedTo = to; from = to + 1;
  }
  const latest = [...S.events.values()].sort((a, b) => Number(BigInt(b.blockNumber) - BigInt(a.blockNumber)) || Number(BigInt(b.logIndex) - BigInt(a.logIndex))).slice(0, CFG.maxEvents);
  const need = [...new Set(latest.map(l => l.blockNumber))].filter(b => !S.blockTs.has(b));
  if (need.length) {
    const r = await batch(CFG.base.calls, need.map(b => ['eth_getBlockByNumber', [b, false]]));
    need.forEach((b, i) => r[i] && S.blockTs.set(b, Number(BigInt(r[i].timestamp))));
  }
  S.latest = latest;
}

function guardLine(guards) {
  const open = guards.filter(g => g.status === 'open' && g.user.toLowerCase() === CFG.owner.toLowerCase() && BigInt(g.pool) !== 0n);
  return open.length ? open.reduce((a, g) => (g.line > a.line ? g : a)) : null;
}
function renderPosition(a, guards, ethPrice, now) {
  const coll = a[0], debt = a[1], hf = a[5]; const g = guardLine(guards);
  $('hfv').textContent = fmtHF(hf);
  $('sColl').textContent = '$' + fmtUnits(coll, 8, 2); $('sDebt').textContent = '$' + fmtUnits(debt, 8, 2);
  const m = $('meter'); m.textContent = '';
  const pos = v => Math.max(0, Math.min(100, (v - 1) * 100)) + '%';   // scale 1.00 .. 2.00
  m.append(el('span', { class: 'lab', style: 'left:0;transform:none' }, '1.00 liquidation'), el('span', { class: 'lab', style: 'right:0;left:auto;transform:none' }, '2.00'));
  const hfn = hf > 10n ** 30n ? Infinity : Number(hf) / 1e18;
  if (g) { const ln = Number(g.line) / 1e18; m.append(el('span', { class: 'mark', style: 'left:' + pos(ln) }), el('span', { class: 'lab ln', style: 'left:' + pos(ln) }, 'line ' + ln.toFixed(2))); }
  m.append(el('span', { class: 'fill', style: 'left:' + pos(hfn), title: 'health factor' }));
  const v = $('verdict');
  if (!g) { $('sLine').textContent = 'none open'; $('sDrop').textContent = '–'; v.className = 'verdict'; v.textContent = 'No open guard on this position right now.'; return; }
  const ln = Number(g.line) / 1e18; $('sLine').textContent = ln.toFixed(2) + ' (#' + g.id + ')';
  if (hfn >= ln) {
    const drop = 1 - ln / hfn; const px = Number(ethPrice) / 1e8;
    $('sDrop').textContent = isFinite(drop) ? (drop * 100).toFixed(1) + '%' : '–';
    v.className = 'verdict ok'; v.textContent = `Above the line: arm(${g.id}) reverts, nothing to do.` + (isFinite(drop) ? ` ETH at $${usd(px)} (Aave oracle); guard #${g.id} opens near $${usd(px * ln / hfn)}.` : '');
  } else {
    $('sDrop').textContent = 'crossed'; v.className = 'verdict bad';
    v.textContent = `Under the line: guard #${g.id} is open to rescuers now (arm, then repay at least the minimum).`;
  }
  $('posNote').textContent = 'Read with Pool.getUserAccountData. Liquidation starts at 1.00. The ETH-drop estimate assumes WETH is the only collateral and the debt is in USDC (true for this position).';
}
function renderGuards(guards, now) {
  const box = $('guards'); box.textContent = '';
  if (!guards.length) { box.append(el('p', { class: 'hint' }, 'No guards on this escrow yet.')); return; }
  for (const g of guards) {
    const tk = CFG.tokens[g.token.toLowerCase()] || { sym: short(g.token), dec: S.dec.get(g.token) ?? 18 };
    const armedLive = g.armedAt && now < g.armedAt + 3600;
    const pill = el('span', { class: 'pill ' + (armedLive && g.status === 'open' ? 'armed' : g.status) }, armedLive && g.status === 'open' ? 'armed' : g.status);
    const out = S.outcome.get(g.id);   // amount is zeroed on payout/refund: show what the event paid instead
    const money = g.status === 'open' || !out ? ` · bounty ${fmtUnits(g.amount, tk.dec, 4)} ${tk.sym}` : ` · ${out.kind} ${fmtUnits(out.amount, tk.dec, 4)} ${tk.sym}`;
    const meta = [`line HF ${(Number(g.line) / 1e18).toFixed(2)}`, money,
      ` · deadline ${utc(g.deadline)} UTC` + (g.status === 'open' ? (g.deadline > now ? ` (in ${dur(g.deadline - now)})` : ' (passed, refund pending)') : ''),
      ' · armed ' + (g.armedAt ? `${utc(g.armedAt)} UTC` + (armedLive ? ` (valid ${dur(g.armedAt + 3600 - now)} more)` : '') : 'never')];
    const m = el('span', { class: 'm' }, ...meta);
    if (g.status === 'paid' && BigInt(g.winner) !== 0n) m.append(' · winner ', addrLink(g.winner));
    m.append(' · owner ', addrLink(g.user));
    box.append(el('div', { class: 'b' }, el('span', { class: 'n' }, '#' + g.id), el('span', { class: 't' }, g.title || '(untitled)'), pill, m));
  }
}
function renderEvents() {
  const box = $('ev'); box.textContent = '';
  const L = S.latest || [];
  if (!L.length) box.append(el('p', { class: 'hint' }, 'No guard events yet.'));
  for (const l of L) {
    const t0 = l.topics[0], id = l.topics[1] ? Number(BigInt(l.topics[1])) : '?'; let name = '', detail = '', cls = 'refunded';
    try {
      if (t0 === T.paid) { const w = words(l.data); name = 'BountyPaid'; cls = 'paid';
        detail = el('span', {}, `${fmtUnits(w[0], 6, 4)} USDC to `, addrLink(toAddr(BigInt(l.topics[2]))), ' · proof (repay) ', txLink('0x' + w[1].toString(16).padStart(64, '0'))); }
      else if (t0 === T.armed) { const w = words(l.data); name = 'GuardArmed'; cls = 'armed'; detail = `HF ${fmtHF(w[0])}, valid until ${utc(w[1])} UTC`; }
      else if (t0 === T.refunded) { const w = words(l.data); name = 'BountyRefunded'; detail = el('span', {}, `${fmtUnits(w[0], 6, 4)} USDC to `, addrLink(toAddr(BigInt(l.topics[2])))); }
      else if (t0 === T.skipped) { name = 'CallbackSkipped'; cls = 'open'; detail = abiString(l.data, 0); }
    } catch (e) { detail = '(could not decode)'; }
    const ts = S.blockTs.get(l.blockNumber);
    box.append(el('div', { class: 'b' }, el('span', { class: 'n' }, '#' + id), el('span', { class: 't' }, ts ? utc(ts) + ' UTC' : 'block ' + Number(BigInt(l.blockNumber))),
      el('span', { class: 'pill ' + cls }, name), el('span', { class: 'm' }, detail, ' · tx ', txLink(l.transactionHash))));
  }
  if (S.olderSkipped) box.append(el('p', { class: 'hint' }, 'Older events were not scanned here; every hash is in the repo evidence.'));
  box.append(el('p', { class: 'hint' }, 'The Reactive side of each payout (react() and the callback) is on ', link(`${CFG.reactscan}/address/${CFG.reactive}`, 'reactscan', ''), '.'));
}
function renderWatcher(bal, until) {
  $('wBal').textContent = fmtUnits(bal, 18, 3);
  $('wUntil').textContent = until ? utc(until) + ' UTC' : '–';
  const left = until - Date.now() / 1000;
  $('wLeft').textContent = left > 0 ? dur(left) : 'run out';
  $('wLeft').style.color = left < 48 * 3600 ? 'var(--warn)' : '';
}

// ---------- rescuer log snapshot (static file published with the app) ----------
async function loadRescuerLog() {
  const asOf = $('rAsOf'), tb = $('rl');
  try {
    const r = await fetch('rescuer-log.json', { cache: 'no-store', credentials: 'omit' });
    if (r.status === 404) { asOf.textContent = 'No log snapshot is published with this copy of the app yet.'; return; }
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const txt = await r.text(); if (txt.length > 400000) throw new Error('too large');
    const d = JSON.parse(txt); if (!d || !Array.isArray(d.lines)) throw new Error('bad format');
    const st = d.last_start || {}, c = d.counts || {};
    asOf.textContent = '';
    asOf.append(`Log snapshot as of ${String(d.generated_at || '?').replace('T', ' ').replace('Z', ' UTC')}: a static copy published with the app, not live. `,
      `${c.checks ?? '?'} checks from ${String(d.first_at || '?').replace('T', ' ').replace('Z', '')} to ${String(d.last_at || '?').replace('T', ' ').replace('Z', ' UTC')}, ${c.failed ?? '?'} with rc ≠ 0. `,
      `Mode: ${st.mode === 'send' ? 'send (acts when a guard is under its line and the tip covers gas)' : st.mode === 'dry-run' ? 'dry run' : 'unknown'}`,
      st.interval_s ? `, one check every ${st.interval_s} s` : '', st.min_profit_usd ? `, profit gate $${st.min_profit_usd}` : '', '.');
    if (st.rescuer && /^0x[0-9a-fA-F]{40}$/.test(st.rescuer) && !/^0x0{36}dead$/i.test(st.rescuer)) asOf.append(' Rescuer wallet ', addrLink(st.rescuer), '.');
    tb.textContent = '';
    for (const x of d.lines.slice(-12).reverse()) {
      if (!x || typeof x.t !== 'string') continue;
      const act = String(x.action || '').slice(0, 40); const rc = Number(x.rc);
      const what = x.guard == null ? act : `guard #${Number(x.guard)} · HF ${String(x.hf ?? '–').slice(0, 12)} · line ${String(x.line ?? '–').slice(0, 12)} · ${act}`;
      tb.append(el('div', { role: 'listitem' }, el('span', { class: 'lt' }, x.t.slice(0, 19).replace('T', ' ')),
        el('span', { class: 'la' }, what, x.tx && H32.test(x.tx) ? el('span', {}, ' · ', txLink(x.tx)) : ''), el('span', { class: rc ? 'rc1' : 'lt' }, 'rc ' + rc)));
    }
  } catch (e) { asOf.textContent = 'Could not load the rescuer log snapshot (' + e.message + ').'; }
}

$('again').addEventListener('click', refresh);
setInterval(() => { if (!document.hidden && Date.now() >= S.next) refresh(); }, 1000);
document.addEventListener('visibilitychange', () => { if (!document.hidden && Date.now() >= S.next) refresh(); });
refresh(); loadRescuerLog();
})();

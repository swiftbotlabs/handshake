// NOT DEPLOYED (5 Dec 2026): see README.md in this folder. The live Guard view is static and reads the chain from the browser.
// Handshake Guard view: server-side snapshot. Runs only for /handshake/guard/ and /handshake/guard/snap.json (wrangler run_worker_first);
// every other path of the apps site is served by the static assets without touching this code.
// A Durable Object (GuardSnap) reads the same public RPCs as the page once a minute on its own alarm, with a generous time budget, and keeps
// the rendered values in its storage. A page request only reads that stored snapshot (one call, no RPC on the request path) and writes the
// health factor, guards and watcher runway into the HTML, so they show at first paint (and without JavaScript). Fails open: no snapshot,
// one older than 10 minutes, or any error serves the static page unchanged. Read-only: no keys, no writes to any chain.
const CFG = {
  owner: '0xb1B705981CDFfA4C3F5611A0F08318906A5D2Cc2',
  escrow: '0x011aD6cB25774b5Ae2613E2CAc6D7E78Ca47b6D9',
  reactive: '0xB1829f438e42A8a6Fc1a63eC01E3B035B46199eB',
  pool: '0xA238Dd80C259a72e81d7e4664a9801593F98d1c5',
  weth: '0x4200000000000000000000000000000000000006',
  base: ['https://mainnet.base.org', 'https://base-rpc.publicnode.com'],
  rn: ['https://mainnet-rpc.rnk.dev/'],
  usdc: '0x833589fcd6edb6e08f4c7c32d4f71b54bda02913',
  maxIds: 50, everyMs: 60000, budgetMs: 25000, maxAgeMs: 10 * 60000, pageWaitMs: 1500,
};
const SEL = { nextId: '0x61b8ce8c', guards: '0xc74fc077', bounties: '0xdc2f8744', tokenOf: '0xea78803f', account: '0xbf92857c',
  fundedUntil: '0xcb4e0cba', price: '0xb3596f07', provider: '0x0542975c', oracle: '0xfca513a8' };
const STATUS = ['none', 'open', 'paid', 'refunded'];
const HEX = /^0x[0-9a-fA-F]*$/;
const PAGES = new Set(['/handshake/guard/', '/handshake/guard/index.html']); const STATUS_PATH = '/handshake/guard/snap.json';


async function rpcBatch(urls, reqs, signal) {
  let last = new Error('no endpoint');
  for (const u of urls) {
    try {
      const sig = AbortSignal.any && AbortSignal.timeout ? AbortSignal.any([signal, AbortSignal.timeout(7000)]) : signal;   // one slow host must not eat the whole budget
      const r = await fetch(u, { method: 'POST', headers: { 'content-type': 'application/json' }, signal: sig,
        body: JSON.stringify(reqs.map((q, i) => ({ jsonrpc: '2.0', id: i + 1, method: q[0], params: q[1] }))) });
      if (!r.ok) throw new Error('HTTP ' + r.status);
      if (Number(r.headers.get('content-length') || 0) > 1e6) throw new Error('too large');
      const txt = await r.text(); if (txt.length > 1e6) throw new Error('too large');
      const res = JSON.parse(txt); if (!Array.isArray(res)) throw new Error('bad reply');
      const out = new Array(reqs.length);
      for (const x of res) { if (!x || typeof x.id !== 'number' || x.id < 1 || x.id > reqs.length || x.error) throw new Error('rpc error'); out[x.id - 1] = x.result; }
      if (out.some((v) => v === undefined)) throw new Error('missing');
      return out;
    } catch (e) { last = e; if (signal && signal.aborted) throw e; }
  }
  throw last;
}
const call = (to, data) => ['eth_call', [{ to, data }, 'latest']];
const u256 = (n) => BigInt(n).toString(16).padStart(64, '0');
const addrArg = (a) => a.toLowerCase().replace(/^0x/, '').padStart(64, '0');
function words(hex) {
  if (typeof hex !== 'string' || !HEX.test(hex) || (hex.length - 2) % 64) throw new Error('bad call result');
  const w = []; for (let i = 2; i < hex.length; i += 64) w.push(BigInt('0x' + hex.slice(i, i + 64))); return w;
}
const toAddr = (w) => '0x' + w.toString(16).padStart(40, '0').slice(-40);
function abiString(hex, wi) {
  const w = words(hex); const off = Number(w[wi]) / 32; if (!Number.isInteger(off) || off >= w.length) return '';
  const len = Math.min(Number(w[off]), 400); const h = hex.slice(2 + (off + 1) * 64, 2 + (off + 1) * 64 + len * 2);
  const b = new Uint8Array(h.length / 2); for (let i = 0; i < b.length; i++) b[i] = parseInt(h.substr(i * 2, 2), 16);
  return new TextDecoder('utf-8', { fatal: false }).decode(b).replace(/[\u0000-\u001f\u007f]/g, ' ').slice(0, 160);
}

async function readChain(signal) {
  const watcher = rpcBatch(CFG.rn, [['eth_getBalance', [CFG.reactive, 'latest']], call(CFG.reactive, SEL.fundedUntil)], signal)
    .then((r) => ({ bal: BigInt(r[0]), until: Number(words(r[1])[0]) })).catch(() => null);
  const r1 = await rpcBatch(CFG.base, [['eth_getBlockByNumber', ['latest', false]], call(CFG.escrow, SEL.nextId),
    call(CFG.pool, SEL.account + addrArg(CFG.owner)), call(CFG.pool, SEL.provider)], signal);
  const now = Number(BigInt(r1[0].timestamp)); const nextId = Number(words(r1[1])[0]); const acct = words(r1[2]);
  const ap = toAddr(words(r1[3])[0]);
  const [orc] = await rpcBatch(CFG.base, [call(ap, SEL.oracle)], signal);
  const oracle = toAddr(words(orc)[0]);
  const ids = []; for (let i = nextId - 1; i >= Math.max(1, nextId - CFG.maxIds); i--) ids.push(i);
  const reqs = [call(oracle, SEL.price + addrArg(CFG.weth))];
  for (const id of ids) reqs.push(call(CFG.escrow, SEL.guards + u256(id)), call(CFG.escrow, SEL.bounties + u256(id)), call(CFG.escrow, SEL.tokenOf + u256(id)));
  const r2 = await rpcBatch(CFG.base, reqs, signal);
  const guards = [];
  ids.forEach((id, k) => {
    const g = words(r2[1 + k * 3]); const b = r2[2 + k * 3]; const t = words(r2[3 + k * 3]);
    const user = toAddr(g[1]); if (BigInt(user) === 0n) return;
    const bw = words(b);
    guards.push({ id, pool: toAddr(g[0]), user, line: g[2], armedAt: Number(g[3]), deadline: Number(bw[1]), status: STATUS[Number(bw[3])] || 'unknown',
      amount: bw[4], title: abiString(b, 6), token: toAddr(t[0]) });
  });
  return { at: now, coll: acct[0], debt: acct[1], hf: acct[5], price: words(r2[0])[0], guards, watcher: await watcher };
}

// ---------- formatting (same rules as guard.js) ----------
const esc = (s) => String(s).replace(/[\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const pad = (n) => String(n).padStart(2, '0');
function utc(ts) { const d = new Date(Number(ts) * 1000); return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}`; }
function dur(s) { s = Math.max(0, Math.floor(s)); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return d ? `${d} d ${h} h` : h ? `${h} h ${m} min` : `${m} min`; }
const fmtUnits = (v, dec, dp) => (Number(v) / 10 ** dec).toLocaleString('en-US', { maximumFractionDigits: dp, minimumFractionDigits: Math.min(dp, 2) });
const usd = (x) => x.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const short = (a) => a.slice(0, 6) + '…' + a.slice(-4);

function view(s) {
  const owner = CFG.owner.toLowerCase();
  const open = s.guards.filter((g) => g.status === 'open' && g.user.toLowerCase() === owner && BigInt(g.pool) !== 0n);
  const g = open.length ? open.reduce((a, x) => (x.line > a.line ? x : a)) : null;
  const hfn = s.hf > 10n ** 30n ? Infinity : Number(s.hf) / 1e18;
  const v = { hfv: s.hf > 10n ** 30n ? '∞' : hfn.toFixed(4), sColl: '$' + fmtUnits(s.coll, 8, 2), sDebt: '$' + fmtUnits(s.debt, 8, 2),
    sLine: 'none open', sDrop: '–', verdictCls: 'verdict', verdict: 'No open guard on this position right now.' };
  const pos = (x) => Math.max(0, Math.min(100, (x - 1) * 100)) + '%';
  let meter = '<span class="lab" style="left:0;transform:none">1.00 liquidation</span><span class="lab" style="right:0;left:auto;transform:none">2.00</span>';
  if (g) {
    const ln = Number(g.line) / 1e18; v.sLine = ln.toFixed(2) + ' (#' + g.id + ')';
    meter += `<span class="mark" style="left:${pos(ln)}"></span><span class="lab ln" style="left:${pos(ln)}">line ${ln.toFixed(2)}</span>`;
    if (hfn >= ln) {
      const drop = 1 - ln / hfn; const px = Number(s.price) / 1e8;
      v.sDrop = isFinite(drop) ? (drop * 100).toFixed(1) + '%' : '–'; v.verdictCls = 'verdict ok';
      v.verdict = `Above the line: arm(${g.id}) reverts, nothing to do.` + (isFinite(drop) ? ` ETH at $${usd(px)} (Aave oracle); guard #${g.id} opens near $${usd(px * ln / hfn)}.` : '');
    } else { v.sDrop = 'crossed'; v.verdictCls = 'verdict bad'; v.verdict = `Under the line: guard #${g.id} is open to rescuers now (arm, then repay at least the minimum).`; }
  }
  meter += `<span class="fill" style="left:${pos(hfn)}" title="health factor"></span>`;
  v.meter = meter;
  let gh = '';
  for (const x of s.guards) {
    const isUsdc = x.token.toLowerCase() === CFG.usdc;
    const armedLive = x.armedAt && s.at < x.armedAt + 3600; const st = armedLive && x.status === 'open' ? 'armed' : x.status;
    const money = x.status === 'open' ? ` · bounty ${fmtUnits(x.amount, isUsdc ? 6 : 18, 4)} ${isUsdc ? 'USDC' : short(x.token)}` : '';
    const dl = ` · deadline ${utc(x.deadline)} UTC` + (x.status === 'open' ? (x.deadline > s.at ? ` (in ${dur(x.deadline - s.at)})` : ' (passed, refund pending)') : '');
    gh += `<div class="b"><span class="n">#${x.id}</span><span class="t">${esc(x.title || '(untitled)')}</span><span class="pill ${esc(st)}">${esc(st)}</span>` +
      `<span class="m">line HF ${(Number(x.line) / 1e18).toFixed(2)}${esc(money)}${esc(dl)} · armed ${x.armedAt ? esc(utc(x.armedAt)) + ' UTC' : 'never'}</span></div>`;
  }
  v.guards = gh || '<p class="hint">No guards on this escrow yet.</p>';
  if (s.watcher) {
    const left = s.watcher.until - s.at;
    v.wBal = fmtUnits(s.watcher.bal, 18, 3); v.wUntil = s.watcher.until ? utc(s.watcher.until) + ' UTC' : '–'; v.wLeft = left > 0 ? dur(left) : 'run out';
  }
  return v;
}

class Text { constructor(t) { this.t = t; } element(e) { e.setInnerContent(this.t); } }
class Html { constructor(h) { this.h = h; } element(e) { e.setInnerContent(this.h, { html: true }); } }
class Show { element(e) { const c = (e.getAttribute('class') || '').split(/\s+/).filter((x) => x && x !== 'js-only'); e.setAttribute('class', c.join(' ')); } }

// ---------- the Durable Object: one snapshot for the whole site, refreshed on its own alarm ----------
export class GuardSnap {
  constructor(state) { this.state = state; }
  async ensureAlarm() { if ((await this.state.storage.getAlarm()) == null) await this.state.storage.setAlarm(Date.now() + 1000); }
  async fetch() {
    await this.ensureAlarm();   // the first page view starts the loop; after that the alarm keeps itself going
    const [snap, st] = await Promise.all([this.state.storage.get('snap'), this.state.storage.get('status')]);
    return new Response(JSON.stringify({ snap: snap || null, status: st || null }), { headers: { 'content-type': 'application/json' } });
  }
  async alarm() {
    const t0 = Date.now(); const ctl = new AbortController(); const tm = setTimeout(() => ctl.abort(), CFG.budgetMs);
    try {
      const s = await readChain(ctl.signal);
      const v = view(s);
      await this.state.storage.put('snap', { at: s.at, read_at: Date.now(), v });
      await this.state.storage.put('status', { ok: true, at: new Date().toISOString(), ms: Date.now() - t0, watcher: !!v.wBal });
    } catch (e) {
      await this.state.storage.put('status', { ok: false, at: new Date().toISOString(), ms: Date.now() - t0, error: String((e && e.message) || e).slice(0, 120) });
    } finally {
      clearTimeout(tm);
      await this.state.storage.setAlarm(Date.now() + CFG.everyMs);
    }
  }
}

async function stored(env) {
  const stub = env.GUARD_SNAP.get(env.GUARD_SNAP.idFromName('guard-view'));
  const r = await Promise.race([stub.fetch('https://guard-snap/read'), new Promise((res) => setTimeout(() => res(null), CFG.pageWaitMs))]);
  if (!r || !r.ok) return null;
  return r.json();
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === STATUS_PATH && request.method === 'GET') {
      // public status of the snapshot loop (times, ok/error text from our own code; no secrets): used for the read-backs
      let d = null; try { d = await stored(env); } catch { d = null; }
      const snap = d && d.snap;
      const body = { snapshot_block_time: snap ? new Date(snap.at * 1000).toISOString() : null, read_at: snap ? new Date(snap.read_at).toISOString() : null,
        age_s: snap ? Math.round((Date.now() - snap.read_at) / 1000) : null, hf: snap ? snap.v.hfv : null, last_run: d && d.status };
      return new Response(JSON.stringify(body, null, 1) + '\n', { headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
    }
    const asset = await env.ASSETS.fetch(request);
    if (!PAGES.has(url.pathname) || request.method !== 'GET' || asset.status !== 200 || !(asset.headers.get('content-type') || '').includes('text/html')) return asset;
    let snap = null; try { const d = await stored(env); snap = d && d.snap; } catch { snap = null; }
    if (!snap || !snap.v || Date.now() - snap.read_at > CFG.maxAgeMs) return asset;
    const v = snap.v;
    const when = new Date(snap.at * 1000).toISOString().slice(11, 19);
    let rw = new HTMLRewriter()
      .on('main', { element(e) { e.setAttribute('data-snap', String(snap.at)); } })
      .on('#upd', new Text(`Server snapshot of block time ${when} UTC · reading the chain live…`))
      .on('#hfv', new Text(v.hfv)).on('#sColl', new Text(v.sColl)).on('#sDebt', new Text(v.sDebt)).on('#sLine', new Text(v.sLine)).on('#sDrop', new Text(v.sDrop))
      .on('#verdict', { element(e) { e.setAttribute('class', v.verdictCls); e.setInnerContent(v.verdict); } })
      .on('#meter', new Html(v.meter)).on('#guards', new Html(v.guards))
      .on('section[aria-labelledby="h-pos"]', new Show()).on('section[aria-labelledby="h-g"]', new Show());
    if (v.wBal) rw = rw.on('#wBal', new Text(v.wBal)).on('#wLeft', new Text(v.wLeft)).on('#wUntil', new Text(v.wUntil)).on('section[aria-labelledby="h-w"]', new Show());
    const out = rw.transform(asset);
    const h = new Headers(out.headers); h.set('cache-control', 'no-store'); h.delete('etag'); h.delete('content-length');
    return new Response(out.body, { status: 200, headers: h });
  },
};

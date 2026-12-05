# Guard view snapshot worker (NOT DEPLOYED)

Status 5 Dec 2026: built and tested locally, not deployed. A test deploy on Cloudflare's edge got HTTP 429 from the public RPCs, so the live
Guard view stays a static page that reads the chain from the visitor's browser (`web/guard/guard.js`).

`worker.js` is the `main` of the static-assets worker that serves the app. It runs only for `/handshake/guard/`, `/handshake/guard/index.html`
and `/handshake/guard/snap.json` (`run_worker_first`); every other path is plain static assets.

- `GuardSnap` (Durable Object) reads Base (Aave v3 Pool, guard escrow, Aave oracle) and Reactive mainnet (watcher) over public JSON-RPC
  once a minute on its own alarm, renders the values and stores them.
- A page request reads only that stored snapshot and writes it into the HTML (health factor, guards, watcher runway), so the values are
  there at first paint and without JavaScript; `guard.js` then keeps them live from the browser.
- Fails open: no snapshot, one older than 10 minutes, or any error serves the static page unchanged.
- `snap.json` shows the loop's last run (ok/error, duration) and the snapshot's age.

wrangler.toml additions:

```toml
main = "worker.js"
[assets]
binding = "ASSETS"
run_worker_first = ["/handshake/guard/", "/handshake/guard/index.html", "/handshake/guard/snap.json"]
[[durable_objects.bindings]]
name = "GUARD_SNAP"
class_name = "GuardSnap"
[[migrations]]
tag = "guard-snap-v1"
new_sqlite_classes = ["GuardSnap"]
```

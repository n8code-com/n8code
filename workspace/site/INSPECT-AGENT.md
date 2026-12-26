# Sites Inspect — agent setup instructions

Give this file to the workspace coding agent when a customer wants Sites Inspect
(page views, errors, Web Vitals, Lighthouse, session replay, live watch) wired
into their app. Most sites need no code changes: enabling Inspect in the N8 Code
dashboard (Sites → row menu → **Inspect**) rewrites `/etc/n8code/site.json` and
the site runtime (`/opt/n8code/site/server.mjs`) injects the tracker into HTML
pages automatically.

## What to check

1. **No code change needed** for normal static and server-rendered sites. The
   runtime serves `/__n8code/i.js` and `/__n8code/r.js` itself and adds
   `<script src="/__n8code/i.js" defer data-n8code-i="1">` before `</body>`.
2. **SPA route changes** are captured automatically (patched
   `history.pushState` / `replaceState` and `popstate`).
3. **Strict Content-Security-Policy**: if the app sets a CSP with a nonce or
   hash that blocks the injected tag, either allow `'self'` for script-src (the
   scripts are same-origin) or add the equivalent tag manually to the root HTML
   template:
   ```html
   <script src="/__n8code/i.js" defer data-n8code-i="1"></script>
   ```
   Add `data-consent="1"` when `Wait for visitor consent` is enabled, and
   `data-replay="1"` when `Record session replay` is enabled. Do not add the tag
   twice; the runtime skips injection when `data-n8code-i` already exists in
   the HTML.
4. **Consent**: when the site requires consent, wire the cookie banner to call:
   ```js
   window.n8codeInspect.consent(true)  // or false to stop collection
   ```
   Nothing is sent before `consent(true)`.
5. **Custom events** (optional):
   ```js
   window.n8codeInspect.track("signup_completed", { plan: "pro" })
   ```
   Names are capped at 100 chars; props are JSON-serialised and capped at 1000
   chars.
6. **Replay privacy**: inputs are masked by default and elements with
   `data-n8code-private` are blocked/masked. Add `data-n8code-private` to any
   element that must never appear in a replay (account balances, order details,
   admin panels). Do not remove `maskAllInputs` from the recorder options.
7. **Live watch** is watch-only and only shows sessions that are already being
   recorded (so consent rules apply). Never inject code that forwards clicks
   back into the visitor's browser.

## Where things live

- Browser script: `/opt/n8code/site/inspect.js` (served at `/__n8code/i.js`)
- Recorder bundle (rrweb, MIT): `/opt/n8code/site/inspect-replay.js`
  (served at `/__n8code/r.js`, loaded lazily only when replay is enabled)
- Receiver endpoints on the site origin: `POST /__n8code/i/c` (page views,
  errors, vitals) and `POST /__n8code/i/r` (replay events)
- Runtime config: `/etc/n8code/site.json` → `inspect: { enabled, token,
  endpoint, consentRequired, replay }` written by the control plane
- Settings/overview API: `GET/PATCH /api/sites/:id/inspect`,
  `GET /api/sites/:id/inspect/overview|errors|vitals|lighthouse|replays|live`
- Do not hardcode the ingest token or call the API ingest endpoint from the
  page; the runtime already batches and authenticates outbound pushes.

# Task: Web identity + browser UI — magic-link auth, notifier, deals API, landing page & dashboard (v1)

## Goal

Give the Surplus Scout SaaS a browser face: passwordless magic-link email auth, a pluggable
`Notifier` (Log + Bird backends), public read-only deals endpoints, and a static web frontend
(landing page + dashboard) served by the same FastAPI app. Liam must be able to open the app in
a browser, sign in with an email (magic link), and browse real scored deals.

## Context (read first)

- `src/surplus_scout_saas/app.py` — FastAPI `create_app(store, *, settings, stripe_webhook_secret, stripe_api_key)`. Endpoints for users, config, watches, credits, subscriptions, checkout, Stripe webhook, Telegram webhook, prompts, matches. Follow its conventions.
- `src/surplus_scout_saas/store.py` — tenant-scoped data access (SQLite/postgres via SQLAlchemy).
- `src/surplus_scout_saas/billing.py` — Stripe test-mode checkout session creation.
- `src/surplus_scout/db.py` — schema + `MIGRATIONS` list (currently ends at 12). **Do not add a migration unless genuinely required** (users table already has `email`).
- `src/surplus_scout/models.py`, `src/surplus_scout/watchlist.py` — listing/url helpers used by store.
- `tests/test_saas_*.py` — offline test conventions: SQLite test DB + `fastapi.testclient.TestClient`, no network.
- `pyproject.toml` — deps: httpx, fastapi, sqlalchemy, psycopg. Dev: pytest, ruff, respx.

## Requirements

### 1. Notifier — `src/surplus_scout_saas/notifier.py`

- `class Notifier(Protocol)`: `send_email(to: str, subject: str, html: str) -> bool`.
- `LogNotifier`: logs the email; keeps last 50 sent messages in memory at `.sent` (list of dicts `{"to","subject","html"}`) for test assertions.
- `BirdNotifier(access_key: str, from_email: str)`: calls the Bird (MessageBird) transactional email API via httpx (`POST https://rest.email.bird.com/v1/emails` with Bearer auth — keep the exact endpoint configurable via constructor arg `endpoint` defaulting to that URL). MUST NOT be constructed without a non-empty key (raise `ValueError`). Network never happens in tests (respx mock or never instantiated).
- `build_notifier(settings: dict) -> Notifier` — reads `{"backend": "log"|"bird", "access_key": ..., "from_email": ...}`; default `"log"`.
- Wire into `create_app(..., notifier=None, demo_mode=False)`; default `LogNotifier`. Also accept env `SAAS_NOTIFIER_BACKEND` etc. via a small helper so deployment can configure without code changes.

### 2. Magic-link auth — `src/surplus_scout_saas/auth.py`

- Token format: `base64url(email).base64url(expires_ts).hmac_sha256(secret, payload)` using stdlib `hmac`/`hashlib`/`base64` only. Secret from `create_app(..., auth_secret=...)` (default: env `SAAS_AUTH_SECRET` or per-process random secret; document that production must set it).
- `issue_magic_link(email, ttl_seconds=900) -> str` (URL path token).
- `verify_magic_token(token, now=None) -> str | None` (email or None; expiry + signature enforced).
- Endpoints in app.py:
  - `POST /auth/request-link` — body `{email}` → 202 always (no user enumeration); sends magic link via the notifier when configured to. Link URL: `{base_url}/auth/verify?token=***` (base from `SAAS_BASE_URL` env, default `http://localhost:8000`).
  - `GET /auth/verify?token=***` → 200 `{token, user_id, email}` on valid token (store the token so `/auth/me` can use it), 401 otherwise; on success creates a user row (email only) if none exists.
  - `GET /auth/me` with header `X-Saas-Token: ***` → `{user_id, email, tier}` or 401.
- **Demo escape hatch**: when `demo_mode=True` (env `SAAS_DEMO_MODE=true`), `POST /auth/request-link` response includes `dev_token` (the raw magic-link URL) so the demo works without a real mailbox. Gate strictly behind demo_mode.

### 3. Public deals API — in app.py

- `GET /deals?limit=50&offset=0&q=` — read-only feed from the existing `listings` table, newest first; optional `q` filters title ILIKE. Response: `{items: [{id, source, title, city, state, current_bid, ends_at, url, score?}], total}`. Join `scores` table if present for `score`; nullable otherwise.
- `GET /deals/{listing_id}` — full detail: listing row + any parsed/pricing rows available (`parsed`, `listing_prices`) + url. 404 if unknown.
- Public (no auth) — same stance as existing endpoints. Cap `limit` at 200.

### 4. Web frontend — `src/surplus_scout_saas/web/` (static, no build step)

Plain HTML/CSS/vanilla JS served by the app itself (mount via `app.mount` or `HTMLResponse`/`FileResponse`; no templating engine, no npm):

- `GET /` → **landing page**: product name "Surplus Scout", one-line pitch (deal radar for resellers — surplus equipment deals scored for profit), how-it-works (3 steps), two tiers (Free / Pro — prices configurable via a small `pricing` dict in the web module, default Free $0 and Pro $29/mo), and an email capture form that calls `POST /auth/request-link`. In demo mode the response's `dev_token` is rendered as a clickable "Open your magic link" button. Clean dark theme, mobile-friendly, no external CSS/JS CDNs (all local files).
- `GET /app` → **dashboard** (single page, JS):
  - Sign-in state: if no token in `localStorage`, show the email form; after magic-link verify, store token, call `/auth/me`.
  - Deals feed: fetch `/deals`, render cards/table with title, source, city/state, current bid, ending time, score badge; search box (`q`), pagination (limit/offset); click a deal → detail panel from `/deals/{id}` with link out to the listing URL.
  - "My prompts" section (requires sign-in): list `/users/{id}/prompts`, create prompt form (textarea + submit), pause/resume via existing status endpoint, and view matches for a prompt via `/users/{id}/matches`.
  - Credits balance display (`/users/{id}/credits`) and an "Upgrade" button that POSTs `/users/{id}/checkout` and redirects to the returned Stripe URL (if checkout unavailable, show a friendly message).
- Keep JS dependency-free and readable; one `app.js`, one `styles.css`, `index.html`, `app.html`.

### 5. Server entry point

- `src/surplus_scout_saas/__main__.py`: `python -m surplus_scout_saas` runs uvicorn on `SAAS_HOST` (default `0.0.0.0`) / `SAAS_PORT` (default `8000`), building the app from env (`create_app()` defaults) with `demo_mode` from `SAAS_DEMO_MODE`.
- Add `uvicorn>=0.30` to `dependencies` in pyproject.toml. **This is the ONLY approved new dependency** — an ASGI server is required to serve the web UI. Nothing else may be added.
- The repo `.venv` has no pip (it was made with uv). To install the new dep locally: `uv pip install --python .venv/bin/python -e ".[dev]"` (run from the repo root). CI installs from pyproject automatically.

### 6. Tests (all offline: SQLite, TestClient, no network)

- `tests/test_saas_auth.py`: token round-trip, expiry, tampered signature rejected, wrong-secret rejected; request-link 202 for unknown + known emails; LogNotifier.sent contains link only for known email; verify valid → 200 + user created + usable at `/auth/me`; expired → 401; demo_mode dev_token present when true, absent when false.
- `tests/test_saas_deals_api.py`: seeded listings come back paginated; `q` filters; `limit` capped at 200; `/deals/{id}` 200 + 404 paths; score field joined when scores exist.
- `tests/test_saas_web_ui.py`: `GET /` and `GET /app` return 200 HTML containing expected markers; static assets (styles.css, app.js) served; bird notifier tested with respx mock (never real network).
- BirdNotifier: no key → ValueError; with key + respx mock → correct endpoint/auth header.

## Acceptance Criteria

- `.venv/bin/pytest tests -q` — ALL pass (existing + new)
- `.venv/bin/ruff check src tests` — clean
- No new pip dependencies except `uvicorn`
- Existing endpoints behaviorally unchanged (their tests still pass untouched)
- `python -m surplus_scout_saas` starts the server (smoke-check manually: `curl localhost:PORT/health`, `curl localhost:PORT/` returns the landing HTML)

## Scope constraints (do NOT)

- Do not touch the scanner pipeline: `src/surplus_scout/` modules except `db.py` ONLY if a migration is genuinely required (prefer none), and nothing else.
- Do not duplicate scoring/pricing/watchlist logic — import from existing modules.
- No password hashing, no OAuth, no JWT library — HMAC tokens only.
- No network in tests; BirdNotifier never instantiated without a key.
- No npm/node build step; frontend is plain static files.
- Do not weaken existing tests; no `# noqa`; no suppressed errors.

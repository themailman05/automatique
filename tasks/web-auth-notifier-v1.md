# Task: Web auth (magic links) + Notifier interface + public deals API (v1)

## Goal

Give the SaaS a web identity and a public read surface: passwordless magic-link email
auth, a pluggable `Notifier` (Log + Bird backends), and public deals-feed endpoints.
No frontend in this task — API only.

## Context (read first)

- `src/surplus_scout_saas/` — `app.py` (FastAPI `create_app()`), `store.py`, `evaluation.py`, `billing.py`. Follow conventions.
- `src/surplus_scout/db.py` — migration pattern; next migration number after 12.
- `tests/test_saas_*.py` — offline test conventions (SQLite test DB, TestClient).
- `src/surplus_scout_saas/app.py` already has `POST /users` creating tenants with email.

## Requirements

1. **Notifier** — `src/surplus_scout_saas/notifier.py`:
   - `class Notifier(Protocol)`: `send_email(to: str, subject: str, html: str) -> bool`.
   - `LogNotifier`: prints/logs the email (used in demo + tests); keeps last N sent
     messages in memory accessible via `sent: list[dict]` for test assertions.
   - `BirdNotifier(access_key: str, from_email: str)`: calls the Bird/MessageBird
     transactional email API via httpx. MUST NOT be constructed without a key; network
     never happens in tests (respx mock or never instantiated).
   - `build_notifier(settings: dict) -> Notifier` — reads `{"backend": "log"|"bird", ...}`;
     default `"log"`. Wire into `create_app(..., notifier=None)` (default LogNotifier).
2. **Magic-link auth** — `src/surplus_scout_saas/auth.py`:
   - Token format: `base64url(email).base64url(expires_ts).hmac_sha256(secret, payload)`
     using stdlib `hmac`/`hashlib`/`base64` only. Secret from `create_app(..., auth_secret=...)`
     (default: env `SAAS_AUTH_SECRET` or a per-process random secret — document that
     production must set it).
   - `issue_magic_link(email, ttl_seconds=900) -> str` (the URL path token).
   - `verify_magic_token(token, now=None) -> str | None` (email or None; expiry + signature enforced).
   - Endpoints in app.py:
     - `POST /auth/request-link` — body `{email}` → 202 always (no user enumeration);
       if a `saas_users` row exists with that email, send the magic link via the notifier.
     - `GET /auth/verify?token=***` → 200 `{user_id, email}` on valid token, 401 otherwise;
       on success, if no user row exists yet, create one (email only).
     - `GET /auth/me` with header `X-Saas-Token: ***` → user info or 401.
   - **Demo escape hatch**: when app is constructed with `demo_mode=True` (env
     `SAAS_DEMO_MODE=true`), `POST /auth/request-link` response includes `dev_token`
     so the demo works without a real mailbox. Gate strictly behind demo_mode.
3. **Public deals API** — in app.py:
   - `GET /deals?limit=50&offset=0` — read-only feed from the existing `listings` table
     (newest first): `{items: [{id, source, title, city, state, current_bid, ends_at, url, score?}], total}`.
     Join `scores` table if present for a `score` field; nullable otherwise.
   - `GET /deals/{listing_id}` — full detail: listing row + any parsed/pricing rows
     available (`parsed`, `listing_prices`) + url. 404 if unknown.
   - These are public (no auth) — same stance as existing endpoints.
4. **Tenant linkage**: `POST /users` unchanged; magic-link verify creates/links users by
   email. A user created via magic link must appear in `/auth/me` and be able to use
   existing `/users/{id}/...` endpoints (no new authorization required — same stance).
5. **Tests** (`tests/test_saas_auth.py`, `tests/test_saas_deals_api.py`):
   - Token round-trip, expiry, tampered signature rejected, wrong-secret rejected.
   - request-link: 202 for unknown + known emails; LogNotifier.sent contains link only for known email.
   - verify: valid → 200 + user created; expired → 401; tampered → 401.
   - demo_mode: dev_token present when true, absent when false.
   - /deals: seeded listings come back paginated; /deals/{id} 404 + 200 paths.
   - All offline (SQLite, TestClient, no network).

## Acceptance Criteria

- `.venv/bin/pytest tests -q` — ALL pass; `.venv/bin/ruff check src tests` — clean
- No new pip dependencies (stdlib hmac/base64 + existing fastapi/httpx)
- Existing endpoints behaviorally unchanged

## Anti-patterns (do NOT)

- No password hashing, no OAuth, no JWT library — HMAC tokens only
- No network in tests; BirdNotifier never instantiated without a key
- Do not weaken existing tests; no `# noqa`

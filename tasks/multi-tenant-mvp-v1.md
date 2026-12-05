# Task: Multi-tenant SaaS MVP — users, per-user config, credits, Stripe test-mode billing

## Goal

Turn surplus-scout from a single-user scanner into a multi-tenant SaaS foundation:
paying users (resellers/dealers) get their own interests, watch entries, alert
routing, and a credit ledger for pay-per-tip alerts. This is the commercial MVP
scaffold — the existing scanner keeps working exactly as it does today.

## Context (read these first)

- `src/surplus_scout/db.py` — SQLAlchemy + `schema_migrations` pattern. Follow it for new tables.
- `src/surplus_scout/alerts/telegram.py` — existing Telegram bot with inbound commands (PR #1, merged as c3a6058). Onboarding commands extend this router; do not break existing commands.
- `src/surplus_scout/pipeline.py` + scoring/pricing modules — the alert engine. The SaaS layer reuses its confidence/net logic via imports; do NOT duplicate or modify scoring math.
- `config/config.yaml` — `alerts.snipe` / `personal_interests` show the shape of per-user config to generalize.
- `tests/` — pytest + respx conventions; `conftest.py` has a `settings` fixture. Current suite: 403 tests, all passing.

## Requirements

1. **New package `src/surplus_scout_saas/`** with a FastAPI app factory `create_app()` in `surplus_scout_saas/app.py`. Add `fastapi` to `pyproject.toml` dependencies and install it into `.venv` (`.venv/bin/pip install -e '.[dev]'` or `pip install fastapi`) so local checks resolve imports.
2. **Multi-tenant schema** (new tables via the db.py migration pattern; existing tables untouched):
   - `saas_users`: id, telegram_chat_id (unique, nullable), email (unique, nullable), tier ('free'|'pro'), stripe_customer_id, created_at
   - `saas_user_configs`: user_id FK (unique), interests JSON (list of {name, categories, keywords, exclude_keywords}), max_drive_hours, min_projected_net, min_bid_multiple, notify_channel ('telegram'|'email')
   - `saas_watch_entries`: user_id FK, listing_id nullable, url nullable, note, status ('active'|'removed'), created_at
   - `saas_subscriptions`: user_id FK, stripe_subscription_id (unique), status, tier, current_period_end
   - `saas_credit_ledger`: user_id FK, delta (int; +purchase, −spend), reason, listing_id nullable, created_at
3. **Tenant isolation**: every data-access path scoped by user_id. A test must prove user A's configs/watch entries/alerts never surface in user B's context.
4. **Per-user alert evaluation**: `evaluate_for_user(listing, user_config) -> decision|None` in `surplus_scout_saas/evaluation.py`, reusing engine confidence/net semantics via imports from `surplus_scout`.
5. **Stripe (test mode only — no live keys, no network in tests)**:
   - Webhook endpoint verifying the `Stripe-Signature` header (HMAC per Stripe spec); handles `checkout.session.completed` and `invoice.paid` → subscription upsert + credit ledger entries.
   - `create_checkout_session(user, plan)` helper. Unit tests use crafted/mocked payloads and signatures only.
6. **Credit ledger semantics**: buying credits adds +delta; spending on a tip subtracts −delta; insufficient balance is rejected (no negative balance).
7. **Telegram onboarding** (extend existing bot router): `/start` creates or links a `saas_users` row by chat id; `/config` shows the user's current config; `/watch <url|listing-id>` adds a watch entry.
8. **Tests** under `tests/test_saas_*.py`: schema/migrations, tenant isolation, per-user evaluation, webhook signature verification (valid + tampered payloads rejected), credit spend/reject. All tests offline — SQLite or the existing test-DB pattern, no live Postgres, no network.

## Acceptance Criteria

- `.venv/bin/pytest tests -q` — ALL tests pass (existing 403 + new), zero failures
- `.venv/bin/ruff check src tests` — clean
- Multi-tenant isolation test exists and passes
- Credit insufficient-balance rejection test passes
- Stripe webhook tests pass offline (valid signature accepted, tampered rejected)
- Existing scanner behavior unchanged: no edits to pipeline.py scoring/alert logic (imports only)

## Anti-Patterns (DO NOT)

- Do NOT delete, skip, or weaken existing tests
- Do NOT modify existing alert/gating/scoring behavior to make SaaS tests pass
- Do NOT add live Stripe keys or any network calls in tests
- Do NOT hardcode values to satisfy assertions
- Do NOT add `# noqa`/ignore comments to silence the linter

## Out of Scope (do NOT build)

- Landing page / frontend
- Live Stripe account or real keys
- Email delivery channel (schema field only)
- Deployment manifests / k8s changes

## References

- PR #1 (watchlist bot) merged as c3a6058 — inbound bot command pattern lives in telegram.py
- Commercial model: subscription core + pay-per-tip credits (snipe lane = the premium tip)

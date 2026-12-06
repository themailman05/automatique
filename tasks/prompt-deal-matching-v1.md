# Task: Prompt-driven deal matching (v1) — "tell it what you want, it watches everything"

## Goal

Add the matcha.fm-style core to the SaaS layer: a user writes ONE natural-language
prompt ("box truck or cargo van under $4k within 4 hours of Rochester, hydraulics a
plus"), the system structures it into an intent, and matches it against every listing
in the unified `listings` table. No delivery changes, no scanner changes — this is the
matching brain only.

## Context (read these first)

- `src/surplus_scout/models.py` — `Listing` dataclass (source, source_id, title,
  category, description, city/state/zip, lat/lon, current_bid, bid_count, ends_at).
- `src/surplus_scout/db.py` — SQLAlchemy Core + versioned migrations pattern
  (`schema_migrations`, append-only). Migration 11 added the `saas_*` tables; yours is
  migration 12. There is already a `listings` table — do NOT create a new one.
- `src/surplus_scout_saas/` — existing SaaS package: `app.py` (FastAPI `create_app()`),
  `store.py` (tenant-scoped data access), `evaluation.py`, `billing.py`. Follow its
  conventions exactly.
- `src/surplus_scout/sources/` — `Source` protocol + `REGISTRY` + `build_sources()`.
  Craigslist/FB are stubs today; do NOT implement them in this task.
- `src/surplus_scout/pricing/llm_pricer.py` — shows how remote LLM backends are
  configured. You may reference this pattern but this task must NOT require any live
  LLM or network at runtime or test time.
- `tests/` — pytest + respx conventions; `conftest.py` has fixtures. Current suite:
  424 tests, all passing.

## Requirements

1. **`saas_prompts` table** (migration 12, existing tables untouched):
   - `id`, `user_id` FK → saas_users (indexed), `prompt_text` (text),
     `intent_json` (parsed structured intent), `status` ('active'|'paused'|'archived'),
     `created_at`, `updated_at`.
2. **Intent parser** — `surplus_scout_saas/intent.py`:
   - `@dataclass Intent`: `categories: list[str]`, `keywords: list[str]`,
     `exclude_keywords: list[str]`, `budget_min: float | None`, `budget_max: float | None`,
     `radius_miles: float | None`, `nice_to_haves: list[str]`, `raw: str`.
   - `parse_prompt(text: str) -> Intent` — DETERMINISTIC parser (regex/keyword based):
     - dollar amounts ("under $4k", "$2000-5000", "max $3,500") → budget_min/budget_max
     - category/keyword nouns (truck, van, skid steer, forklift, imac, generator, …)
     - "within N hours/miles of X" → radius_miles (hours × 60 rough conversion ok)
     - "no X" / "exclude X" → exclude_keywords
   - No LLM calls in v1. The parser must be pure Python, fully testable offline.
3. **Matcher** — `surplus_scout_saas/matcher.py`:
   - `match_listing(intent: Intent, listing_row: dict) -> MatchResult | None`
     where MatchResult has `score: float`, `reasons: list[str]`.
   - Hard filters (return None on fail): budget_max below current_bid/price;
     any exclude_keyword in title/description; category mismatch when intent has
     explicit categories (token overlap on title+category+description).
   - Scoring: keyword overlap weight, budget headroom (bid well under budget_max scores
     higher), recency of `ends_at`. Keep it transparent and deterministic — no embeddings,
     no external services. Document the scoring weights in a module docstring.
   - `rank_matches(intent: Intent, listings: Iterable[dict], limit: int = 20) -> list[MatchResult]`
     sorting desc by score, ties broken by ends_at soonest first.
4. **Store additions** — `surplus_scout_saas/store.py`:
   - `create_prompt(conn, user_id, prompt_text) -> dict` (parses intent on insert)
   - `list_prompts(conn, user_id, status='active') -> list[dict]`
   - `set_prompt_status(conn, user_id, prompt_id, status) -> bool` (tenant-scoped;
     False if prompt not owned by user)
   - `recent_listings(conn, limit: int = 500) -> list[dict]` — newest rows from the
     existing `listings` table.
5. **API endpoints** (extend `create_app()` in app.py; same unauthenticated style as
   existing endpoints):
   - `POST /users/{user_id}/prompts` — body `{prompt_text}` → 201 with parsed intent;
     404 unknown user; 400 empty/oversized (>2000 chars) prompt
   - `GET /users/{user_id}/prompts` — list with statuses
   - `PATCH /users/{user_id}/prompts/{prompt_id}` — body `{status}` → pause/resume/archive
   - `GET /users/{user_id}/matches?limit=20` — for each active prompt, ranked matches
     against `recent_listings`; response shape:
     `{matches: [{prompt_id, prompt_text, results: [{listing_id, title, score, reasons, current_bid, ends_at}]}]}`
6. **Tests** under `tests/test_saas_prompts.py` and `tests/test_saas_matcher.py`:
   - Intent parser: budget parsing ($4k, $2,000-5,000, max $3,500), radius ("within
     4 hours", "within 200 miles"), exclusions, category extraction; empty/garbage
     input degrades gracefully (no exceptions, empty intent).
   - Matcher: budget hard filter, exclusion filter, category mismatch None, keyword
     scoring sanity (better overlap → higher score), ranking order + tie-break.
   - API: create/list/patch prompts, tenant isolation (user A's prompts never appear
     for user B; patching someone else's prompt → 404), matches endpoint shape.
   - All offline: SQLite test DB, no network, no live LLM.

## Acceptance Criteria

- `.venv/bin/pytest tests -q` — ALL tests pass (existing 424 + new), zero failures
- `.venv/bin/ruff check src tests` — clean
- Matcher + parser are pure/deterministic (same input → same output, no randomness)
- Existing scanner pipeline, scoring, and SaaS endpoints unchanged behaviorally

## Anti-patterns (do NOT)

- Do not delete or weaken existing tests; do not add `# noqa` to silence ruff
- Do not modify the scanner pipeline, scoring, or pricing modules
- Do not implement Craigslist/FB adapters or any network source in this task
- Do not add embedding/vector stores, LLM calls, or new pip dependencies
- Do not touch the `listings` table schema — read from it only

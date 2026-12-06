# Task: Craigslist source adapter (v1) — fill the stub, prove the registry

## Goal

Implement the `CraigslistSource` stub as a real source that returns normalized
`Listing` objects, proving the pluggable-source registry end-to-end. Polite, offline-testable.

## Context (read first)

- `src/surplus_scout/sources/base.py` — `Source` protocol (`search(location)`, `enrich(listing)`), `StubSource`.
- `src/surplus_scout/sources/craigslist.py` — current stub.
- `src/surplus_scout/sources/govdeals.py` + `tests/test_govdeals_pipeline.py` — the reference implementation + its offline test conventions (respx/httpx mocks, HTML fixtures under `tests/fixtures/`).
- `src/surplus_scout/models.py` — `Listing`, `Location`.
- `src/surplus_scout/sources/__init__.py` — `REGISTRY`, `build_sources()`. Do not change the registry contract.

## Requirements

1. **Real `CraigslistSource`** in `src/surplus_scout/sources/craigslist.py`:
   - `search(location)`: query Craigslist search results for a location (region subdomain from settings, e.g. `rochester.craigslist.org`), categories from settings (default: matters — tools, semi-trucks, auto parts etc. — keep a small default list), via the public RSS/JSON endpoint if available, else parse the HTML search page. Keep request count per search small (paginate at most 2 pages).
   - Normalize each result into `Listing`: source="craigslist", source_id = posting id from URL, title, price (`current_bid` semantics: price asked), city/state/zip from posting, url, description snippet, `ends_at=None` (classifieds don't close), photos into `raw["photos"]`.
   - Respect settings: `enabled`, `regions` (list), `categories` (list), `max_pages`, `polite_delay_seconds` (default 2.0; used between requests — implement with `time.sleep` but make it injectable/skippable in tests via settings `polite_delay_seconds: 0`).
   - Failures: network errors per-region are logged and skipped, never crash the whole search (yield what succeeded).
2. **Dedup hook**: listings from craigslist must carry `raw["source"]` + `raw["external_id"]` consistent with the `Listing.key` contract so the existing persistence dedup works unchanged. Do NOT modify the pipeline.
3. **Tests** (`tests/test_craigslist_source.py`), fully offline:
   - Fixture HTML/RSS samples in `tests/fixtures/craigslist/` (hand-crafted, 3-5 listings).
   - Parsing: title/price/location/url/ids extracted correctly; garbage rows skipped without exceptions.
   - Region/category settings respected (mock the HTTP layer with respx like the govdeals tests).
   - `polite_delay_seconds=0` in tests; assert no real network is ever attempted (respx asserts all requests).
   - Registry test: `build_sources({"craigslist": {"enabled": True, ...}})` returns the real source, not the stub.

## Acceptance Criteria

- `.venv/bin/pytest tests -q` — ALL tests pass (existing + new), zero failures
- `.venv/bin/ruff check src tests` — clean
- No network calls in tests; no new pip dependencies (stdlib + existing httpx/respx only)

## Anti-patterns (do NOT)

- Do not hit the real network in tests or add live-credential requirements
- Do not modify the pipeline, scoring, or other sources
- Do not delete/weaken existing tests; no `# noqa`

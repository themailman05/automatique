# Saved-filter search: LLM-compiled filter sets, hit-feed emails, second-pass semantic eval + query eval dataset

## Description

PR #6 shipped the deterministic /search (parse-per-request) plus the teaser paywall. That model re-evaluates the prompt on every search, and deterministic-only matching has known failure modes: the keyword lexicon over-matches across domains (a "corvette" search matched "stingray" and surfaced a boat — Stingray is both a Corvette trim and a boat model), and some user concepts have no corresponding filter on any single source ("pickup trucks" spans autotrader/govdeals/craigslist differently per source).

Redesign direction (Liam):
1. The prompt becomes a SAVED FILTER SEARCH, compiled ONCE by the LLM — not re-evaluated per search. Saved filters drive a feed and email hits.
2. Second-pass semantic eval: deterministic filter output is the candidate set; an LLM eval pass checks candidates against the original user prompt and drops/downgrades false positives (the boat-for-corvette case).
3. A dataset of the query types people actually ask, plus an eval set for refining filter precision over time.

## Design Notes

1) Compile-once filter sets:
- LLM compiler with an INJECTABLE client (dependency injection — tests use a fake; prod uses the chonk judge endpoint or anthropic per config). The intent.py lexicon serves as a prior/validation layer, not the sole source of truth.
- FilterSet JSON schema: {categories, keywords, exclude_keywords, budget_min, budget_max, geo {radius_miles, near}, sources, nice_to_haves, unmapped_concepts, semantic_notes}.
- Compilation happens at prompt create/edit (POST/PATCH /users/{id}/prompts); persist on the prompts table (extend intent_json or add compiled_filters + compiler + compiled_at). Searches and feeds use the stored FilterSet — zero LLM calls at search time.

2) Hit feed + email:
- New listing ingested (or on the digest cycle) -> apply each active users saved FilterSet deterministically -> candidates -> second-pass eval -> hits -> email via the existing notifier/digest plumbing, respecting per-user cadence.

3) Second-pass semantic eval:
- LLM judge with structured output {match: bool, confidence, reason}; runs only on deterministic candidates (cost-bounded), batched, cached per (listing, filter-set) pair. Rejection reasons are logged for eval/telemetry.

4) Query dataset + eval harness:
- evals/query_dataset.(yaml|jsonl): 30+ realistic queries across sources/categories. MUST include: corvette-stingray-vs-boat regression; "pickup trucks" cross-source unmapped-concept case; budget edge ("under $10k"); geo ("within 4 hours of Rochester"); negation ("no salvage title"); multi-category.
- Each entry: query, golden FilterSet assertions (what must/must-not appear in compiled filters), and expected match/non-match listing fixtures.
- Harness runs OFFLINE (fake/recorded LLM responses), reports compile precision + second-pass precision; CI runs it fast with no network; optional live run with keys for real refinement (Braintrust-tracked when available).

5) The PR #6 teaser paywall keeps working: /search for signed-in users uses the stored FilterSet.

## Acceptance Criteria

1. Prompt create/edit compiles via the injectable LLM client; tests assert the stored FilterSet shape AND that a subsequent search makes zero LLM calls (counting fake).
2. Unmappable concepts are recorded (unmapped_concepts) and fall back to keyword search — never silently dropped.
3. Feed: saved filters applied to fixture listings produce hits; ONLY second-pass-approved hits reach the email digest (fake judge); cadence respected.
4. Corvette/stingray regression: a fixture BOAT listing that keyword-matches "stingray" is rejected by second-pass eval for a corvette prompt (assert exclusion + reason logged); a genuine Corvette Stingray fixture passes.
5. "pickup trucks" case: compiles to keyword fallback + unmapped flag; second-pass eval on a mixed fixture set surfaces only actual trucks.
6. Query dataset has >=30 entries covering the cases above; the offline harness runs in CI, exits 0, and reports precision; it works with no network and no API keys.
7. All prior tests stay green; ruff check src tests clean; zero changes under src/surplus_scout/ (scanner/scoring/pricing) — read-only use only.
8. Address the PR #6 review findings (scored 0.88): landing {{pro_*}} placeholder rendering; _viewer_tier must catch store errors beyond HTTPException; avoid re-ranking all 500 candidates per request where cheap; teaser key omitted-vs-null consistency.

## Notes

- Every LLM access must be injectable; CI must never touch the network or require keys.
- Reuse existing plumbing: prompts table, notifier.py, alerts/digest.py, intent.py lexicon as compile prior.
- Judge endpoints: chonk (http://100.93.91.31:8083/v1, qwen4-35b-a3b) or anthropic per config; cache second-pass verdicts.
- Cost-bounded: second-pass eval runs only on deterministic candidates, batched.
- CI gate (.github/workflows/ci.yml): pytest tests -q then ruff check src tests. Local: .venv/bin/pytest tests -q, .venv/bin/ruff check src tests.
- Follow existing test patterns: tests/test_saas_search.py (new in PR #6), test_saas_prompts.py, test_saas_matcher.py, conftest.py.
- Do not touch the surplus_scout package, scanner pipeline, scoring, or pricing — SaaS layer only.

Labels: repo:surplus-scout

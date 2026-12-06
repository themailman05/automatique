# Review-gate findings for PR #7 (saved-filter search) — address ALL of these

Source: factory review gate, run 20261206-095941-878679, verdict PASS overall 0.84/1.0
(bar 1.0). Posted as the PR review comment on https://github.com/themailman05/surplus-scout/pull/7.

This is a RETRY: the branch already contains commits that passed CI but scored below the bar.
At least one commit is REQUIRED addressing every finding below. Concluding "the task is
already done" is a FAILURE. Do NOT weaken tests, suppress checks, or delete acceptance
criteria to chase the score — fix the substance.

## Findings to address

1. **Circular second-pass precision (correctness 0.8):** the offline eval harness
   (query_eval.py) defaults the recorded judge verdict to "agrees with expect" when a
   recorded verdict is absent. That makes second-pass precision partly circular — the
   harness grades itself. Fix: when a recorded judge verdict is missing, mark the case
   as unresolved/skipped (NOT agreeing), exclude it from the precision denominator, and
   report the skip count. Precision must only be computed over cases with a real
   recorded verdict.

2. **AC8 evidence missing (acceptance_criteria 0.8):** PR #6 review findings — landing
   placeholder rendering, `_viewer_tier` error handling, re-ranking cost, teaser key
   consistency — are not clearly evidenced in the diff or test naming. Add explicit
   regression tests for each of the four AC8 items and reference them by AC8 in test
   names/comments so the evidence is auditable.

3. **LLM compile path untested against a real backend (correctness 0.8):** default
   SAAS_LLM_BACKEND=none means the LLM compile path only runs via fakes/recorded
   responses in CI. Add a smoke path (opt-in via env, e.g. SAAS_LLM_BACKEND=chonk with
   the judge endpoint) plus a test that exercises the real compile code path with a
   stubbed-but-real-shaped HTTP response, and document how to run it.

4. **Dataset coverage only asserted via tests (completeness 0.8):** the >=30-entry query
   dataset is validated only through test code. Add a direct dataset assertion step (or
   extend query_eval) that counts entries, checks schema on every entry, and fails the
   build if the dataset drops below the mandated coverage (corvette/stingray,
   pickup-trucks, budget, geo, negation).

5. **requirements_met 0.8 / code_quality 0.8:** no specific defects were cited — keep
   the existing module separation (filters/semantic/feed/llm/query_eval/store) and
   maintain the documented dataset schema while fixing 1-4.

## Bar

Gate requires: verdict PASS, overall >= 1.0, completeness >= 1.0, correctness >= 1.0.

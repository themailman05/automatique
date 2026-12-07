#!/usr/bin/env python3
"""
CI/CD hook: Score a PR and post results as a GitHub PR comment.

Called from a GHA workflow step. Reads PR context from env vars,
runs the LLM scorer, posts a comment with scores + Braintrust link.

Environment:
  GITHUB_REPOSITORY   — owner/repo
  PR_NUMBER            — PR number
  PR_BRANCH            — branch name
  BRAINTRUST_API_KEY   — for scoring + logging
  BRAINTRUST_CC_PROJECT — project name (default: Factory)
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import braintrust
from braintrust import wrap_openai
from openai import OpenAI

PROJECT = os.environ.get("BRAINTRUST_CC_PROJECT", "Factory")
# Quality bar (RALPH_SCORE_GATE). The verdict is derived from these numbers,
# not from the judge's coarse PASS/FAIL label (2026-12-07 contradiction fix).
try:
    GATE = float(os.environ.get("RALPH_SCORE_GATE", "1.0"))
except ValueError:
    GATE = 1.0
REPO_SLUG = os.environ.get("GITHUB_REPOSITORY", "")
PR_NUMBER = os.environ.get("PR_NUMBER", "")
PR_BRANCH = os.environ.get("PR_BRANCH", "")
RUN_ID = os.environ.get("GITHUB_RUN_ID", "unknown")
RUN_URL = f"https://github.com/{REPO_SLUG}/actions/runs/{RUN_ID}"

if not PR_NUMBER or not REPO_SLUG:
    print("Missing PR_NUMBER or GITHUB_REPOSITORY", file=sys.stderr)
    sys.exit(1)

# ── Gather PR context ────────────────────────────────────────────────────────

# Get PR body (contains task spec)
pr_body = subprocess.check_output(
    ["gh", "pr", "view", PR_NUMBER, "--json", "body,title", "-q", ".body"],
    text=True, stderr=subprocess.DEVNULL
).strip()

pr_title = subprocess.check_output(
    ["gh", "pr", "view", PR_NUMBER, "--json", "title", "-q", ".title"],
    text=True, stderr=subprocess.DEVNULL
).strip()

# Get diff
diff_stat = subprocess.check_output(
    ["gh", "pr", "diff", PR_NUMBER, "--stat"],
    text=True, stderr=subprocess.DEVNULL
)[:2000]

diff_content = subprocess.check_output(
    ["gh", "pr", "diff", PR_NUMBER],
    text=True, stderr=subprocess.DEVNULL
)[:15000]

# Get CI check results
checks_json = subprocess.check_output(
    ["gh", "pr", "checks", PR_NUMBER, "--json", "name,state,link"],
    text=True, stderr=subprocess.DEVNULL
)
checks = json.loads(checks_json)
ci_summary = "\n".join(
    f"{'✅' if c['state']=='SUCCESS' else '❌' if c['state']=='FAILURE' else '⏳'} {c['name']}: {c['state']}"
    for c in checks
)

# Extract task spec from PR body (between ### Task and ---)
task_text = pr_body
task_match = re.search(r'### Task\s*\n(.*?)(?:\n---|\Z)', pr_body, re.DOTALL)
if task_match:
    task_text = task_match.group(1).strip()

# Beads tracker reference — ralph.sh embeds the issue id in the PR body.
# (Runs in CI without access to the beads DB, so this is display-only; the
# full spec — including acceptance criteria — lives in the ### Task section.)
bead_ref = ""
bead_match = re.search(r'Tracker issue:\s*`?([\w-]+)`?', pr_body)
if bead_match:
    bead_ref = bead_match.group(1)

# ── Score with LLM ───────────────────────────────────────────────────────────

scoring_prompt = f"""You are evaluating a code PR produced by an automated software factory.

## Original Task
{task_text}

## Beads Tracker
{('Issue: ' + bead_ref) if bead_ref else '(no beads issue linked)'}

## PR: {pr_title}
{diff_stat}

## Diff (truncated)
```diff
{diff_content[:10000]}
```

## CI Results
{ci_summary}

---

Score this PR on the following dimensions (0.0 to 1.0 each):

1. **requirements_met**: Did the PR address ALL requirements listed in the task?
2. **acceptance_criteria**: Did the PR meet the stated acceptance criteria?
3. **no_regressions**: Did the PR avoid the "DO NOT" items and not break existing functionality?
4. **correctness**: Is the implementation actually correct — does it do what the spec asks, handle edge cases, no bugs or half-wired logic?
5. **code_quality**: Is the code well-structured, idiomatic, and maintainable?
6. **completeness**: Is this a complete solution or partial/WIP?

Respond in JSON:
```json
{{
  "requirements_met": {{"score": 0.0, "reason": "..."}},
  "acceptance_criteria": {{"score": 0.0, "reason": "..."}},
  "no_regressions": {{"score": 0.0, "reason": "..."}},
  "correctness": {{"score": 0.0, "reason": "..."}},
  "code_quality": {{"score": 0.0, "reason": "..."}},
  "completeness": {{"score": 0.0, "reason": "..."}},
  "overall": {{"score": 0.0, "reason": "one-line summary"}},
  "verdict": "PASS|FAIL|NEEDS_WORK"
}}
```

Overall = weighted avg: requirements_met (25%), correctness (25%), acceptance_criteria (15%), no_regressions (15%), completeness (10%), code_quality (10%).
Set verdict to PASS only if overall >= {GATE:.2f} AND completeness >= {GATE:.2f} AND correctness >= {GATE:.2f} (the factory quality bar); otherwise NEEDS_WORK. The verdict field is advisory — a deterministic gate re-checks the numbers, so score honestly.
"""

client = wrap_openai(OpenAI(
    api_key=os.environ.get("BRAINTRUST_API_KEY"),
    base_url="https://api.braintrust.dev/v1/proxy",
))

response = client.chat.completions.create(
    model=os.environ.get("FACTORY_JUDGE_MODEL", "claude-sonnet-5-5"),
    messages=[
        {"role": "system", "content": "You are a code review scorer. Be precise and honest."},
        {"role": "user", "content": scoring_prompt},
    ],
    temperature=0,
    max_tokens=2000,
)

raw = response.choices[0].message.content
json_match = re.search(r'```json\s*(.*?)\s*```', raw, re.DOTALL)
scores_json = json.loads(json_match.group(1) if json_match else raw)

scores = {}
reasons = {}
for key in ["requirements_met", "acceptance_criteria", "no_regressions", "correctness", "code_quality", "completeness", "overall"]:
    entry = scores_json.get(key, {})
    scores[key] = float(entry.get("score", 0.0))
    reasons[key] = entry.get("reason", "")

judge_verdict = scores_json.get("verdict", "UNKNOWN")

# Deterministic gate verdict from the numbers: the judge's coarse label used to
# be printed as "the verdict", so a 0.87 score against a 0.90 bar displayed
# "verdict PASS ... BELOW BAR" — self-contradictory on PRs and in traces.
overall_v = scores.get("overall", 0.0)
comp_v = scores.get("completeness", overall_v)
corr_v = scores.get("correctness", overall_v)
verdict = "PASS" if (overall_v >= GATE and comp_v >= GATE and corr_v >= GATE) else "FAIL"

# ── Log to Braintrust ────────────────────────────────────────────────────────

logger = braintrust.init_logger(project=PROJECT)
span = logger.log(
    input={"task": task_text[:5000], "bead": bead_ref, "pr_title": pr_title},
    output={"verdict": verdict, "pr": f"https://github.com/{REPO_SLUG}/pull/{PR_NUMBER}", "ci": ci_summary},
    scores=scores,
    metadata={
        "scorer": "ci-pr-scorer",
        "pr_number": PR_NUMBER,
        "branch": PR_BRANCH,
        "run_url": RUN_URL,
        "reasons": reasons,
        "gate": GATE,
        "judge_verdict": judge_verdict,
    },
)

# Get Braintrust trace URL
bt_org = os.environ.get("BRAINTRUST_ORG_ID", "")
trace_url = f"https://www.braintrust.dev/app/{PROJECT}/logs"

# ── Post GitHub PR comment ───────────────────────────────────────────────────

verdict_emoji = {"PASS": "✅", "NEEDS_WORK": "⚠️", "FAIL": "❌"}.get(verdict, "❓")

def score_bar(score):
    filled = int(score * 10)
    return "█" * filled + "░" * (10 - filled)

comment = f"""## 🏭 L'Automatique — PR Evaluation

{verdict_emoji} **Gate verdict: {verdict}** (overall: {scores['overall']:.2f}/1.0, bar {GATE:.2f}) — judge label: {judge_verdict} (advisory)

> {reasons.get('overall', '')}

### Scores

| Criteria | Score | Detail |
|----------|-------|--------|
| Requirements Met | `{score_bar(scores['requirements_met'])}` {scores['requirements_met']:.2f} | {reasons.get('requirements_met', '')} |
| Acceptance Criteria | `{score_bar(scores['acceptance_criteria'])}` {scores['acceptance_criteria']:.2f} | {reasons.get('acceptance_criteria', '')} |
| No Regressions | `{score_bar(scores['no_regressions'])}` {scores['no_regressions']:.2f} | {reasons.get('no_regressions', '')} |
| Correctness | `{score_bar(scores['correctness'])}` {scores['correctness']:.2f} | {reasons.get('correctness', '')} |
| Code Quality | `{score_bar(scores['code_quality'])}` {scores['code_quality']:.2f} | {reasons.get('code_quality', '')} |
| Completeness | `{score_bar(scores['completeness'])}` {scores['completeness']:.2f} | {reasons.get('completeness', '')} |

### CI Status
{ci_summary}

### Observability
🔗 [Braintrust Trace]({trace_url})
🔗 [CI Run]({RUN_URL})

---
<sub>Scored by L'Automatique CI eval • Model: {os.environ.get("FACTORY_JUDGE_MODEL", "claude-sonnet-5-5")}</sub>
"""

# Post comment via gh CLI
subprocess.run(
    ["gh", "pr", "comment", PR_NUMBER, "--body", comment],
    check=True, text=True
)

print(f"✅ Posted eval comment on PR #{PR_NUMBER}")
print(f"   Verdict: {verdict} ({scores['overall']:.2f})")

#!/usr/bin/env python3
"""
PR Scorer — evaluates factory output against original task criteria.

Inputs:
  1. Original prompt/message from Liam (what was asked)
  2. Beads issue (acceptance criteria, design notes, requirements)
  3. PR diff (what was actually done)
  4. CI results (did it pass?)

Scores using Braintrust LLM scorer:
  - requirements_met: Did the PR satisfy all requirements from the task?
  - acceptance_criteria: Did it meet the stated acceptance criteria?
  - no_regressions: Did it avoid breaking things (DO NOT list)?
  - overall: Weighted composite

Usage: ./score_pr.py <run-dir>
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import braintrust
from braintrust import Eval, init_logger

RUN_DIR = Path(sys.argv[1]) if len(sys.argv) > 1 else None
if not RUN_DIR or not (RUN_DIR / "result.json").exists():
    print("Usage: score_pr.py <run-dir>", file=sys.stderr)
    sys.exit(1)

PROJECT = os.environ.get("BRAINTRUST_CC_PROJECT", "Factory")

# ── Load run data ─────────────────────────────────────────────────────────────

# result.json may contain raw control chars (harness-written); be lenient.
result = json.loads((RUN_DIR / "result.json").read_text(), strict=False)
task_text = (RUN_DIR / "task.md").read_text() if (RUN_DIR / "task.md").exists() else ""

run_id = result["run_id"]
status = result["status"]
iters = int(result["iterations"])
branch = result.get("branch", "")

# result["pr"] may carry harness noise ("Warning: ..." prefix); extract the URL.
_pr_m = re.search(r"https://github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)", result.get("pr", "") or "")
pr_url = (f"https://github.com/{_pr_m.group(1)}/{_pr_m.group(2)}/pull/{_pr_m.group(3)}"
          if _pr_m else result.get("pr", ""))

# Repo: prefer the PR's own repo (~/src/<name>), then env override, then legacy default.
def _repo_from_pr() -> str:
    if not _pr_m:
        return ""
    cand = os.path.expanduser(f"~/src/{_pr_m.group(2)}")
    return cand if os.path.isdir(os.path.join(cand, ".git")) else ""

REPO = _repo_from_pr() or os.environ.get("RALPH_REPO", os.path.expanduser("~/src/flowstate"))

# ── Gather evidence ──────────────────────────────────────────────────────────

# Prefer the PR's actual base (stacked PRs); fall back to default-branch detection.
def _ref_exists(ref: str) -> bool:
    return subprocess.run(["git", "-C", REPO, "rev-parse", "--verify", ref],
                          stderr=subprocess.DEVNULL).returncode == 0

BASE = "origin/main"
if pr_url:
    try:
        base_ref = subprocess.check_output(
            ["gh", "pr", "view", pr_url, "--json", "baseRefName", "--jq", ".baseRefName"],
            text=True, stderr=subprocess.DEVNULL).strip()
        if base_ref and _ref_exists(f"origin/{base_ref}"):
            BASE = f"origin/{base_ref}"
    except Exception:
        pass
if not _ref_exists(BASE):
    BASE = "origin/master" if not _ref_exists("origin/main") else "origin/main"

# 1. PR diff. Prefer local git; the factory merges squash PRs with
# --delete-branch, so the branch may already be gone from the local repo when
# the gate runs late or a retry scores an old run — fall back to GitHub, which
# always has the PR diff. Never score against an empty diff: that produced
# false 0.1 FAILs on 12/6 (run 20261206-185833-def6e4).
diff_content = ""
diff_stat = ""
_diff_ok = False
if branch and REPO:
    try:
        diff_stat = subprocess.check_output(
            ["git", "-C", REPO, "diff", f"{BASE}...{branch}", "--stat"],
            text=True, stderr=subprocess.DEVNULL
        )[:2000]
        diff_content = subprocess.check_output(
            ["git", "-C", REPO, "diff", f"{BASE}...{branch}"],
            text=True, stderr=subprocess.DEVNULL
        )[:80000]  # Cap at 80k chars; basalt serves 131k ctx, prompt totals ~92k
        _diff_ok = bool(diff_content.strip())
    except Exception as e:
        print(f"  ⚠️  Local diff unavailable: {e}")
if not _diff_ok and pr_url:
    try:
        gh_diff = subprocess.check_output(
            ["gh", "pr", "diff", pr_url], text=True, stderr=subprocess.DEVNULL
        )[:80000]
        gh_stat = subprocess.check_output(
            ["gh", "pr", "view", pr_url, "--json", "additions,deletions",
             "--jq", '"\\(.additions) additions, \\(.deletions) deletions"'],
            text=True, stderr=subprocess.DEVNULL
        )[:2000]
        if gh_diff.strip():
            diff_content, diff_stat = gh_diff, gh_stat
            _diff_ok = True
            print("  ℹ️  Diff fetched from GitHub (branch not in local repo)")
    except Exception as e:
        print(f"  ⚠️  GitHub diff fallback failed: {e}")
if not _diff_ok:
    print("  ⚠️  No diff obtainable — scoring would be meaningless; aborting")
    sys.exit(2)

# 2. CI results (check logs from the run dir)
ci_log = ""
for f in sorted(RUN_DIR.glob("ci-iter-*.log")):
    ci_log += f.read_text()[-3000:]  # Last 3k per iteration
if not ci_log:
    # Check final local check log
    for f in sorted(RUN_DIR.glob("checks-iter-*.log")):
        ci_log += f.read_text()[-3000:]

# 3. Beads issue (tracker for this run) — the spec lives in the issue fields.
#    ralph.sh records the bead id in result.json; the beads workspace lives in
#    the factory dir (parent of hooks/). Degrades gracefully when bd is absent.
bead_info = ""
bead_id = (result.get("bead") or "").strip()
if bead_id:
    try:
        factory_dir = os.environ.get("FACTORY_DIR", str(Path(__file__).resolve().parent.parent))
        out = subprocess.check_output(
            ["bd", "-C", factory_dir, "show", bead_id, "--json"],
            text=True, stderr=subprocess.DEVNULL, timeout=30)
        data = json.loads(out)
        issue = data[0] if isinstance(data, list) and data else data
        parts = [f"Bead {bead_id} ({issue.get('issue_type', 'task')}, status: {issue.get('status', '?')})"]
        for label, key in [("Description", "description"), ("Design Notes", "design"),
                           ("Acceptance Criteria", "acceptance_criteria"), ("Notes", "notes")]:
            v = (issue.get(key) or "").strip()
            if v:
                parts.append(f"**{label}:** {v}")
        labels = issue.get("labels") or []
        if labels:
            parts.append("**Labels:** " + ", ".join(labels))
        bead_info = "\n".join(parts)
    except Exception as e:
        print(f"  ⚠️  Could not fetch bead {bead_id}: {e}")

# ── Build scoring prompt ─────────────────────────────────────────────────────

scoring_prompt = f"""You are evaluating a code PR produced by an automated software factory.

## Original Task
{task_text}

## Beads Issue Context
{bead_info or "(no beads issue linked — task file is the spec)"}

## PR Diff Summary
{diff_stat}

## PR Diff (truncated)
```diff
{diff_content[:80000]}
```

## CI/Check Results
```
{ci_log[:3000] or "(no CI results available)"}
```

## Run Status
- Status: {status}
- Iterations: {iters}
- Branch: {branch}

---

Score this PR on the following dimensions. For each, provide a score from 0.0 to 1.0 and a brief justification.

1. **requirements_met**: Did the PR address ALL requirements listed in the task? (1.0 = all met, 0.5 = partially, 0.0 = missed key requirements)

2. **acceptance_criteria**: Did the PR meet the stated acceptance criteria? (1.0 = all criteria satisfied, 0.0 = none met)

3. **no_regressions**: Did the PR avoid the "DO NOT" items? Did it avoid breaking existing functionality? (1.0 = clean, 0.0 = introduced regressions)

4. **correctness**: Is the implementation actually correct? Does it do what the spec asks, handle edge cases, and contain no bugs, dead paths, or half-wired logic? (1.0 = correct and robust, 0.5 = works but with gaps, 0.0 = incorrect)

5. **code_quality**: Is the code well-structured, idiomatic, and maintainable? (1.0 = excellent, 0.5 = acceptable, 0.0 = poor)

6. **completeness**: Is this a complete solution or a partial/WIP? (1.0 = fully complete, 0.5 = mostly done, 0.0 = barely started)

Respond in JSON format:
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

The overall score should be a weighted average: requirements_met (25%), correctness (25%), acceptance_criteria (15%), no_regressions (15%), completeness (10%), code_quality (10%).
Set verdict to PASS if overall >= 0.7, NEEDS_WORK if >= 0.4, FAIL otherwise.
"""

# ── Call LLM scorer via Braintrust ────────────────────────────────────────────

print(f"  🧠 Scoring PR with LLM...")

# Use braintrust's OpenAI-compatible client, or a local OpenAI-compatible judge
# endpoint when FACTORY_JUDGE_BASE_URL is set (e.g. chonk's qwen server).
from openai import OpenAI

_judge_base = os.environ.get("FACTORY_JUDGE_BASE_URL", "")
if _judge_base:
    _key_env = os.environ.get("FACTORY_JUDGE_API_KEY_ENV", "LLAMA_API_KEY")
    client = OpenAI(
        api_key=os.environ.get(_key_env, ""),
        base_url=_judge_base,
    )
    _model = os.environ.get("FACTORY_JUDGE_MODEL", "qwen4-35b-a3b")
else:
    from braintrust import wrap_openai
    client = wrap_openai(OpenAI(
        api_key=os.environ.get("BRAINTRUST_API_KEY"),
        base_url="https://api.braintrust.dev/v1/proxy",
    ))
    _model = os.environ.get("FACTORY_JUDGE_MODEL", "claude-sonnet-5-5")

def _call_judge(budget: int):
    return client.chat.completions.create(
        model=_model,
        messages=[
            {"role": "system", "content": "You are a code review scorer. Be precise and honest. Score based on evidence in the diff and CI results, not assumptions."},
            {"role": "user", "content": scoring_prompt},
        ],
        temperature=0,
        max_tokens=budget,  # reasoning models spend part of the budget on thinking
    )

response = _call_judge(16000)

raw_response = response.choices[0].message.content or ""
_finish = getattr(response.choices[0], "finish_reason", None)
(RUN_DIR / "score-raw.txt").write_text(f"finish_reason={_finish}\n---\n{raw_response}")
print(f"  🧾 judge finish_reason={_finish}, {len(raw_response)} chars")

# Parse JSON from response — judges often wrap JSON in fences or prose.
def _extract_json(text: str):
    # 1. fenced block (```json or plain ```)
    for pat in (r'```json\s*(.*?)\s*```', r'```\s*(.*?)\s*```'):
        m = re.search(pat, text, re.DOTALL)
        if m:
            try:
                return json.loads(m.group(1))
            except json.JSONDecodeError:
                pass
    # 2. raw parse
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        pass
    # 3. outermost brace-delimited object
    start, end = text.find("{"), text.rfind("}")
    if start != -1 and end > start:
        try:
            return json.loads(text[start:end + 1])
        except json.JSONDecodeError:
            pass
    raise ValueError(f"judge response is not JSON: {text[:400]!r}")

try:
    scores_json = _extract_json(raw_response)
except ValueError:
    # Truncated or malformed judge output: one retry with a larger budget.
    print("  🔁 judge output unparseable — retrying once with a larger token budget")
    response = _call_judge(24000)
    raw_response = response.choices[0].message.content or ""
    _finish = getattr(response.choices[0], "finish_reason", None)
    (RUN_DIR / "score-raw.txt").write_text(f"finish_reason={_finish}\n---\n{raw_response}")
    print(f"  🧾 judge finish_reason={_finish}, {len(raw_response)} chars")
    scores_json = _extract_json(raw_response)
except ValueError as e:
    print(f"  ⚠️  {e}", file=sys.stderr)
    sys.exit(1)

# ── Extract scores ────────────────────────────────────────────────────────────

scores = {}
reasons = {}
for key in ["requirements_met", "acceptance_criteria", "no_regressions", "correctness", "code_quality", "completeness", "overall"]:
    entry = scores_json.get(key, {})
    scores[key] = float(entry.get("score", 0.0))
    reasons[key] = entry.get("reason", "")

verdict = scores_json.get("verdict", "UNKNOWN")

print(f"  📊 Scores:")
for k, v in scores.items():
    print(f"     {k}: {v:.1f} — {reasons.get(k, '')}")
print(f"  🏷️  Verdict: {verdict}")

# ── Log to Braintrust ────────────────────────────────────────────────────────

logger = init_logger(project=PROJECT)
logger.log(
    input={
        "task": task_text[:5000],
        "bead": bead_info[:2000],
    },
    output={
        "status": status,
        "pr": pr_url,
        "branch": branch,
        "diff_lines": diff_stat[:500],
        "verdict": verdict,
        "reasons": reasons,
    },
    scores=scores,
    metadata={
        "run_id": run_id,
        "scorer": "llm-pr-scorer",
        "model": _model,
        "iterations": iters,
    },
)

# Also update the experiment if it exists
try:
    experiment = braintrust.init(
        project=PROJECT,
        experiment=f"ralph-{run_id}",
    )
    experiment.log(
        input=task_text[:5000],
        output={
            "status": status,
            "verdict": verdict,
            "pr": pr_url,
        },
        scores=scores,
        metadata={
            "run_id": run_id,
            "scorer": "llm-pr-scorer",
            "reasons": reasons,
        },
    )
    experiment.summarize()
except Exception:
    pass

print(f"\n  ✅ Scored and logged to Braintrust project: {PROJECT}")

# ── Write local result ────────────────────────────────────────────────────────

score_result = {
    "run_id": run_id,
    "scores": scores,
    "reasons": reasons,
    "verdict": verdict,
    "scorer": "llm-pr-scorer",
}
(RUN_DIR / "score.json").write_text(json.dumps(score_result, indent=2))
print(f"  💾 Saved to {RUN_DIR / 'score.json'}")

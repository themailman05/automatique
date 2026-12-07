#!/usr/bin/env python3
"""Post the review-gate findings on the PR as a GitHub review.

The gate decides run→retry in-loop; this hook makes the same findings visible
on the PR itself so a human can see why a run was bounced without digging
through factory logs. Best-effort: any GitHub failure degrades to SKIP so the
factory loop is never wedged by notification problems.

Usage: pr_review.py <score.json> <pr-url> [--gate 1.0] [--dry-run]

Output (single record, always exit 0):
  REVIEW|<review-url>   — posted as a PR review (COMMENT event)
  COMMENT|<comment-url> — review rejected (e.g. own-PR limits); fell back to a PR comment
  SKIP|<reason>         — nothing posted (no gh, API error, dry-run)
"""
import json
import re
import subprocess
import sys

DIMS = ["requirements_met", "acceptance_criteria", "no_regressions",
        "correctness", "code_quality", "completeness"]


def fmt_body(s: dict, gate: float) -> str:
    sc = s.get("scores") or {}
    reasons = s.get("reasons") or {}
    verdict = s.get("verdict", "UNKNOWN")

    def f(k):
        try:
            return float(sc.get(k, 0))
        except (TypeError, ValueError):
            return 0.0

    overall = f("overall")
    comp = f("completeness")
    corr = f("correctness") if "correctness" in sc else overall
    cleared = verdict == "PASS" and overall >= gate and comp >= gate and corr >= gate

    # Never print the judge's coarse verdict next to the gate decision — that is
    # how "BELOW BAR — verdict PASS, overall 0.87 (bar 0.9)" contradictions happen.
    if cleared:
        head = (f"✅ **Factory review gate: CLEARED** — overall {overall:.2f}/1.0 "
                f"(bar {gate:.2f}).")
    else:
        head = (f"🤖 **Factory review gate: BELOW BAR** — overall {overall:.2f}/1.0 "
                f"(bar {gate:.2f}). Run bounced for another iteration; findings below.")

    lines = [head, "",
             f"Gate requires: overall >= {gate:.2f}, completeness >= {gate:.2f}, correctness >= {gate:.2f} — the verdict is derived from these numbers.",
             "",
             "| Dimension | Score | |",
             "|---|---|---|"]
    for k in DIMS:
        if k in sc:
            v = f(k)
            mark = "✅" if v >= gate else "🔧"
            lines.append(f"| {k} | {v:.2f}/1.0 | {mark} |")
    lines.append(f"| **overall** | **{overall:.2f}/1.0** |  |")
    lines += ["", "**Findings:**", ""]
    for k in DIMS:
        if k in sc and reasons.get(k):
            mark = "✅" if f(k) >= gate else "🔧"
            lines.append(f"- {mark} **{k}** ({f(k):.2f}/1.0): {reasons[k]}")
    if reasons.get("overall"):
        lines += ["", f"**Summary:** {reasons['overall']}"]
    if not cleared:
        lines += ["", "_Do NOT weaken tests, suppress checks, or delete acceptance "
                  "criteria to chase the score — fix the substance._", ""]
    lines += [f"_Scorer: {s.get('scorer', 'llm-pr-scorer')} · gate: {gate:.2f} · "
              f"judge label: {s.get('judge_verdict', verdict)} · run: {s.get('run_id', '?')}_"]
    return "\n".join(lines)


def gh(*args: str, stdin: str = "") -> subprocess.CompletedProcess:
    return subprocess.run(["gh", *args], input=stdin, capture_output=True, text=True, timeout=60)


def main() -> int:
    args = [a for a in sys.argv[1:]]
    dry = "--dry-run" in args
    args = [a for a in args if a != "--dry-run"]
    gate = 1.0
    if "--gate" in args:
        i = args.index("--gate")
        gate = float(args[i + 1])
        args = args[:i] + args[i + 2:]
    if len(args) < 2:
        print("SKIP|usage: pr_review.py <score.json> <pr-url> [--gate N] [--dry-run]")
        return 0
    score_path, pr_url = args[0], args[1]

    m = re.match(r"https://github\.com/([^/]+)/([^/]+)/pull/(\d+)", pr_url.strip())
    if not m:
        print(f"SKIP|unparseable PR url: {pr_url}")
        return 0
    owner, repo, num = m.group(1), m.group(2), m.group(3)

    try:
        s = json.loads(open(score_path).read(), strict=False)
    except Exception as e:
        print(f"SKIP|could not read score.json: {e}")
        return 0
    body = fmt_body(s, gate)

    if dry:
        print(body)
        print("SKIP|dry-run")
        return 0

    # Try a formal review first. The factory pushes and opens the PR as the same
    # account, so APPROVE/REQUEST_CHANGES are rejected by GitHub; COMMENT is allowed.
    r = gh("api", f"repos/{owner}/{repo}/pulls/{num}/reviews",
           "-X", "POST", "-f", "event=COMMENT", "-f", f"body={body}")
    if r.returncode == 0:
        try:
            url = json.loads(r.stdout).get("html_url", "")
        except Exception:
            url = ""
        print(f"REVIEW|{url or 'posted (no url returned)'}")
        return 0

    # Fallback: regular PR comment so the findings are never lost.
    err1 = (r.stderr or r.stdout or "").strip()[:200]
    c = gh("pr", "comment", pr_url, "--body", body)
    if c.returncode == 0:
        print(f"COMMENT|{pr_url} (review rejected: {err1})")
    else:
        err2 = (c.stderr or c.stdout or "").strip()[:200]
        print(f"SKIP|review failed ({err1}); comment failed ({err2})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
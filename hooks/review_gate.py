#!/usr/bin/env python3
"""Review gate: decide whether a scored factory run clears the quality bar.

The factory loop is run → review → score → run. CI green is necessary but
not sufficient: after CI passes, ralph.sh scores the PR (hooks/score_pr.py)
and asks this gate whether the score clears the bar. Below the bar, the
gate emits the findings as feedback for the next iteration.

Usage: review_gate.py <score.json> <gate>

Output (single record; first token before '|' is the decision):
  OK|<overall>       — gate cleared (verdict PASS, overall/completeness/correctness >= gate)
  RETRY|<feedback>   — below bar; <feedback> is markdown for the next iteration's prompt
  NOSCORE|<reason>   — no usable score (scorer down/missing); caller decides
"""
import json
import sys


def main() -> int:
    if len(sys.argv) < 3:
        print("NOSCORE|usage: review_gate.py <score.json> <gate>")
        return 0
    path, gate_s = sys.argv[1], sys.argv[2]
    try:
        gate = float(gate_s)
    except ValueError:
        print(f"NOSCORE|bad gate value: {gate_s}")
        return 0

    try:
        s = json.loads(open(path).read(), strict=False)
    except Exception as e:
        print(f"NOSCORE|could not read score.json: {e}")
        return 0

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
    # Older score.json files predate the correctness dimension: fall back to overall.
    corr = f("correctness") if "correctness" in sc else overall

    if verdict == "PASS" and overall >= gate and comp >= gate and corr >= gate:
        print(f"OK|{overall:.2f}")
        return 0

    lines = [
        "CODE REVIEW — BELOW THE QUALITY GATE. The previous iteration's work passed CI",
        "but was scored below the bar. Address EVERY finding below, then resubmit.",
        "",
        f"Verdict: {verdict} | overall: {overall:.1f}/1.0 | gate: {gate:.1f}/1.0",
        f"(gate requires: verdict PASS, overall >= {gate}, completeness >= {gate}, correctness >= {gate})",
        "",
        "Findings by dimension:",
    ]
    for k in ["requirements_met", "acceptance_criteria", "no_regressions",
              "correctness", "code_quality", "completeness"]:
        if k in sc:
            v = f(k)
            mark = "ok " if v >= gate else "FIX"
            lines.append(f"- [{mark}] {k}: {v:.1f}/1.0 — {reasons.get(k, '')}")
    if reasons.get("overall"):
        lines.append(f"- [summary] {reasons['overall']}")
    lines += ["",
              "Do NOT weaken tests, suppress checks, or delete acceptance criteria to chase the score — fix the substance."]
    print("RETRY|" + "\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())

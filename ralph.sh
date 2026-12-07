#!/usr/bin/env bash
###############################################################################
# ralph.sh — Ralph Wiggum Loop harness for Claude Code
#
# Full factory loop:
#   1. Claude Code makes changes (with retry on local check failures)
#   2. Local checks (analyze, lint, test) — fast feedback
#   3. Push + create draft PR
#   4. Wait for CI to complete (GHA checks on the PR)
#   5. If CI fails: feed errors back, retry from step 1
#   6. If CI passes: run the review & score gate (eval + LLM scorer)
#   7. Below the gate (RALPH_SCORE_GATE, default 1.0 = 10/10 on the bar
#      dimensions): feed the review findings back and iterate again — the
#      run → review → score cycle repeats until the bar is cleared
#   8. THEN notify with real results
#
# Usage:
#   ./ralph.sh <task-file.md>
#   ./ralph.sh --issue <bead-id>                # task rendered from the beads issue
#   ./ralph.sh <task-file.md> --issue <bead-id> # task file + beads tracking
#   ./ralph.sh <task-file.md> --branch my-feature --max-iters 10
#
# Beads integration (tracker + context store):
#   The beads workspace lives in this factory dir (.beads/). With --issue, the
#   run claims the bead (status → in_progress), comments progress on every
#   iteration, links the PR, and closes the bead with the PR URL on success.
#
# Environment:
#   BRAINTRUST_API_KEY     — Required for tracing
#   RALPH_MAX_ITERS        — Max iterations (default: 8)
#   RALPH_MAX_COST_USD     — Max spend per run (default: 50.00)
#   RALPH_REPO             — Repo path (default: ~/src/flowstate)
#   RALPH_CLI              — Which CLI to run: opencode (default), claude, or agy
#   RALPH_MODEL            — Model (default: openai/qwen4-35b-a3b, Chonk basalt via opencode). Format is CLI-specific:
#                            claude -> model name; agy -> effort-suffixed (e.g. gemini-4-neon-medium);
#                            opencode -> provider/model#variant (e.g. openai/qwen3.8-27b)
#   RALPH_EFFORT           — Claude Code effort: low|medium|high|xhigh|max (default: high)
#   RALPH_NOTIFY_CHAT      — Telegram chat ID for notifications
#   RALPH_CI_TIMEOUT       — Minutes to wait for CI (default: 30)
#   RALPH_SKIP_CI          — Set to "true" to skip CI wait (local checks only)
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Defaults ──────────────────────────────────────────────────────────────────
MAX_ITERS="${RALPH_MAX_ITERS:-8}"
MAX_COST="${RALPH_MAX_COST_USD:-50.00}"
REPO="${RALPH_REPO:-$HOME/src/flowstate}"
MODEL="${RALPH_MODEL:-openai/qwen4-35b-a3b}"
EFFORT="${RALPH_EFFORT:-high}"
CLI="${RALPH_CLI:-opencode}"
PROJECT="${BRAINTRUST_CC_PROJECT:-factory}"
NOTIFY_CHAT="${RALPH_NOTIFY_CHAT:-906083113}"
CHECKS="${RALPH_CHECKS:-}"
CHECK_SCRIPT=""
CI_TIMEOUT="${RALPH_CI_TIMEOUT:-30}"
SKIP_CI="${RALPH_SKIP_CI:-false}"
REVIEW_GATE="${RALPH_SCORE_GATE:-1.0}"   # run→review→score bar (1.0 = 10/10)
BRANCH=""
TASK_FILE=""
BEADS_ISSUE=""
BEADS_DIR="$SCRIPT_DIR"   # beads workspace (.beads/) lives in the factory dir
RUN_ID="$(date +%Y%m%d-%H%M%S)-$(openssl rand -hex 3)"
LOG_DIR="$SCRIPT_DIR/runs/$RUN_ID"
PR_URL=""

# ── Load Braintrust API key from keychain (if present) so eval/trace capture works ──
if command -v security &>/dev/null; then
  BT_KEY="$(security find-generic-password -s braintrust-api-key -w 2>/dev/null || true)"
  if [[ -n "$BT_KEY" ]]; then
    export BRAINTRUST_API_KEY="$BT_KEY"
    echo "  🔑 Braintrust API key loaded from keychain (trace capture enabled)"
  fi
fi

# ── Load chonk LLM key from keychain (if present) so hook judge evals work ──
LLAMA_KEY="$(security find-generic-password -a chonk-llm -s chonk-llama-api-key -w 2>/dev/null || true)"
if [[ -n "$LLAMA_KEY" ]]; then
  export LLAMA_API_KEY="$LLAMA_KEY"
  export FACTORY_JUDGE_BASE_URL="${FACTORY_JUDGE_BASE_URL:-http://100.93.91.31:8083/v1}"
  export FACTORY_JUDGE_MODEL="${FACTORY_JUDGE_MODEL:-qwen4-35b-a3b}"
  echo "  🔑 chonk LLM key loaded from keychain (hook judge evals enabled)"
fi

# ── Local secrets (factory/.env, chmod 600, untracked) — deterministic fallback
#    for background dispatches where the keychain lookup may not resolve.
if [[ -f "$SCRIPT_DIR/.env" ]]; then
  set -a; source "$SCRIPT_DIR/.env"; set +a
fi

# .env may define tunables (e.g. RALPH_SCORE_GATE); re-read them now that it has
# been sourced — the defaults block above ran before .env was loaded.
REVIEW_GATE="${RALPH_SCORE_GATE:-1.0}"

# ── Parse args ────────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --branch)       BRANCH="$2"; shift 2 ;;
    --max-iters)    MAX_ITERS="$2"; shift 2 ;;
    --max-cost)     MAX_COST="$2"; shift 2 ;;
    --model)        MODEL="$2"; shift 2 ;;
    --effort)       EFFORT="$2"; shift 2 ;;
    --repo)         REPO="$2"; shift 2 ;;
    --checks)       CHECKS="$2"; shift 2 ;;
    --check-script) CHECK_SCRIPT="$2"; shift 2 ;;
    --ci-timeout)   CI_TIMEOUT="$2"; shift 2 ;;
    --skip-ci)      SKIP_CI="true"; shift ;;
    --notify)       NOTIFY_CHAT="$2"; shift 2 ;;
    --issue)        BEADS_ISSUE="$2"; shift 2 ;;
    --feedback-file) FEEDBACK_FILE="$2"; shift 2 ;;
    --help|-h)
      head -20 "$0" | grep '^#' | sed 's/^# \?//'
      exit 0 ;;
    *)
      if [[ -z "$TASK_FILE" ]]; then
        TASK_FILE="$1"; shift
      else
        echo "Unknown arg: $1" >&2; exit 1
      fi ;;
  esac
done

# Export the repo path for hooks: post_run_eval.py/score_pr.py read RALPH_REPO.
# 2026-12-07: mechanical eval silently diffed ~/src/flowstate for surplus-scout
# runs (branch not found -> bogus "diff=1.0 (0 lines)" in Braintrust traces).
export RALPH_REPO="$REPO"

if [[ -z "$TASK_FILE" && -z "$BEADS_ISSUE" ]]; then
  echo "Usage: ralph.sh <task-file.md> | --issue <bead-id> [--branch NAME] [--max-iters N]" >&2
  exit 1
fi

# ── Single-run lock ───────────────────────────────────────────────────────────
# Two concurrent ralph.sh processes on the same repo+branch interleave their
# notifications, double-count commits against each other's work, and race on
# push (2026-12-06 surplus-scout incident). One lock per repo+task; a lock
# whose PID is dead is reclaimed.
LOCK_KEY="$(printf '%s|%s' "$REPO" "${TASK_FILE:-$BEADS_ISSUE}" | md5 -q 2>/dev/null || printf '%s|%s' "$REPO" "${TASK_FILE:-$BEADS_ISSUE}" | md5sum | cut -d' ' -f1)"
LOCK_FILE="/tmp/ralph-run-${LOCK_KEY}.lock"
if [[ -f "$LOCK_FILE" ]]; then
  OLD_PID="$(cat "$LOCK_FILE" 2>/dev/null || true)"
  if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
    echo "❌ Another ralph.sh run is already active for this repo+task (PID $OLD_PID) — refusing to double-launch." >&2
    echo "   If it is dead, remove $LOCK_FILE and retry." >&2
    exit 1
  fi
  echo "♻️  Reclaiming stale lock (dead PID ${OLD_PID:-?})"
fi
echo "$$" > "$LOCK_FILE"
trap 'rm -f "$LOCK_FILE"' EXIT

# ── Beads integration ─────────────────────────────────────────────────────────
# The beads issue is the tracker + context store for this run. If no task file
# was given, the task spec is rendered from the issue's fields.
if [[ -n "$BEADS_ISSUE" ]] && ! command -v bd >/dev/null 2>&1; then
  echo "⚠️  bd not found on PATH — continuing without beads tracking" >&2
  BEADS_ISSUE=""
fi

bd_run() { bd -C "$BEADS_DIR" "$@"; }

beads_render_task() {
  bd_run show "$1" --json | python3 -c '
import json, sys
data = json.load(sys.stdin)
i = data[0] if isinstance(data, list) and data else data
out = ["# " + (i.get("title") or "").strip(), ""]
for name, key in [("Description", "description"), ("Design Notes", "design"),
                  ("Acceptance Criteria", "acceptance_criteria"), ("Notes", "notes")]:
    v = (i.get(key) or "").strip()
    if v:
        out += ["## " + name, "", v, ""]
labels = ", ".join(i.get("labels") or [])
if labels:
    out += ["Labels: " + labels, ""]
print("\n".join(out).rstrip())
'
}

beads_comment() {
  local text="$1"
  [[ -n "$BEADS_ISSUE" ]] || return 0
  printf '%s' "$text" | bd_run comment "$BEADS_ISSUE" --stdin >/dev/null 2>&1 && \
    echo "  🧷 Beads comment posted ($BEADS_ISSUE)" || true
}

if [[ -n "$BEADS_ISSUE" ]]; then
  BEAD_JSON="$(bd_run show "$BEADS_ISSUE" --json 2>/dev/null)" || BEAD_JSON=""
  BEAD_COUNT="$(printf '%s' "$BEAD_JSON" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(len(d) if isinstance(d, list) else (1 if d else 0))
except Exception:
    print(0)')"
  if [[ "$BEAD_COUNT" == "0" ]]; then
    echo "Bead not found: $BEADS_ISSUE (bd -C $BEADS_DIR show $BEADS_ISSUE)" >&2
    exit 1
  fi
  if [[ -z "$TASK_FILE" ]]; then
    mkdir -p "$LOG_DIR"
    beads_render_task "$BEADS_ISSUE" > "$LOG_DIR/beads-task.md"
    TASK_FILE="$LOG_DIR/beads-task.md"
  fi
fi

if [[ -z "$TASK_FILE" ]]; then
  echo "Task file required (no --issue given)" >&2
  exit 1
fi

if [[ ! -f "$TASK_FILE" ]]; then
  echo "Task file not found: $TASK_FILE" >&2
  exit 1
fi

# ── Telegram notify helper ────────────────────────────────────────────────────
# Sends progress updates via OpenClaw's sessions_send or direct API
notify() {
  local msg="$1"
  echo "  📨 $msg"

  # Send directly via the Telegram Bot API. (Previously went through
  # `openclaw message send`, whose gateway delivery path double-delivered
  # every message — one curl, exactly one delivery.)
  local token="${TELEGRAM_BOT_TOKEN:-}"
  if [[ -z "$token" ]]; then
    token=$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/.openclaw/openclaw.json')))['channels']['telegram'].get('botToken',''))" 2>/dev/null)
  fi
  if [[ -n "$token" && -n "$NOTIFY_CHAT" ]]; then
    curl -sf -X POST "https://api.telegram.org/bot${token}/sendMessage" \
      --data-urlencode "chat_id=${NOTIFY_CHAT}" \
      --data-urlencode "text=${msg}" \
      --data-urlencode "parse_mode=Markdown" >/dev/null 2>&1 || true
  fi
}

# ── Setup ─────────────────────────────────────────────────────────────────────
mkdir -p "$LOG_DIR"
cp "$TASK_FILE" "$LOG_DIR/task.md"

TASK="$(cat "$TASK_FILE")"
TASK_TITLE="$(head -1 "$TASK_FILE" | sed -E 's/^#+ *//')"
BRANCH="${BRANCH:-agent/ralph-$RUN_ID}"

echo "🏭 Ralph Wiggum Loop — Run $RUN_ID"
echo "   Task:       $TASK_TITLE"
echo "   Branch:     $BRANCH"
echo "   Repo:       $REPO"
echo "   Model:      $MODEL"
echo "   Max iters:  $MAX_ITERS"
echo "   Max cost:   \$$MAX_COST"
echo "   CI timeout: ${CI_TIMEOUT}min"
echo "   Log dir:    $LOG_DIR"
echo ""

notify "🏭 Factory run started: *${TASK_TITLE}*
Branch: \`$BRANCH\`
Model: $MODEL | Max iters: $MAX_ITERS"

# ── Claim the beads issue (status → in_progress) ─────────────────────────────
if [[ -n "$BEADS_ISSUE" ]]; then
  if bd_run update "$BEADS_ISSUE" --claim >/dev/null 2>&1; then
    echo "  🧷 Claimed $BEADS_ISSUE (in_progress)"
  else
    echo "  ⚠️  Could not claim $BEADS_ISSUE — already claimed by another actor?"
  fi
  beads_comment "🏭 Factory run $RUN_ID started
Branch: $BRANCH | Repo: $REPO | Model: $MODEL"
fi

cd "$REPO"

# Detect base branch (main vs master); RALPH_BASE_REF overrides (e.g. an unmerged feature branch)
git fetch origin --prune 2>/dev/null || true
BASE_REF="${RALPH_BASE_REF:-}"
if [[ -z "$BASE_REF" ]]; then
  if git show-ref --verify --quiet refs/remotes/origin/main; then
    BASE_REF="origin/main"
  else
    BASE_REF="origin/master"
  fi
fi
echo "   Base ref: $BASE_REF"

# ── Reuse the bead's existing open PR, if any ──
# Review-gate retries re-dispatch the same bead. Without this, each run
# creates its own branch + PR unconditionally and the ticket ends up with
# duplicate PRs (2026-12-07: factory-2dm produced PR #23 and #24 pointing at
# the identical commit). The PR body carries the bead id ("Tracker issue"),
# so an open PR whose body contains the bead id is this ticket's PR.
BEAD_PR_REUSE=""
if [[ -n "$BEADS_ISSUE" ]] && command -v gh >/dev/null 2>&1; then
  BEAD_PR_INFO=$(gh pr list --state open --limit 100 \
    --json headRefName,url,body \
    --jq ".[] | select((.body // \"\") | contains(\"$BEADS_ISSUE\")) | \"\(.headRefName)|\(.url)\"" \
    2>/dev/null | head -1 || true)
  if [[ -n "$BEAD_PR_INFO" ]]; then
    REUSE_BRANCH="${BEAD_PR_INFO%%|*}"
    REUSE_PR_URL="${BEAD_PR_INFO#*|}"
    if git checkout "$REUSE_BRANCH" 2>/dev/null || git checkout -b "$REUSE_BRANCH" "origin/$REUSE_BRANCH" 2>/dev/null; then
      BRANCH="$REUSE_BRANCH"
      PR_URL="$REUSE_PR_URL"
      BEAD_PR_REUSE=1
      echo "   ♻️  Bead $BEADS_ISSUE already has an open PR — reusing: $REUSE_PR_URL (branch $BRANCH)"
    else
      echo "   ⚠️  Could not check out $REUSE_BRANCH (dirty worktree?) — falling back to a new branch/PR"
    fi
  fi
fi

# Create or checkout branch
if ! git show-ref --verify --quiet "refs/heads/$BRANCH" 2>/dev/null; then
  git checkout -b "$BRANCH" "$BASE_REF" 2>/dev/null || git checkout -b "$BRANCH"
  echo "   Created branch: $BRANCH"
else
  git checkout "$BRANCH"
  echo "   Checked out existing branch: $BRANCH"
fi

# Ensure submodules are pinned to the correct commits
echo "   Syncing submodules..."
if [[ -f "$REPO/.gitmodules" ]]; then
  git submodule sync 2>/dev/null || true
  git submodule update --init --force plugins/f_link plugins/flutter_soloud 2>&1 || true
  git submodule update --init --force plugins/flutter_recorder 2>&1 || true
fi
echo "   Submodules synced"

# ── Default checks ────────────────────────────────────────────────────────────
if [[ -z "$CHECKS" && -z "$CHECK_SCRIPT" ]]; then
  if [[ -f "pubspec.yaml" ]]; then
    CHECKS="flutter_analyze"
  elif [[ -f "package.json" ]]; then
    CHECKS="npm_test"
  elif [[ -f "Makefile" ]]; then
    CHECKS="make_test"
  else
    CHECKS="true"
  fi
fi

# ── Local check runner ────────────────────────────────────────────────────────
run_local_checks() {
  local check_log="$LOG_DIR/checks-iter-$1.log"
  local failed=0

  if [[ -n "$CHECK_SCRIPT" ]]; then
    # Resolve relative paths against factory dir
    local resolved_script="$CHECK_SCRIPT"
    [[ "$resolved_script" != /* ]] && resolved_script="$SCRIPT_DIR/$resolved_script"
    echo "  ▶ Running check script: $resolved_script"
    if ! bash "$resolved_script" 2>&1 | tee -a "$check_log"; then
      failed=1
    fi
    return $failed
  fi

  IFS=':' read -ra CHECK_LIST <<< "$CHECKS"
  for check in "${CHECK_LIST[@]}"; do
    echo "  ▶ Running check: $check"
    case "$check" in
      flutter_analyze)
        if ! ~/development/flutter/bin/flutter analyze --no-pub lib/ test/ integration_test/ --no-fatal-warnings --no-fatal-infos 2>&1 | tee -a "$check_log"; then
          failed=1
        fi ;;
      flutter_test)
        if ! ~/development/flutter/bin/flutter test 2>&1 | tee -a "$check_log"; then
          failed=1
        fi ;;
      npm_test)
        if ! npm test 2>&1 | tee -a "$check_log"; then
          failed=1
        fi ;;
      make_test)
        if ! make test 2>&1 | tee -a "$check_log"; then
          failed=1
        fi ;;
      true)
        echo "  (no local checks configured)" | tee -a "$check_log" ;;
      *)
        echo "  ▶ Custom check: $check"
        if ! eval "$check" 2>&1 | tee -a "$check_log"; then
          failed=1
        fi ;;
    esac
  done

  return $failed
}

# ── CI wait: poll GHA until checks pass/fail ──────────────────────────────────
wait_for_ci() {
  local branch="$1"
  local timeout_min="$2"
  local ci_log="$LOG_DIR/ci-iter-$ITER.log"
  local deadline=$((SECONDS + timeout_min * 60))
  local poll_interval=30

  echo "  ⏳ Waiting for CI on $branch (timeout: ${timeout_min}min)..."
  notify "⏳ Waiting for CI on PR..."

  while [[ $SECONDS -lt $deadline ]]; do
    sleep "$poll_interval"

    # Get all check runs for the PR
    local checks_json
    checks_json=$(gh pr checks "$branch" --json "name,state,link" 2>&1) || continue

    local total pending failed passed
    total=$(echo "$checks_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d))" 2>/dev/null || echo "0")
    pending=$(echo "$checks_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(1 for c in d if c['state'] in ('PENDING','QUEUED','IN_PROGRESS')))" 2>/dev/null || echo "0")
    failed=$(echo "$checks_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(1 for c in d if c['state'] == 'FAILURE'))" 2>/dev/null || echo "0")
    passed=$(echo "$checks_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(1 for c in d if c['state'] == 'SUCCESS'))" 2>/dev/null || echo "0")

    echo "    CI: $passed passed, $failed failed, $pending pending (of $total)"

    if [[ "$total" -eq 0 ]]; then
      continue  # Checks haven't started yet
    fi

    if [[ "$pending" -eq 0 ]]; then
      # All checks completed
      echo "$checks_json" > "$ci_log"

      if [[ "$failed" -gt 0 ]]; then
        echo "  ❌ CI failed ($failed failures)"

        # Capture failure details
        local fail_details
        fail_details=$(echo "$checks_json" | python3 -c "
import json,sys
d=json.load(sys.stdin)
for c in d:
    if c['state'] == 'FAILURE':
        print(f'  FAILED: {c[\"name\"]} — {c[\"link\"]}')
" 2>/dev/null || echo "")
        echo "$fail_details" | tee -a "$ci_log"

        # Try to get CI run logs for failed jobs
        local run_ids
        run_ids=$(gh run list --branch "$branch" --limit 5 --json databaseId,status,conclusion \
          | python3 -c "import json,sys; [print(r['databaseId']) for r in json.load(sys.stdin) if r.get('conclusion')=='failure']" 2>/dev/null || true)

        for rid in $run_ids; do
          echo "  Fetching logs for run $rid..." | tee -a "$ci_log"
          gh run view "$rid" --log-failed 2>/dev/null | tail -50 >> "$ci_log" || true
        done

        return 1
      else
        echo "  ✅ All CI checks passed!"
        notify "✅ CI passed on PR"
        return 0
      fi
    fi
  done

  echo "  ⏰ CI timed out after ${timeout_min} minutes" | tee -a "$ci_log"
  return 2
}

# ── Braintrust eval ───────────────────────────────────────────────────────────
run_eval() {
  local venv="$SCRIPT_DIR/.venv"
  local hooks_dir="$SCRIPT_DIR/hooks"

  if [[ ! -f "$venv/bin/python3" ]]; then
    echo "  ⚠️  No venv at $venv — skipping eval"
    return
  fi

  if [[ -z "${BRAINTRUST_API_KEY:-}" && -z "${FACTORY_JUDGE_BASE_URL:-}" ]]; then
    echo "  ⚠️  No BRAINTRUST_API_KEY and no judge config — skipping eval"
    return
  fi

  # 1. Mechanical scorer (build/efficiency/diff/integrity) — logs to Braintrust
  if [[ -n "${BRAINTRUST_API_KEY:-}" && -f "$hooks_dir/post_run_eval.py" ]]; then
    echo "  📊 Running mechanical eval..."
    "$venv/bin/python3" "$hooks_dir/post_run_eval.py" "$LOG_DIR" "$REPO" || echo "  ⚠️  Mechanical eval failed (non-fatal)"
  fi

  # 2. LLM scorer (requirements/acceptance/regressions/quality/completeness)
  if [[ -f "$hooks_dir/score_pr.py" ]]; then
    echo "  🧠 Running LLM PR scorer..."
    "$venv/bin/python3" "$hooks_dir/score_pr.py" "$LOG_DIR" || echo "  ⚠️  LLM scorer failed (non-fatal)"

    # Include verdict in notification
    if [[ -f "$LOG_DIR/score.json" ]]; then
      VERDICT=$(python3 -c "import json; print(json.load(open('$LOG_DIR/score.json'))['verdict'])" 2>/dev/null || echo "UNKNOWN")
      OVERALL=$(python3 -c "import json; print(f\"{json.load(open('$LOG_DIR/score.json'))['scores']['overall']:.2f}\")" 2>/dev/null || echo "?")
      echo "  🏷️  Verdict: $VERDICT (overall: $OVERALL)"
    fi
  fi
}

# ── Main loop ─────────────────────────────────────────────────────────────────
ITER=0
FEEDBACK=""
# Plateau tracking (Liam 12/6): if a scored iteration does not improve on the
# previous score, grant exactly ONE more iteration, then stop with a note
# instead of burning the remaining iterations.
PREV_OVERALL=""
PLATEAU_STALLS=0
PLATEAU_GRACE=false
SCORE_HISTORY=""
# Seed feedback for retry runs (e.g. a review-gate RETRY body from a prior run).
# Resolve relative paths against the script dir: cwd is $REPO by this point.
if [[ -n "${FEEDBACK_FILE:-}" ]]; then
  [[ "$FEEDBACK_FILE" = /* ]] || FEEDBACK_FILE="$SCRIPT_DIR/$FEEDBACK_FILE"
  if [[ -f "$FEEDBACK_FILE" ]]; then
    FEEDBACK="$(cat "$FEEDBACK_FILE")"
  else
    echo "⚠️  --feedback-file not found: $FEEDBACK_FILE"
  fi
fi

# Beads as iterative memory: when tracking a bead, the bead comment thread is
# the audit trail. A restarted run (new process, same bead) seeds its retry
# feedback from the bead's latest REVIEW-GATE FINDINGS comment instead of a
# static note — the next session reads the ledger and continues from there.
if [[ -z "$FEEDBACK" && -n "$BEADS_ISSUE" ]]; then
  FEEDBACK="$(bd_run comments "$BEADS_ISSUE" --json 2>/dev/null | python3 -c '
import json, sys
MARKER = "***"
try:
    comments = json.load(sys.stdin)
except Exception:
    sys.exit(0)
hits = [c for c in comments if MARKER in (c.get("text") or "")]
if hits:
    hits.sort(key=lambda c: c.get("created_at", ""))
    print(hits[-1]["text"])
')"
  if [[ -n "$FEEDBACK" ]]; then
    echo "  🧷 Seeded retry feedback from bead $BEADS_ISSUE (latest REVIEW-GATE FINDINGS comment)"
  fi
fi
STATUS="running"
PR_CREATED=false

while [[ $ITER -lt $MAX_ITERS ]]; do
  ITER=$((ITER + 1))
  echo ""
  echo "━━━ Iteration $ITER/$MAX_ITERS ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  notify "🔄 Iteration $ITER/$MAX_ITERS: Running Claude Code..."

  # ── Step 1: Build prompt ──
  PROMPT="$TASK"

  if [[ -n "$FEEDBACK" ]]; then
    PROMPT="$PROMPT

---
## PREVIOUS RUN(S) DID NOT SHIP — this is iteration $ITER of $MAX_ITERS

The previous iteration failed checks or the review score gate. Address the feedback below and try again.
Do NOT disable tests, weaken assertions, or suppress errors.
Fix the actual underlying problem.
If this is a review-gate retry, the previous commit already passed CI but scored below
the bar: concluding 'the task is already done' is a FAILURE. You must commit at least
one change that addresses EVERY finding below.

\`\`\`
$FEEDBACK
\`\`\`"
  fi

  PROMPT="$PROMPT

---
## INSTRUCTIONS
- You are on branch \`$BRANCH\` in \`$REPO\`
- Make your changes, then commit with a descriptive message
- Do not push — the harness handles that
- Focus on making the checks pass and addressing any review feedback
- Iteration $ITER of $MAX_ITERS — be efficient"

  echo "$PROMPT" > "$LOG_DIR/prompt-iter-$ITER.md"

  # ── Step 2: Run the CLI ──
  echo "  🤖 Running $CLI (model: $MODEL, effort: $EFFORT)..."
  # System prompt: appended via --append-system-prompt for claude; agy and
  # opencode have no such flag, so it is prepended to the prompt instead.
  SYSTEM_PROMPT="You are a factory worker in a Ralph Wiggum loop. Your job is to make the code changes described in the task and ensure all checks pass. Be surgical and precise. Do not over-engineer."
  if [[ "$CLI" == "agy" ]]; then
    # agy: model names are suffixed with the effort (e.g. gemini-4-neon-medium);
    # no --max-budget-usd, no --effort flag (it lives in the model name), no
    # --append-system-prompt (prepend to the prompt). -p takes the next arg as
    # the prompt, so --dangerously-skip-permissions must come before -p.
    AGY_PROMPT="$SYSTEM_PROMPT

$PROMPT"
    agy \
      --model "$MODEL" \
      --dangerously-skip-permissions \
      -p "$AGY_PROMPT" \
      > "$LOG_DIR/claude-iter-$ITER.log" 2>&1 &
  elif [[ "$CLI" == "opencode" ]]; then
    # opencode: model is "provider/model#variant" (e.g. openai/qwen3.8-27b);
    # no --max-budget-usd, no --effort flag, no --append-system-prompt
    # (prepend to the prompt). --auto approves permissions; --archived keeps
    # the session out of the session list (scripted/CI runs).
    OPENCODE_PROMPT="$SYSTEM_PROMPT

$PROMPT"
    opencode run \
      --model "$MODEL" \
      --auto \
      --archived \
      "$OPENCODE_PROMPT" \
      > "$LOG_DIR/claude-iter-$ITER.log" 2>&1 &
  else
    # Run claude in background with timeout — unbuffer can hang if PTY doesn't close
    claude \
      --model "$MODEL" \
      --effort "$EFFORT" \
      -p \
      --dangerously-skip-permissions \
      --max-budget-usd "$MAX_COST" \
      --append-system-prompt "$SYSTEM_PROMPT" \
      "$PROMPT" \
      > "$LOG_DIR/claude-iter-$ITER.log" 2>&1 &
  fi
  CLAUDE_PID=$!
  echo "  🤖 $CLI PID: $CLAUDE_PID"

  # Wait with timeout (30 min per iteration)
  CLAUDE_TIMEOUT=${CLAUDE_TIMEOUT:-1800}
  CLAUDE_ELAPSED=0
  while kill -0 "$CLAUDE_PID" 2>/dev/null; do
    sleep 10
    CLAUDE_ELAPSED=$((CLAUDE_ELAPSED + 10))
    if [[ $CLAUDE_ELAPSED -ge $CLAUDE_TIMEOUT ]]; then
      echo "  ⏰ Claude Code timed out after ${CLAUDE_TIMEOUT}s — killing"
      # Guarded with || true: under `set -euo pipefail` (line 42), a kill that
      # fails because the child already exited makes ralph.sh exit silently
      # mid-timeout — observed 2026-12-07 run 20261207-080630: "killing"
      # printed, then the whole script vanished with no result.json.
      kill "$CLAUDE_PID" 2>/dev/null || true
      sleep 2
      kill -9 "$CLAUDE_PID" 2>/dev/null || true
      break
    fi
  done
  BUILDER_RC=0
  wait "$CLAUDE_PID" 2>/dev/null || BUILDER_RC=$?
  echo "  ✅ Claude Code finished (${CLAUDE_ELAPSED}s, exit ${BUILDER_RC})"

  # ── Step 2.5: Check if Claude Code made any changes ──
  CHANGES="$(cd "$REPO" && git log "$BASE_REF..HEAD" --oneline 2>/dev/null)"
  UNCOMMITTED="$(cd "$REPO" && git diff HEAD --stat 2>/dev/null)"
  if [[ -z "$CHANGES" && -z "$UNCOMMITTED" ]]; then
    # Builder produced nothing. Distinguish "task already done" from "builder
    # errored out" (credit/auth/rate-limit) — the latter must abort, not burn
    # the remaining iterations against an unchanged tree.
    BUILDER_LOG="$LOG_DIR/claude-iter-$ITER.log"
    # Reliable builder-error signal. The builder's log echoes every file it
    # reads, and this repos legitimately contain 'rate limit'/'quota' strings
    # (telegram.py, sources/base.py, store.py) — keyword-grepping the whole
    # log false-positived on healthy runs (2026-12-06 incident). So:
    #   1) Unambiguous CLI credit-exhaustion banners: safe to match anywhere.
    #   2) Anything looser requires a NON-ZERO builder exit AND the signature
    #      in the last 30 lines, where real CLI error banners appear.
    BUILDER_ERROR=false
    if grep -qiE "you('ve| have) hit your (weekly|session|daily) limit|out of usage credits|insufficient credit" "$BUILDER_LOG" 2>/dev/null; then
      BUILDER_ERROR=true
    elif [[ $BUILDER_RC -ne 0 ]] && tail -30 "$BUILDER_LOG" 2>/dev/null | grep -qiE "rate.?limit|quota|unauthorized|invalid api key|authentication|overloaded|HTTP 429|429 too many"; then
      BUILDER_ERROR=true
    fi
    if [[ "$BUILDER_ERROR" == true ]]; then
      echo "  🛑 Builder errored (credit/auth/rate-limit, exit ${BUILDER_RC}) — aborting, not retrying"
      notify "🛑 Builder error (credits/auth/rate-limit) at iteration $ITER — aborting run"
      STATUS="builder_error"
      break
    fi
    echo "  ⚠️  No changes detected — Claude Code made no commits or modifications"
    if [[ $ITER -eq 1 ]]; then
      echo "  ℹ️  Task may already be complete on this branch"
      notify "⚠️ Iteration $ITER: No changes made — task may already be done"
      STATUS="done"
      break
    fi
  else
    echo "  📝 Changes since master: $(echo "$CHANGES" | wc -l | tr -d ' ') commit(s)"
  fi

  # ── Step 3: Local checks (fast feedback) ──
  echo ""
  echo "  🔍 Running local checks..."
  notify "🔍 Iteration $ITER: Running local checks..."

  if ! run_local_checks "$ITER"; then
    FEEDBACK="$(cat "$LOG_DIR/checks-iter-$ITER.log" 2>/dev/null | tail -100)"
    echo ""
    echo "  ❌ Local checks failed. Retrying..."
    notify "❌ Iteration $ITER: Local checks failed, retrying..."
    # Run Braintrust eval even on failure
    EVAL_MD=""
    if [[ -f "$SCRIPT_DIR/hooks/iter_eval.py" ]]; then
      echo "  📊 Running Braintrust eval..."
      EVAL_JSON=$("$SCRIPT_DIR/.venv/bin/python3" "$SCRIPT_DIR/hooks/iter_eval.py" \
        "$LOG_DIR" "$ITER" "$REPO" "$BRANCH" 2>/dev/null || echo '{"markdown":"eval unavailable"}')
      EVAL_MD=$(echo "$EVAL_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin).get('markdown',''))" 2>/dev/null || echo "")
    fi

    beads_comment "🔄 **Ralph Loop $ITER/$MAX_ITERS — RETRY**

**Status:** ❌ Local checks failed

**Check output (last 30 lines):**
\`\`\`
$(echo "$FEEDBACK" | tail -30)
\`\`\`

**Eval:**
$EVAL_MD"
    STATUS="retry"
    continue
  fi

  echo "  ✅ Local checks passed"

  # Run Braintrust eval on success
  EVAL_MD=""
  if [[ -f "$SCRIPT_DIR/hooks/iter_eval.py" ]]; then
    echo "  📊 Running Braintrust eval..."
    EVAL_JSON=$("$SCRIPT_DIR/.venv/bin/python3" "$SCRIPT_DIR/hooks/iter_eval.py" \
      "$LOG_DIR" "$ITER" "$REPO" "$BRANCH" 2>/dev/null || echo '{"markdown":"eval unavailable"}')
    EVAL_MD=$(echo "$EVAL_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin).get('markdown',''))" 2>/dev/null || echo "")
  fi

  beads_comment "✅ **Ralph Loop $ITER/$MAX_ITERS — CHECKS PASSED**

**Status:** Local checks passed, pushing to CI

**Eval:**
$EVAL_MD"

  # ── Step 4: Push + PR ──
  echo ""
  echo "  📤 Pushing to origin..."
  git push -u origin "$BRANCH" 2>&1
  echo "  📤 Pushed branch: $BRANCH"

  # PR_URL non-empty means the bead's PR was reused at startup (BEAD_PR_REUSE);
  # pushing to its branch updates that PR instead of opening a duplicate.
  if [[ "$PR_CREATED" == false && -z "$PR_URL" ]]; then
    PR_RAW=$(gh pr create \
      --title "$TASK_TITLE" \
      --body "$(cat <<EOF
## 🏭 Factory Run: $RUN_ID

**Iterations:** $ITER/$MAX_ITERS (so far)
**Model:** $MODEL
**Status:** ⏳ Awaiting CI

### Task
$(cat "$LOG_DIR/task.md")

$(if [[ -n "$BEADS_ISSUE" ]]; then echo "### Beads Tracker"; echo "Tracker issue: \`$BEADS_ISSUE\` (L'Automatique beads board — \`bd -C $SCRIPT_DIR list\`)"; fi)

---
*Generated by L-Automatique factory harness*
EOF
)" \
      --draft 2>&1) || PR_RAW="${PR_RAW:-}"$'\n(git/gh warning or PR creation error — see run log)'

    # gh writes warnings (e.g. "Warning: 1 uncommitted change") to stderr;
    # keep only the PR URL out of the combined stream.
    PR_URL=$(printf '%s\n' "$PR_RAW" | grep -oE 'https://github\.com/[^[:space:]]+/pull/[0-9]+' | head -1 || true)
    if [[ -z "$PR_URL" ]]; then
      PR_URL=$(gh pr view "$BRANCH" --json url -q '.url' 2>/dev/null || echo "unknown")
    fi

    PR_CREATED=true
    echo "  📋 PR: $PR_URL"
    notify "📤 PR created: $PR_URL
⏳ Waiting for CI..."
  else
    echo "  📋 Pushed update to existing PR: $PR_URL"
    notify "📤 Pushed fixes to PR, waiting for CI..."
  fi

  # ── Step 5: Wait for CI ──
  if [[ "$SKIP_CI" == "true" ]]; then
    echo "  ⏩ Skipping CI wait (--skip-ci)"
    STATUS="success"
    break
  fi

  # Give GHA a moment to pick up the push
  sleep 10

  ci_result=0
  wait_for_ci "$BRANCH" "$CI_TIMEOUT" || ci_result=$?

  if [[ $ci_result -eq 0 ]]; then
    # ── Review & score gate: CI green is necessary, not sufficient ──
    echo ""
    echo "  🔍 CI green — review & score gate (bar: ${REVIEW_GATE}/1.0)..."
    # Score hooks read result.json, which is only written after the loop ends.
    # Write a provisional one at gate time so the gate can actually score the PR.
    if [[ ! -f "$LOG_DIR/result.json" ]]; then
      cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"review","iterations":$ITER,"max_iters":$MAX_ITERS,"branch":"$BRANCH","pr":"${PR_URL:-none}","model":"$MODEL","bead":"$BEADS_ISSUE"}
EOF
    fi
    run_eval
    GATE_OUT="$("$SCRIPT_DIR/hooks/review_gate.py" "$LOG_DIR/score.json" "$REVIEW_GATE" 2>/dev/null)" || GATE_OUT="NOSCORE|review_gate.py failed"
    # Archive this iteration's score + track trajectory (plateau detection).
    if [[ -f "$LOG_DIR/score.json" ]]; then
      cp "$LOG_DIR/score.json" "$LOG_DIR/score-iter-$ITER.json" 2>/dev/null || true
      CUR_OVERALL=$(python3 -c "import json; print(json.load(open('$LOG_DIR/score.json'))['scores']['overall'])" 2>/dev/null || echo "")
      if [[ -n "$CUR_OVERALL" ]]; then
        SCORE_HISTORY="${SCORE_HISTORY:+$SCORE_HISTORY → }$CUR_OVERALL"
      fi
    fi
    GATE_DECISION="${GATE_OUT%%|*}"
    GATE_BODY="${GATE_OUT#*|}"
    case "$GATE_DECISION" in
      OK)
        echo "  ✅ Review gate passed (${GATE_BODY}/1.0)"
        STATUS="success"
        break
        ;;
      NOSCORE)
        echo "  ⚠️  No usable score ($GATE_BODY) — passing the run through unscored"
        beads_comment "⚠️ Review gate unavailable ($GATE_BODY) — run passed on CI alone."
        STATUS="success"
        break
        ;;
      *)  # RETRY — findings go back into the next iteration's prompt
        echo "  🔁 Review gate BELOW BAR — sending back to the line (iteration $((ITER + 1)) will address the findings)"
        FEEDBACK="$GATE_BODY"
        STATUS="review"
        # ── Plateau detection (Liam 12/6): score not improving → one more
        # iteration, then stop with a note instead of burning the rest. ──
        if [[ -n "$CUR_OVERALL" && -n "$PREV_OVERALL" ]] \
           && python3 -c "import sys; sys.exit(0 if float('$CUR_OVERALL') <= float('$PREV_OVERALL') else 1)" 2>/dev/null; then
          PLATEAU_STALLS=$((PLATEAU_STALLS + 1))
        else
          PLATEAU_STALLS=0
        fi
        [[ -n "$CUR_OVERALL" ]] && PREV_OVERALL="$CUR_OVERALL"

        if [[ "$PLATEAU_GRACE" == "true" ]]; then
          # Grace iteration already given and evaluated — still below bar: stop.
          echo "  📉 Plateau confirmed ($SCORE_HISTORY) — stopping run per policy"
          STATUS="plateau"
          FEEDBACK="$GATE_BODY"
          if [[ -n "$PR_URL" ]]; then
            "$SCRIPT_DIR/.venv/bin/python3" "${SCRIPT_DIR}/hooks/pr_review.py" \
              "$LOG_DIR/score.json" "$PR_URL" --gate "$REVIEW_GATE" 2>/dev/null || true
          fi
          notify "📉 Factory run stopped — review score plateaued

*${TASK_TITLE}*
Trajectory: ${SCORE_HISTORY:-n/a} (gate: ${REVIEW_GATE})
Score is not increasing on this task — flagged for human review on bead ${BEADS_ISSUE:-n/a}.
PR: ${PR_URL:-none}"
          beads_comment "📉 **Review score plateau — stopping run $RUN_ID**

**Score trajectory:** ${SCORE_HISTORY:-n/a}
**Gate:** ${REVIEW_GATE}

The grace iteration did not improve on the previous score. Per policy (Liam 12/6):
one extra iteration granted after a non-improving score, then stop. **The score is
not increasing on this task** — needs a different approach or human review before
re-dispatching."
          break
        fi

        if (( PLATEAU_STALLS >= 1 )); then
          PLATEAU_GRACE=true
          echo "  📉 Plateau detected ($SCORE_HISTORY) — granting ONE more iteration, then stop if still below bar"
        fi
        # Surface the findings on the PR itself so a human can see why the run
        # was bounced — every bounce, best-effort (never wedges the loop).
        if [[ -n "$PR_URL" ]]; then
          PR_REVIEW_OUT="$("${SCRIPT_DIR}/.venv/bin/python3" "${SCRIPT_DIR}/hooks/pr_review.py" \
            "$LOG_DIR/score.json" "$PR_URL" --gate "$REVIEW_GATE" 2>/dev/null)" || PR_REVIEW_OUT="SKIP|pr_review.py failed"
          echo "  📎 PR findings: ${PR_REVIEW_OUT}"
        fi
        notify "🔍 Review gate: below the ${REVIEW_GATE} bar — iteration $((ITER + 1)) will address the findings"
        beads_comment "🔍 *** — review gate iteration $ITER: BELOW BAR**

$GATE_BODY"
        continue
        ;;
    esac
  elif [[ $ci_result -eq 2 ]]; then
    # Timeout — don't retry, just report
    notify "⏰ CI timed out after ${CI_TIMEOUT}min. Check: $PR_URL"
    STATUS="ci_timeout"
    break
  else
    # CI failed — feed errors back
    FEEDBACK="CI FAILED. Check logs:
$(cat "$LOG_DIR/ci-iter-$ITER.log" 2>/dev/null | tail -100)"
    echo ""
    echo "  ❌ CI failed. Feeding errors back..."
    notify "❌ Iteration $ITER: CI failed, retrying..."
    STATUS="retry"
  fi
done

# ── Final result ──────────────────────────────────────────────────────────────
echo ""
echo "━━━ Run Complete ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [[ "$STATUS" == "success" ]]; then
  # Build score summary (from the in-loop review gate) for PR body + notification
  SCORE_MSG=""
  if [[ -f "$LOG_DIR/score.json" ]]; then
    SCORE_MSG=$(python3 -c "
import json
s = json.load(open('$LOG_DIR/score.json'))
v = s['verdict']
o = s['scores']['overall']
reasons = s.get('reasons', {})
overall_reason = reasons.get('overall', '')
print(f'Verdict: {v} ({o:.2f}/1.0)')
print(f'{overall_reason}')
for k in ['requirements_met','acceptance_criteria','no_regressions','correctness','code_quality','completeness']:
    sc = s['scores'].get(k, 0)
    r = reasons.get(k, '')
    print(f'  {k}: {sc:.2f} — {r}')
" 2>/dev/null || echo "Score: unavailable")
  fi
  REVIEW_LINE="$(echo "$SCORE_MSG" | head -1)"

  # Update PR description with final status
  gh pr edit "$BRANCH" --body "$(cat <<EOF
## 🏭 Factory Run: $RUN_ID

**Iterations:** $ITER/$MAX_ITERS
**Model:** $MODEL
**Status:** ✅ Local checks + CI + review gate
**Review:** ${REVIEW_LINE:-no score (gate unavailable)}

### Task
$(cat "$LOG_DIR/task.md")

$(if [[ -n "$BEADS_ISSUE" ]]; then echo "### Beads Tracker"; echo "Tracker issue: \`$BEADS_ISSUE\` (L'Automatique beads board — \`bd -C $SCRIPT_DIR list\`)"; fi)

---
*Generated by L-Automatique factory harness*
EOF
)" 2>/dev/null || true

  # Save result (score from the in-loop review gate)
  FINAL_SCORE="null"
  if [[ -f "$LOG_DIR/score.json" ]]; then
    FINAL_SCORE=$(python3 -c "import json; print(json.load(open('$LOG_DIR/score.json'))['scores']['overall'])" 2>/dev/null || echo "null")
  fi
  cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"success","iterations":$ITER,"max_iters":$MAX_ITERS,"branch":"$BRANCH","pr":"$PR_URL","model":"$MODEL","bead":"$BEADS_ISSUE","score":$FINAL_SCORE}
EOF

  echo ""
  echo "  🎉 SUCCESS after $ITER iteration(s)"
  echo "  PR: $PR_URL"

  notify "🏭✅ Factory run complete!

*${TASK_TITLE}*
PR: $PR_URL
Iterations: $ITER/$MAX_ITERS
Model: $MODEL

📊 $SCORE_MSG"

  beads_comment "🏭✅ **Factory Run Complete — $RUN_ID**

**Result:** SUCCESS after $ITER/$MAX_ITERS iterations
**PR:** $PR_URL
**Model:** $MODEL

📊 $SCORE_MSG"

  # Close the bead with the PR link as the reason
  if [[ -n "$BEADS_ISSUE" ]]; then
    if bd_run close "$BEADS_ISSUE" --reason "Factory run $RUN_ID — CI green. PR: $PR_URL" >/dev/null 2>&1; then
      echo "  🧷 Closed $BEADS_ISSUE"
    else
      echo "  ⚠️  Could not close $BEADS_ISSUE (open children/blockers? try: bd close $BEADS_ISSUE --force)"
    fi
  fi

elif [[ "$STATUS" == "ci_timeout" ]]; then
  cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"ci_timeout","iterations":$ITER,"branch":"$BRANCH","pr":"$PR_URL","model":"$MODEL","bead":"$BEADS_ISSUE"}
EOF

  echo ""
  echo "  ⏰ CI TIMED OUT after $ITER iteration(s)"
  beads_comment "⏰ CI timed out after $ITER iteration(s) — run $RUN_ID. PR: $PR_URL"

elif [[ "$STATUS" == "plateau" ]]; then
  cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"plateau","iterations":$ITER,"max_iters":$MAX_ITERS,"branch":"$BRANCH","pr":"${PR_URL:-none}","model":"$MODEL","bead":"$BEADS_ISSUE","score":$(python3 -c "import json; print(json.load(open('$LOG_DIR/score.json'))['scores']['overall'])" 2>/dev/null || echo "null"),"trajectory":"${SCORE_HISTORY}"}
EOF

  echo ""
  echo "  📉 STOPPED after $ITER iteration(s) — score plateaued"
  echo "  Trajectory: $SCORE_HISTORY"

elif [[ "$STATUS" == "builder_error" ]]; then
  cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"builder_error","iterations":$ITER,"max_iters":$MAX_ITERS,"branch":"$BRANCH","pr":"${PR_URL:-none}","model":"$MODEL","bead":"$BEADS_ISSUE"}
EOF

  BUILDER_ERR="$(grep -iE "weekly limit|out of usage credits|rate.?limit|insufficient credit|quota|unauthorized|invalid api key|authentication|overloaded" "$LOG_DIR/claude-iter-$ITER.log" 2>/dev/null | head -1)"
  echo ""
  echo "  🛑 BUILDER ERROR at iteration $ITER — $BUILDER_ERR"
  notify "🏭⚠️ Factory run halted — builder error

*${TASK_TITLE}*
Stopped at iteration $ITER/$MAX_ITERS (builder could not run).
Error: $BUILDER_ERR
PR: ${PR_URL:-none}
Logs: $LOG_DIR"
  beads_comment "🏭⚠️ **Factory Run Halted — $RUN_ID**

**Builder error at iteration $ITER/$MAX_ITERS** (credits/auth/rate-limit), not a task failure.
**Error:** $BUILDER_ERR
**Branch:** \`$BRANCH\`
**PR:** ${PR_URL:-none}"

else
  cat > "$LOG_DIR/result.json" <<EOF
{"run_id":"$RUN_ID","status":"failed","iterations":$ITER,"max_iters":$MAX_ITERS,"branch":"$BRANCH","pr":"${PR_URL:-none}","model":"$MODEL","bead":"$BEADS_ISSUE","score":$(python3 -c "import json; print(json.load(open('$LOG_DIR/score.json'))['scores']['overall'])" 2>/dev/null || echo "null")}
EOF

  FINAL_NOTE="Checks/iterations exhausted"
  if [[ "$STATUS" == "review" ]]; then
    FINAL_NOTE="Iterations exhausted — final review score below the ${REVIEW_GATE} bar"
  fi

  echo ""
  echo "  💀 FAILED after $MAX_ITERS iterations"
  echo "  Check logs: $LOG_DIR"
  notify "🏭❌ Factory run FAILED

*${TASK_TITLE}*
Iterations: $MAX_ITERS/$MAX_ITERS exhausted
Result: $FINAL_NOTE
Model: $MODEL
Logs: $LOG_DIR"

  beads_comment "🏭❌ **Factory Run Failed — $RUN_ID**

**Result:** FAILED after $MAX_ITERS/$MAX_ITERS iterations exhausted
**Model:** $MODEL
**Branch:** \`$BRANCH\`

Last check output:
\`\`\`
$(echo "$FEEDBACK" | tail -30)
\`\`\`"
fi

echo "$STATUS"

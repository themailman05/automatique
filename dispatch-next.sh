#!/bin/bash
# Factory queue driver — dispatches the next surplus-scout bead when no ralph.sh
# run is active. Called by the factory-queue-driver automation (every 30min) or
# manually. Kill switch: touch ~/.openclaw/workspace/factory/QUEUE-PAUSED
set -uo pipefail
FACTORY="$HOME/.openclaw/workspace/factory"
REPO="$HOME/src/surplus-scout"
# Harden PATH for automation contexts (bd/git live in brew dirs).
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Order: ops stability first, then features; VIN (vjr) last — its filter side
# needs 4vp's FilterSet machinery merged.
ORDER=(factory-2dm factory-4vp factory-wmj factory-lz6 factory-vjr)

if [[ -f "$FACTORY/QUEUE-PAUSED" ]]; then echo "PAUSED"; exit 0; fi

# Active-run guard: never two concurrent runs (one ralph.sh per repo; git
# worktrees/branch state would interleave).
if pgrep -f "ralph.sh --issue" >/dev/null 2>&1; then echo "ACTIVE"; exit 0; fi

cd "$FACTORY" || { echo "ERROR: no factory dir"; exit 1; }

bead_state() {
  bd show "$1" --json 2>/dev/null | python3 -c 'import json,sys
try:
  d=json.load(sys.stdin); i=d[0] if isinstance(d,list) and d else d
  print(i.get("status","?"))
except Exception:
  print("?")'
}

# Terminal statuses written to result.json when a run ends. Anything else
# (none/?/in-flight) means the run died without concluding — safe to redispatch.
last_run_status() {
  local d st
  for d in $(ls -dt runs/2*/ 2>/dev/null); do
    if [[ -f "${d}result.json" ]] && grep -q "\"bead\":\"$1\"" "${d}result.json" 2>/dev/null; then
      st=$(python3 -c "import json; print(json.load(open('${d}result.json')).get('status','?'))" 2>/dev/null || echo "?")
      echo "$st"
      return 0
    fi
  done
  echo "none"
}

stale=0
for bead in "${ORDER[@]}"; do
  st="$(bead_state "$bead")"
  case "$st" in
    open) : ;;  # dispatch below
    in_progress)
      rst="$(last_run_status "$bead")"
      case "$rst" in
        success|plateau|failed|ci_timeout|builder_error)
          echo "STALE $bead (in_progress, last run ended '$rst' — needs human review, not auto-redispatched)"
          stale=1
          continue ;;
        *)
          echo "REDISPATCH $bead (in_progress, no active run, last result '$rst' — run likely killed mid-flight)" ;;
      esac ;;
    *)
      continue ;;  # closed or unreadable — skip
  esac
  # vjr's filter dimensions build on 4vp's FilterSet — require 4vp closed/merged.
  if [[ "$bead" == "factory-vjr" && "$(bead_state factory-4vp)" != "closed" ]]; then
    echo "SKIP $bead (depends on factory-4vp merging)"
    continue
  fi
  mkdir -p "$FACTORY/runs"
  echo "DISPATCH $bead"
  nohup ./ralph.sh --issue "$bead" --repo "$REPO" >> "$FACTORY/runs/dispatch-$bead.log" 2>&1 &
  echo "LAUNCHED pid=$! log=runs/dispatch-$bead.log"
  exit 0
done
echo "EMPTY"
exit $((stale ? 2 : 0))
# Headless Factory Mode for Pausable

## Current state
- Pausable is deployed on Chonk's microk8s — API, agent, gateway, SeaweedFS all Running
- `plaude run` creates a session + SSHes in interactively
- Session image (`pausable-claude`) has Claude Code installed
- Liam's local changes on Chonk: fixed response envelope parsing, added PATH for claude, added port-forward config to skaffold
- First session pod is pulling the image right now (~5min, first pull)

## What needs to work

### 1. `plaude run` — basic interactive (needs debugging)
Current flow: POST /sessions → wait_for_running → ssh_connect (interactive shell)

Known issues to fix:
- API create_session timeout: `_wait_for_pod_ready` polls 60 times at 1s = 60s max. First image pull takes 5+ min. Need to increase `_POD_POLL_MAX_ATTEMPTS` to 300+ or add image pre-pull.
- CLI response parsing: Already fixed locally on Chonk (unwrap `resp["session"]`)
- Claude PATH: Already fixed locally (`ENV PATH="/home/claude/.local/bin:${PATH}"`)

### 2. `plaude run --headless` — factory mode (NEW)
New CLI flag that runs Claude Code non-interactively:

```bash
# Run a task headlessly
plaude run --headless --prompt "Fix the AEC bypass bug" --model claude-opus-4-6

# Run from a task file
plaude run --headless --prompt-file tasks/aec-bypass.md --model claude-opus-4-6

# With cost limit
plaude run --headless --prompt "..." --max-cost 50
```

Flow:
1. POST /sessions → create pod
2. Wait for RUNNING
3. Instead of interactive SSH, exec command in pod:
   ```
   kubectl exec -i session-{id} -n pausable-sessions -c session -- \
     claude -p --model {model} --dangerously-skip-permissions \
     --max-budget-usd {max_cost} \
     --append-system-prompt "You are a factory worker..." \
     "{prompt}"
   ```
4. Stream stdout to terminal (or capture for API return)
5. On completion: print results, optionally auto-pause/terminate

### 3. Environment: ANTHROPIC_API_KEY injection
Claude Code in the container needs an API key. Options:
- **a) K8s Secret mounted into session pods** (best for security)
  - Create `factory-secrets` Secret in `pausable-sessions` namespace
  - Add `envFrom: [{secretRef: {name: factory-secrets}}]` to session-template
- **b) API env injection** — add `env` field to create_session endpoint
- **c) Baked into image** — least flexible, leaks key if image is shared

**Recommendation:** Option (a) — one-time setup, all sessions get it automatically.

```bash
kubectl create secret generic factory-secrets \
  -n pausable-sessions \
  --from-literal=ANTHROPIC_API_KEY=sk-ant-... \
  --from-literal=BRAINTRUST_API_KEY=sk-THY3Q1... \
  --from-literal=TRACE_TO_BRAINTRUST=true \
  --from-literal=BRAINTRUST_CC_PROJECT=Factory
```

Then patch session-template to mount it.

### 4. Factory prompt format
The prompt injected into Claude Code follows this structure:

```
{task_content}

---
## INSTRUCTIONS
- You are on branch `{branch}` in `/home/claude/workspace`
- Make your changes, then commit with a descriptive message
- Do not push — the harness handles that
- Focus on making the checks pass
- Iteration {n} of {max} — be efficient
```

The `--append-system-prompt` flag adds:
```
You are a factory worker in a Ralph Wiggum loop. Your job is to make the
code changes described in the task and ensure all checks pass. Be surgical
and precise. Do not over-engineer.
```

### 5. Le Automat integration
Once headless mode works, the factory dispatch from Le Automat becomes:

```bash
# From Mac mini (has kubectl access to Chonk)
ssh chonk "cd ~/src/pausable/cli && python3 plaude.py run \
  --headless \
  --prompt-file /path/to/task.md \
  --model claude-opus-4-6 \
  --max-cost 50"
```

Or directly via the Pausable API:
```bash
# Create session
SESSION_ID=$(curl -s -X POST http://chonk:8080/api/v1/sessions \
  -H 'Content-Type: application/json' \
  -d '{"user_id":"factory"}' | jq -r '.session.id')

# Wait for running
while true; do
  STATE=$(curl -s http://chonk:8080/api/v1/sessions/$SESSION_ID | jq -r '.session.state')
  [ "$STATE" = "running" ] && break
  sleep 2
done

# Exec claude headlessly
kubectl exec -i session-${SESSION_ID:0:8} -n pausable-sessions -c session -- \
  claude -p --model claude-opus-4-6 --dangerously-skip-permissions \
  --max-budget-usd 50 "$(cat task.md)"
```

### 6. Pre-warmed repo
For factory speed, the session needs the flowstate repo ready. Options:
- **a) Clone on first use** — slow (~30s for shallow clone + submodules)
- **b) Bake into image** — fast but image gets huge and stale
- **c) SeaweedFS workspace template** — pre-populate a workspace snapshot in S3, new sessions mount it
- **d) Git clone in session init script** — add to CMD/entrypoint

**Recommendation:** Start with (a), optimize to (c) later. The factory orchestrator can clone as the first exec command after session is Running.

## Implementation order
1. Fix the image pull timeout (increase poll attempts)
2. Create k8s Secret with ANTHROPIC_API_KEY
3. Patch session-template to mount the secret
4. Test: create session, `kubectl exec` into it, run `claude --version`
5. Test: run `claude -p "echo hello"` inside session
6. Add `--headless` flag to plaude CLI
7. Test full factory run: create session → inject task → claude runs → read results
8. Wire Le Automat dispatch to use Pausable

# Spec: L'Automatique on Pausable Runtime

**Goal:** Replace the fragile local-Mac-mini factory harness (ralph.sh + nohup + unbuffer) with Pausable sessions running on Chonk's microk8s. Le Automat dispatches tasks to Pausable sessions via the API; Claude Code runs inside pausable containers; sessions freeze when idle and restore instantly for retries.

---

## Current State

### What exists in Pausable (`themailman05/pausable`)
- **Complete architecture:** API server (Quart/SQLite), Node Agent (gRPC/containerd/CRIU), SSH Gateway (OpenSSH + SFTP-to-S3 bridge), CLI (`plaude`), session sidecar (idle detection + auto-pause)
- **Session lifecycle:** CREATING → RUNNING → HOT_PAUSED → COLD_CHECKPOINTED (and back)
- **Storage:** SeaweedFS for S3-compatible workspace storage + CRIU checkpoint storage
- **microk8s overlay:** Ready for Chonk — containerd socket path, ctr binary path, hostpath storage class, NodePort 30022 for SSH gateway
- **5 Docker images:** pausable-agent, pausable-api, pausable-gateway, pausable-claude, pausable-sidecar
- **Registry:** `registry.digitalocean.com/pausable/` (DO registry, same as cloudloop-builds)
- **Last commit:** Feb 16 — "cli and bootup working"
- **Maturity:** Code is complete-looking but likely untested on real infrastructure. No CI. No integration tests. Probably needs debugging during first deploy.

### What exists in L'Automatique (`themailman05/automatique`)
- **ralph.sh:** Shell harness that creates branches, runs Claude Code, checks output, pushes PRs, waits for CI, runs LLM scorer
- **dispatch.sh:** Quick dispatch from inline text
- **Hooks:** `score_pr.py`, `ci_comment.py`, `ci_eval.py`, `regression_eval.py` (Braintrust Python SDK)
- **Task specs:** 9 tracked task files in `tasks/`
- **Trello integration:** Card lifecycle (Needs Work → In Progress → Ready for TestFlight)
- **Telegram notifications:** Progress updates during runs

### What's broken today
- ralph.sh dies under `nohup` (git submodule sync --recursive, FACTORY_DIR unbound, flutter analyze on submodules)
- Only 1 successful factory run ever (Feb 8)
- Runs on Mac mini, competing with CI runners for resources
- No pre-warmed environments — every run starts cold
- Claude Code output goes to /dev/null — no observability beyond Braintrust traces
- No retry/resume — if a run dies mid-iteration, everything is lost

---

## Architecture: Factory on Pausable

```
Le Automat (OpenClaw)                    Chonk (microk8s)
┌──────────────────┐                     ┌─────────────────────────────────┐
│ Telegram message  │                     │  pausable-system namespace      │
│ "fix the AEC bug" │                     │  ┌─────────┐  ┌─────────────┐  │
│        │          │    HTTP API          │  │ API     │  │ SeaweedFS   │  │
│        ▼          │ ──────────────────▶  │  │ Server  │  │ (S3+Filer)  │  │
│  Create Trello    │                     │  └────┬────┘  └──────┬──────┘  │
│  card + dispatch  │                     │       │              │         │
│        │          │                     │  pausable-sessions namespace    │
│        ▼          │                     │  ┌────▼────────────────────┐   │
│  POST /sessions   │                     │  │ Session Pod             │   │
│  + inject task    │                     │  │ ┌──────────────────┐   │   │
│        │          │                     │  │ │ Claude Code      │   │   │
│        ▼          │                     │  │ │ + flowstate repo │   │   │
│  Poll status /    │                     │  │ │ + task prompt    │   │   │
│  wait for done    │                     │  │ └──────────────────┘   │   │
│        │          │                     │  │ ┌──────────────────┐   │   │
│        ▼          │                     │  │ │ Sidecar (pause)  │   │   │
│  Read results,    │                     │  │ └──────────────────┘   │   │
│  run checks,      │                     │  │ ┌──────────────────┐   │   │
│  iterate or       │                     │  │ │ weed mount       │   │   │
│  create PR        │                     │  │ │ (workspace FS)   │   │   │
│                   │                     │  │ └──────────────────┘   │   │
└──────────────────┘                     │  └─────────────────────────┘   │
                                          └─────────────────────────────────┘
```

### Key Design Decisions

1. **Le Automat is the orchestrator, not ralph.sh.** The factory loop moves from a shell script to OpenClaw session logic. Le Automat creates sessions, injects tasks, polls for completion, runs checks, and iterates — all via the Pausable API + SSH/exec.

2. **Claude Code runs inside Pausable sessions.** The `pausable-claude` image already has Claude Code installed. We customize it with:
   - Pre-cloned flowstate repo in workspace
   - `ANTHROPIC_API_KEY` injected as env var
   - `--dangerously-skip-permissions` mode (no human in the loop)
   - Braintrust tracing env vars

3. **Workspace is in SeaweedFS.** The flowstate repo lives in the session's S3-backed workspace (`/home/claude/workspace/`). This means:
   - Workspace persists across pause/resume cycles
   - SFTP access to workspace files without running the pod
   - Le Automat can read/write files (task prompts, results) via SFTP
   - Multiple sessions can share a base workspace snapshot

4. **Sessions pause between iterations.** When Claude Code finishes and is idle (waiting for input), the sidecar auto-pauses. Le Automat resumes when ready for the next iteration. This saves resources on Chonk.

5. **Le Automat drives the loop, not the container.** Instead of ralph.sh running a while loop inside the container, Le Automat:
   - Creates session → injects task file via SFTP → resumes → runs `claude -p` via SSH exec
   - Reads results via SFTP (git log, check output)
   - Decides: iterate, push PR, or give up
   - This keeps orchestration observable and restartable

---

## Phase 1: Deploy Pausable on Chonk

### Prerequisites on Chonk
- [x] microk8s v1.33.7 installed
- [ ] `microk8s enable dns storage` (verify both addons)
- [ ] CRIU installed (`sudo apt install criu`) — required for checkpoint/restore
- [ ] Docker available for building images (or use Skaffold remote build)
- [ ] `doctl` installed and authenticated (for registry push)
- [ ] Skaffold installed

### Chonk Constraints
- **9.2GB free on root ZFS** — SeaweedFS data needs to fit here (hostpath PVC). 50Gi claim in manifest is too large; reduce to 10Gi.
- **/mnt/mybook is exFAT** — unusable for k8s volumes, containerd, or anything Unix
- **No passwordless sudo** — agent DaemonSet needs privileged: true (already set), but CRIU operations may need host-level access
- **Existing ARC runners** — `arc-systems` and `arc-runners` namespaces already in use. Pausable gets its own namespaces (`pausable-system`, `pausable-sessions`).
- **containerd socket** — microk8s uses `/var/snap/microk8s/common/run/containerd.sock` (already patched in microk8s overlay)
- **ctr binary** — microk8s uses `/snap/microk8s/current/bin/ctr` (already patched)

### Deployment Steps
1. SSH to Chonk, verify microk8s addons: `microk8s status`
2. Install CRIU: `sudo apt install criu && criu check`
3. Install Skaffold: `curl -Lo skaffold https://storage.googleapis.com/skaffold/releases/latest/skaffold-linux-amd64 && chmod +x skaffold && sudo mv skaffold /usr/local/bin/`
4. Install doctl (if not present): snap or binary
5. Clone pausable repo on Chonk: `git clone git@github.com:themailman05/pausable.git ~/src/pausable`
6. Authenticate DO registry: `doctl registry login`
7. Create registry secrets: `cd ~/src/pausable && ./setup-registry.sh`
8. **Reduce SeaweedFS PVC** from 50Gi to 10Gi in microk8s overlay
9. Build + deploy: `skaffold run` (builds 5 images, pushes to DO, deploys via kustomize)
10. Verify: `kubectl get pods -n pausable-system` — expect api, gateway, agent, seaweedfs all Running
11. Test: `kubectl port-forward -n pausable-system svc/pausable-api 8080:8080` then `curl localhost:8080/healthz`

### Expected Issues
- **CRIU + microk8s containerd compatibility** — CRIU checkpoint of containerd-managed containers may need specific kernel config (`CONFIG_CHECKPOINT_RESTORE=y`). Chonk kernel needs checking.
- **ctr namespace** — microk8s uses `k8s.io` namespace (already configured in configmap)
- **Memory pressure** — SeaweedFS (512Mi limit) + API (512Mi) + Agent (256Mi) + Gateway (256Mi) = ~1.5Gi base. Each session pod adds up to 1Gi. Chonk has plenty of RAM (44 cores implies decent memory).
- **Docker context** — Skaffold `build.local.push: true` needs Docker to push. If Chonk doesn't have regular Docker, may need to build images differently (e.g., `microk8s ctr image import`).
- **Generated proto stubs** — The `generated/` directories aren't in git; they're built inside Dockerfiles. This is fine for container builds but means local testing needs a separate proto compile step.

---

## Phase 2: Custom Session Image for Factory

### Modified `Dockerfile.claude`
The existing image is generic. For the factory, we need:

```dockerfile
FROM ubuntu:22.04

RUN apt-get update && apt-get install -y \
    curl git sudo bash openssh-client \
    python3 python3-pip python3-venv nodejs npm \
    procps netcat-openbsd socat jq \
    && rm -rf /var/lib/apt/lists/*

# Create non-root user
RUN useradd -m -s /bin/bash -G sudo claude && \
    echo "claude ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

USER claude
WORKDIR /home/claude

# Install Claude Code
RUN npm install -g @anthropic-ai/claude-code

# Install Flutter (for local checks)
RUN git clone --depth 1 --branch stable https://github.com/flutter/flutter.git ~/flutter
ENV PATH="/home/claude/flutter/bin:$PATH"
RUN flutter precache --no-android --no-web

# Braintrust + factory tools
RUN pip3 install --user braintrust openai

# Configure Claude for non-interactive factory use
COPY --chown=claude:claude claude-settings.json /home/claude/.claude/settings.json
COPY --chown=claude:claude hooks/ /home/claude/.claude/hooks/
RUN chmod +x /home/claude/.claude/hooks/*.sh

# Workspace volume mount point
RUN mkdir -p /home/claude/workspace
VOLUME /home/claude/workspace

CMD ["/bin/bash"]
```

### Environment Variables (injected at session create time)
```
ANTHROPIC_API_KEY=<key>
BRAINTRUST_API_KEY=sk-THY3Q1Ng...
TRACE_TO_BRAINTRUST=true
BRAINTRUST_CC_PROJECT=Factory
```

The API's `create_session` endpoint doesn't support env vars yet. **This needs to be added** — either:
- (a) Add `env` field to create session request, passed through to pod spec
- (b) Use a ConfigMap/Secret mounted into session pods
- (c) Bake env vars into the image (least flexible)

**Recommendation:** Option (b) — create a `factory-secrets` Secret in `pausable-sessions` namespace, reference it in the PodTemplate. This avoids leaking API keys through the REST API.

---

## Phase 3: Factory Dispatch via Pausable API

### New dispatch flow (replaces ralph.sh)

Le Automat (this agent, running in OpenClaw on Mac mini) orchestrates everything:

```
1. Receive task from Liam (Telegram)
2. Create Trello card (full task spec)
3. Create Pausable session:
   POST /api/v1/sessions { user_id: "factory", image: "pausable-claude-factory:latest" }
4. Wait for RUNNING
5. Upload task file to workspace via SFTP:
   sftp -P 30022 s-{session_id}@chonk put task.md /home/claude/workspace/task.md
6. Execute Claude Code via SSH:
   ssh -p 30022 s-{session_id}@chonk 'cd /home/claude/workspace && claude -p --model claude-opus-4-6 --dangerously-skip-permissions --max-budget-usd 50 "$(cat task.md)"'
7. Wait for SSH command to complete (Claude Code exits after -p mode)
8. Read results via SFTP:
   - git log (what was committed)
   - check results (flutter analyze output)
9. Run local checks (flutter analyze via SSH exec)
10. If checks fail: resume session, inject feedback, run Claude Code again (iterate)
11. If checks pass: push branch, create PR, wait for CI
12. Notify Liam via Telegram
13. Terminate or checkpoint session
```

### API Extensions Needed

1. **Environment variable injection** on session create:
   ```json
   {
     "user_id": "factory",
     "env": {
       "ANTHROPIC_API_KEY": "...",
       "BRAINTRUST_API_KEY": "..."
     }
   }
   ```
   Alternative: pre-baked Secret (see Phase 2).

2. **Exec endpoint** (optional, can use SSH instead):
   ```
   POST /api/v1/sessions/{id}/exec
   { "command": ["claude", "-p", "..."] }
   ```
   Returns stdout/stderr + exit code. Avoids SSH overhead for simple commands.

3. **Session metadata/labels** for tracking:
   ```json
   {
     "user_id": "factory",
     "metadata": {
       "task": "aec-bypass",
       "trello_card": "699b5ad7...",
       "run_id": "20260222-160000"
     }
   }
   ```

### Le Automat Integration

Instead of `ralph.sh`, the factory loop runs as **OpenClaw tool calls** in the main session:

```python
# Pseudocode for what Le Automat does
session = pausable_api.create_session(user_id="factory")
pausable_api.wait_running(session.id)

for iter in range(max_iters):
    # Upload task + context
    sftp_put(session.id, "task.md", task_content)
    
    # Run Claude Code
    result = ssh_exec(session.id, f"cd workspace && claude -p --model opus ...")
    
    # Check results
    check_result = ssh_exec(session.id, "cd workspace && flutter analyze lib/")
    
    if check_result.success:
        # Push and PR
        ssh_exec(session.id, "cd workspace && git push origin HEAD")
        create_pr(...)
        break
    else:
        # Inject feedback for next iteration
        sftp_put(session.id, "feedback.md", check_result.stderr)

pausable_api.terminate(session.id)
notify_telegram(result)
```

Le Automat already has `exec` (shell commands) and `web_fetch` (HTTP). The Pausable API is HTTP-based. SSH can be done via `exec` tool (`ssh -p 30022 ...`). SFTP via `exec` (`sftp` commands). **No new tools needed.**

---

## Phase 4: Pre-warmed Repo Snapshots

### Problem
Every new session starts with an empty workspace. Cloning flowstate + submodules takes time.

### Solution
Pre-seed the SeaweedFS workspace with a base repo snapshot:

1. Create a "template session" that clones the repo once
2. Checkpoint it to S3
3. New factory sessions start from this snapshot (or we pre-populate the workspace prefix in SeaweedFS)

**Alternative (simpler):** The factory image includes a pre-cloned repo at build time:
```dockerfile
RUN git clone --depth 1 https://github.com/themailman05/flowstate.git /home/claude/workspace/flowstate
RUN cd /home/claude/workspace/flowstate && git submodule update --init plugins/f_link plugins/flutter_soloud plugins/flutter_recorder
```

This bakes a snapshot into the image. Fresh branches pull from origin. **Downside:** image gets large (~500MB+ with submodules). **Upside:** instant start, no clone time.

**Recommendation:** Bake the repo into the image for now. Optimize later with SeaweedFS template workspaces.

---

## Phase 5: Observability + Iteration

### Braintrust Tracing
- `TRACE_TO_BRAINTRUST=true` + `BRAINTRUST_CC_PROJECT=Factory` env vars in session
- Claude Code's Braintrust plugin captures all turns and tool calls
- Every factory run creates a Braintrust trace automatically
- Le Automat can query Braintrust for run status/scores

### Telegram Notifications
- Le Automat sends progress via its existing Telegram integration
- No need for the container to send notifications — orchestrator handles it

### Logs
- `kubectl logs session-{id} -n pausable-sessions` for Claude Code output
- API tracks session state transitions with timestamps
- SeaweedFS workspace has all artifacts (code, logs, check output)

---

## Implementation Order

### Sprint 1: Get Pausable running on Chonk (1-2 hours)
1. SSH to Chonk, install prerequisites (CRIU, Skaffold, doctl)
2. Clone repo, setup registry secrets
3. Adjust SeaweedFS PVC size
4. `skaffold run` — debug until all pods are Running
5. Smoke test: create session via API, SSH in, run `echo hello`

### Sprint 2: Factory session image (1 hour)
1. Modify `Dockerfile.claude` with Claude Code (npm), Flutter, factory tools
2. Add factory-secrets Secret (ANTHROPIC_API_KEY, BRAINTRUST_API_KEY)
3. Build + push image
4. Test: create session, run `claude --version`, `flutter --version`

### Sprint 3: Dispatch integration (2-3 hours)
1. Write the orchestration logic as Le Automat behavior (not a shell script)
2. Test: dispatch AEC bypass task, watch Claude Code work in the session
3. Verify: branch created, commits made, checks run, PR opened
4. Verify: Braintrust trace appears
5. Verify: Telegram notifications sent

### Sprint 4: Polish + pre-warming (1 hour)
1. Bake flowstate repo into image
2. Add env var injection to Pausable API (if not using Secrets)
3. Test full cycle: task → session → code → checks → PR → CI → notify
4. Checkpoint a "golden" session for instant restore

---

## Resource Budget

| Component | CPU | Memory | Storage |
|-----------|-----|--------|---------|
| API Server | 250m-500m | 256-512Mi | 1Gi (SQLite PVC) |
| Node Agent | 100-250m | 128-256Mi | checkpoint dir (host) |
| SSH Gateway | 100-250m | 128-256Mi | — |
| SeaweedFS | 250m+ | 256-512Mi | 10Gi (hostpath PVC) |
| Session Pod | 250m-1cpu | 256Mi-1Gi | workspace (SeaweedFS) |
| **Total base** | **~1 cpu** | **~1.5Gi** | **~11Gi** |
| **Per session** | **+1 cpu** | **+1Gi** | **shared** |

Chonk can handle this easily (44 cores). Disk is the constraint — 9.2GB free on root ZFS means we need the 10Gi SeaweedFS PVC and some headroom. May need to clean more space or shrink further.

---

## Risk Assessment

| Risk | Likelihood | Impact | Mitigation |
|------|-----------|--------|------------|
| CRIU not working with microk8s containerd | Medium | High | Fall back to pod delete/recreate (no hot pause, just cold restart). Lose instant resume but factory still works. |
| Chonk disk too small for SeaweedFS | Medium | Medium | Reduce PVC to 5Gi. Clean Chonk further. SeaweedFS data is just workspace files. |
| Claude Code auth in container | Low | High | Need ANTHROPIC_API_KEY. Liam needs to provide or we use existing key from Mac mini. |
| Network: Mac mini → Chonk API | Low | Low | Already have SSH. Port-forward or NodePort for API access. |
| Skaffold build fails on Chonk | Medium | Medium | Build images on Mac mini, push to DO, import on Chonk via `microk8s ctr image import`. |
| Session pod OOM (1Gi limit for Claude Code) | Medium | Medium | Increase to 2Gi. Claude Code + Flutter analyze can use significant memory. |

---

## What We DON'T Need (Simplifications)

- **SSH Gateway for factory use:** Le Automat can `kubectl exec` directly from Mac mini (kubeconfig already configured). SSH gateway is nice-to-have for human access but not required for automated factory.
- **SFTP bridge:** Same — `kubectl cp` or direct S3 access works.
- **Sidecar pause detection:** Factory sessions run to completion and are terminated. No idle detection needed. But keeping the sidecar doesn't hurt.
- **Cold checkpoint to S3:** Not needed initially. Sessions are short-lived (minutes). Just delete when done.
- **`plaude` CLI:** Le Automat calls the API directly via `curl`/`web_fetch`.

This means for MVP, we really need:
1. **API Server + PodTemplate** — session create/delete/status
2. **Custom session image** — Claude Code + Flutter + repo
3. **SeaweedFS** — workspace persistence (useful for reading results)
4. **Node Agent** — optional for MVP (no CRIU needed if we don't pause)

**Minimum viable deploy:** API + SeaweedFS + session pods. Skip gateway, skip CRIU, skip sidecar. Add them later.

---

## Open Questions for Liam

1. **Anthropic API key** — Need `ANTHROPIC_API_KEY` to set as k8s Secret. Claude Code on Mac uses OAuth but containers need an API key.
2. **Chonk disk space** — Can we free more root ZFS space? 9.2GB is tight for SeaweedFS + checkpoint storage.
3. **DO registry** — Use existing `cloudloop-builds` registry or separate `pausable` registry? Separate keeps concerns clean but costs another registry.
4. **Session resource limits** — 1Gi memory enough for Claude Code + Flutter analyze? May need 2Gi.
5. **Priority** — Deploy full Pausable stack or go minimal (API + sessions, no CRIU/gateway)?

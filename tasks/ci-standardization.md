# CI/CD Standardization for cloudloop-flask

## Context
The cloudloop-flask CI is broken — runner label mismatches, missing tools on self-hosted runners, one giant workflow file doing everything. We need to standardize.

The repo is at `~/src/cloudloop-flask`. The existing workflow is `.github/workflows/main.yml`. There's also a `pr-checks.yml` on the `ci/add-pr-checks` branch (PR #26).

Reference design doc: `docs/CI_STANDARDIZATION.md`

## Tasks

### 1. Split main.yml into focused workflow files

Create these separate files:

**`.github/workflows/pr-checks.yml`** — runs on every PR to master
- Python syntax check (`find app/ -name "*.py" -exec python3 -c "import py_compile; py_compile.compile('{}', doraise=True)"`)
- Check for bare excepts
- runs-on: self-hosted

**`.github/workflows/review-deploy.yml`** — deploys review env on PR open/sync
- Triggers: `pull_request: types: [opened, synchronize, reopened]` to master
- runs-on: self-hosted
- Steps: checkout (with submodules using `${{ secrets.GH_PAT }}`), install doctl, authenticate with `${{ secrets.DOCTL_TOKEN }}`, save kubeconfig for cluster `elcheapo`, login to DO registry, sanitize branch name (lowercase, replace `_/` with `-`, truncate 50, prefix `cl-`), envsubst kustomization-template.yaml, create namespace, build docker image, skaffold deploy --profile review, comment PR with URL `https://$BRANCH.dev.cloudloop.io`

**`.github/workflows/review-destroy.yml`** — destroys review env on PR close
- Triggers: `pull_request: types: [closed]` to master
- runs-on: self-hosted
- Steps: install doctl, authenticate, sanitize branch name, `kubectl delete ns $BRANCH --ignore-not-found`

**`.github/workflows/deploy-dev.yml`** — deploys to dev.cloudloop.io on master merge
- Triggers: `push: branches: [master]`
- runs-on: self-hosted
- Steps: same as existing `build-and-deploy-dev` job from main.yml but using doctl + skaffold deploy --profile devserver
- Include the existing secret handling (ENVIRONMENT_SECRET, DOCTL_SECRET, TLS_SECRET, DO_TOKEN, DO_TOKEN_CERT_MANAGER)

### 2. Keep migration handling from main.yml

The existing `warn-new-migrations`, `run-supabase-migrations`, `atlas-staging`, `atlas-prod` jobs should be preserved. Move them to a separate **`.github/workflows/migrations.yml`** that runs on both PRs and master pushes.

### 3. Delete main.yml

After all jobs are moved to their own files, delete the original `main.yml`.

### 4. Add review kustomize overlay

Ensure `infra/kustomize/overlays/review/` exists with:
- `kustomization-template.yaml` — uses `$GIT_SANITIZED_BRANCH_NAME` for namespace
- `session-server.yaml` — 1 replica
- `ingress.yaml` — routes `$GIT_SANITIZED_BRANCH_NAME.dev.cloudloop.io`
- `environment-properties.env` — REDIS_HOST=redis, S3 config, LOG_LEVEL=DEBUG
- `redis/` — single-instance Redis for review

### 5. Add review profile to skaffold.yaml

Add a `review` profile pointing to `infra/kustomize/overlays/review`.

## Anti-Patterns
- Do NOT remove the migration/atlas jobs — they are critical
- Do NOT change the devserver overlay — it works
- Do NOT hardcode secrets — use `${{ secrets.X }}` 
- Do NOT use `ubuntu-latest` anywhere — everything is `self-hosted`
- Do NOT modify the Dockerfile

## Acceptance
- All Python files compile
- All YAML workflow files are valid
- main.yml is deleted
- 4+ new workflow files exist in `.github/workflows/`
- `skaffold.yaml` has a `review` profile
- `infra/kustomize/overlays/review/` directory exists with template

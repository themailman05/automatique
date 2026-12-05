# Review Branching CI/CD for cloudloop-flask

## Context
CloudLoop Flask backend needs PR-based review environments on DigitalOcean Kubernetes (DOKS). When a PR is opened, a temporary deployment spins up in its own namespace. When the PR is closed, it's torn down.

Cluster: `elcheapo` in `nyc3`. Already authenticated via `doctl`. Existing skaffold.yaml has `local` and `devserver` profiles. Existing kustomize overlays at `infra/kustomize/overlays/` for `dev`, `devserver`.

## Reference Pattern
See the GroupVAN project structure at `/tmp/groupvan/GroupVAN-master/` for the review branching pattern:
- `infra/kustomize/overlays/review/kustomization-template.yaml` — uses `$GIT_SANITIZED_BRANCH_NAME` for namespace
- `.github/workflows/docker-image.yml` — `deploy-review` and `destroy-review` jobs
- PR → sanitize branch name → `envsubst` on kustomization template → `skaffold deploy --profile review` → comment PR with URL
- PR close → `kubectl delete ns`

## Requirements

### 1. Create review kustomize overlay
Create `infra/kustomize/overlays/review/` with:
- `kustomization-template.yaml` — references `../../base`, sets `namespace: $GIT_SANITIZED_BRANCH_NAME`, patches for review-specific config
- `session-server.yaml` — 1 replica, review-specific env vars
- `ingress.yaml` — route `$GIT_SANITIZED_BRANCH_NAME.dev.cloudloop.io` to the review deployment

Use the existing base resources at `infra/kustomize/base/`.

### 2. Add review profile to skaffold.yaml
Add a `review` profile that:
- Uses `infra/kustomize/overlays/review` for manifests
- Builds the same Docker image as other profiles
- Uses DigitalOcean Container Registry: `registry.digitalocean.com/cloudloop-builds`

### 3. Update GitHub Actions workflow
Modify `.github/workflows/main.yml` to add:

**Triggers** — add `pull_request: types: [opened, synchronize, reopened, closed]`

**`deploy-review` job** (on PR open/sync/reopen):
- Checkout code
- Install doctl, authenticate with `${{ secrets.DOCTL_TOKEN }}`
- Save DOKS kubeconfig: `doctl kubernetes cluster kubeconfig save elcheapo`
- Login to DO registry: `doctl registry login`
- Sanitize branch name (lowercase, replace `_/` with `-`, truncate 50 chars, prefix `cl-`)
- `envsubst` the kustomization template with sanitized branch name
- Build image with skaffold
- Create namespace: `kubectl create namespace $SANITIZED_BRANCH --dry-run=client -o yaml | kubectl apply -f -`
- Deploy: `skaffold deploy --profile review --namespace $SANITIZED_BRANCH`
- Comment PR with review URL: `https://$SANITIZED_BRANCH.dev.cloudloop.io`

**`destroy-review` job** (on PR close):
- Install doctl, authenticate, get kubeconfig
- Sanitize branch name (same logic)
- `kubectl delete ns $SANITIZED_BRANCH --ignore-not-found=true`

### 4. Environment config for review
Create `infra/kustomize/overlays/review/environment-properties.env` with review-specific settings:
- `REDIS_HOST=redis` (in-namespace Redis)
- `S3_ENDPOINT_URL=https://nyc3.digitaloceanspaces.com`
- `S3_BUCKET_NAME=cloudloop-dev`
- `S3_ACCESS_KEY_ID` and `S3_SECRET_ACCESS_KEY` from GitHub secrets
- `LOG_LEVEL=DEBUG`

## Anti-Patterns
- Do NOT modify the existing `devserver` profile or overlay
- Do NOT hardcode secrets in files — use GitHub secrets + envsubst
- Do NOT use `ubuntu-latest` for deploy jobs — but it's OK for now since we don't have self-hosted runners wired to this repo yet
- Do NOT add AWS/ECR references — this is DigitalOcean only

## Acceptance
- All Python files still compile
- `.github/workflows/main.yml` is valid YAML
- `infra/kustomize/overlays/review/` directory exists with proper kustomization template
- `skaffold.yaml` has a `review` profile
- The deploy-review and destroy-review jobs reference correct DO resources

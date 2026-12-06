#!/usr/bin/env bash
# Fast local test pass for surplus-scout (CI runs the same suite + ruff)
set -eo pipefail
.venv/bin/python -m pytest -q
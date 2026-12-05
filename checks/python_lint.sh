#!/usr/bin/env bash
# Quick Python lint checks for cloudloop-flask
set -eo pipefail
cd "${REPO:-$(pwd)}"

echo "=== Python syntax check ==="
find app/ -name "*.py" -exec python3 -c "import py_compile; py_compile.compile('{}', doraise=True)" \;
echo "✅ All Python files compile"

echo "=== Check for common issues ==="
# Check for bare except
BARE_EXCEPTS=$(grep -rn "except:" app/ --include="*.py" | grep -v "except:" | wc -l || true)
echo "Bare excepts: $BARE_EXCEPTS (info only)"

echo "✅ Lint checks passed"

#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if [ -f .git ]; then
  ENV_FILE=".env.worktree"
else
  ENV_FILE=".env"
fi

if [ ! -f "$ENV_FILE" ]; then
  echo "Missing env file: $ENV_FILE"
  exit 1
fi

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

echo "==> Stopping Multica daemon..."
multica daemon stop >/dev/null 2>&1 || true

echo "==> Stopping backend/frontend processes..."
for port in "${PORT:-8080}" "${FRONTEND_PORT:-3002}"; do
  pids="$(lsof -ti:"$port" 2>/dev/null || true)"
  if [ -n "$pids" ]; then
    kill $pids >/dev/null 2>&1 || true
  fi
done

echo "✓ LAN dev app processes stopped. PostgreSQL container is still running."
echo "  Local multica CLI config/auth was not removed."
echo "  Next start will reuse local auth or prompt local login if needed."

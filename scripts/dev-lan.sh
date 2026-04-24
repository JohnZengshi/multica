#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# ---------- Check prerequisites ----------
missing=()
command -v node >/dev/null 2>&1 || missing+=("node")
command -v pnpm >/dev/null 2>&1 || missing+=("pnpm")
command -v go >/dev/null 2>&1 || missing+=("go")
command -v docker >/dev/null 2>&1 || missing+=("docker")
command -v multica >/dev/null 2>&1 || missing+=("multica")

if [ ${#missing[@]} -gt 0 ]; then
  echo "✗ Missing prerequisites: ${missing[*]}"
  echo "  Please install: Node.js v20+, pnpm v10.28+, Go v1.26+, Docker, multica CLI"
  exit 1
fi

# ---------- Environment file ----------
if [ -f .git ]; then
  ENV_FILE=".env.worktree"
  if [ ! -f "$ENV_FILE" ]; then
    echo "==> Worktree detected. Generating $ENV_FILE..."
    bash scripts/init-worktree-env.sh "$ENV_FILE"
  fi
else
  ENV_FILE=".env"
  if [ ! -f "$ENV_FILE" ]; then
    echo "==> Creating $ENV_FILE from .env.example..."
    cp .env.example "$ENV_FILE"
  fi
fi

echo "==> Using $ENV_FILE"

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

PORT="${PORT:-8080}"
FRONTEND_PORT="${FRONTEND_PORT:-3002}"
export PORT FRONTEND_PORT

LOCAL_APP_URL="${MULTICA_APP_URL:-${FRONTEND_ORIGIN:-http://localhost:${FRONTEND_PORT}}}"
if [ -n "${NEXT_PUBLIC_API_URL:-}" ]; then
  LOCAL_SERVER_URL="$NEXT_PUBLIC_API_URL"
elif [ -n "${MULTICA_SERVER_URL:-}" ]; then
  LOCAL_SERVER_URL="${MULTICA_SERVER_URL%/ws}"
  LOCAL_SERVER_URL="${LOCAL_SERVER_URL/#ws:\/\//http://}"
  LOCAL_SERVER_URL="${LOCAL_SERVER_URL/#wss:\/\//https://}"
else
  LOCAL_SERVER_URL="http://127.0.0.1:${PORT}"
fi

ensure_local_cli_auth() {
  local auth_output
  local token_login_output

  echo "==> Configuring multica CLI for local LAN instance..."
  multica config set server_url "$LOCAL_SERVER_URL" >/dev/null
  multica config set app_url "$LOCAL_APP_URL" >/dev/null

  auth_output="$(multica auth status 2>&1 || true)"
  if printf '%s\n' "$auth_output" | grep -Fq "Server:  $LOCAL_SERVER_URL"; then
    if printf '%s\n' "$auth_output" | grep -Fq "User:"; then
      echo "✓ multica CLI already authenticated against $LOCAL_SERVER_URL"
      printf '%s\n' "$auth_output"
      return 0
    fi
  fi

  if [ -n "${MULTICA_TOKEN:-}" ]; then
    echo "==> Authenticating multica CLI with MULTICA_TOKEN..."
    token_login_output="$(printf '%s\n' "$MULTICA_TOKEN" | multica login --token 2>&1)" || {
      printf '%s\n' "$token_login_output"
      echo "✗ Token-based multica CLI authentication failed"
      exit 1
    }
    printf '%s\n' "$token_login_output"

    auth_output="$(multica auth status 2>&1 || true)"
    printf '%s\n' "$auth_output"
    if printf '%s\n' "$auth_output" | grep -Fq "Server:  $LOCAL_SERVER_URL" && printf '%s\n' "$auth_output" | grep -Fq "User:"; then
      echo "✓ multica CLI authenticated against $LOCAL_SERVER_URL using MULTICA_TOKEN"
      return 0
    fi

    echo "✗ Token-based multica CLI authentication did not complete against $LOCAL_SERVER_URL"
    exit 1
  fi

  echo "==> multica CLI needs local authentication, but browser callback auth is disabled for this LAN flow"
  printf '%s\n' "$auth_output"
  echo "  Export a local PAT first, then rerun this script:"
  echo "    export MULTICA_TOKEN=mul_..."
  echo "  You can create the PAT in the local app's Settings → API Tokens:" 
  echo "    $LOCAL_APP_URL/settings"
  exit 1
}

stop_port_listener() {
  local port="$1"
  local pids

  pids="$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)"
  if [ -z "$pids" ]; then
    return 0
  fi

  kill $pids >/dev/null 2>&1 || true

  for _ in $(seq 1 10); do
    if ! lsof -tiTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  pids="$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)"
  if [ -n "$pids" ]; then
    kill -9 $pids >/dev/null 2>&1 || true
  fi
}

ensure_port_free() {
  local port="$1"
  if lsof -tiTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "✗ Port $port is still in use after cleanup"
    lsof -nP -iTCP:"$port" -sTCP:LISTEN || true
    exit 1
  fi
}

HERMES_PATH="${MULTICA_HERMES_PATH:-/Users/littleflower/Work/hermes-agent/venv/bin/hermes}"
export MULTICA_HERMES_PATH="$HERMES_PATH"

if [ ! -x "$MULTICA_HERMES_PATH" ]; then
  echo "✗ Hermes executable not found or not executable: $MULTICA_HERMES_PATH"
  exit 1
fi

# ---------- Install dependencies ----------
if [ ! -d node_modules ]; then
  echo "==> Installing dependencies..."
  pnpm install
fi

# ---------- Database ----------
bash scripts/ensure-postgres.sh "$ENV_FILE"

echo "==> Running migrations..."
(cd server && go run ./cmd/migrate up)

echo "==> Stopping any existing daemon before restart..."
multica daemon stop >/dev/null 2>&1 || true

echo "==> Clearing existing listeners on ports ${PORT} and ${FRONTEND_PORT}..."
stop_port_listener "$PORT"
stop_port_listener "$FRONTEND_PORT"
ensure_port_free "$PORT"
ensure_port_free "$FRONTEND_PORT"

CLEANING_UP=0
BACKEND_PID=""
FRONTEND_PID=""

cleanup() {
  if [ "$CLEANING_UP" -eq 1 ]; then
    return
  fi
  CLEANING_UP=1

  local pid
  for pid in "$BACKEND_PID" "$FRONTEND_PID"; do
    if [ -n "$pid" ] && kill -0 "$pid" >/dev/null 2>&1; then
      kill "$pid" >/dev/null 2>&1 || true
    fi
  done

  wait "$BACKEND_PID" >/dev/null 2>&1 || true
  wait "$FRONTEND_PID" >/dev/null 2>&1 || true
}

trap 'cleanup; exit 0' INT TERM
trap cleanup EXIT

echo ""
echo "✓ Ready. Starting LAN-accessible services..."
echo "  Backend:  http://0.0.0.0:${PORT:-8080}"
echo "  Frontend: http://0.0.0.0:${FRONTEND_PORT:-3000}"
echo "  App URL:  ${LOCAL_APP_URL}"
echo "  API URL:  ${LOCAL_SERVER_URL}"
echo "  Hermes:   $MULTICA_HERMES_PATH"
echo ""

(cd server && go run ./cmd/server) &
BACKEND_PID=$!
HOSTNAME=0.0.0.0 pnpm dev:web &
FRONTEND_PID=$!

sleep 2

if ! kill -0 "$BACKEND_PID" >/dev/null 2>&1; then
  echo "✗ Backend process exited before becoming healthy"
  wait "$BACKEND_PID" || true
  exit 1
fi

if ! kill -0 "$FRONTEND_PID" >/dev/null 2>&1; then
  echo "✗ Frontend process exited before becoming ready"
  wait "$FRONTEND_PID" || true
  exit 1
fi

echo "==> Waiting for backend health check..."
for i in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if ! curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
  echo "✗ Backend did not become healthy on port ${PORT}"
  exit 1
fi

echo "==> Waiting for frontend to respond..."
for i in $(seq 1 30); do
  if curl -sfI "http://127.0.0.1:${FRONTEND_PORT}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if ! curl -sfI "http://127.0.0.1:${FRONTEND_PORT}" >/dev/null 2>&1; then
  echo "✗ Frontend did not become ready on port ${FRONTEND_PORT}"
  exit 1
fi

if ! kill -0 "$BACKEND_PID" >/dev/null 2>&1; then
  echo "✗ Backend process exited after startup"
  wait "$BACKEND_PID" || true
  exit 1
fi

if ! kill -0 "$FRONTEND_PID" >/dev/null 2>&1; then
  echo "✗ Frontend process exited after startup"
  wait "$FRONTEND_PID" || true
  exit 1
fi

ensure_local_cli_auth

echo "==> Starting daemon with Hermes runtime..."
multica daemon start

echo ""
echo "✓ LAN dev stack is up."
echo "  Web:    ${MULTICA_APP_URL:-${FRONTEND_ORIGIN:-http://localhost:${FRONTEND_PORT:-3000}}}"
echo "  API:    http://127.0.0.1:${PORT}"
echo "  Logs:   multica daemon logs -f"
echo "  Stop:   make stop-lan"
echo ""

wait "$BACKEND_PID" "$FRONTEND_PID"

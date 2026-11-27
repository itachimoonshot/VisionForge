#!/bin/bash
# Native backend + worker for STEP testing on macOS/Linux (DAW-73 / DAW-118).
#
# ARM64 containers can't run cadquery (STEP feature/part extraction), so for
# live STEP sessions the API + worker run natively while postgres/redis stay
# in Podman/Docker. Stops the containerized backend/worker first to free port 8002.
#
# Usage:  ./scripts/e2e/run_native_step_backend.sh
# Stop:   Ctrl-C (kills both processes)

set -euo pipefail
cd "$(dirname "$0")/../.."
REPO_ROOT="$(pwd)"

if [ -n "${BACKEND_VENV:-}" ] && [ -x "$BACKEND_VENV/bin/python" ]; then
  PY="$BACKEND_VENV/bin/python"
elif [ -x "$REPO_ROOT/backend/.venv/bin/python" ]; then
  PY="$REPO_ROOT/backend/.venv/bin/python"
elif [ -x "$REPO_ROOT/backend/.venv-test/bin/python" ]; then
  PY="$REPO_ROOT/backend/.venv-test/bin/python"
else
  echo "ERROR: No backend virtualenv found at backend/.venv or backend/.venv-test." >&2
  echo "       Run scripts/setup/setup_backend.sh first (or set BACKEND_VENV)." >&2
  exit 1
fi

echo "Using Python: $PY"
echo "Stopping containerized backend + worker (postgres/redis stay up)..."
podman stop yolo_backend yolo_celery_worker yolo_celery_beat 2>/dev/null || true
docker stop yolo_backend yolo_celery_worker yolo_celery_beat 2>/dev/null || true

if [ -z "${DATABASE_URL:-}" ]; then
  PG_PORT="5433"
  if ! (echo >/dev/tcp/127.0.0.1/5433) 2>/dev/null && (echo >/dev/tcp/127.0.0.1/5432) 2>/dev/null; then
    PG_PORT="5432"
  fi
  export DATABASE_URL="postgresql://yolo_user:yolo_dev_pass@localhost:${PG_PORT}/yolo_assembly"
fi
export REDIS_URL="${REDIS_URL:-redis://localhost:6379/0}"
export CELERY_BROKER_URL="${CELERY_BROKER_URL:-redis://localhost:6379/0}"
export CELERY_RESULT_BACKEND="${CELERY_RESULT_BACKEND:-redis://localhost:6379/1}"
export SECRET_KEY="${SECRET_KEY:-dev-secret-key-change-in-production}"
export UPLOAD_DIR="${UPLOAD_DIR:-$REPO_ROOT/backend/storage/uploads}"
export DATASET_DIR="${DATASET_DIR:-$REPO_ROOT/backend/storage/datasets}"
export MODEL_DIR="${MODEL_DIR:-$REPO_ROOT/backend/storage/models}"
export BLENDER_SCRIPTS_DIR="${BLENDER_SCRIPTS_DIR:-$REPO_ROOT/blender}"
export CORS_ORIGINS="${CORS_ORIGINS:-[\"*\"]}"

command -v blender >/dev/null || export BLENDER_PATH="/Applications/Blender.app/Contents/MacOS/Blender"

# PyTorch MPS (Apple GPU) aborts (SIGABRT) in forked workers; use --pool=solo on macOS.
CELERY_POOL_ARGS=()
if [ "$(uname -s)" = "Darwin" ]; then
  CELERY_POOL_ARGS=(--pool=solo)
fi

echo "Starting native Celery worker (cadquery + Blender available)..."
(cd backend && "$PY" -m celery -A app.celery_app.celery_app worker \
    --loglevel=info "${CELERY_POOL_ARGS[@]}" -Q rendering,training,default,celery) &
WORKER_PID=$!

echo "Starting native FastAPI on 0.0.0.0:8002 ..."
(cd backend && "$PY" -m uvicorn app.main:app --host 0.0.0.0 --port 8002) &
API_PID=$!

trap 'kill $WORKER_PID $API_PID 2>/dev/null || true' EXIT
LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo 'localhost')"
echo ""
echo "Native stack up. Phone backend URL: http://${LAN_IP:-localhost}:8002"
wait

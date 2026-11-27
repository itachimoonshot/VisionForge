#!/bin/bash
# Start native STEP-capable backend + seed a known login account.
# For local dev/testing only (DAW-73). Creds are env-overridable.
set -uo pipefail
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

ADMIN_EMAIL="${ADMIN_EMAIL:-admin@visionforge.local}"
ADMIN_PASS="${ADMIN_PASS:-Admin!2345}"

echo "Using Python: $PY"
echo "Freeing port 8002 (stopping containerized backend/worker)..."
podman stop yolo_backend yolo_celery_worker yolo_celery_beat >/dev/null 2>&1 || true
docker stop yolo_backend yolo_celery_worker yolo_celery_beat >/dev/null 2>&1 || true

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
# Long-lived access token for local device testing (default 15 min expires
# mid-session if not refreshed). Production keeps the short default.
export ACCESS_TOKEN_EXPIRE_MINUTES="${ACCESS_TOKEN_EXPIRE_MINUTES:-1440}"
export UPLOAD_DIR="${UPLOAD_DIR:-$REPO_ROOT/backend/storage/uploads}"
export DATASET_DIR="${DATASET_DIR:-$REPO_ROOT/backend/storage/datasets}"
export MODEL_DIR="${MODEL_DIR:-$REPO_ROOT/backend/storage/models}"
export BLENDER_SCRIPTS_DIR="${BLENDER_SCRIPTS_DIR:-$REPO_ROOT/blender}"
export CORS_ORIGINS="${CORS_ORIGINS:-[\"*\"]}"
command -v blender >/dev/null || export BLENDER_PATH="/Applications/Blender.app/Contents/MacOS/Blender"

CELERY_POOL_ARGS=()
if [ "$(uname -s)" = "Darwin" ]; then
  # --pool=solo: PyTorch MPS (Apple GPU) aborts (SIGABRT) if initialised in a
  # forked child, which Celery's default prefork pool does.
  CELERY_POOL_ARGS=(--pool=solo)
fi

echo "Starting native Celery worker + FastAPI..."
( cd backend && "$PY" -m celery -A app.celery_app.celery_app worker \
    --loglevel=info "${CELERY_POOL_ARGS[@]}" -Q rendering,training,default,celery ) &
WORKER_PID=$!
( cd backend && "$PY" -m uvicorn app.main:app --host 0.0.0.0 --port 8002 \
    --log-level info ) &
API_PID=$!
trap 'kill $WORKER_PID $API_PID 2>/dev/null' EXIT

echo "Waiting for API readiness (DB + Redis)..."
until curl -sf -m 2 http://localhost:8002/api/v1/monitoring/ready >/dev/null; do sleep 2; done

echo "Seeding account $ADMIN_EMAIL ..."
curl -s -X POST http://localhost:8002/api/v1/auth/register \
  -H "Content-Type: application/json" \
  -d "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASS\",\"full_name\":\"Admin\"}" \
  -o /tmp/seed_result.json -w "register HTTP %{http_code}\n" || true

LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo '<host-ip>')"
echo "============================================================"
echo "READY. Phone backend URL:  http://${LAN_IP:-<host-ip>}:8002"
echo "Login:  $ADMIN_EMAIL  /  $ADMIN_PASS"
echo "============================================================"
wait

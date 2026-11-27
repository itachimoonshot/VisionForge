# VisionForge Production Deployment Guide

This guide covers deploying the VisionForge backend stack (FastAPI, Celery, PostgreSQL, Redis, headless Blender, and YOLO training/export) and shipping the Flutter mobile app.

## 1. Docker Compose Deployment (Recommended)

Docker Compose is the recommended production path on Linux or Windows x86_64 (full `cadquery` STEP parsing + official Blender 4.4.0 + pinned TFLite export toolchain).

### Configure Environment

```bash
cp .env.example .env
```

Edit `.env` and update all production values before starting:

```env
APP_NAME="VisionForge API"
APP_VERSION="1.0.0"
DEBUG=False

# Generate a strong secret: python3 -c "import secrets; print(secrets.token_urlsafe(48))"
SECRET_KEY=<replace-with-strong-random-secret>

POSTGRES_DB=yolo_assembly
POSTGRES_USER=visionforge
POSTGRES_PASSWORD=<replace-with-strong-db-password>

# Restrict CORS to your trusted web/mobile origins
CORS_ORIGINS=["https://api.your-domain.com"]

# Tune rate limits for your deployment
RATE_LIMIT_PER_MINUTE=600
RATE_LIMIT_BURST=120
AUTH_RATE_LIMIT_LOGIN=20
AUTH_RATE_LIMIT_REGISTER=10
```

> **Security note:** Never run with `DEBUG=False` and the default `SECRET_KEY`. When deploying publicly, put NGINX or Caddy with HTTPS/TLS in front of port `8002` and avoid exposing PostgreSQL (`5433`) or Redis (`6379`) to untrusted networks.

### Build & Start

```bash
docker compose up -d --build
```

- Database migrations (`alembic upgrade head`) run automatically when the `backend` container boots.
- Optional container management UI (Portainer): `docker compose --profile tools up -d` (local/trusted networks only).

### Verify Stack

```bash
# Public liveness & readiness probes
curl -f http://localhost:8002/health
curl -f http://localhost:8002/api/v1/monitoring/ready

# Verify ML/CAD dependencies inside container
docker compose exec backend python -c \
  "import tensorflow, tf_keras, onnx, onnx2tf, onnx_graphsurgeon, ai_edge_litert, cadquery, ultralytics; print('OK')"

# Automated E2E smoke test
python scripts/e2e/validate_mvp.py --smoke --base-url http://localhost:8002
```

## 2. Native Deployment (macOS / Linux without Docker)

See [SETUP.md](SETUP.md) for full details. Summary:

```bash
# 1. Create venv and install dependencies
scripts/setup/setup_backend.sh
source backend/.venv/bin/activate

# 2. Configure backend/.env (copy from backend/.env.example)
cp backend/.env.example backend/.env

# 3. Apply database migrations
cd backend
alembic upgrade head

# 4. Start API server
uvicorn app.main:app --host 0.0.0.0 --port 8002

# 5. Start Celery worker (separate terminal, MUST include all 4 queues)
# Add --pool=solo on macOS for PyTorch MPS compatibility
celery -A app.celery_app.celery_app worker --loglevel=info -Q rendering,training,default,celery
```

## 3. GPU Acceleration

Training automatically selects the best available accelerator in order: **CUDA → MPS (Apple Silicon) → CPU** (no manual config edits required).

- **NVIDIA GPU in Docker (Linux/WSL2):** Install `nvidia-container-toolkit` and pass GPU access (`deploy.resources.reservations.devices`) in a `docker-compose.override.yml`.
- **Apple Silicon (macOS):** Run the worker natively with `--pool=solo` (`./scripts/e2e/run_native_step_backend.sh`).

## 4. Mobile App Release Builds

### Android Release APK (GitHub Actions)

Publishing a GitHub Release automatically triggers `.github/workflows/build-android.yml`, which runs `flutter analyze` and `flutter test`, builds `app-release.apk`, and attaches it to the Release.

To sign release APKs with your own release keystore (instead of the debug fallback), add these repository secrets in **Settings → Secrets and variables → Actions**:

| Secret | Description |
|--------|-------------|
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded `.jks` keystore (`base64 -w 0 release.jks`) |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore store password |
| `ANDROID_KEY_ALIAS` | Key alias inside the keystore |
| `ANDROID_KEY_PASSWORD` | Key password |

For local signed builds, export `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and `ANDROID_KEY_PASSWORD`, then run:

```bash
cd flutter_app
flutter build apk --release --dart-define=API_BASE_URL=https://api.your-domain.com
```

### iOS Release

See [INSTALL.md](INSTALL.md) (TestFlight / Ad Hoc) and [IOS_TESTING.md](IOS_TESTING.md) (developer builds with a free Apple ID).

## 5. Backups & Operations

```bash
# Database backup
docker compose exec postgres pg_dump -U "${POSTGRES_USER:-yolo_user}" "${POSTGRES_DB:-yolo_assembly}" > backup.sql

# Database restore
docker compose exec -T postgres psql -U "${POSTGRES_USER:-yolo_user}" "${POSTGRES_DB:-yolo_assembly}" < backup.sql

# Persistent storage backup (uploads, rendered datasets, trained models)
tar czf storage-backup.tar.gz backend/storage/
```

## 6. Production Checklist

- [ ] `.env` created from `.env.example` with unique `SECRET_KEY` and strong `POSTGRES_PASSWORD`
- [ ] `DEBUG=False` and `CORS_ORIGINS` locked to trusted domains
- [ ] Reverse proxy (NGINX / Caddy) terminating HTTPS/TLS
- [ ] PostgreSQL and Redis ports not exposed publicly
- [ ] Scheduled backups configured for PostgreSQL and `backend/storage/`
- [ ] Android keystore secrets configured for signed Releases

# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

VisionForge is an end-to-end pipeline: upload any 3D design file (`.step`/`.stp`, `.blend`, `.obj`, `.stl`, `.fbx`) → resolve dynamic class labels from the model → generate labeled synthetic training images via headless Blender → train YOLO object detection models → export to mobile (TFLite / CoreML / ONNX) → detect live on-device in Flutter (Android & iOS).

**Monorepo structure:**
- `backend/` — FastAPI + Celery API server
- `flutter_app/` — Primary cross-platform mobile app (use this, not the legacy `yolo_assembly_app/`)
- `blender/` — Headless Blender Python scripts for synthetic data generation
- `training/` — Standalone YOLO training and analysis utilities
- `yolo-ios-app/` — Legacy native Swift iOS app submodule (separate from Flutter)
- `scripts/` — Docker/Podman lifecycle, setup, and E2E validation scripts
- `docs/` — Architecture, setup, deployment, and workflow guides
- `.github/workflows/` — CI (`ci.yml`) and Android APK release builds (`build-android.yml`)

## Git Flow & Linear

**GitHub:** https://github.com/dawarazhar11/VisionForge · **Linear:** VisionForge project (team: Dawar-personal)

```
master  ← production (GitHub default)
  ↑
develop ← integration branch
  ↑
feature/daw-XX-short-name
```

1. Start from `develop`: `git checkout develop && git pull origin develop`
2. Branch name must include the Linear ID: `feature/daw-37-wire-models-api`
3. Commit format: `type(scope): message (DAW-XX)` — e.g. `feat(flutter): wire ModelsScreen (DAW-37)`
4. Open PR **feature → develop**; at milestone completion, PR **develop → master**
5. Never commit directly to `master`. Never force-push `master`.

Linear hygiene: set the issue **In Progress** when starting; mark **Done** after the PR merges to `develop` and comment with the PR URL + merge commit SHA.

## Backend Commands

```bash
# Full stack (preferred for dev; runs Alembic migrations automatically on startup)
cp .env.example .env   # optional: customize secrets/ports
docker compose up -d --build
# API docs at http://localhost:8002/docs
# Optional Portainer UI: docker compose --profile tools up -d

# Local dev without Docker
scripts/setup/setup_backend.sh
source backend/.venv/bin/activate
cd backend
alembic upgrade head
uvicorn app.main:app --host 0.0.0.0 --port 8002 --reload

# Run tests (lightweight test deps in backend/requirements-test.txt; no torch/tf/cadquery needed)
cd backend
pip install -r requirements-test.txt
TESTING=1 pytest tests/ -v

# Run a single test file
TESTING=1 pytest tests/test_auth.py -v

# Database migrations
cd backend
alembic revision --autogenerate -m "description"
alembic upgrade head
```

## E2E MVP Validation

```bash
# API pipeline: health → auth → upload → render → train → TFLite export (requires httpx)
python scripts/e2e/validate_mvp.py --smoke
python scripts/e2e/validate_mvp.py --full --upload-file "STEP Files/Test 1.STEP"
```

Mobile camera inference is a manual step — see `docs/E2E_MVP_CHECKLIST.md`.

For dynamic-class validation, generate a non-desk test scene inside the worker
(`scripts/e2e/make_test_scene.py`; copy it into `backend/storage/e2e/` — the
storage volume is shared — then `podman exec yolo_celery_worker blender
--background --python /app/storage/e2e/make_test_scene.py` produces
`generic_parts.blend` with parts rotor/stator/bolt_m4/base_plate). Run the
pipeline against it — class names must flow from the auto class-map through
training to `/models/{id}/labels`.

## Flutter App Commands

```bash
cd flutter_app
flutter pub get
flutter run                      # Debug on connected device
flutter run --release            # Release mode
flutter build apk --release      # Android APK
flutter build ios                # iOS (requires macOS + Xcode)
flutter analyze --fatal-infos    # Lint (enforced in CI)
flutter test                     # Unit & widget tests (enforced in CI)
```

## Training & Blender

```bash
# Validate training environment
python training/setup_training_env.py

# Generate synthetic dataset from the legacy bundled desk scene
blender scene.blend --background --python blender/eevee_desk_scene17_dualpass.py

# Env-configurable wrapper (BLENDER_NUM_RENDERS, BLENDER_RESOLUTION_X/Y, ...)
BLENDER_NUM_RENDERS=200 blender scene.blend --background --python blender/eevee_api_wrapper.py

# Train and export YOLO model (CoreML + TFLite)
python training/train_yolo_model.py
```

## Architecture

### Backend (`backend/app/`)

FastAPI app with these layers:
- `api/` — Route handlers grouped by resource (`auth`, `projects`, `jobs`, `datasets`, `models`, `monitoring`, `webhooks`)
- `models/` — SQLAlchemy ORM: `User`, `AssemblyProject`, `TrainingJob`, `Model`, `PartFeature`
- `schemas/` — Pydantic request/response validation
- `services/` — Business logic (`auth.py`, `storage.py`, `webhooks.py`, `preview.py`, `step_assembly.py`, `step_parser.py`)
- `workers/` — Celery tasks for async rendering and training jobs
- `blender/` — Blender subprocess integration (`BlenderRunner`) and class-map resolution
- `training/` — Ultralytics YOLO trainer, dataset preparer, and TFLite/ONNX/CoreML exporter
- `config.py` — Pydantic Settings loaded from `.env`; cached via `@lru_cache()`
- `database.py` — Synchronous SQLAlchemy (`psycopg2`) engine & `SessionLocal` setup

**Docker services:** `backend:8002`, `postgres:5433` (host) → 5432 (container), `redis:6379`, `celery_worker`, `celery_beat` (plus opt-in `portainer:9000` via `--profile tools`) — all on `yolo_network`.

**Auth & Security:** JWT (HS256) with strict `type` (`access` vs `refresh`) verification, 15-min access tokens, 7-day refresh tokens, bcrypt passwords, and `POST /api/v1/auth/change-password`. Default rate limits (configurable via env): `600 req/min` (burst `120`) general, `20/min` login, `10/min` register. `/monitoring/health/detailed` and `/monitoring/metrics` require auth; `/health` and `/api/v1/monitoring/ready` are public.

**Async job flow:**
1. Client uploads file → stored in `backend/storage/uploads/`
2. API creates a `TrainingJob` record and enqueues a Celery task
3. Worker runs Blender render or YOLO training; updates job status, progress, timestamps, and errors in PostgreSQL
4. Client polls `GET /api/v1/jobs/{id}` or streams SSE from `/api/v1/jobs/{id}/stream`
5. Output artifacts saved to `backend/storage/datasets/` or `backend/storage/models/`

### Dynamic Class Mapping & Generic `.blend` / Mesh / STEP Rendering

Any uploaded `.blend` (or `.obj`/`.stl`/`.fbx` mesh) can be rendered via `blender/generic_blend_render_script.py`, driven by `VFORGE_*` env vars (`VFORGE_OUTPUT_DIR`, `VFORGE_NUM_RENDERS`, `VFORGE_RESOLUTION_X/Y`, `VFORGE_EEVEE_SAMPLES`, `VFORGE_CLASS_MAP_JSON`) set by `BlenderRunner`.

The object→class mapping is resolved in `backend/app/blender/class_map.py` (`resolve_blend_class_map`) with this priority:
1. **metadata** — `class_map` in the project's `metadata_json` (set via `PATCH /projects/{id}` with a `class_map` body; read back via `GET /projects/{id}/class-map`)
2. **desk_preset** — auto-detected legacy desk scene (signature objects like `main_body`, `screw_01`, 7 canonical classes in `DESK_CLASS_NAMES`)
3. **auto** — one class per unique mesh object name

STEP assemblies use OpenCASCADE/XDE component names (`step_assembly.py`); single-body STEP parts fall back to geometric feature recognition (`hole`, `boss`, `chamfer`, `planar_face`).

**Class names flow end-to-end:** render stores `class_names` in the job's `metrics_json` → train task picks them up (priority: job config > render job > STEP PartFeatures, see `resolve_training_class_names` in `workers/tasks.py`) → `GET /models/{id}/class-names` (JSON) and `/labels` (plain text) serve them → Flutter `YoloService` loads `labels.txt` downloaded next to the TFLite model.

**Containers:** the repo's `blender/` scripts are volume-mounted at `/app/blender_scripts` and located via `BLENDER_SCRIPTS_DIR` (see `find_blender_script` in `app/blender/runner.py`). Headless EEVEE requires the Mesa EGL/GLES libs baked into the Dockerfile. Training auto-falls back CUDA → MPS → CPU, and the trainer swaps `-seg`/plain YOLO weights to match the dataset's label format (render scripts emit detection boxes, not polygons).

### Flutter App (`flutter_app/lib/`)

- `providers/` — `provider` (`ChangeNotifier`) state management (`AuthProvider`)
- `services/` — API client (`ApiService` with 401 refresh/retry), SSE client (`JobStreamService`), and on-device TFLite inference (`YoloService`)
- `screens/` — 4-tab Material 3 shell (`AppShell`: Projects, Detect, Models, Settings) + New Project wizard, Project Detail (jobs, SSE, preview grid, class map), Training Results, Model Comparison, Login
- `models/` — Dart data classes (`User`, `AuthToken`, `Project`)
- `utils/api_config.dart` — Backend URL defaulting to `String.fromEnvironment('API_BASE_URL', defaultValue: 'http://localhost:8002')`, overridable at runtime in Login/Settings
- TFLite models + `labels.txt` are downloaded dynamically from the backend to app documents storage (`flutter_app/assets/models/` is optional for bundled test models).

### Testing & CI

- **Backend:** pytest with SQLite in-memory (JSONB monkeypatched to JSON for test isolation), lightweight deps in `backend/requirements-test.txt`. Markers: `unit`, `integration`, `slow`.
- **Flutter:** `flutter analyze --fatal-infos` and `flutter test`.
- **GitHub Actions:** `.github/workflows/ci.yml` runs backend pytest + Flutter analyze/test on PRs and pushes to `develop`/`master`. `.github/workflows/build-android.yml` builds and attaches `app-release.apk` on published releases (supports optional keystore signing via `ANDROID_KEYSTORE_*` secrets).

## Key Config Variables

Copy root `.env.example` → `.env` for Docker Compose, or `backend/.env.example` → `backend/.env` for local dev:

```env
DATABASE_URL=postgresql://yolo_user:yolo_dev_pass@localhost:5433/yolo_assembly
REDIS_URL=redis://localhost:6379/0
CELERY_BROKER_URL=redis://localhost:6379/0
CELERY_RESULT_BACKEND=redis://localhost:6379/1
SECRET_KEY=<generate strong key in production>
DEBUG=False
ACCESS_TOKEN_EXPIRE_MINUTES=15
UPLOAD_DIR=storage/uploads
DATASET_DIR=storage/datasets
MODEL_DIR=storage/models
CORS_ORIGINS=["http://localhost:3000","http://localhost:8080","http://localhost:8002"]
```

## Platform Notes

### Mac (ARM64) — local dev environment

Run the stack with Podman (`podman-compose up -d`) or Docker Desktop. Key differences from x86_64:

- **cadquery unavailable in ARM64 Linux containers**: `cadquery-ocp` has no ARM64 Linux wheels, so STEP feature recognition is skipped inside ARM64 containers. To run STEP cadquery natively on macOS ARM64 alongside containerized Postgres/Redis, use `scripts/setup/setup_backend.sh` and `scripts/e2e/run_native_step_backend.sh` (which uses `--pool=solo` for PyTorch MPS safety).
- **Blender 4.3.2 (apt)**: ARM64 containers get Blender via apt instead of the 4.4.0 x86_64 binary.
- **Alembic migrations in Docker**: `env.py` reads `DATABASE_URL` env var to override `alembic.ini`. Never edit `alembic.ini` directly for Docker use.

### Windows / Linux (x86_64) — production

1. Install Docker Engine / Docker Desktop (or Podman).
2. Copy `.env.example` to `.env`, set a strong `SECRET_KEY`, database password, and `DEBUG=False`.
3. `docker compose up -d --build` — `cadquery-ocp` x86_64 wheels and official Blender 4.4.0 install automatically, and Alembic runs on boot.

### Celery queue routing

`celery_app.py` routes tasks to named queues: `render_synthetic_data` → `rendering`, `train_yolo_model` → `training`. The Celery worker command must include `-Q rendering,training,default,celery` or tasks will stay `PENDING` forever.

## Legacy Desk Scene Preset Classes

Defined canonically in `backend/app/blender/class_map.py` (`DESK_CLASS_NAMES`) and auto-selected only when a legacy desk `.blend` scene is detected:

`small_screw` (0), `small_hole` (1), `large_screw` (2), `large_hole` (3), `bracket_A` (4), `bracket_B` (5), `surface` (6)

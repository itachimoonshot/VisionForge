# VisionForge — Status & Backlog

**Status:** v1.0 Finalized (End-to-End Pipeline + Cross-Platform Flutter App + CI/CD)

---

## Completed — v1.0 Core Platform

### 1. Backend API & Infrastructure
- [x] FastAPI application with OpenAPI/Swagger (`/docs`) and liveness/readiness probes (`/health`, `/api/v1/monitoring/ready`)
- [x] PostgreSQL + SQLAlchemy ORM (`User`, `AssemblyProject`, `TrainingJob`, `Model`, `PartFeature`) and Alembic migrations (auto-applied on Docker boot)
- [x] JWT authentication (HS256) with strict `access`/`refresh` token type enforcement, `POST /api/v1/auth/refresh`, `GET /api/v1/auth/me`, and `POST /api/v1/auth/change-password`
- [x] Rate limiting (`RateLimitMiddleware`, `AuthRateLimitMiddleware`), CORS configuration, and production `SECRET_KEY` startup guard
- [x] Authenticated monitoring endpoints (`/api/v1/monitoring/health/detailed`, `/api/v1/monitoring/metrics`)
- [x] Multi-format 3D/CAD upload (`.step`, `.stp`, `.blend`, `.obj`, `.stl`, `.fbx`) with extension & size enforcement and cascade cleanup on project delete
- [x] Celery + Redis async job queue (`rendering`, `training`, `default`, `celery` queues) with task revocation (`DELETE /api/v1/jobs/{id}`), job timestamps, and error reporting
- [x] Real-time SSE job streaming (`/api/v1/jobs/{id}/stream`) with disconnect detection and keepalive
- [x] Webhook registration & delivery for training completion/failure
- [x] Lightweight backend test suite (`backend/requirements-test.txt`, `TESTING=1 pytest tests/ -v`)

### 2. Blender & CAD Synthetic Data Pipeline
- [x] Headless Blender EEVEE rendering with Mesa EGL/GLES libs in Docker
- [x] Dynamic class-map resolution: project metadata override → STEP assembly parts (OpenCASCADE/XDE) → STEP feature recognition (`hole`, `boss`, `chamfer`, `planar_face`) → `.blend`/mesh object names → legacy desk preset
- [x] Per-part isolation rendering, camera/lighting randomization, and automatic YOLO bounding-box label generation
- [x] Annotated dataset preview generation (`/api/v1/jobs/{id}/previews`)

### 3. YOLO Training & Mobile Export
- [x] Ultralytics YOLO training worker with automatic accelerator selection (`CUDA → MPS → CPU`) and per-epoch progress updates
- [x] Automatic train/val split and `data.yaml` generation with end-to-end dynamic class name propagation
- [x] Pinned, offline-reproducible export toolchain (`PyTorch → ONNX → TensorFlow → TFLite` + CoreML `.mlpackage` zip + ONNX)
- [x] Model download endpoints + plain-text `labels.txt` (`/api/v1/models/{id}/labels`) and JSON class names (`/api/v1/models/{id}/class-names`)

### 4. Flutter Mobile App (Android & iOS)
- [x] Material 3 four-tab shell (**Projects · Detect · Models · Settings**) using `provider` state management
- [x] Reactive auth flow (Login, Register, Logout, `/auth/me`, automatic 401 refresh-and-retry, no plaintext password storage)
- [x] New Project upload wizard (`.step`/`.stp`/`.blend`/`.obj`/`.stl`/`.fbx`), class-map review/edit, and render configuration sliders
- [x] Project Detail screen with live SSE job progress, job cancellation, annotated preview gallery, and training launcher
- [x] Real Training Results screen (live backend metrics + export/download/share) and real Model Comparison screen (on-device inference comparison)
- [x] Models screen (download progress, local cache/delete, active model selection, class names)
- [x] Live camera TFLite detection with dynamic `labels.txt`, proper bounding-box scaling, lifecycle camera pause/resume, and confidence threshold settings
- [x] Settings screen (runtime Backend URL override + Test Connection, Change Password, Clear Cache, Logout)
- [x] VisionForge branding, Android cleartext + ProGuard rules + optional release keystore signing, iOS `Info.plist` cleanup
- [x] `flutter analyze --fatal-infos` clean and unit/widget test suite passing

### 5. CI/CD, Deployment & Documentation
- [x] GitHub Actions CI (`.github/workflows/ci.yml`): backend `pytest` + Flutter `analyze` & `test` on PRs and pushes
- [x] GitHub Actions Android Release APK workflow (`.github/workflows/build-android.yml`) with quality gate and optional release keystore signing
- [x] Production-configurable root `docker-compose.yml` + `.env.example` (opt-in Portainer profile, shared backend image, automatic Alembic migrations)
- [x] Fixed setup, E2E, Docker, Podman, and Windows helper scripts
- [x] Up-to-date `README.md`, `CLAUDE.md`, `docs/SETUP.md`, `docs/DEPLOYMENT.md`, `docs/DOCKER_GUIDE.md`, `docs/E2E_MVP_CHECKLIST.md`, `docs/INSTALL.md`, `docs/IOS_TESTING.md`

---

## Post-v1 Backlog (Deferred / Future Enhancements)

### Infrastructure & Scale
- [ ] S3 / MinIO object storage backend for multi-node deployments
- [ ] Kubernetes manifests / Helm chart & cloud GPU autoscaling (AWS/GCP)
- [ ] Centralized observability stack (Prometheus/Grafana, Loki, Sentry)
- [ ] Automated scheduled DB + storage backups

### ML & Pipeline Enhancements
- [ ] Pre-render interactive 3D viewport for visual class selection
- [ ] Instance segmentation model support alongside bounding-box detection
- [ ] Active learning loop (capture hard real-world frames from mobile to retrain)
- [ ] Transfer learning / fine-tuning from previously trained project models

### Mobile & Multi-Platform
- [ ] Push notifications (Firebase / APNs) for background job completion
- [ ] Internationalization (i18n) and additional localization
- [ ] Project sharing & multi-user workspaces
- [ ] Dedicated desktop (Windows/macOS webcam) and depth-camera (ZED 2i) clients

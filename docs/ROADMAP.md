# VisionForge — Product Roadmap

## Vision Statement

Turn any 3D CAD or mesh design file into a deployable, real-time object-detection model — with zero manual labeling. Upload a 3D file from your phone or API, automatically generate labeled synthetic datasets via headless Blender, train a custom YOLO model, export it for mobile, and run live on-device detection.

## System Architecture Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                FLUTTER MOBILE APP (Android & iOS)               │
│  ┌────────────┐  ┌─────────────┐  ┌──────────────────┐         │
│  │  Camera    │  │  Projects & │  │  Models, Results │         │
│  │  Inference │  │  Class Map  │  │  & Comparison    │         │
│  └────────────┘  └─────────────┘  └──────────────────┘         │
│         ▲                │                     ▲                │
│         │ (SSE / REST)   │ (REST / Multipart)  │ (REST)         │
└─────────┼────────────────┼─────────────────────┼────────────────┘
          │                ▼                     │
┌─────────────────────────────────────────────────────────────────┐
│                   BACKEND STACK (Docker Compose)                │
│  FastAPI REST/SSE API  ──▶  Celery + Redis  ──▶  Workers        │
│    • JWT Auth & RBAC         • rendering queue     • Blender    │
│    • Projects & Storage      • training queue      • YOLO11     │
│    • Jobs, Previews, SSE     • default queue       • TFLite/    │
│    • Models & Webhooks                               CoreML/ONNX│
│  PostgreSQL (SQLAlchemy + Alembic)  ·  Local Storage Volumes    │
└─────────────────────────────────────────────────────────────────┘
```

## Multi-Platform Strategy

- **Primary Client (v1.0 — Shipped):** Cross-platform Flutter app (`flutter_app/`) supporting both **Android** (automated APK via GitHub Releases) and **iOS** (Xcode / TestFlight), running on-device TFLite inference with dynamic class labels.
- **Legacy Reference:** Native Swift prototype (`yolo-ios-app/` submodule) superseded by `flutter_app/`.
- **Post-v1 Expansion:** Desktop webcam inspection app (ONNX Runtime) and stereo depth-camera integration (ZED 2i) for 3D localization and dimensional QA.

---

## Completed Milestones (v1.0)

### Phase 1: Backend Foundation & Auth
- [x] FastAPI REST API with OpenAPI docs, health/readiness probes, and structured logging
- [x] PostgreSQL schema with SQLAlchemy ORM and Alembic migrations
- [x] JWT authentication (strict access/refresh token types, password change, rate limiting)
- [x] Multi-format 3D/CAD file upload (`.step`, `.stp`, `.blend`, `.obj`, `.stl`, `.fbx`) and project CRUD
- [x] Celery + Redis async job queue with cancellation, timestamps, and error persistence
- [x] Real-time SSE progress streaming and training webhooks

### Phase 2: Headless Blender & CAD Pipeline
- [x] Automated Blender EEVEE rendering for arbitrary `.blend` and mesh files (`.obj`, `.stl`, `.fbx`)
- [x] STEP assembly part-name extraction (OpenCASCADE/XDE) and single-part feature recognition
- [x] Dynamic object-to-class mapping with user override (`GET /class-map`, `PATCH /projects/{id}`)
- [x] Camera/lighting randomization, per-part isolation passes, and automatic YOLO labeling
- [x] Annotated dataset preview generation and viewer API

### Phase 3: YOLO Training & Mobile Export
- [x] Ultralytics YOLO training worker with automatic CUDA → MPS → CPU selection
- [x] Automatic train/val split, `data.yaml` generation, and per-epoch progress reporting
- [x] Pinned, offline-reproducible export to TFLite, CoreML (`.mlpackage`), and ONNX
- [x] Dynamic `labels.txt` and JSON class-name serving aligned with trained models

### Phase 4: Flutter Mobile App
- [x] Material 3 4-tab navigation shell (**Projects · Detect · Models · Settings**)
- [x] Full authentication flow with 401 token refresh/retry and runtime Backend URL configuration
- [x] New Project upload wizard with STEP/3D file selection and class-map review/editing
- [x] Live SSE job tracking, job cancellation, annotated preview gallery, and Training Results screen
- [x] Model download, caching, active switching, and on-device Model Comparison screen
- [x] Real-time camera detection with TFLite, dynamic labels, scaled bounding boxes, and lifecycle handling
- [x] Settings (connection test, change password, cache cleanup, logout)

### Phase 5: CI/CD & Production Readiness
- [x] GitHub Actions CI (`ci.yml`: backend pytest + Flutter analyze & test)
- [x] Automated Android APK release workflow (`build-android.yml`) with quality gate and keystore signing support
- [x] Production-ready `docker-compose.yml` + `.env.example` with automatic Alembic migrations and opt-in Portainer profile
- [x] End-to-end automated API validation script (`scripts/e2e/validate_mvp.py`) and updated deployment/setup docs

---

## Post-v1 Roadmap (Phase 6+)

### Milestone 6.1: Cloud & Enterprise Deployment
- [ ] S3 / MinIO object storage backend for stateless multi-node workers
- [ ] Cloud deployment templates (Terraform / Kubernetes / GPU autoscaling)
- [ ] Observability stack (Prometheus/Grafana metrics, Loki logs, Sentry error tracking)
- [ ] Automated database and artifact backup/restore jobs

### Milestone 6.2: Advanced ML & Dataset Quality
- [ ] Interactive 3D pre-render viewer for visual part/class selection
- [ ] Instance segmentation training & mobile mask overlay support
- [ ] Active learning: flag false positives/misses on-device to augment retraining datasets
- [ ] Transfer learning / incremental fine-tuning from existing project checkpoints

### Milestone 6.3: Collaboration & UX
- [ ] Push notifications (Firebase / APNs) on render/train completion
- [ ] Multi-user workspaces, project sharing, and role-based permissions
- [ ] Internationalization (i18n) and accessibility enhancements

### Milestone 6.4: Additional Platforms
- [ ] Desktop inspection client (Windows/macOS webcam via ONNX Runtime)
- [ ] Stereo depth-camera integration (ZED 2i) for 3D bounding boxes and measurements

---

**Version:** 1.0.0
**Status:** v1.0 Finalized — Post-v1 enhancements tracked above.

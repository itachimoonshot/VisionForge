# E2E Verification Checklist

Cross-platform end-to-end validation (Android & iOS): **upload → class map → render + previews → train → TFLite export → Flutter live camera inference**.

Use `scripts/e2e/validate_mvp.py` for automated backend pipeline verification and the checklist below for manual mobile verification.

## Prerequisites

| Item | Local Dev / Docker | Notes |
|------|--------------------|-------|
| Container runtime | Docker Compose or Podman Compose | `docker compose up -d --build` (runs Alembic migrations on boot) |
| Native macOS STEP option | `scripts/setup/setup_backend.sh` + `scripts/e2e/run_native_step_backend.sh` | Needed for `cadquery` STEP feature extraction on Apple Silicon (uses `--pool=solo` for MPS) |
| API reachable | `http://localhost:8002/health` & `/api/v1/monitoring/ready` | Backend on port `8002` |
| Celery worker queues | `rendering,training,default,celery` | Configured in root `docker-compose.yml` |
| Sample upload files | `STEP Files/Test 1.STEP` or generated `generic_parts.blend` | Supports `.step`, `.stp`, `.blend`, `.obj`, `.stl`, `.fbx` |
| Mobile client | Android APK ([INSTALL.md](INSTALL.md)) or iOS build ([IOS_TESTING.md](IOS_TESTING.md)) | Physical device recommended for camera inference |

### Platform Notes

- **x86_64 Docker**: Full stack including `cadquery` STEP assembly/feature extraction and Blender 4.4.0 runs inside containers.
- **ARM64 Docker (Apple Silicon)**: `cadquery` has no ARM64 Linux wheels; use `scripts/e2e/run_native_step_backend.sh` for STEP parsing, or upload `.blend`/`.obj`/`.stl`/`.fbx` directly to the containerized worker.

## Phase 1 — Backend Stack & API (Automated)

```bash
# Start stack
docker compose up -d --build

# Smoke test: health, auth, project, test job (~30s)
python scripts/e2e/validate_mvp.py --smoke

# Full API pipeline: upload → render → train → TFLite + labels download
python scripts/e2e/validate_mvp.py --full \
  --upload-file "STEP Files/Test 1.STEP" \
  --num-renders 2 --epochs 1
```

**Pass criteria**

- [ ] `GET /health` and `GET /api/v1/monitoring/ready` return `200`
- [ ] Register + login (`/api/v1/auth/login/json`) + refresh (`/api/v1/auth/refresh`) succeed
- [ ] Project upload (`POST /api/v1/projects/upload`) returns `201` with `file_path`
- [ ] Test job reaches `SUCCESS`
- [ ] Render job reaches `SUCCESS` with `images_generated > 0` and annotated previews at `/api/v1/jobs/{id}/previews`
- [ ] Train job reaches `SUCCESS` with `best_model_path`, metrics, `started_at`, and `completed_at`
- [ ] TFLite export returns `success: true`
- [ ] Download produces `model.tflite` + `labels.txt` (`/api/v1/models/{id}/labels`)

## Phase 2 — Flutter App (Android & iOS)

### Backend URL

Default compile-time URL is `http://localhost:8002` (override at build time via `--dart-define=API_BASE_URL=http://<server>:8002` or at runtime on the **Login** screen / **Settings** tab, saved in `SharedPreferences`).

- **iOS Simulator**: `http://127.0.0.1:8002`
- **Android Emulator**: `http://10.0.2.2:8002`
- **Physical Android / iPhone**: Server LAN IP (e.g. `http://192.168.x.x:8002`), VPN IP (NetBird/Tailscale), or HTTPS domain

### Walkthrough (4-Tab Navigation: Projects · Detect · Models · Settings)

```bash
cd flutter_app
flutter pub get
flutter run --release   # or install app-release.apk on Android
```

| Step | Tab / Screen | Pass Criteria |
|------|--------------|---------------|
| 1 | **Login / Register** | Set Backend URL, sign in; user email loaded via `/auth/me`; no plaintext password persisted |
| 2 | **Projects → New Project** | Upload `.step`, `.blend`, or mesh; review/edit class map; start render job |
| 3 | **Project Detail** | Live SSE progress updates; cancel active job works; completed render shows tappable annotated preview grid |
| 4 | **Project Detail → Train** | Launch training job; SSE progress updates per epoch; tap completed job to view real **Training Results** metrics |
| 5 | **Models** | Trained model listed with class names; download `.tflite` + `labels.txt`; tap **Set Active**; **Compare Models** runs real inference on a picked image |
| 6 | **Detect** | Active model loads with dynamic `labels.txt`; live camera preview draws properly scaled bounding boxes + class labels; pauses when switching tabs |
| 7 | **Settings** | Test Connection works; **Change Password** calls `/auth/change-password`; **Clear Cache** removes cached files; **Logout** returns cleanly to Login screen |

## Phase 3 — CI Verification

- [ ] `.github/workflows/ci.yml`: `Backend Tests (pytest)` passes with 0 failures
- [ ] `.github/workflows/ci.yml`: `Flutter Analyze & Test` passes with 0 issues (`flutter analyze --fatal-infos`) and all `flutter test` cases passing
- [ ] `.github/workflows/build-android.yml`: builds `app-release.apk` cleanly

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| Jobs stuck `PENDING` | Celery queue mismatch | Ensure worker runs with `-Q rendering,training,default,celery` |
| Render `FAILED` ("cadquery") | STEP inside ARM64 container | Use x86_64 Docker or `./scripts/e2e/run_native_step_backend.sh` |
| Render `FAILED` ("Blender not found") | Missing in native PATH | Install Blender or set `BLENDER_PATH` |
| Train `FAILED` ("No successful rendering") | Render not finished | Wait for render `SUCCESS` |
| Flutter can't reach API | Wrong URL or firewall | Check Backend URL in Login/Settings; verify LAN/VPN port `8002` is reachable |
| TFLite export fails | Missing export deps in native venv | Re-run `scripts/setup/setup_backend.sh` |

# Docker Deployment Guide

## Quick Start

### 1. Install Docker

- **Windows / macOS:** [Docker Desktop](https://www.docker.com/products/docker-desktop) (or [Podman](PODMAN_GUIDE.md))
- **Linux:** Docker Engine + Docker Compose plugin (`docker compose version`)

### 2. Configure Environment (Optional for Dev, Required for Production)

```bash
cp .env.example .env
```

Edit `.env` to set `SECRET_KEY`, `POSTGRES_PASSWORD`, `DEBUG=False`, and `CORS_ORIGINS` before deploying to production. Do **not** commit `.env` (it is gitignored).

### 3. Start the Stack

From the repository root:

```bash
docker compose up -d --build
```

On Windows, you can also double-click or run `scripts\docker\DOCKER_START.bat` (it automatically switches to the repository root).

This starts:
- **PostgreSQL 15** (`postgres`, host port `5433` → container `5432`)
- **Redis 7** (`redis`, port `6379`)
- **FastAPI Backend** (`backend`, port `8002`, automatically runs `alembic upgrade head` on startup)
- **Celery Worker** (`celery_worker`, queues `rendering,training,default,celery`)
- **Celery Beat** (`celery_beat`)

To also start the optional **Portainer** container management UI (`http://localhost:9000`):

```bash
docker compose --profile tools up -d
```

### 4. Stop or Clean Up

```bash
# Stop containers (preserves volumes and data)
docker compose --profile tools down

# Stop and delete all containers + volumes (destructive!)
docker compose --profile tools down -v
```

Windows helper scripts in `scripts/docker/`:
- `scripts\docker\DOCKER_START.bat` — start services
- `scripts\docker\DOCKER_STOP.bat` — stop services
- `scripts\docker\DOCKER_RESTART.bat` — restart services
- `scripts\docker\DOCKER_LOGS.bat` — follow logs
- `scripts\docker\DOCKER_CLEANUP.bat` — remove containers, volumes, and images

## Services & Ports

| Service | Default Host Port | URL / Endpoint | Notes |
|---------|-------------------|----------------|-------|
| Backend API | `8002` (`BACKEND_PORT`) | `http://localhost:8002` | FastAPI app (`/health`, `/api/v1/monitoring/ready`) |
| API Docs | `8002` | `http://localhost:8002/docs` | Swagger UI |
| PostgreSQL | `5433` (`POSTGRES_PORT`) | `localhost:5433` | Database (`yolo_assembly`) |
| Redis | `6379` (`REDIS_PORT`) | `localhost:6379` | Celery broker & result backend |
| Portainer | `9000` / `9443` | `http://localhost:9000` | Opt-in via `--profile tools` |

## Persistent Storage & Volumes

- **`postgres_data`**: PostgreSQL database files
- **`redis_data`**: Redis persistence
- **`./backend/storage`**: Uploaded 3D/CAD files, rendered datasets, and trained/exported models
- **`./backend/logs`**: Application logs
- **`./blender`**: Mounted read-only at `/app/blender_scripts` for headless Blender rendering

## Development Workflow

### Applying Backend Code or Dependency Changes

The backend Python code is baked into the `visionforge-backend:local` image (shared by `backend`, `celery_worker`, and `celery_beat`). After editing `backend/` code or `backend/requirements.txt`, rebuild and recreate containers:

```bash
docker compose up -d --build
```

Changes to scripts under `blender/` take effect immediately because `./blender` is bind-mounted into the containers.

### Database Migrations

`backend` runs `alembic upgrade head` automatically on every container start. To create a new migration during development:

```bash
docker compose exec backend alembic revision --autogenerate -m "description"
docker compose exec backend alembic upgrade head
```

## Health Checks & Logs

```bash
docker compose ps
docker compose logs -f backend celery_worker
curl -f http://localhost:8002/health
curl -f http://localhost:8002/api/v1/monitoring/ready
```

## Backup & Restore

```bash
# Backup database
docker compose exec postgres pg_dump -U "${POSTGRES_USER:-yolo_user}" "${POSTGRES_DB:-yolo_assembly}" > backup.sql

# Restore database
docker compose exec -T postgres psql -U "${POSTGRES_USER:-yolo_user}" "${POSTGRES_DB:-yolo_assembly}" < backup.sql
```

## Troubleshooting

- **Jobs stay `PENDING`**: Verify `celery_worker` is running with `-Q rendering,training,default,celery` (`docker compose logs celery_worker`).
- **Port `8002` or `5433` already in use**: Override `BACKEND_PORT` or `POSTGRES_PORT` in `.env` and run `docker compose up -d`.
- **STEP feature recognition on ARM64 (Apple Silicon)**: `cadquery-ocp` has no ARM64 Linux wheels; run the backend natively with `scripts/e2e/run_native_step_backend.sh` while keeping Postgres/Redis in containers (see [SETUP.md](SETUP.md)).
- **Production hardening**: See [DEPLOYMENT.md](DEPLOYMENT.md).

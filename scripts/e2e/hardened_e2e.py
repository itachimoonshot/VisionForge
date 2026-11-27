#!/usr/bin/env python3
"""
VisionForge Hardened Complete-Flow E2E Test Suite.

Exercises the REAL, UNMOCKED VisionForge stack across 5 comprehensive flows:
  Flow 1 — Auth & Security Hardening (health, ready, auth-gated monitoring,
           register/duplicate, login, /auth/me, refresh, JWT type-confusion
           attacks, change-password lifecycle).
  Flow 2 — Validation & Injection Hardening (disallowed upload extension,
           empty upload, malformed class_map payloads, export path/glob
           injection).
  Flow 3 — Complete .blend Dynamic-Class Pipeline (Blender scene generation,
           upload, auto class discovery + custom class_map override, REAL
           Blender render + LIVE SSE stream, previews + dataset info + ZIP
           label validation, REAL YOLO11 training + LIVE SSE epoch updates,
           REAL TFLite export + download + labels/class-names, REAL TFLite
           forward-pass inference sanity check).
  Flow 4 — Complete STEP CAD Pipeline + .obj Mesh Render (STEP Files/Test 1.STEP
           via cadquery + Blender, features/assembly check, generated .obj cube
           via Blender, previews + dataset ZIP + YOLO label verification).
  Flow 5 — Live Job Cancellation, Real Webhook Delivery & Project Cleanup
           (local HTTP webhook receiver + CRUD + real job completion delivery,
           mid-flight render cancellation + persistence check, DELETE projects
           with DB and disk artifact cleanup verification).

Usage:
  # Self-hosted isolated run (temp Postgres DB, temp storage, isolated Redis
  # DBs 14/15, Celery --pool=solo, Uvicorn on free test port 8012):
  python scripts/e2e/hardened_e2e.py --self-host

  # Target a specific backend worktree (e.g., pipeline-fixer fixes):
  python scripts/e2e/hardened_e2e.py --self-host --backend-dir /path/to/worktree/backend

  # Target an already-running VisionForge server:
  python scripts/e2e/hardened_e2e.py --base-url http://localhost:8002
"""
from __future__ import annotations

import argparse
import getpass
import io
import json
import os
import platform
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import zipfile
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

import httpx
import numpy as np
from PIL import Image

REPO_ROOT = Path(__file__).resolve().parents[2]
MAKE_SCENE_SCRIPT = Path(__file__).resolve().parent / "make_test_scene.py"
DEFAULT_STEP_FILE = REPO_ROOT / "STEP Files" / "Test 1.STEP"
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"


# ──────────────────────────────────────────────────────────────────────────────
# Helpers: environment discovery, ports, local webhook server, self-host stack
# ──────────────────────────────────────────────────────────────────────────────


def _find_main_repo_root(start: Path) -> Optional[Path]:
    """Resolve the primary git repository root even when invoked inside a worktree."""
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", "--git-common-dir"],
            cwd=str(start),
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        common = Path(out)
        if not common.is_absolute():
            common = (start / common).resolve()
        if common.name == ".git":
            return common.parent
    except Exception:
        pass
    return None


def resolve_backend_python(backend_dir: Path, explicit: Optional[str] = None) -> Path:
    """Locate the backend virtualenv Python interpreter (preserving venv symlinks)."""
    if explicit:
        p = Path(os.path.abspath(os.path.expanduser(explicit)))
        if p.exists():
            return p
        raise FileNotFoundError(f"Specified --python not found: {p}")

    candidates: List[Path] = [
        backend_dir / ".venv-test" / "bin" / "python",
        backend_dir / ".venv" / "bin" / "python",
        REPO_ROOT / "backend" / ".venv-test" / "bin" / "python",
        REPO_ROOT / "backend" / ".venv" / "bin" / "python",
    ]
    main_root = _find_main_repo_root(backend_dir) or _find_main_repo_root(REPO_ROOT)
    if main_root:
        candidates.extend([
            main_root / "backend" / ".venv-test" / "bin" / "python",
            main_root / "backend" / ".venv" / "bin" / "python",
        ])

    for cand in candidates:
        if cand.exists() and os.access(cand, os.X_OK):
            return Path(os.path.abspath(str(cand)))
    return Path(os.path.abspath(sys.executable))


def resolve_blender_bin() -> str:
    env_path = os.environ.get("BLENDER_PATH")
    if env_path and Path(env_path).exists():
        return env_path
    found = shutil.which("blender")
    if found:
        return found
    mac_candidates = [
        Path("/opt/homebrew/bin/blender"),
        Path("/Applications/Blender.app/Contents/MacOS/Blender"),
    ]
    for cand in mac_candidates:
        if cand.exists():
            return str(cand)
    raise FileNotFoundError("Blender executable not found (checked BLENDER_PATH, PATH, /opt/homebrew/bin/blender)")


def is_port_free(port: int, host: str = "127.0.0.1") -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind((host, port))
            return True
        except OSError:
            return False


def choose_free_port(preferred: int = 8012, host: str = "127.0.0.1") -> int:
    if is_port_free(preferred, host):
        return preferred
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind((host, 0))
        return int(s.getsockname()[1])


def _terminate_proc_group(proc: Optional[subprocess.Popen], name: str, timeout: float = 6.0) -> None:
    if proc is None or proc.poll() is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except Exception:
        try:
            proc.terminate()
        except Exception:
            pass

    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            return
        time.sleep(0.2)

    try:
        pgid = os.getpgid(proc.pid)
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass
    try:
        proc.wait(timeout=3.0)
    except Exception:
        print(f"  [WARN] Could not reap {name} (pid={proc.pid})", file=sys.stderr)


class LocalWebhookReceiver:
    """Lightweight threaded HTTP server capturing incoming webhook POSTs."""

    def __init__(self, host: str = "127.0.0.1", port: int = 0):
        self.events: List[Dict[str, Any]] = []
        self._lock = threading.Lock()
        self._event_signal = threading.Event()
        outer = self

        class _Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b""
                try:
                    body = json.loads(raw.decode("utf-8")) if raw else {}
                except Exception:
                    body = {"_raw": raw.decode("utf-8", errors="replace")}
                record = {
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                    "received_at": time.time(),
                }
                with outer._lock:
                    outer.events.append(record)
                    outer._event_signal.set()
                resp = json.dumps({"ok": True}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

            def log_message(self, format, *args):
                return  # silence stderr request logs

        self._server = ThreadingHTTPServer((host, port), _Handler)
        self.host, self.port = self._server.server_address
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def url(self) -> str:
        return f"http://{self.host}:{self.port}/webhook"

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=3.0)

    def clear(self) -> None:
        with self._lock:
            self.events.clear()
            self._event_signal.clear()

    def wait_for(
        self, predicate: Callable[[Dict[str, Any]], bool], timeout: float = 15.0
    ) -> Optional[Dict[str, Any]]:
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self._lock:
                for ev in self.events:
                    if predicate(ev):
                        return ev
                self._event_signal.clear()
            remaining = deadline - time.time()
            if remaining <= 0:
                break
            self._event_signal.wait(timeout=min(0.5, remaining))
        with self._lock:
            for ev in self.events:
                if predicate(ev):
                    return ev
        return None


class SelfHostedStack:
    """Isolated temporary Postgres DB + Redis DBs + storage + Celery + Uvicorn."""

    def __init__(
        self,
        backend_dir: Path,
        blender_scripts_dir: Path,
        python_bin: Path,
        port: int = 8012,
        pg_host: str = "localhost",
        pg_port: int = 5432,
        pg_app_user: str = "yolo_user",
        pg_app_pass: str = "yolo_dev_pass",
        pg_admin_user: Optional[str] = None,
        redis_host: str = "localhost",
        redis_port: int = 6379,
        redis_broker_db: int = 14,
        redis_result_db: int = 15,
    ):
        self.backend_dir = backend_dir.resolve()
        self.blender_scripts_dir = blender_scripts_dir.resolve()
        # Preserve venv symlink path so Python activates pyvenv.cfg properly
        self.python_bin = Path(os.path.abspath(str(python_bin)))
        self.port = choose_free_port(port)
        self.pg_host = pg_host
        self.pg_port = pg_port
        self.pg_app_user = pg_app_user
        self.pg_app_pass = pg_app_pass
        self.pg_admin_user = pg_admin_user or os.environ.get("PGADMIN_USER") or getpass.getuser()
        self.redis_host = redis_host
        self.redis_port = redis_port
        self.redis_broker_db = redis_broker_db
        self.redis_result_db = redis_result_db

        self.run_id = uuid.uuid4().hex[:8]
        self.temp_db_name = f"vf_e2e_{self.run_id}"
        self.temp_root = Path(tempfile.mkdtemp(prefix=f"vf_e2e_{self.run_id}_")).resolve()
        self.upload_dir = self.temp_root / "uploads"
        self.dataset_dir = self.temp_root / "datasets"
        self.model_dir = self.temp_root / "models"
        self.workdir = self.temp_root / "workdir"
        self.logs_dir = self.temp_root / "logs"

        self.uvicorn_proc: Optional[subprocess.Popen] = None
        self.celery_proc: Optional[subprocess.Popen] = None
        self._db_created = False
        self._log_handles: List[Any] = []

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    @property
    def database_url(self) -> str:
        return (
            f"postgresql://{self.pg_app_user}:{self.pg_app_pass}"
            f"@{self.pg_host}:{self.pg_port}/{self.temp_db_name}"
        )

    def _connect_pg_admin(self):
        import psycopg2

        # Try OS superuser first (Homebrew Postgres local trust), fallback to app user
        last_err = None
        for user, password in (
            (self.pg_admin_user, os.environ.get("PGPASSWORD")),
            (self.pg_app_user, self.pg_app_pass),
        ):
            try:
                kwargs: Dict[str, Any] = {
                    "host": self.pg_host,
                    "port": self.pg_port,
                    "dbname": "postgres",
                    "user": user,
                }
                if password:
                    kwargs["password"] = password
                conn = psycopg2.connect(**kwargs)
                conn.autocommit = True
                return conn
            except Exception as exc:
                last_err = exc
        raise RuntimeError(f"Could not connect to Postgres admin DB: {last_err}")

    def _flush_test_redis_dbs(self) -> None:
        import redis

        for db_idx in (self.redis_broker_db, self.redis_result_db):
            try:
                r = redis.Redis(host=self.redis_host, port=self.redis_port, db=db_idx)
                r.flushdb()
                r.close()
            except Exception as exc:
                print(f"  [WARN] Redis DB {db_idx} flush failed: {exc}", file=sys.stderr)

    def _seed_cached_weights(self) -> None:
        """Copy cached YOLO weights into isolated workdir so git worktrees stay clean."""
        search_dirs = [self.backend_dir, REPO_ROOT / "backend"]
        main_root = _find_main_repo_root(self.backend_dir) or _find_main_repo_root(REPO_ROOT)
        if main_root:
            search_dirs.append(main_root / "backend")

        copied = set()
        for d in search_dirs:
            if not d.is_dir():
                continue
            for pt_file in d.glob("yolo*.pt"):
                if pt_file.name not in copied:
                    shutil.copy2(pt_file, self.workdir / pt_file.name)
                    copied.add(pt_file.name)

    def _build_env(self) -> Dict[str, str]:
        env = os.environ.copy()
        env.pop("TESTING", None)
        blender_bin = resolve_blender_bin()
        existing_py = env.get("PYTHONPATH", "")
        py_path = f"{self.backend_dir}:{existing_py}" if existing_py else str(self.backend_dir)

        env.update({
            "PYTHONPATH": py_path,
            "DATABASE_URL": self.database_url,
            "REDIS_URL": f"redis://{self.redis_host}:{self.redis_port}/{self.redis_broker_db}",
            "CELERY_BROKER_URL": f"redis://{self.redis_host}:{self.redis_port}/{self.redis_broker_db}",
            "CELERY_RESULT_BACKEND": f"redis://{self.redis_host}:{self.redis_port}/{self.redis_result_db}",
            "SECRET_KEY": secrets.token_urlsafe(32),
            "DEBUG": "false",
            "UPLOAD_DIR": str(self.upload_dir),
            "DATASET_DIR": str(self.dataset_dir),
            "MODEL_DIR": str(self.model_dir),
            "BLENDER_SCRIPTS_DIR": str(self.blender_scripts_dir),
            "BLENDER_PATH": blender_bin,
            "CORS_ORIGINS": '["*"]',
            "RATE_LIMIT_PER_MINUTE": "2000",
            "RATE_LIMIT_BURST": "400",
            "AUTH_RATE_LIMIT_LOGIN": "100",
            "AUTH_RATE_LIMIT_REGISTER": "100",
            "PYTHONUNBUFFERED": "1",
        })
        return env

    def start(self) -> None:
        for d in (self.upload_dir, self.dataset_dir, self.model_dir, self.workdir, self.logs_dir):
            d.mkdir(parents=True, exist_ok=True)

        self._seed_cached_weights()

        print(f"[self-host] Creating isolated Postgres DB: {self.temp_db_name}")
        conn = self._connect_pg_admin()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    f'CREATE DATABASE "{self.temp_db_name}" OWNER "{self.pg_app_user}"'
                )
            self._db_created = True
        finally:
            conn.close()

        self._flush_test_redis_dbs()
        env = self._build_env()

        print(f"[self-host] Running Alembic migrations against {self.temp_db_name}...")
        alembic_bin = self.python_bin.parent / "alembic"
        if alembic_bin.exists():
            mig_cmd = [str(alembic_bin), "upgrade", "head"]
        else:
            mig_cmd = [
                str(self.python_bin),
                "-c",
                "import sys; from alembic.config import main; main(sys.argv[1:])",
                "upgrade",
                "head",
            ]
        mig = subprocess.run(
            mig_cmd,
            cwd=str(self.backend_dir),
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if mig.returncode != 0:
            raise RuntimeError(
                f"Alembic upgrade head failed (rc={mig.returncode}):\n"
                f"STDOUT:\n{mig.stdout}\nSTDERR:\n{mig.stderr}"
            )

        # Start Celery worker (--pool=solo on macOS to avoid PyTorch MPS fork SIGABRT)
        celery_cmd = [
            str(self.python_bin),
            "-m",
            "celery",
            "-A",
            "app.celery_app.celery_app",
            "worker",
            "--loglevel=info",
            "--pool=solo",
            "-Q",
            "rendering,training,default,celery",
            "-n",
            f"vf_e2e_{self.run_id}@%h",
        ]
        celery_log = (self.logs_dir / "celery.log").open("w", encoding="utf-8")
        self._log_handles.append(celery_log)
        print(f"[self-host] Starting isolated Celery worker (--pool=solo, redis db {self.redis_broker_db}/{self.redis_result_db})...")
        self.celery_proc = subprocess.Popen(
            celery_cmd,
            cwd=str(self.workdir),
            env=env,
            stdout=celery_log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

        # Start Uvicorn
        uvicorn_cmd = [
            str(self.python_bin),
            "-m",
            "uvicorn",
            "app.main:app",
            "--host",
            "127.0.0.1",
            "--port",
            str(self.port),
            "--log-level",
            "info",
        ]
        uvicorn_log = (self.logs_dir / "uvicorn.log").open("w", encoding="utf-8")
        self._log_handles.append(uvicorn_log)
        print(f"[self-host] Starting Uvicorn on {self.base_url} (backend={self.backend_dir})...")
        self.uvicorn_proc = subprocess.Popen(
            uvicorn_cmd,
            cwd=str(self.workdir),
            env=env,
            stdout=uvicorn_log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

        self._wait_ready(timeout=45.0)

    def _wait_ready(self, timeout: float = 45.0) -> None:
        deadline = time.time() + timeout
        api_ready = False
        celery_ready = False
        celery_log_path = self.logs_dir / "celery.log"

        while time.time() < deadline:
            if self.uvicorn_proc and self.uvicorn_proc.poll() is not None:
                raise RuntimeError(
                    f"Uvicorn exited early (rc={self.uvicorn_proc.returncode}). Log:\n"
                    f"{self.read_log('uvicorn.log')}"
                )
            if self.celery_proc and self.celery_proc.poll() is not None:
                raise RuntimeError(
                    f"Celery exited early (rc={self.celery_proc.returncode}). Log:\n"
                    f"{self.read_log('celery.log')}"
                )

            if not api_ready:
                try:
                    r = httpx.get(f"{self.base_url}/api/v1/monitoring/ready", timeout=2.0)
                    if r.status_code == 200:
                        api_ready = True
                except Exception:
                    pass

            if not celery_ready and celery_log_path.exists():
                text = celery_log_path.read_text(encoding="utf-8", errors="replace")
                if "ready." in text:
                    celery_ready = True

            if api_ready and celery_ready:
                print(f"[self-host] Stack ready: API={self.base_url}, Celery=ready, DB={self.temp_db_name}")
                return
            time.sleep(0.4)

        raise RuntimeError(
            f"Self-hosted stack did not become ready within {timeout}s "
            f"(api_ready={api_ready}, celery_ready={celery_ready}).\n"
            f"--- Uvicorn log ---\n{self.read_log('uvicorn.log')}\n"
            f"--- Celery log ---\n{self.read_log('celery.log')}"
        )

    def read_log(self, filename: str, tail_chars: int = 4000) -> str:
        p = self.logs_dir / filename
        if not p.exists():
            return "<no log>"
        content = p.read_text(encoding="utf-8", errors="replace")
        return content[-tail_chars:]

    def stop(self) -> None:
        print("[self-host] Tearing down isolated stack...")
        _terminate_proc_group(self.uvicorn_proc, "uvicorn")
        _terminate_proc_group(self.celery_proc, "celery")
        self.uvicorn_proc = None
        self.celery_proc = None

        for fh in self._log_handles:
            try:
                fh.close()
            except Exception:
                pass
        self._log_handles.clear()

        self._flush_test_redis_dbs()

        if self._db_created:
            try:
                conn = self._connect_pg_admin()
                try:
                    with conn.cursor() as cur:
                        cur.execute(
                            f'DROP DATABASE IF EXISTS "{self.temp_db_name}" WITH (FORCE)'
                        )
                    print(f"[self-host] Dropped temp Postgres DB: {self.temp_db_name}")
                    self._db_created = False
                finally:
                    conn.close()
            except Exception as exc:
                print(f"  [WARN] Failed to drop temp DB {self.temp_db_name}: {exc}", file=sys.stderr)

        shutil.rmtree(self.temp_root, ignore_errors=True)
        print(f"[self-host] Removed temp storage dir: {self.temp_root}")


# ──────────────────────────────────────────────────────────────────────────────
# Result tracking & Test Runner
# ──────────────────────────────────────────────────────────────────────────────


@dataclass
class CheckResult:
    flow: str
    name: str
    passed: bool
    duration_s: float
    detail: str = ""
    data: Dict[str, Any] = field(default_factory=dict)


class HardenedE2ESuite:
    def __init__(
        self,
        base_url: str,
        step_file: Path,
        stack: Optional[SelfHostedStack] = None,
        render_timeout: int = 300,
        train_timeout: int = 600,
    ):
        self.base_url = base_url.rstrip("/")
        self.api = f"{self.base_url}/api/v1"
        self.step_file = step_file
        self.stack = stack
        self.render_timeout = render_timeout
        self.train_timeout = train_timeout

        self.run_tag = uuid.uuid4().hex[:8]
        self.email = f"hardened-{self.run_tag}@example.com"
        self.password = "HardenedPass!123"
        self.new_password = "HardenedPass!456"
        self.access_token: Optional[str] = None
        self.refresh_token: Optional[str] = None
        self.user_id: Optional[str] = None

        self.scratch_dir = Path(tempfile.mkdtemp(prefix=f"vf_e2e_scratch_{self.run_tag}_"))
        self.results: List[CheckResult] = []
        self.flow_timings: Dict[str, float] = {}
        self.tflite_proof: Dict[str, Any] = {}

        # Track created projects so Flow 5 cleans up and verifies disk deletion
        self.created_projects: Dict[str, Dict[str, Any]] = {}
        self.blend_project_id: Optional[str] = None
        self.obj_project_id: Optional[str] = None
        self.step_project_id: Optional[str] = None
        self.blend_model_id: Optional[str] = None

    def cleanup_scratch(self) -> None:
        shutil.rmtree(self.scratch_dir, ignore_errors=True)

    def _headers(self, token: Optional[str] = None, auth: bool = True) -> Dict[str, str]:
        headers = {"Accept": "application/json"}
        if auth:
            tok = token if token is not None else self.access_token
            if tok:
                headers["Authorization"] = f"Bearer {tok}"
        return headers

    def _req(
        self,
        method: str,
        path: str,
        *,
        auth: bool = True,
        token: Optional[str] = None,
        json_body: Any = None,
        data: Any = None,
        files: Any = None,
        params: Optional[Dict[str, Any]] = None,
        timeout: float = 60.0,
    ) -> httpx.Response:
        url = path if path.startswith("http") else f"{self.api}{path}"
        with httpx.Client(timeout=timeout) as client:
            return client.request(
                method,
                url,
                headers=self._headers(token=token, auth=auth),
                json=json_body,
                data=data,
                files=files,
                params=params,
            )

    def _record(
        self,
        flow: str,
        name: str,
        passed: bool,
        start_ts: float,
        detail: str = "",
        **data: Any,
    ) -> bool:
        dur = round(time.time() - start_ts, 2)
        self.results.append(
            CheckResult(
                flow=flow,
                name=name,
                passed=passed,
                duration_s=dur,
                detail=detail,
                data=dict(data),
            )
        )
        tag = "PASS" if passed else "FAIL"
        suffix = f" — {detail}" if detail else ""
        print(f"  [{tag}] ({dur:5.2f}s) {flow}/{name}{suffix}", flush=True)
        return passed

    def _consume_sse_job(
        self, job_id: str, timeout: float
    ) -> Tuple[List[Dict[str, Any]], Optional[Dict[str, Any]], Optional[str]]:
        """Consume live GET /api/v1/jobs/{id}/stream until terminal state."""
        events: List[Dict[str, Any]] = []
        url = f"{self.api}/jobs/{job_id}/stream"
        headers = self._headers()
        headers["Accept"] = "text/event-stream"

        deadline = time.time() + timeout
        current_event = "message"
        data_lines: List[str] = []

        try:
            with httpx.Client(timeout=httpx.Timeout(timeout, read=30.0)) as client:
                with client.stream("GET", url, headers=headers) as resp:
                    if resp.status_code != 200:
                        return events, None, f"SSE HTTP {resp.status_code}: {resp.read().decode(errors='replace')[:200]}"
                    for raw_line in resp.iter_lines():
                        if time.time() > deadline:
                            return events, None, f"SSE timed out after {timeout}s"
                        line = raw_line.strip()
                        if not line:
                            if data_lines:
                                payload_str = "\n".join(data_lines)
                                data_lines = []
                                try:
                                    payload = json.loads(payload_str)
                                except json.JSONDecodeError:
                                    payload = {"raw": payload_str}
                                ev = {"event": current_event, "data": payload}
                                events.append(ev)
                                status_val = payload.get("status")
                                progress_val = payload.get("progress")
                                print(
                                    f"      SSE [{current_event}] job={job_id[:8]} "
                                    f"status={status_val} progress={progress_val}%",
                                    flush=True,
                                )
                                if current_event == "error":
                                    return events, payload, f"SSE error event: {payload}"
                                if status_val in ("SUCCESS", "FAILED", "CANCELLED"):
                                    return events, payload, None
                                current_event = "message"
                            continue
                        if line.startswith(":"):
                            continue
                        if line.startswith("event:"):
                            current_event = line.split(":", 1)[1].strip()
                        elif line.startswith("data:"):
                            data_lines.append(line.split(":", 1)[1].strip())
        except Exception as exc:
            return events, None, f"SSE exception: {exc}"

        last = events[-1]["data"] if events else None
        return events, last, None if (last and last.get("status") in ("SUCCESS", "FAILED", "CANCELLED")) else "SSE closed before terminal state"

    def _validate_yolo_zip(
        self, zip_bytes: bytes, expected_min_pairs: int, num_classes: Optional[int] = None
    ) -> Tuple[bool, str, Dict[str, Any]]:
        try:
            zf = zipfile.ZipFile(io.BytesIO(zip_bytes))
        except Exception as exc:
            return False, f"Invalid ZIP archive: {exc}", {}

        names = zf.namelist()
        imgs = sorted(n for n in names if n.startswith("images/") and n.endswith(".png"))
        lbls = sorted(n for n in names if n.startswith("labels/") and n.endswith(".txt"))

        if len(imgs) < expected_min_pairs or len(lbls) < expected_min_pairs:
            return (
                False,
                f"Expected >= {expected_min_pairs} image/label pairs, got {len(imgs)} imgs / {len(lbls)} lbls",
                {"images": len(imgs), "labels": len(lbls)},
            )

        img_stems = {Path(n).stem for n in imgs}
        lbl_stems = {Path(n).stem for n in lbls}
        if img_stems != lbl_stems:
            return (
                False,
                f"Image/label stem mismatch: imgs={sorted(img_stems)} lbls={sorted(lbl_stems)}",
                {},
            )

        # Verify first PNG decodes cleanly
        first_png = zf.read(imgs[0])
        if not first_png.startswith(PNG_MAGIC):
            return False, f"{imgs[0]} missing PNG magic header", {}
        im = Image.open(io.BytesIO(first_png))
        im.verify()

        total_boxes = 0
        seen_classes: set[int] = set()
        for lbl_name in lbls:
            text = zf.read(lbl_name).decode("utf-8", errors="strict")
            for lineno, line in enumerate(text.splitlines(), start=1):
                line = line.strip()
                if not line:
                    continue
                parts = line.split()
                if len(parts) < 5:
                    return False, f"{lbl_name}:{lineno} invalid YOLO row (<5 cols): {line}", {}
                try:
                    cid = int(parts[0])
                    coords = [float(x) for x in parts[1:]]
                except ValueError as exc:
                    return False, f"{lbl_name}:{lineno} non-numeric values: {exc}", {}
                if cid < 0 or (num_classes is not None and cid >= num_classes):
                    return (
                        False,
                        f"{lbl_name}:{lineno} class_id={cid} out of range [0, {num_classes})",
                        {},
                    )
                if any(c < -1e-3 or c > 1.0 + 1e-3 for c in coords):
                    return False, f"{lbl_name}:{lineno} normalized coord out of [0,1]: {coords[:4]}", {}
                seen_classes.add(cid)
                total_boxes += 1

        if total_boxes == 0:
            return False, "All YOLO label files were empty (0 annotations)", {}

        info = {
            "images": len(imgs),
            "labels": len(lbls),
            "total_boxes": total_boxes,
            "seen_classes": sorted(seen_classes),
        }
        return True, f"{len(imgs)} pairs, {total_boxes} annotations, classes={sorted(seen_classes)}", info

    # ──────────────────────────────────────────────────────────────────────────
    # Flow 1 — Auth & Security Hardening
    # ──────────────────────────────────────────────────────────────────────────

    def run_flow_1(self) -> bool:
        flow = "Flow1_AuthSecurity"
        print(f"\n=== {flow}: Auth & Security Hardening ===")
        t0_flow = time.time()
        ok_all = True

        # 1. /health
        t = time.time()
        r = self._req("GET", f"{self.base_url}/health", auth=False)
        ok_all &= self._record(
            flow, "health", r.status_code == 200 and r.json().get("status") == "healthy",
            t, f"HTTP {r.status_code} {r.text[:100]}"
        )

        # 2. /api/v1/monitoring/ready
        t = time.time()
        r = self._req("GET", "/monitoring/ready", auth=False)
        ok_all &= self._record(
            flow, "monitoring_ready", r.status_code == 200 and r.json().get("status") == "ready",
            t, f"HTTP {r.status_code} {r.text[:100]}"
        )

        # 3. Unauthenticated /monitoring/health/detailed & /monitoring/metrics -> 401
        t = time.time()
        r1 = self._req("GET", "/monitoring/health/detailed", auth=False)
        r2 = self._req("GET", "/monitoring/metrics", auth=False)
        ok_all &= self._record(
            flow,
            "monitoring_unauth_401",
            r1.status_code == 401 and r2.status_code == 401,
            t,
            f"detailed={r1.status_code}, metrics={r2.status_code}",
        )

        # 4. Register user
        t = time.time()
        r = self._req(
            "POST",
            "/auth/register",
            auth=False,
            json_body={
                "email": self.email,
                "password": self.password,
                "full_name": "Hardened E2E Tester",
            },
        )
        reg_ok = r.status_code == 201 and r.json().get("email") == self.email
        if reg_ok:
            self.user_id = r.json().get("id")
        ok_all &= self._record(flow, "register", reg_ok, t, f"HTTP {r.status_code} email={self.email}")

        # 5. Duplicate register -> 400
        t = time.time()
        r = self._req(
            "POST",
            "/auth/register",
            auth=False,
            json_body={
                "email": self.email,
                "password": self.password,
                "full_name": "Duplicate Tester",
            },
        )
        ok_all &= self._record(
            flow, "duplicate_register_400", r.status_code == 400, t, f"HTTP {r.status_code}"
        )

        # 6. Login
        t = time.time()
        r = self._req(
            "POST",
            "/auth/login/json",
            auth=False,
            json_body={"email": self.email, "password": self.password},
        )
        login_ok = r.status_code == 200
        if login_ok:
            body = r.json()
            self.access_token = body.get("access_token")
            self.refresh_token = body.get("refresh_token")
            login_ok = bool(self.access_token and self.refresh_token and body.get("token_type") == "bearer")
        ok_all &= self._record(flow, "login", login_ok, t, f"HTTP {r.status_code}")
        if not login_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 7. Authenticated /monitoring/health/detailed & /monitoring/metrics -> 200
        t = time.time()
        r1 = self._req("GET", "/monitoring/health/detailed")
        r2 = self._req("GET", "/monitoring/metrics")
        mon_ok = (
            r1.status_code == 200
            and r1.json().get("checks", {}).get("database", {}).get("status") == "healthy"
            and r1.json().get("checks", {}).get("redis", {}).get("status") == "healthy"
            and r2.status_code == 200
            and "system" in r2.json()
            and "application" in r2.json()
        )
        ok_all &= self._record(
            flow,
            "monitoring_auth_200",
            mon_ok,
            t,
            f"detailed={r1.status_code}, metrics={r2.status_code}",
        )

        # 8. /auth/me
        t = time.time()
        r = self._req("GET", "/auth/me")
        ok_all &= self._record(
            flow,
            "auth_me",
            r.status_code == 200 and r.json().get("email") == self.email,
            t,
            f"HTTP {r.status_code}",
        )

        # 9. /auth/refresh
        t = time.time()
        r = self._req(
            "POST",
            "/auth/refresh",
            auth=False,
            json_body={"refresh_token": self.refresh_token},
        )
        ref_ok = r.status_code == 200 and bool(r.json().get("access_token")) and bool(r.json().get("refresh_token"))
        if ref_ok:
            self.access_token = r.json()["access_token"]
            self.refresh_token = r.json()["refresh_token"]
        ok_all &= self._record(flow, "auth_refresh", ref_ok, t, f"HTTP {r.status_code}")

        # 10. JWT type-confusion attacks
        t = time.time()
        r_refresh_as_bearer = self._req("GET", "/auth/me", token=self.refresh_token)
        r_access_to_refresh = self._req(
            "POST",
            "/auth/refresh",
            auth=False,
            json_body={"refresh_token": self.access_token},
        )
        ok_all &= self._record(
            flow,
            "jwt_type_confusion_401",
            r_refresh_as_bearer.status_code == 401 and r_access_to_refresh.status_code == 401,
            t,
            f"refresh_as_bearer={r_refresh_as_bearer.status_code}, access_to_refresh={r_access_to_refresh.status_code}",
        )

        # 11. Change password lifecycle
        t = time.time()
        r_wrong = self._req(
            "POST",
            "/auth/change-password",
            json_body={
                "current_password": "DefinitelyWrongPassword!",
                "new_password": self.new_password,
            },
        )
        r_valid = self._req(
            "POST",
            "/auth/change-password",
            json_body={
                "current_password": self.password,
                "new_password": self.new_password,
            },
        )
        r_old_login = self._req(
            "POST",
            "/auth/login/json",
            auth=False,
            json_body={"email": self.email, "password": self.password},
        )
        r_new_login = self._req(
            "POST",
            "/auth/login/json",
            auth=False,
            json_body={"email": self.email, "password": self.new_password},
        )
        pw_ok = (
            r_wrong.status_code == 400
            and r_valid.status_code == 200
            and r_old_login.status_code == 401
            and r_new_login.status_code == 200
        )
        if r_new_login.status_code == 200:
            self.access_token = r_new_login.json()["access_token"]
            self.refresh_token = r_new_login.json()["refresh_token"]
            self.password = self.new_password
        ok_all &= self._record(
            flow,
            "change_password_lifecycle",
            pw_ok,
            t,
            f"wrong={r_wrong.status_code}, valid={r_valid.status_code}, "
            f"old_login={r_old_login.status_code}, new_login={r_new_login.status_code}",
        )

        self.flow_timings[flow] = round(time.time() - t0_flow, 2)
        return ok_all

    # ──────────────────────────────────────────────────────────────────────────
    # Flow 2 — Validation & Injection Hardening
    # ──────────────────────────────────────────────────────────────────────────

    def run_flow_2(self) -> bool:
        flow = "Flow2_ValidationInjection"
        print(f"\n=== {flow}: Validation & Injection Hardening ===")
        t0_flow = time.time()
        ok_all = True

        # 1. Disallowed file extension -> 400
        t = time.time()
        r = self._req(
            "POST",
            "/projects/upload",
            files={"file": ("payload.exe", b"MZ\x90\x00not-a-model", "application/octet-stream")},
            data={"name": "Bad Extension"},
        )
        ok_all &= self._record(
            flow, "disallowed_extension_400", r.status_code == 400, t, f"HTTP {r.status_code}: {r.text[:120]}"
        )

        # 2. Empty upload (0 bytes) -> 400
        t = time.time()
        r = self._req(
            "POST",
            "/projects/upload",
            files={"file": ("empty.obj", b"", "application/octet-stream")},
            data={"name": "Empty Upload"},
        )
        if r.status_code == 201 and r.json().get("id"):
            # Track for cleanup even though this check failed
            self.created_projects[r.json()["id"]] = r.json()
        ok_all &= self._record(
            flow, "empty_upload_400", r.status_code == 400, t, f"HTTP {r.status_code}: {r.text[:140]}"
        )

        # Create a small metadata project to test malformed class_map payloads
        proj_resp = self._req(
            "POST",
            "/projects/",
            json_body={"name": "Validation Scratch Project", "description": "Flow 2 validation"},
        )
        scratch_proj_id = proj_resp.json().get("id") if proj_resp.status_code == 201 else None
        if scratch_proj_id:
            self.created_projects[scratch_proj_id] = proj_resp.json()

        # 3. Malformed class_map payloads -> 422
        t = time.time()
        if not scratch_proj_id:
            ok_all &= self._record(flow, "malformed_class_map_422", False, t, "Failed to create scratch project")
        else:
            bad_payloads = {
                "negative": {"class_map": {"rotor": -1}},
                "bool": {"class_map": {"rotor": True}},
                "empty_dict": {"class_map": {}},
                "empty_nested": {"class_map": {"object_to_class": {}, "class_names": []}},
                "empty_key": {"class_map": {"   ": 0}},
            }
            statuses = {}
            for label, body in bad_payloads.items():
                resp = self._req("PATCH", f"/projects/{scratch_proj_id}", json_body=body)
                statuses[label] = resp.status_code
            ok_all &= self._record(
                flow,
                "malformed_class_map_422",
                all(code == 422 for code in statuses.values()),
                t,
                f"statuses={statuses}",
            )

        # 4. Model export path/glob injection -> 422
        t = time.time()
        fake_model_id = str(uuid.uuid4())
        r_trav = self._req(
            "POST",
            f"/models/{fake_model_id}/export",
            json_body={"format": "../../etc/passwd", "imgsz": 320},
        )
        r_glob = self._req(
            "POST",
            f"/models/{fake_model_id}/export",
            json_body={"format": "*.tflite", "imgsz": 320},
        )
        ok_all &= self._record(
            flow,
            "export_path_glob_injection_422",
            r_trav.status_code == 422 and r_glob.status_code == 422,
            t,
            f"traversal={r_trav.status_code}, glob={r_glob.status_code}",
        )

        self.flow_timings[flow] = round(time.time() - t0_flow, 2)
        return ok_all

    # ──────────────────────────────────────────────────────────────────────────
    # Flow 3 — Complete .blend Dynamic-Class Pipeline (REAL Blender + YOLO11 + TFLite + Inference)
    # ──────────────────────────────────────────────────────────────────────────

    def run_flow_3(self) -> bool:
        flow = "Flow3_BlendPipeline"
        print(f"\n=== {flow}: Complete .blend Dynamic-Class -> YOLO11 -> TFLite -> Inference ===")
        t0_flow = time.time()
        ok_all = True

        # 1. Generate generic_parts.blend via real Blender + make_test_scene.py
        t = time.time()
        blend_path = self.scratch_dir / "generic_parts.blend"
        try:
            blender_bin = resolve_blender_bin()
            proc = subprocess.run(
                [blender_bin, "--background", "--python", str(MAKE_SCENE_SCRIPT), "--", str(blend_path)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            gen_ok = proc.returncode == 0 and blend_path.is_file() and blend_path.stat().st_size > 0
            detail = (
                f"{blend_path.name} ({blend_path.stat().st_size} bytes)"
                if gen_ok
                else f"rc={proc.returncode} {proc.stderr[-300:] or proc.stdout[-300:]}"
            )
        except Exception as exc:
            gen_ok = False
            detail = str(exc)
        ok_all &= self._record(flow, "generate_blend_scene", gen_ok, t, detail)
        if not gen_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 2. Upload generic_parts.blend
        t = time.time()
        with blend_path.open("rb") as fh:
            r = self._req(
                "POST",
                "/projects/upload",
                files={"file": ("generic_parts.blend", fh, "application/octet-stream")},
                data={"name": "Hardened Blend Assembly", "description": "Flow 3 dynamic-class .blend"},
                timeout=120.0,
            )
        up_ok = r.status_code == 201 and r.json().get("file_type") == ".blend"
        if up_ok:
            proj = r.json()
            self.blend_project_id = proj["id"]
            self.created_projects[self.blend_project_id] = proj
        ok_all &= self._record(
            flow, "upload_blend", up_ok, t, f"HTTP {r.status_code} id={self.blend_project_id}"
        )
        if not up_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 3a. Verify GET /projects/{id}/class-map before override (404 -> auto fallback)
        #     AND run a quick 1-image auto-discovery render to verify auto classes from Blender
        t = time.time()
        r_cm_initial = self._req("GET", f"/projects/{self.blend_project_id}/class-map")
        auto_job_resp = self._req(
            "POST",
            "/jobs/",
            json_body={
                "project_id": self.blend_project_id,
                "job_type": "render",
                "config": {
                    "num_renders": 1,
                    "resolution_x": 320,
                    "resolution_y": 320,
                    "eevee_samples": 8,
                    "use_gpu": False,
                },
            },
        )
        auto_ok = False
        auto_detail = f"initial_class_map={r_cm_initial.status_code}"
        if r_cm_initial.status_code == 404 and auto_job_resp.status_code == 201:
            auto_jid = auto_job_resp.json()["id"]
            _, auto_last, auto_err = self._consume_sse_job(auto_jid, timeout=self.render_timeout)
            if auto_err is None and auto_last and auto_last.get("status") == "SUCCESS":
                auto_metrics = auto_last.get("metrics") or {}
                auto_classes = auto_metrics.get("class_names") or []
                auto_source = auto_metrics.get("class_map_source")
                expected_auto = ["base_plate", "bolt_m4", "rotor", "stator"]
                auto_ok = auto_source == "auto" and sorted(auto_classes) == expected_auto
                auto_detail = f"initial_cm=404, source={auto_source}, auto_classes={auto_classes}"
            else:
                auto_detail = f"auto render failed: err={auto_err} last={auto_last}"
        else:
            auto_detail = f"initial_cm={r_cm_initial.status_code}, auto_job={auto_job_resp.status_code}"
        ok_all &= self._record(flow, "class_map_auto_discovery", auto_ok, t, auto_detail)

        # 3b. Override via PATCH /projects/{id} with custom class_map -> verify persisted via GET /class-map
        t = time.time()
        custom_class_names = ["custom_rotor", "custom_stator", "custom_bolt", "custom_base"]
        custom_class_map = {
            "object_to_class": {
                "rotor": 0,
                "stator": 1,
                "bolt_m4": 2,
                "base_plate": 3,
            },
            "class_names": custom_class_names,
        }
        r_patch = self._req(
            "PATCH",
            f"/projects/{self.blend_project_id}",
            json_body={"class_map": custom_class_map},
        )
        r_get_cm = self._req("GET", f"/projects/{self.blend_project_id}/class-map")
        cm_ok = (
            r_patch.status_code == 200
            and r_get_cm.status_code == 200
            and r_get_cm.json().get("source") == "metadata"
            and r_get_cm.json().get("class_names") == custom_class_names
            and r_get_cm.json().get("object_to_class") == custom_class_map["object_to_class"]
        )
        ok_all &= self._record(
            flow,
            "class_map_custom_override",
            cm_ok,
            t,
            f"patch={r_patch.status_code}, get={r_get_cm.status_code}, names={r_get_cm.json().get('class_names') if r_get_cm.status_code == 200 else None}",
        )
        if not cm_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 4. REAL Blender render (4 images, 320x320, 8 samples) + LIVE SSE
        t = time.time()
        r_rj = self._req(
            "POST",
            "/jobs/",
            json_body={
                "project_id": self.blend_project_id,
                "job_type": "render",
                "config": {
                    "num_renders": 4,
                    "resolution_x": 320,
                    "resolution_y": 320,
                    "eevee_samples": 8,
                    "use_gpu": False,
                },
            },
        )
        if r_rj.status_code != 201:
            ok_all &= self._record(flow, "blend_render_sse", False, t, f"create HTTP {r_rj.status_code}: {r_rj.text[:200]}")
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        render_job_id = r_rj.json()["id"]
        sse_events, sse_last, sse_err = self._consume_sse_job(render_job_id, timeout=self.render_timeout)
        r_job_detail = self._req("GET", f"/jobs/{render_job_id}")
        job_detail = r_job_detail.json() if r_job_detail.status_code == 200 else {}
        render_ok = (
            sse_err is None
            and sse_last is not None
            and sse_last.get("status") == "SUCCESS"
            and len(sse_events) >= 1
            and bool(job_detail.get("started_at"))
            and bool(job_detail.get("completed_at"))
            and (job_detail.get("metrics_json") or {}).get("class_names") == custom_class_names
            and (job_detail.get("metrics_json") or {}).get("class_map_source") == "metadata"
        )
        ok_all &= self._record(
            flow,
            "blend_render_sse",
            render_ok,
            t,
            f"events={len(sse_events)}, status={job_detail.get('status')}, "
            f"started_at={bool(job_detail.get('started_at'))}, completed_at={bool(job_detail.get('completed_at'))}, "
            f"err={sse_err or job_detail.get('error_message')}",
        )
        if not render_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 5. Previews, Dataset Info, Dataset ZIP validation
        t = time.time()
        r_prev = self._req("GET", f"/datasets/{render_job_id}/preview", params={"image_index": 0})
        preview_png_bytes = r_prev.content if r_prev.status_code == 200 else b""
        prev_valid = r_prev.status_code == 200 and preview_png_bytes.startswith(PNG_MAGIC)
        if prev_valid:
            try:
                im = Image.open(io.BytesIO(preview_png_bytes))
                im.verify()
            except Exception:
                prev_valid = False

        r_annot_list = self._req("GET", f"/jobs/{render_job_id}/previews")
        annot_ok = r_annot_list.status_code == 200 and r_annot_list.json().get("count", 0) > 0
        if annot_ok:
            first_annot = r_annot_list.json()["previews"][0]
            r_annot_img = self._req("GET", f"/jobs/{render_job_id}/previews/{first_annot}")
            annot_ok = r_annot_img.status_code == 200 and r_annot_img.content.startswith(PNG_MAGIC)

        r_info = self._req("GET", f"/datasets/{render_job_id}/info")
        info_json = r_info.json() if r_info.status_code == 200 else {}
        info_ok = (
            r_info.status_code == 200
            and info_json.get("dataset_ready") is True
            and info_json.get("images_generated") == 4
            and info_json.get("labels_generated") == 4
        )

        r_zip = self._req("GET", f"/datasets/{render_job_id}/download", timeout=120.0)
        zip_ok, zip_detail, _ = (
            self._validate_yolo_zip(r_zip.content, expected_min_pairs=4, num_classes=4)
            if r_zip.status_code == 200
            else (False, f"HTTP {r_zip.status_code}", {})
        )

        ok_all &= self._record(
            flow,
            "blend_previews_info_zip",
            prev_valid and annot_ok and info_ok and zip_ok,
            t,
            f"preview={prev_valid} ({len(preview_png_bytes)}B), annot={annot_ok}, info={info_ok}, zip={zip_detail}",
        )

        # 6. REAL YOLO11 Training (model="yolo11n-seg.pt", epochs=2, imgsz=320) + LIVE SSE epoch progress
        t = time.time()
        r_tj = self._req(
            "POST",
            "/jobs/",
            json_body={
                "project_id": self.blend_project_id,
                "job_type": "train",
                "config": {
                    "model": "yolo11n-seg.pt",
                    "epochs": 2,
                    "batch_size": 2,
                    "imgsz": 320,
                    "workers": 1,
                },
            },
        )
        if r_tj.status_code != 201:
            ok_all &= self._record(flow, "yolo11_train_sse", False, t, f"create HTTP {r_tj.status_code}: {r_tj.text[:200]}")
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        train_job_id = r_tj.json()["id"]
        t_events, t_last, t_err = self._consume_sse_job(train_job_id, timeout=self.train_timeout)
        progress_values = [
            ev["data"].get("progress")
            for ev in t_events
            if ev["event"] == "progress" and isinstance(ev["data"].get("progress"), (int, float))
        ]
        intermediate_progress = [p for p in progress_values if 0 < p < 100]

        r_model = self._req("GET", f"/models/{train_job_id}")
        model_json = r_model.json() if r_model.status_code == 200 else {}
        metrics = model_json.get("metrics") or {}

        train_ok = (
            t_err is None
            and t_last is not None
            and t_last.get("status") == "SUCCESS"
            and len(intermediate_progress) >= 1
            and r_model.status_code == 200
            and "mAP50" in metrics
            and (model_json.get("training_time_seconds") or 0) > 0
            and model_json.get("class_names") == custom_class_names
        )
        if train_ok:
            self.blend_model_id = train_job_id
        ok_all &= self._record(
            flow,
            "yolo11_train_sse",
            train_ok,
            t,
            f"status={t_last.get('status') if t_last else None}, progress_seq={progress_values}, "
            f"mAP50={metrics.get('mAP50')}, train_s={round(model_json.get('training_time_seconds') or 0, 2)}, "
            f"classes={model_json.get('class_names')}, err={t_err or (t_last.get('error_message') if t_last else None)}",
        )
        if not train_ok:
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 7. REAL TFLite Export + Download + labels.txt + class-names
        t = time.time()
        r_exp = self._req(
            "POST",
            f"/models/{self.blend_model_id}/export",
            json_body={"format": "tflite", "imgsz": 320, "optimize": False, "int8": False},
            timeout=600.0,
        )
        exp_json = r_exp.json() if r_exp.status_code == 200 else {}
        exp_ok = r_exp.status_code == 200 and exp_json.get("success") is True and bool(exp_json.get("export_path"))

        tflite_path = self.scratch_dir / f"model_{self.blend_model_id}.tflite"
        dl_ok = False
        labels_ok = False
        cnames_ok = False
        tflite_magic_ok = False

        if exp_ok:
            r_dl = self._req("GET", f"/models/{self.blend_model_id}/export/tflite/download", timeout=120.0)
            if r_dl.status_code == 200 and len(r_dl.content) > 1024:
                tflite_path.write_bytes(r_dl.content)
                dl_ok = True
                tflite_magic_ok = r_dl.content[4:8] == b"TFL3"

            r_lbl = self._req("GET", f"/models/{self.blend_model_id}/labels")
            if r_lbl.status_code == 200:
                lines = [ln.strip() for ln in r_lbl.text.splitlines() if ln.strip()]
                labels_ok = lines == custom_class_names

            r_cn = self._req("GET", f"/models/{self.blend_model_id}/class-names")
            if r_cn.status_code == 200:
                cnames_ok = r_cn.json().get("class_names") == custom_class_names

        ok_all &= self._record(
            flow,
            "tflite_export_and_labels",
            exp_ok and dl_ok and tflite_magic_ok and labels_ok and cnames_ok,
            t,
            f"export={exp_ok} ({exp_json.get('file_size_mb')}MB, err={exp_json.get('error_message')}), "
            f"dl={dl_ok}, TFL3={tflite_magic_ok}, labels={labels_ok}, class_names={cnames_ok}",
        )
        if not (exp_ok and dl_ok):
            self.flow_timings[flow] = round(time.time() - t0_flow, 2)
            return False

        # 8. REAL TFLite Inference Sanity Check
        t = time.time()
        inf_ok, inf_detail, inf_proof = self._run_tflite_inference_check(
            tflite_path=tflite_path,
            image_bytes=preview_png_bytes,
            num_classes=len(custom_class_names),
        )
        self.tflite_proof = inf_proof
        ok_all &= self._record(flow, "tflite_inference_sanity", inf_ok, t, inf_detail, **inf_proof)

        self.flow_timings[flow] = round(time.time() - t0_flow, 2)
        return ok_all

    def _run_tflite_inference_check(
        self, tflite_path: Path, image_bytes: bytes, num_classes: int
    ) -> Tuple[bool, str, Dict[str, Any]]:
        try:
            try:
                from ai_edge_litert.interpreter import Interpreter
                runtime_name = "ai_edge_litert"
            except ImportError:
                import tensorflow as tf
                Interpreter = tf.lite.Interpreter
                runtime_name = "tf.lite"

            interp = Interpreter(model_path=str(tflite_path))
            interp.allocate_tensors()
            in_det = interp.get_input_details()[0]
            out_det = interp.get_output_details()[0]

            in_shape = [int(x) for x in in_det["shape"]]
            in_dtype = in_det["dtype"]

            # Standard TFLite image input is NHWC (1, H, W, 3); also handle NCHW
            if len(in_shape) == 4 and in_shape[-1] == 3:
                h, w = in_shape[1], in_shape[2]
                layout = "NHWC"
            elif len(in_shape) == 4 and in_shape[1] == 3:
                h, w = in_shape[2], in_shape[3]
                layout = "NCHW"
            else:
                return False, f"Unexpected input tensor shape: {in_shape}", {"input_shape": in_shape}

            im = Image.open(io.BytesIO(image_bytes)).convert("RGB").resize((w, h))
            arr = np.asarray(im)
            if in_dtype == np.float32:
                arr = (arr.astype(np.float32) / 255.0)
            else:
                arr = arr.astype(in_dtype)

            if layout == "NCHW":
                arr = np.transpose(arr, (2, 0, 1))
            arr = np.expand_dims(arr, axis=0)

            interp.set_tensor(in_det["index"], arr)
            interp.invoke()
            out = interp.get_tensor(out_det["index"])
            out_shape = [int(x) for x in out.shape]

            has_nan = bool(np.isnan(out).any())
            has_inf = bool(np.isinf(out).any())
            expected_channels = 4 + num_classes
            # YOLO11 detect head: (1, 4+nc, num_anchors) or (1, num_anchors, 4+nc)
            # YOLO11 seg head: (1, 4+nc+32, num_anchors) if segmentation
            channel_match = expected_channels in out_shape[1:]

            proof = {
                "runtime": runtime_name,
                "tflite_bytes": tflite_path.stat().st_size,
                "input_shape": in_shape,
                "input_dtype": str(in_dtype),
                "output_shape": out_shape,
                "output_dtype": str(out.dtype),
                "expected_4_plus_nc": expected_channels,
                "output_min": float(np.min(out)),
                "output_max": float(np.max(out)),
                "has_nan": has_nan,
                "has_inf": has_inf,
            }
            passed = (not has_nan) and (not has_inf) and channel_match
            detail = (
                f"runtime={runtime_name} in={in_shape}({in_dtype.__name__}) "
                f"out={out_shape}({out.dtype}) 4+nc={expected_channels} "
                f"min={proof['output_min']:.4f} max={proof['output_max']:.4f}"
            )
            return passed, detail, proof
        except Exception as exc:
            return False, f"TFLite inference error: {exc}", {"error": str(exc)}

    # ──────────────────────────────────────────────────────────────────────────
    # Flow 4 — Complete STEP CAD Pipeline + .obj Mesh Render
    # ──────────────────────────────────────────────────────────────────────────

    def run_flow_4(self) -> bool:
        flow = "Flow4_StepAndObj"
        print(f"\n=== {flow}: Complete STEP CAD Pipeline + .obj Mesh Render ===")
        t0_flow = time.time()
        ok_all = True

        # 1. STEP CAD upload + real cadquery + Blender render
        t = time.time()
        if not self.step_file.is_file():
            ok_all &= self._record(flow, "step_upload", False, t, f"Missing STEP file: {self.step_file}")
        else:
            with self.step_file.open("rb") as fh:
                r = self._req(
                    "POST",
                    "/projects/upload",
                    files={"file": (self.step_file.name, fh, "application/octet-stream")},
                    data={"name": "Hardened STEP CAD", "description": "Flow 4 STEP pipeline"},
                    timeout=120.0,
                )
            up_ok = r.status_code == 201 and r.json().get("file_type") in (".step", ".stp")
            if up_ok:
                self.step_project_id = r.json()["id"]
                self.created_projects[self.step_project_id] = r.json()
            ok_all &= self._record(
                flow, "step_upload", up_ok, t, f"HTTP {r.status_code} id={self.step_project_id}"
            )

            if up_ok:
                t = time.time()
                r_sj = self._req(
                    "POST",
                    "/jobs/",
                    json_body={
                        "project_id": self.step_project_id,
                        "job_type": "render",
                        "config": {
                            "num_renders": 2,
                            "resolution_x": 320,
                            "resolution_y": 320,
                            "eevee_samples": 8,
                            "use_gpu": False,
                        },
                    },
                )
                step_job_id = r_sj.json().get("id") if r_sj.status_code == 201 else None
                if not step_job_id:
                    ok_all &= self._record(flow, "step_render_sse", False, t, f"HTTP {r_sj.status_code}: {r_sj.text[:200]}")
                else:
                    _, s_last, s_err = self._consume_sse_job(step_job_id, timeout=self.render_timeout)
                    s_ok = s_err is None and s_last is not None and s_last.get("status") == "SUCCESS"
                    s_metrics = (s_last or {}).get("metrics") or {}
                    ok_all &= self._record(
                        flow,
                        "step_render_sse",
                        s_ok,
                        t,
                        f"status={s_last.get('status') if s_last else None}, "
                        f"classes={s_metrics.get('class_names')}, "
                        f"components={s_metrics.get('components')}, "
                        f"features={s_metrics.get('features_recognised')}, "
                        f"err={s_err or (s_last.get('error_message') if s_last else None)}",
                    )

                    if s_ok:
                        t = time.time()
                        r_prev = self._req("GET", f"/datasets/{step_job_id}/preview", params={"image_index": 0})
                        prev_ok = r_prev.status_code == 200 and r_prev.content.startswith(PNG_MAGIC)
                        r_zip = self._req("GET", f"/datasets/{step_job_id}/download", timeout=120.0)
                        zip_ok, zip_detail, _ = (
                            self._validate_yolo_zip(r_zip.content, expected_min_pairs=2)
                            if r_zip.status_code == 200
                            else (False, f"HTTP {r_zip.status_code}", {})
                        )
                        r_feat = self._req("GET", f"/projects/{self.step_project_id}/features")
                        feat_json = r_feat.json() if r_feat.status_code == 200 else {}
                        # Either single-part feature mode (features total > 0) or multi-component assembly mode (components >= 2)
                        has_semantics = (
                            r_feat.status_code == 200
                            and (
                                feat_json.get("total", 0) > 0
                                or len(s_metrics.get("components") or []) >= 2
                                or len(s_metrics.get("class_names") or []) > 0
                            )
                        )
                        ok_all &= self._record(
                            flow,
                            "step_outputs_and_features",
                            prev_ok and zip_ok and has_semantics,
                            t,
                            f"preview={prev_ok}, zip={zip_detail}, features_http={r_feat.status_code}, "
                            f"features_total={feat_json.get('total')}, class_names={s_metrics.get('class_names')}",
                        )

        # 2. .obj mesh generation + upload + REAL Blender render
        t = time.time()
        obj_path = self.scratch_dir / "test_cube.obj"
        obj_path.write_text(
            "\n".join([
                "o test_cube",
                "v -1.0 -1.0 -1.0",
                "v  1.0 -1.0 -1.0",
                "v  1.0  1.0 -1.0",
                "v -1.0  1.0 -1.0",
                "v -1.0 -1.0  1.0",
                "v  1.0 -1.0  1.0",
                "v  1.0  1.0  1.0",
                "v -1.0  1.0  1.0",
                "f 1 2 3", "f 1 3 4",
                "f 5 6 7", "f 5 7 8",
                "f 1 2 6", "f 1 6 5",
                "f 2 3 7", "f 2 7 6",
                "f 3 4 8", "f 3 8 7",
                "f 4 1 5", "f 4 5 8",
            ]) + "\n",
            encoding="utf-8",
        )
        with obj_path.open("rb") as fh:
            r = self._req(
                "POST",
                "/projects/upload",
                files={"file": ("test_cube.obj", fh, "application/octet-stream")},
                data={"name": "Hardened OBJ Cube", "description": "Flow 4 .obj mesh pipeline"},
                timeout=120.0,
            )
        obj_up_ok = r.status_code == 201 and r.json().get("file_type") == ".obj"
        if obj_up_ok:
            self.obj_project_id = r.json()["id"]
            self.created_projects[self.obj_project_id] = r.json()
        ok_all &= self._record(
            flow, "obj_upload", obj_up_ok, t, f"HTTP {r.status_code} id={self.obj_project_id}"
        )

        if obj_up_ok:
            t = time.time()
            r_oj = self._req(
                "POST",
                "/jobs/",
                json_body={
                    "project_id": self.obj_project_id,
                    "job_type": "render",
                    "config": {
                        "num_renders": 2,
                        "resolution_x": 320,
                        "resolution_y": 320,
                        "eevee_samples": 8,
                        "use_gpu": False,
                    },
                },
            )
            obj_job_id = r_oj.json().get("id") if r_oj.status_code == 201 else None
            if not obj_job_id:
                ok_all &= self._record(flow, "obj_render_and_zip", False, t, f"HTTP {r_oj.status_code}: {r_oj.text[:200]}")
            else:
                _, o_last, o_err = self._consume_sse_job(obj_job_id, timeout=self.render_timeout)
                o_ok = o_err is None and o_last is not None and o_last.get("status") == "SUCCESS"
                zip_ok, zip_detail = False, "skipped"
                if o_ok:
                    r_zip = self._req("GET", f"/datasets/{obj_job_id}/download", timeout=120.0)
                    if r_zip.status_code == 200:
                        zip_ok, zip_detail, _ = self._validate_yolo_zip(r_zip.content, expected_min_pairs=2)
                    else:
                        zip_detail = f"HTTP {r_zip.status_code}"
                ok_all &= self._record(
                    flow,
                    "obj_render_and_zip",
                    o_ok and zip_ok,
                    t,
                    f"status={o_last.get('status') if o_last else None}, zip={zip_detail}, "
                    f"err={o_err or (o_last.get('error_message') if o_last else None)}",
                )

        self.flow_timings[flow] = round(time.time() - t0_flow, 2)
        return ok_all

    # ──────────────────────────────────────────────────────────────────────────
    # Flow 5 — Live Job Cancellation, Real Webhook Delivery & Project Cleanup
    # ──────────────────────────────────────────────────────────────────────────

    def run_flow_5(self) -> bool:
        flow = "Flow5_CancelWebhooksCleanup"
        print(f"\n=== {flow}: Live Cancellation, Real Webhook Delivery & Project Cleanup ===")
        t0_flow = time.time()
        ok_all = True

        # 1. Real Webhook Delivery & CRUD
        receiver = LocalWebhookReceiver()
        receiver.start()
        try:
            t = time.time()
            r_add = self._req(
                "POST",
                "/webhooks/",
                json_body={"url": receiver.url, "description": "Hardened E2E webhook"},
            )
            add_ok = r_add.status_code == 201
            wh_index = r_add.json().get("index", 0) if add_ok else 0

            # Test endpoint delivery
            r_test = self._req("POST", "/webhooks/test", json_body={"url": receiver.url}) if add_ok else None
            test_ev = receiver.wait_for(
                lambda e: e["body"].get("event") == "job.test", timeout=10.0
            ) if add_ok else None

            # Trigger a real 1-image render job to verify live Celery -> HTTP webhook delivery
            receiver.clear()
            target_proj = self.obj_project_id or self.blend_project_id
            wh_job_ok = False
            wh_job_detail = "no project available"
            if add_ok and target_proj:
                r_wj = self._req(
                    "POST",
                    "/jobs/",
                    json_body={
                        "project_id": target_proj,
                        "job_type": "render",
                        "config": {
                            "num_renders": 1,
                            "resolution_x": 256,
                            "resolution_y": 256,
                            "eevee_samples": 8,
                            "use_gpu": False,
                        },
                    },
                )
                if r_wj.status_code == 201:
                    wh_job_id = r_wj.json()["id"]
                    _, w_last, w_err = self._consume_sse_job(wh_job_id, timeout=self.render_timeout)
                    if w_err is None and w_last and w_last.get("status") == "SUCCESS":
                        delivered = receiver.wait_for(
                            lambda e: (e["body"].get("data") or {}).get("job_id") == wh_job_id,
                            timeout=15.0,
                        )
                        wh_job_ok = (
                            delivered is not None
                            and delivered["body"].get("event") == "job.success"
                            and (delivered["body"].get("data") or {}).get("status") == "SUCCESS"
                        )
                        wh_job_detail = (
                            f"received event={delivered['body'].get('event')} job={wh_job_id[:8]}"
                            if delivered
                            else f"no webhook received (events={len(receiver.events)})"
                        )
                    else:
                        wh_job_detail = f"webhook trigger job failed: {w_err or w_last}"

            # Update & Delete webhook
            r_upd = (
                self._req(
                    "PUT",
                    f"/webhooks/{wh_index}",
                    json_body={"description": "Updated E2E webhook"},
                )
                if add_ok
                else None
            )
            upd_ok = r_upd is not None and r_upd.status_code == 200 and r_upd.json().get("description") == "Updated E2E webhook"

            r_del = self._req("DELETE", f"/webhooks/{wh_index}") if add_ok else None
            r_list = self._req("GET", "/webhooks/")
            del_ok = r_del is not None and r_del.status_code == 204 and r_list.status_code == 200 and r_list.json().get("total") == 0

            ok_all &= self._record(
                flow,
                "webhook_delivery_and_crud",
                add_ok and (r_test is not None and r_test.status_code == 200) and (test_ev is not None) and wh_job_ok and upd_ok and del_ok,
                t,
                f"add={add_ok}, test_post={test_ev is not None}, live_job_hook={wh_job_detail}, upd={upd_ok}, del={del_ok}",
            )
        finally:
            receiver.stop()

        # 2. Live Mid-Flight Job Cancellation
        t = time.time()
        cancel_proj = self.blend_project_id or self.obj_project_id
        if not cancel_proj:
            ok_all &= self._record(flow, "live_job_cancellation", False, t, "No project available")
        else:
            r_cj = self._req(
                "POST",
                "/jobs/",
                json_body={
                    "project_id": cancel_proj,
                    "job_type": "render",
                    "config": {
                        "num_renders": 30,
                        "resolution_x": 640,
                        "resolution_y": 480,
                        "eevee_samples": 16,
                        "use_gpu": False,
                    },
                },
            )
            if r_cj.status_code != 201:
                ok_all &= self._record(flow, "live_job_cancellation", False, t, f"create HTTP {r_cj.status_code}")
            else:
                cancel_job_id = r_cj.json()["id"]
                # Wait briefly until worker picks it up (RUNNING) so cancellation is genuinely mid-flight
                seen_running = False
                wait_deadline = time.time() + 15.0
                while time.time() < wait_deadline:
                    st = self._req("GET", f"/jobs/{cancel_job_id}").json().get("status")
                    if st == "RUNNING":
                        seen_running = True
                        break
                    if st in ("SUCCESS", "FAILED", "CANCELLED"):
                        break
                    time.sleep(0.3)

                r_cancel = self._req("DELETE", f"/jobs/{cancel_job_id}")
                st_immediate = self._req("GET", f"/jobs/{cancel_job_id}").json().get("status")
                # Wait to ensure worker does NOT overwrite CANCELLED with RUNNING/SUCCESS/FAILED
                time.sleep(5.0)
                st_after = self._req("GET", f"/jobs/{cancel_job_id}").json().get("status")
                celery_alive = (
                    self.stack is None
                    or (self.stack.celery_proc is not None and self.stack.celery_proc.poll() is None)
                )

                cancel_ok = (
                    r_cancel.status_code == 204
                    and st_immediate == "CANCELLED"
                    and st_after == "CANCELLED"
                    and celery_alive
                )
                ok_all &= self._record(
                    flow,
                    "live_job_cancellation",
                    cancel_ok,
                    t,
                    f"seen_running={seen_running}, delete={r_cancel.status_code}, "
                    f"immediate={st_immediate}, after_5s={st_after}, celery_alive={celery_alive}",
                )

        # 3. Project Cleanup (DB + disk verification)
        t = time.time()
        deleted_ids: List[str] = []
        cleanup_errors: List[str] = []

        for pid, pdata in list(self.created_projects.items()):
            r_del = self._req("DELETE", f"/projects/{pid}")
            if r_del.status_code != 204:
                cleanup_errors.append(f"DELETE /projects/{pid} -> {r_del.status_code}")
                continue
            deleted_ids.append(pid)

            r_check = self._req("GET", f"/projects/{pid}")
            if r_check.status_code != 404:
                cleanup_errors.append(f"GET /projects/{pid} after delete -> {r_check.status_code}")

            r_jobs = self._req("GET", "/jobs/", params={"project_id": pid})
            if r_jobs.status_code != 200 or r_jobs.json().get("total", -1) != 0:
                cleanup_errors.append(f"jobs for {pid} still present: {r_jobs.text[:120]}")

            # Verify disk cleanup when running self-hosted (or when path is local)
            fpath = pdata.get("file_path")
            if fpath and not fpath.startswith("placeholder/") and Path(fpath).exists():
                cleanup_errors.append(f"upload file still exists on disk: {fpath}")

            if self.stack is not None:
                if self.user_id:
                    up_dir = self.stack.upload_dir / self.user_id / pid
                    if up_dir.exists():
                        cleanup_errors.append(f"upload dir still exists: {up_dir}")
                ds_dir = self.stack.dataset_dir / pid
                if ds_dir.exists():
                    cleanup_errors.append(f"dataset dir still exists: {ds_dir}")
                md_dir = self.stack.model_dir / pid
                if md_dir.exists():
                    cleanup_errors.append(f"model dir still exists: {md_dir}")

        ok_all &= self._record(
            flow,
            "project_cleanup_db_and_disk",
            len(deleted_ids) > 0 and len(cleanup_errors) == 0,
            t,
            f"deleted={len(deleted_ids)} projects"
            + (f", errors={cleanup_errors}" if cleanup_errors else ", all DB & disk artifacts removed"),
        )

        self.flow_timings[flow] = round(time.time() - t0_flow, 2)
        return ok_all

    def print_summary(self) -> Tuple[bool, Dict[str, Any]]:
        total = len(self.results)
        passed = sum(1 for r in self.results if r.passed)
        failed = total - passed

        by_flow: Dict[str, Dict[str, Any]] = {}
        for r in self.results:
            entry = by_flow.setdefault(
                r.flow,
                {"passed": 0, "failed": 0, "duration_s": self.flow_timings.get(r.flow, 0.0), "checks": []},
            )
            if r.passed:
                entry["passed"] += 1
            else:
                entry["failed"] += 1
            entry["checks"].append({
                "name": r.name,
                "passed": r.passed,
                "duration_s": r.duration_s,
                "detail": r.detail,
            })

        print("\n" + "=" * 78)
        print(f"VISIONFORGE HARDENED E2E MATRIX: {passed}/{total} checks passed ({failed} failed)")
        print("=" * 78)
        for fname, fdata in by_flow.items():
            status = "PASS" if fdata["failed"] == 0 else "FAIL"
            print(
                f"  [{status}] {fname:28s}  "
                f"{fdata['passed']}/{fdata['passed'] + fdata['failed']} checks  "
                f"({fdata['duration_s']:.2f}s)"
            )
        if self.tflite_proof:
            print("-" * 78)
            print(f"  TFLite Inference Proof: {json.dumps(self.tflite_proof)}")
        if failed > 0:
            print("-" * 78)
            print("  FAILURES:")
            for r in self.results:
                if not r.passed:
                    print(f"    - {r.flow}/{r.name}: {r.detail}")
        print("=" * 78)

        report = {
            "base_url": self.base_url,
            "all_passed": failed == 0 and total > 0,
            "passed": passed,
            "total": total,
            "flows": by_flow,
            "tflite_proof": self.tflite_proof,
        }
        return failed == 0 and total > 0, report


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="VisionForge Hardened Complete-Flow E2E Suite")
    parser.add_argument(
        "--base-url",
        default=None,
        help="Target server URL (default: http://127.0.0.1:<port> with --self-host, else http://localhost:8002)",
    )
    parser.add_argument(
        "--backend-dir",
        type=Path,
        default=REPO_ROOT / "backend",
        help="Path to backend/ directory (used with --self-host)",
    )
    parser.add_argument(
        "--blender-scripts-dir",
        type=Path,
        default=None,
        help="Path to blender/ scripts directory (default: <backend-dir>/../blender)",
    )
    parser.add_argument(
        "--self-host",
        action="store_true",
        help="Spin up isolated temp Postgres DB + storage + Redis DBs 14/15 + Celery --pool=solo + Uvicorn",
    )
    parser.add_argument("--port", type=int, default=8012, help="Preferred test port for --self-host (default: 8012)")
    parser.add_argument("--python", default=None, help="Explicit Python executable for --self-host backend/Celery")
    parser.add_argument("--step-file", type=Path, default=DEFAULT_STEP_FILE, help="Path to STEP CAD sample file")
    parser.add_argument("--render-timeout", type=int, default=300, help="Per-render-job SSE timeout in seconds")
    parser.add_argument("--train-timeout", type=int, default=600, help="Per-train-job SSE timeout in seconds")
    parser.add_argument("--flows", default="1,2,3,4,5", help="Comma-separated flow numbers to run (default: 1,2,3,4,5)")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional path to write JSON report")
    parser.add_argument("--dump-logs-on-fail", action="store_true", default=True, help="Print backend/celery log tails on failure")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    selected = {int(x.strip()) for x in args.flows.split(",") if x.strip()}

    stack: Optional[SelfHostedStack] = None
    suite: Optional[HardenedE2ESuite] = None

    def _handle_signal(signum, _frame):
        print(f"\n[signal] Caught signal {signum}, cleaning up...", file=sys.stderr)
        if suite:
            suite.cleanup_scratch()
        if stack:
            stack.stop()
        sys.exit(128 + signum)

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    try:
        if args.self_host:
            backend_dir = args.backend_dir.expanduser().resolve()
            blender_dir = (
                args.blender_scripts_dir.expanduser().resolve()
                if args.blender_scripts_dir
                else (backend_dir.parent / "blender").resolve()
            )
            py_bin = resolve_backend_python(backend_dir, args.python)
            stack = SelfHostedStack(
                backend_dir=backend_dir,
                blender_scripts_dir=blender_dir,
                python_bin=py_bin,
                port=args.port,
            )
            stack.start()
            base_url = args.base_url or stack.base_url
        else:
            base_url = args.base_url or "http://localhost:8002"

        suite = HardenedE2ESuite(
            base_url=base_url,
            step_file=args.step_file.expanduser().resolve(),
            stack=stack,
            render_timeout=args.render_timeout,
            train_timeout=args.train_timeout,
        )

        flow_runners = {
            1: suite.run_flow_1,
            2: suite.run_flow_2,
            3: suite.run_flow_3,
            4: suite.run_flow_4,
            5: suite.run_flow_5,
        }

        for num in sorted(selected):
            fn = flow_runners.get(num)
            if fn is None:
                print(f"[WARN] Unknown flow number: {num}", file=sys.stderr)
                continue
            fn()
            if num == 1 and not suite.access_token:
                print("[ERROR] Flow 1 failed to authenticate; aborting remaining flows.", file=sys.stderr)
                break

        all_passed, report = suite.print_summary()

        if not all_passed and stack is not None and args.dump_logs_on_fail:
            print("\n--- Uvicorn log tail ---")
            print(stack.read_log("uvicorn.log", tail_chars=2500))
            print("\n--- Celery log tail ---")
            print(stack.read_log("celery.log", tail_chars=3500))

        if args.json_out:
            args.json_out.parent.mkdir(parents=True, exist_ok=True)
            args.json_out.write_text(json.dumps(report, indent=2), encoding="utf-8")

        return 0 if all_passed else 1
    finally:
        if suite:
            suite.cleanup_scratch()
        if stack:
            stack.stop()


if __name__ == "__main__":
    sys.exit(main())

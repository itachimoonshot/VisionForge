"""Tests for datasets, webhooks, monitoring, rate limiting, storage cleanup, and dataset preparation."""
import io
import time
import uuid
import zipfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import FastAPI, status
from fastapi.testclient import TestClient
from PIL import Image

from app.blender.config import BlenderRenderConfig
from app.blender.runner import BlenderRunner
from app.middleware.rate_limit import AuthRateLimitMiddleware, RateLimitMiddleware
from app.models.training_job import TrainingJob
from app.models.user import User
from app.services.storage import StorageService, sanitize_download_filename
from app.training.config import YOLOTrainingConfig
from app.training.dataset import YOLODatasetPreparer
from app.training.runner import YOLOTrainer
from app.workers.tasks import get_user_webhook_urls


@pytest.fixture
def render_job_with_files(db, test_project, tmp_path):
    for i in range(3):
        Image.new("RGB", (32, 32), color=(10 * i, 20, 30)).save(
            tmp_path / f"render_{i:04d}.png"
        )
        (tmp_path / f"render_{i:04d}.txt").write_text("0 0.5 0.5 0.3 0.3\n")

    job = TrainingJob(
        id=uuid.uuid4(),
        project_id=uuid.UUID(test_project["id"]),
        status="SUCCESS",
        progress=100,
        stage="render",
        config_json={"num_renders": 3},
        metrics_json={"output_dir": str(tmp_path)},
    )
    db.add(job)
    db.commit()
    return job


class TestDatasetsAPI:
    def test_dataset_info_preview_and_download(
        self, client, auth_headers, render_job_with_files
    ):
        info = client.get(
            f"/api/v1/datasets/{render_job_with_files.id}/info", headers=auth_headers
        )
        assert info.status_code == status.HTTP_200_OK
        assert info.json()["images_generated"] == 3
        assert info.json()["labels_generated"] == 3
        assert info.json()["dataset_ready"] is True

        prev = client.get(
            f"/api/v1/datasets/{render_job_with_files.id}/preview?image_index=1",
            headers=auth_headers,
        )
        assert prev.status_code == status.HTTP_200_OK
        assert prev.headers["content-type"] == "image/png"

        oob = client.get(
            f"/api/v1/datasets/{render_job_with_files.id}/preview?image_index=99",
            headers=auth_headers,
        )
        assert oob.status_code == status.HTTP_404_NOT_FOUND

        dl = client.get(
            f"/api/v1/datasets/{render_job_with_files.id}/download",
            headers=auth_headers,
        )
        assert dl.status_code == status.HTTP_200_OK
        assert dl.headers["content-type"] == "application/zip"
        with zipfile.ZipFile(io.BytesIO(dl.content)) as zf:
            names = sorted(zf.namelist())
            assert "images/render_0000.png" in names
            assert "labels/render_0000.txt" in names
            assert len(names) == 6


class TestWebhooksAPI:
    def test_webhooks_crud_persists_in_db_and_extracts_urls(
        self, client, auth_headers, db, test_project
    ):
        # Initially empty
        resp = client.get("/api/v1/webhooks/", headers=auth_headers)
        assert resp.status_code == status.HTTP_200_OK
        assert resp.json()["total"] == 0

        # Add webhook
        add = client.post(
            "/api/v1/webhooks/",
            json={"url": "https://example.com/hook1", "description": "Primary"},
            headers=auth_headers,
        )
        assert add.status_code == status.HTTP_201_CREATED
        assert add.json()["index"] == 0

        # Verify persisted in DB (fresh query) and extractable by Celery helper
        db.expire_all()
        extracted = get_user_webhook_urls(db, uuid.UUID(test_project["id"]))
        assert extracted == ["https://example.com/hook1"]

        # Duplicate rejected
        dup = client.post(
            "/api/v1/webhooks/",
            json={"url": "https://example.com/hook1"},
            headers=auth_headers,
        )
        assert dup.status_code == status.HTTP_400_BAD_REQUEST

        # Update webhook
        upd = client.put(
            "/api/v1/webhooks/0",
            json={"url": "https://example.com/hook2", "description": "Updated"},
            headers=auth_headers,
        )
        assert upd.status_code == status.HTTP_200_OK
        assert upd.json()["url"] == "https://example.com/hook2"

        db.expire_all()
        assert get_user_webhook_urls(db, uuid.UUID(test_project["id"])) == [
            "https://example.com/hook2"
        ]

        # Test delivery endpoint
        with patch(
            "app.api.webhooks.webhook_service.send_webhook",
            new=AsyncMock(return_value=True),
        ):
            tested = client.post("/api/v1/webhooks/test", headers=auth_headers)
            assert tested.status_code == status.HTTP_200_OK
            assert tested.json()[0]["success"] is True

        # Delete webhook
        dele = client.delete("/api/v1/webhooks/0", headers=auth_headers)
        assert dele.status_code == status.HTTP_204_NO_CONTENT

        db.expire_all()
        assert get_user_webhook_urls(db, uuid.UUID(test_project["id"])) == []


class TestMonitoringAPI:
    def test_public_health_and_live(self, client):
        assert client.get("/api/v1/monitoring/health").status_code == 200
        assert client.get("/api/v1/monitoring/live").status_code == 200

    def test_ready_returns_json_503_when_redis_down(self, client, monkeypatch):
        import redis

        class BrokenRedis:
            def ping(self):
                raise ConnectionError("redis unreachable")

        monkeypatch.setattr(redis, "from_url", lambda *a, **kw: BrokenRedis())
        resp = client.get("/api/v1/monitoring/ready")
        assert resp.status_code == status.HTTP_503_SERVICE_UNAVAILABLE
        body = resp.json()
        assert body["status"] == "not_ready"
        assert "redis unreachable" in body["error"]

    def test_ready_returns_200_when_healthy(self, client, monkeypatch):
        import redis

        class OkRedis:
            def ping(self):
                return True

        monkeypatch.setattr(redis, "from_url", lambda *a, **kw: OkRedis())
        resp = client.get("/api/v1/monitoring/ready")
        assert resp.status_code == status.HTTP_200_OK
        assert resp.json()["status"] == "ready"

    def test_detailed_health_and_metrics_require_auth(self, client, auth_headers, monkeypatch):
        import redis

        class OkRedis:
            def ping(self):
                return True

        monkeypatch.setattr(redis, "from_url", lambda *a, **kw: OkRedis())

        assert client.get("/api/v1/monitoring/health/detailed").status_code == 401
        assert client.get("/api/v1/monitoring/metrics").status_code == 401

        det = client.get("/api/v1/monitoring/health/detailed", headers=auth_headers)
        assert det.status_code == 200
        assert "checks" in det.json()

        met = client.get("/api/v1/monitoring/metrics", headers=auth_headers)
        assert met.status_code == 200
        assert "system" in met.json() and "application" in met.json()


class TestRateLimitMiddleware:
    def test_rate_limiter_enforces_429_and_evicts_stale_buckets(self):
        mini = FastAPI()
        mini.add_middleware(RateLimitMiddleware, requests_per_minute=60, burst_size=2)

        @mini.get("/ping")
        def ping():
            return {"ok": True}

        tc = TestClient(mini)
        assert tc.get("/ping").status_code == 200
        assert tc.get("/ping").status_code == 200
        throttled = tc.get("/ping")
        assert throttled.status_code == 429
        assert "Retry-After" in throttled.headers

        # Verify stale bucket eviction
        mw = RateLimitMiddleware(mini, requests_per_minute=60, burst_size=2)
        mw.buckets["1.2.3.4"] = (1.0, time.time() - 1000)
        mw._last_eviction = 0.0
        evicted = mw._evict_stale_buckets(time.time())
        assert evicted == 1
        assert "1.2.3.4" not in mw.buckets

    def test_auth_rate_limiter_throttles_login(self):
        mini = FastAPI()
        mini.add_middleware(
            AuthRateLimitMiddleware,
            login_attempts_per_minute=1,
            register_attempts_per_minute=1,
        )

        @mini.post("/api/v1/auth/login")
        def login():
            return {"ok": True}

        tc = TestClient(mini)
        assert tc.post("/api/v1/auth/login").status_code == 200
        assert tc.post("/api/v1/auth/login").status_code == 429


class TestTrainingAndBlenderPipeline:
    def test_dataset_preparer_pairs_by_stem_when_label_missing(self, tmp_path):
        src = tmp_path / "src"
        src.mkdir()
        # img_0 has NO label; img_1 and img_2 DO have labels
        for i in range(3):
            (src / f"render_{i:04d}.png").write_bytes(f"img-{i}".encode())
        (src / "render_0001.txt").write_text("0 0.5 0.5 0.2 0.2\n")
        (src / "render_0002.txt").write_text("1 0.4 0.4 0.2 0.2\n")

        prep = YOLODatasetPreparer(tmp_path / "out")
        yaml_path, stats = prep.prepare_dataset(src, train_split=0.5)
        assert yaml_path.exists()
        assert stats["total_labels"] == 2
        assert stats["class_names"] == ["class_0", "class_1"]

        # Every copied image must match its copied label by stem (render_0000 never copied)
        for split in ("train", "val"):
            imgs = sorted(p.stem for p in (tmp_path / "out" / split / "images").glob("*.png"))
            lbls = sorted(p.stem for p in (tmp_path / "out" / split / "labels").glob("*.txt"))
            assert imgs == lbls
            assert "render_0000" not in imgs

    def test_dataset_preparer_single_image_split(self, tmp_path):
        src = tmp_path / "src"
        src.mkdir()
        (src / "render_0000.png").write_bytes(b"img")
        (src / "render_0000.txt").write_text("0 0.5 0.5 0.2 0.2\n")

        prep = YOLODatasetPreparer(tmp_path / "out")
        _, stats = prep.prepare_dataset(src, train_split=0.8)
        assert stats["train_images"] == 1
        assert stats["val_images"] == 1

    def test_yolo_trainer_epoch_callback_and_auto_class_names(self, tmp_path):
        src = tmp_path / "src"
        src.mkdir()
        for i in range(2):
            (src / f"render_{i:04d}.png").write_bytes(b"img")
            (src / f"render_{i:04d}.txt").write_text("0 0.5 0.5 0.2 0.2\n")

        progress_updates = []
        cfg = YOLOTrainingConfig(epochs=2, batch_size=2, device="cpu")
        trainer = YOLOTrainer(
            config=cfg,
            output_dir=tmp_path / "run",
            progress_callback=lambda pct, msg: progress_updates.append((pct, msg)),
        )

        # Fake ultralytics model with add_callback & train
        class FakeYOLO:
            def __init__(self):
                self._cbs = {}

            def add_callback(self, event, fn):
                self._cbs[event] = fn

            def train(self, **kwargs):
                save_dir = Path(kwargs["project"]) / kwargs["name"]
                (save_dir / "weights").mkdir(parents=True, exist_ok=True)
                (save_dir / "weights" / "best.pt").write_bytes(b"pt")
                (save_dir / "weights" / "last.pt").write_bytes(b"pt")
                for ep in range(2):
                    self._cbs["on_fit_epoch_end"](SimpleNamespace(epoch=ep))
                return SimpleNamespace(
                    save_dir=str(save_dir),
                    results_dict={"metrics/mAP50(B)": 0.9},
                    best_epoch=1,
                )

        trainer._prepare_dataset(src)
        trainer.model = FakeYOLO()
        res = trainer._execute_training("proj")
        out = trainer._create_training_result(res, time.time(), success=True)

        assert out.success is True
        assert out.epochs_completed == 2
        assert out.class_names == ["class_0"]
        assert any(pct == 60 for pct, _ in progress_updates)
        assert any(pct == 90 for pct, _ in progress_updates)

    def test_blender_render_config_preserves_isolation_fields(self):
        cfg = BlenderRenderConfig(
            num_renders=10, isolation=False, base_part="housing", isolation_full_frac=0.5
        )
        assert cfg.isolation is False
        assert cfg.base_part == "housing"
        assert cfg.isolation_full_frac == 0.5

    def test_blender_runner_mesh_geometry_sets_import_env(self, tmp_path, monkeypatch):
        captured = {}

        def fake_exec(self, cmd, output_dir, num_renders, env=None):
            captured["cmd"] = cmd
            captured["env"] = env
            from app.blender.config import BlenderExecutionResult

            return BlenderExecutionResult(
                success=True, output_dir=output_dir, images_generated=2, labels_generated=2
            )

        monkeypatch.setattr(BlenderRunner, "_execute_blender", fake_exec)
        runner = BlenderRunner(blender_path="/usr/bin/blender")
        mesh = tmp_path / "part.obj"
        mesh.write_text("# obj")
        res = runner.render_mesh_geometry(str(mesh), str(tmp_path / "out"), BlenderRenderConfig())
        assert res.success is True
        assert captured["env"]["VFORGE_IMPORT_MESH_PATH"] == str(mesh)
        assert str(mesh) not in captured["cmd"]

    def test_storage_sanitization_and_project_delete_cleans_artifacts(
        self, client, auth_headers, db, test_project, tmp_path, monkeypatch
    ):
        sanitized = sanitize_download_filename('../../evil"\r\n.blend')
        assert sanitized == "_.._evil_.blend"
        assert all(ch not in sanitized for ch in ('/', '\\', '"', '\r', '\n'))
        svc = StorageService(base_upload_dir=str(tmp_path / "up"))
        assert svc.validate_file_type(None) is False
        assert svc.validate_file_type("model.step") is True

        # Create dummy dataset & model dirs for test_project and verify delete cleans them
        from app.config import get_settings

        settings = get_settings()
        ds_dir = tmp_path / "datasets" / test_project["id"]
        mdl_dir = tmp_path / "models" / test_project["id"]
        ds_dir.mkdir(parents=True)
        mdl_dir.mkdir(parents=True)
        (ds_dir / "render_0000.png").write_bytes(b"png")
        (mdl_dir / "best.pt").write_bytes(b"pt")

        monkeypatch.setattr(settings, "DATASET_DIR", str(tmp_path / "datasets"))
        monkeypatch.setattr(settings, "MODEL_DIR", str(tmp_path / "models"))

        resp = client.delete(f"/api/v1/projects/{test_project['id']}", headers=auth_headers)
        assert resp.status_code == status.HTTP_204_NO_CONTENT
        assert not ds_dir.exists()
        assert not mdl_dir.exists()

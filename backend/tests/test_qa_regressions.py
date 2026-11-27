"""Regression tests for Phase 4 backend QA fixes."""
import uuid
from pathlib import Path
from unittest.mock import patch

import pytest
from fastapi import status
from sqlalchemy.exc import IntegrityError

from app.blender.class_map import parse_metadata_class_map
from app.config import Settings
from app.models.training_job import TrainingJob
from app.training.config import YOLOModelSize, YOLOTrainingConfig
from app.workers.tasks import get_user_webhook_urls


class TestConfigExtraEnvKeys:
    def test_settings_ignores_extra_env_keys(self, tmp_path):
        env_file = tmp_path / ".env"
        env_file.write_text(
            "BLENDER_PATH=/Applications/Blender.app/Contents/MacOS/Blender\n"
            "BLENDER_SCRIPTS_DIR=../blender\n"
            "RATE_LIMIT_PER_MINUTE=600\n"
            "EXTRA_UNRELATED_KEY=hello\n"
        )
        cfg = Settings(_env_file=str(env_file))
        assert cfg.API_PREFIX == "/api/v1"


class TestTrainModelAliases:
    @pytest.mark.parametrize(
        "raw,expected",
        [
            ("yolov8n", YOLOModelSize.NANO),
            ("yolov8s", YOLOModelSize.SMALL),
            ("yolov8m", YOLOModelSize.MEDIUM),
            ("yolov8l", YOLOModelSize.LARGE),
            ("yolov8x", YOLOModelSize.XLARGE),
            ("yolo11n", YOLOModelSize.NANO),
            ("yolo11s.pt", YOLOModelSize.SMALL),
            ("yolo11m-seg.pt", YOLOModelSize.MEDIUM),
            ("nano", YOLOModelSize.NANO),
            ("SMALL", YOLOModelSize.SMALL),
            ("med", YOLOModelSize.MEDIUM),
        ],
    )
    def test_yolo_training_config_normalizes_aliases(self, raw, expected):
        cfg = YOLOTrainingConfig(model=raw)
        assert cfg.model == expected

    @patch("app.workers.tasks.train_yolo_model.delay")
    def test_create_train_job_accepts_flutter_model_alias(
        self, mock_delay, client, auth_headers, test_project
    ):
        mock_delay.return_value.id = "mock-train-task"
        resp = client.post(
            "/api/v1/jobs/",
            json={
                "project_id": test_project["id"],
                "job_type": "train",
                "config": {"model": "yolov8n", "epochs": 5, "imgsz": 320},
            },
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_201_CREATED
        assert resp.json()["config_json"]["model"] == "yolo11n-seg.pt"

    def test_create_train_job_rejects_unknown_model_name(
        self, client, auth_headers, test_project
    ):
        resp = client.post(
            "/api/v1/jobs/",
            json={
                "project_id": test_project["id"],
                "job_type": "train",
                "config": {"model": "not-a-real-model", "epochs": 5},
            },
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT


class TestClassMapAndProjectValidation:
    @pytest.mark.parametrize(
        "bad_map",
        [
            {"bolt": -1},
            {"bolt": True},
            {"bolt": 999999},
            {"object_to_class": {}},
            {"object_to_class": {"bolt": -2}, "class_names": ["bolt"]},
            {"object_to_class": {"bolt": 0}, "class_names": "not_a_list"},
            {"object_to_class": {"bolt": 0}, "class_names": [""]},
        ],
    )
    def test_patch_project_rejects_malformed_class_map_with_422(
        self, client, auth_headers, test_project, bad_map
    ):
        resp = client.patch(
            f"/api/v1/projects/{test_project['id']}",
            json={"class_map": bad_map},
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    def test_parse_metadata_class_map_rejects_negative_index(self):
        with pytest.raises(ValueError):
            parse_metadata_class_map({"class_map": {"bolt": -1}})

    def test_upload_rejects_whitespace_only_name(self, client, auth_headers):
        resp = client.post(
            "/api/v1/projects/upload",
            files={"file": ("part.obj", b"v 0 0 0\n", "application/octet-stream")},
            data={"name": "   "},
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT


class TestModelsNullSafety:
    def test_list_models_and_export_handle_null_model_paths(
        self, client, auth_headers, db, test_project, tmp_path, monkeypatch
    ):
        from app.training.runner import YOLOTrainer

        last_pt = tmp_path / "last.pt"
        last_pt.write_bytes(b"last-weights")
        exported_onnx = tmp_path / "model.onnx"
        exported_onnx.write_bytes(b"onnx-data")

        # Job 1: model_path is None (only best_model_path present) -> list must not 500
        job1 = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            status="SUCCESS",
            progress=100,
            stage="train",
            config_json={"epochs": 1},
            metrics_json={
                "model_path": None,
                "best_model_path": str(last_pt),
                "model_size": None,
                "num_classes": None,
                "epochs_completed": None,
                "training_time_seconds": None,
            },
        )
        # Job 2: best_model_path is None (only model_path present) -> export falls back to model_path
        job2 = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            status="SUCCESS",
            progress=100,
            stage="train",
            config_json={"epochs": 1},
            metrics_json={
                "model_path": str(last_pt),
                "best_model_path": None,
                "output_dir": str(tmp_path),
            },
        )
        db.add_all([job1, job2])
        db.commit()

        list_resp = client.get("/api/v1/models/", headers=auth_headers)
        assert list_resp.status_code == status.HTTP_200_OK
        assert list_resp.json()["total"] == 2

        monkeypatch.setattr(
            YOLOTrainer, "export_model", lambda self, model_path, format, **kw: Path(exported_onnx)
        )
        exp_resp = client.post(
            f"/api/v1/models/{job2.id}/export",
            json={"format": "onnx", "imgsz": 640},
            headers=auth_headers,
        )
        assert exp_resp.status_code == status.HTTP_200_OK
        assert exp_resp.json()["success"] is True


class TestMonitoringAndTasksRegressions:
    def test_monitoring_health_uses_settings(self, client, monkeypatch):
        from app.config import settings

        monkeypatch.setattr(settings, "APP_NAME", "Custom VisionForge")
        monkeypatch.setattr(settings, "APP_VERSION", "9.9.9")
        resp = client.get("/api/v1/monitoring/health")
        assert resp.status_code == status.HTTP_200_OK
        body = resp.json()
        assert body["service"] == "Custom VisionForge"
        assert body["version"] == "9.9.9"

    def test_get_user_webhook_urls_accepts_string_uuid(
        self, client, auth_headers, db, test_project
    ):
        add = client.post(
            "/api/v1/webhooks/",
            json={"url": "https://example.com/str-uuid-hook"},
            headers=auth_headers,
        )
        assert add.status_code == status.HTTP_201_CREATED
        db.expire_all()
        # Passing raw string UUID (as Celery tasks do) must work on SQLite & Postgres
        urls = get_user_webhook_urls(db, str(test_project["id"]))
        assert urls == ["https://example.com/str-uuid-hook"]

    def test_register_integrity_error_returns_400(self, client, monkeypatch):
        from app.api import auth as auth_api

        def boom(*args, **kwargs):
            raise IntegrityError("INSERT", {}, Exception("duplicate key"))

        monkeypatch.setattr(auth_api, "create_user", boom)
        resp = client.post(
            "/api/v1/auth/register",
            json={
                "email": "race@example.com",
                "password": "Password123!",
                "full_name": "Race User",
            },
        )
        assert resp.status_code == status.HTTP_400_BAD_REQUEST
        assert "already registered" in resp.json()["detail"].lower()

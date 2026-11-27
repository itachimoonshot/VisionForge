"""Regression tests for hardened real-pipeline fixes."""
import asyncio
import sys
import uuid
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import status

from app.api.jobs import _format_sse_event
from app.blender.runner import BlenderRunner
from app.models.training_job import TrainingJob
from app.services.storage import storage_service
from app.services.webhooks import WebhookService
from app.training.config import YOLOTrainingConfig
from app.training.runner import YOLOTrainer
from app.workers.tasks import (
    is_job_cancelled,
    render_synthetic_data,
    send_webhook_notification,
    train_yolo_model,
)


class TestEmptyUploadRejection:
    def test_empty_file_upload_rejected_with_400_and_cleans_disk(
        self, client, auth_headers, tmp_path, monkeypatch
    ):
        upload_root = tmp_path / "uploads"
        upload_root.mkdir()
        monkeypatch.setattr(storage_service, "base_upload_dir", upload_root)

        resp = client.post(
            "/api/v1/projects/upload",
            files={"file": ("empty.obj", b"", "application/octet-stream")},
            data={"name": "Empty Upload"},
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_400_BAD_REQUEST
        assert "empty" in resp.json()["detail"].lower()
        # No 0-byte file or leftover user/project directories should remain
        assert list(upload_root.rglob("*")) == []


class TestMidExecutionCancellation:
    def test_blender_runner_terminates_subprocess_on_cancel(self, tmp_path):
        # Launch a tiny Python subprocess that prints multiple lines and sleeps
        script = (
            "import sys, time\n"
            "for i in range(1, 20):\n"
            "    print(f'Rendering image {i}/20', flush=True)\n"
            "    time.sleep(0.2)\n"
        )
        checks = {"count": 0}

        def cancel_after_two():
            checks["count"] += 1
            return checks["count"] >= 2

        runner = BlenderRunner(blender_path=sys.executable, cancel_check=cancel_after_two)
        res = runner._execute_blender(
            [sys.executable, "-c", script],
            output_dir=str(tmp_path),
            num_renders=20,
        )
        assert res.success is False
        assert res.error_message == "Job cancelled"
        assert res.images_generated < 20

    @pytest.mark.skipif(sys.platform == "win32", reason="POSIX process-group test")
    def test_blender_runner_kills_wrapper_grandchild_process_group(self, tmp_path):
        """Mimics Homebrew's non-exec bash wrapper around Blender and ensures grandchild dies too."""
        import os
        import time

        pid_file = tmp_path / "child.pid"
        child_py = tmp_path / "child.py"
        child_py.write_text(
            "import os, pathlib, sys, time\n"
            f"pathlib.Path({str(pid_file)!r}).write_text(str(os.getpid()))\n"
            "for i in range(1, 30):\n"
            "    print(f'Rendering image {i}/30', flush=True)\n"
            "    time.sleep(0.2)\n"
        )
        wrapper = tmp_path / "blender_wrapper.sh"
        wrapper.write_text(
            f"#!/bin/sh\n\"{sys.executable}\" \"{child_py}\"\n"
        )
        wrapper.chmod(0o755)

        checks = {"count": 0}

        def cancel_after_two():
            checks["count"] += 1
            return checks["count"] >= 2

        runner = BlenderRunner(blender_path=str(wrapper), cancel_check=cancel_after_two)
        res = runner._execute_blender([str(wrapper)], output_dir=str(tmp_path), num_renders=30)
        assert res.success is False
        assert res.error_message == "Job cancelled"
        assert pid_file.exists()

        child_pid = int(pid_file.read_text().strip())
        # Give OS a tiny moment to reap the killed grandchild
        deadline = time.time() + 2.0
        alive = True
        while time.time() < deadline:
            try:
                os.kill(child_pid, 0)
                time.sleep(0.05)
            except ProcessLookupError:
                alive = False
                break
        assert alive is False, f"Wrapper grandchild PID {child_pid} was orphaned!"

    def test_yolo_trainer_stops_at_epoch_boundary_when_cancelled(self, tmp_path):
        src = tmp_path / "src"
        src.mkdir()
        for i in range(2):
            (src / f"render_{i:04d}.png").write_bytes(b"img")
            (src / f"render_{i:04d}.txt").write_text("0 0.5 0.5 0.2 0.2\n")

        epochs_run = []
        progress_updates = []

        class FakeYOLO:
            def __init__(self):
                self._cbs = {}

            def add_callback(self, event, fn):
                self._cbs[event] = fn

            def train(self, **kwargs):
                for ep in range(5):
                    trainer_obj = SimpleNamespace(epoch=ep, stop=False)
                    epochs_run.append(ep)
                    self._cbs["on_fit_epoch_end"](trainer_obj)
                    if trainer_obj.stop:
                        break
                return SimpleNamespace(save_dir=str(tmp_path / "run"), results_dict={})

        cfg = YOLOTrainingConfig(epochs=5, batch_size=2, device="cpu")
        # Cancel after epoch 1 completes
        trainer = YOLOTrainer(
            config=cfg,
            output_dir=tmp_path / "out",
            progress_callback=lambda p, m: progress_updates.append((p, m)),
            cancel_check=lambda: len(epochs_run) >= 1,
        )
        trainer._initialize_model = lambda: setattr(trainer, "model", FakeYOLO())
        res = trainer.train(src, project_name="cancel_test")

        assert res.success is False
        assert res.error_message == "Job cancelled"
        assert epochs_run == [0]
        assert not any(p == 100 for p, _ in progress_updates)

    def test_precancelled_render_and_train_tasks_abort_before_work(self, db, test_project):
        project_id = test_project["id"]
        render_job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(project_id),
            stage="render",
            status="CANCELLED",
            progress=0,
            config_json={},
        )
        train_job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(project_id),
            stage="train",
            status="CANCELLED",
            progress=0,
            config_json={},
        )
        db.add_all([render_job, train_job])
        db.commit()

        assert is_job_cancelled(db, str(render_job.id)) is True
        assert is_job_cancelled(db, str(uuid.uuid4())) is True

        render_synthetic_data._db = db
        train_yolo_model._db = db
        try:
            r_res = render_synthetic_data.run(project_id, str(render_job.id), {})
            t_res = train_yolo_model.run(project_id, str(train_job.id), {})
        finally:
            render_synthetic_data._db = None
            train_yolo_model._db = None

        assert r_res == {"status": "cancelled"}
        assert t_res == {"status": "cancelled"}


class TestTFLiteExportAndDownloadHardening:
    def test_export_model_resolves_tflite_file_from_saved_model_dir(self, tmp_path, monkeypatch):
        saved_dir = tmp_path / "best_saved_model"
        saved_dir.mkdir()
        tflite_file = saved_dir / "best_float32.tflite"
        tflite_file.write_bytes(b"TFL3fake")

        class FakeYOLO:
            def __init__(self, _path):
                pass

            def export(self, format="tflite", **kwargs):
                return str(saved_dir)

        import ultralytics

        monkeypatch.setattr(ultralytics, "YOLO", FakeYOLO)
        trainer = YOLOTrainer(config=None, output_dir=tmp_path)
        resolved = trainer.export_model(tmp_path / "best.pt", format="tflite", imgsz=320)
        assert resolved == tflite_file

    def test_download_tflite_resolves_file_when_directory_recorded(
        self, client, auth_headers, db, test_project, tmp_path
    ):
        saved_dir = tmp_path / "best_saved_model"
        saved_dir.mkdir()
        tflite_file = saved_dir / "best_float32.tflite"
        tflite_file.write_bytes(b"TFL3binarypayload")

        job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            status="SUCCESS",
            progress=100,
            stage="train",
            config_json={"epochs": 1},
            metrics_json={
                "output_dir": str(tmp_path),
                "exports": {"tflite": str(saved_dir)},
            },
        )
        db.add(job)
        db.commit()

        dl = client.get(
            f"/api/v1/models/{job.id}/export/tflite/download",
            headers=auth_headers,
        )
        assert dl.status_code == status.HTTP_200_OK
        assert dl.content == b"TFL3binarypayload"
        assert dl.headers["content-type"] == "application/octet-stream"


class TestWebhookAndSSESerialization:
    def test_webhook_sanitizes_non_json_native_values(self, monkeypatch):
        posted = {}

        class FakeResp:
            status_code = 200

        class FakeClient:
            def __init__(self, *args, **kwargs):
                pass

            async def __aenter__(self):
                return self

            async def __aexit__(self, *args):
                return False

            async def post(self, url, json=None, headers=None):
                posted["url"] = url
                posted["json"] = json
                return FakeResp()

        import httpx

        monkeypatch.setattr(httpx, "AsyncClient", FakeClient)
        svc = WebhookService()
        ok = asyncio.run(
            svc.send_webhook(
                webhook_url="http://127.0.0.1:9999/hook",
                event_type="job.success",
                payload={
                    "output_dir": Path("/tmp/model"),
                    "job_id": uuid.uuid4(),
                    "when": datetime(2026, 1, 1, 12, 0, 0),
                },
            )
        )
        assert ok is True
        assert posted["json"]["data"]["output_dir"] == "/tmp/model"

    def test_send_webhook_notification_works_inside_running_event_loop(
        self, client, auth_headers, db, test_project
    ):
        client.post(
            "/api/v1/webhooks/",
            json={"url": "http://127.0.0.1:9999/loop-hook"},
            headers=auth_headers,
        )
        job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            stage="train",
            status="SUCCESS",
            progress=100,
            config_json={},
        )
        db.add(job)
        db.commit()

        mock_notify = AsyncMock(return_value={"http://127.0.0.1:9999/loop-hook": True})

        async def _call_from_running_loop():
            with patch("app.workers.tasks.webhook_service.notify_job_completed", new=mock_notify):
                send_webhook_notification(
                    db=db,
                    job_id=str(job.id),
                    job_type="train",
                    status="SUCCESS",
                    result_data={"path": Path("/tmp/x")},
                )

        asyncio.run(_call_from_running_loop())
        mock_notify.assert_awaited_once()

    def test_sse_format_handles_non_primitive_values(self):
        evt = _format_sse_event(
            "progress",
            {"id": uuid.uuid4(), "path": Path("/tmp/out"), "ts": datetime(2026, 1, 1)},
        )
        assert evt.startswith("event: progress\ndata: ")
        assert "/tmp/out" in evt

"""Tests for model management, export, and class-name/label endpoints."""
import io
import uuid
import zipfile
from pathlib import Path

import pytest
from fastapi import status

from app.models.training_job import TrainingJob


@pytest.fixture
def successful_train_job(db, test_project):
    """A completed training job with recorded class names."""
    job = TrainingJob(
        id=uuid.uuid4(),
        project_id=uuid.UUID(test_project["id"]),
        status="SUCCESS",
        progress=100,
        stage="train",
        config_json={"epochs": 1},
        metrics_json={"class_names": ["rotor", "stator", "bolt_m4"]},
    )
    db.add(job)
    db.commit()
    return job


class TestModelClassNames:
    def test_get_class_names(self, client, auth_headers, successful_train_job):
        response = client.get(
            f"/api/v1/models/{successful_train_job.id}/class-names",
            headers=auth_headers,
        )

        assert response.status_code == status.HTTP_200_OK
        assert response.json()["class_names"] == ["rotor", "stator", "bolt_m4"]

    def test_get_labels_file(self, client, auth_headers, successful_train_job):
        response = client.get(
            f"/api/v1/models/{successful_train_job.id}/labels",
            headers=auth_headers,
        )

        assert response.status_code == status.HTTP_200_OK
        assert response.text.strip().split("\n") == ["rotor", "stator", "bolt_m4"]

    def test_class_names_404_for_unknown_model(self, client, auth_headers):
        response = client.get(
            f"/api/v1/models/{uuid.uuid4()}/class-names",
            headers=auth_headers,
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND

    def test_class_names_404_when_not_recorded(self, client, auth_headers, db, test_project):
        job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            status="SUCCESS",
            progress=100,
            stage="train",
            config_json={"epochs": 1},
            metrics_json={"model_path": "/x.pt"},
        )
        db.add(job)
        db.commit()

        response = client.get(
            f"/api/v1/models/{job.id}/class-names",
            headers=auth_headers,
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND


class TestModelsManagementAndExport:
    """Tests for model listing, details, weights download, export, and CoreML zipping."""

    @pytest.fixture
    def trained_model_job(self, db, test_project, tmp_path):
        weights_dir = tmp_path / "runs" / "proj" / "weights"
        weights_dir.mkdir(parents=True, exist_ok=True)
        best_pt = weights_dir / "best.pt"
        last_pt = weights_dir / "last.pt"
        best_pt.write_bytes(b"fake-best-weights")
        last_pt.write_bytes(b"fake-last-weights")

        job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            status="SUCCESS",
            progress=100,
            stage="train",
            config_json={"epochs": 5},
            metrics_json={
                "model_path": str(last_pt),
                "best_model_path": str(best_pt),
                "output_dir": str(tmp_path),
                "model_size": "yolo11n-seg.pt",
                "num_classes": 2,
                "class_names": ["bracket", "bolt"],
                "metrics": {"mAP50": 0.91, "precision": 0.88, "recall": 0.86},
                "epochs_completed": 5,
                "training_time_seconds": 42.5,
            },
        )
        db.add(job)
        db.commit()
        return job

    def test_list_and_get_model(self, client, auth_headers, trained_model_job):
        list_resp = client.get("/api/v1/models/", headers=auth_headers)
        assert list_resp.status_code == status.HTTP_200_OK
        assert list_resp.json()["total"] == 1
        assert list_resp.json()["models"][0]["id"] == str(trained_model_job.id)

        detail_resp = client.get(
            f"/api/v1/models/{trained_model_job.id}", headers=auth_headers
        )
        assert detail_resp.status_code == status.HTTP_200_OK
        assert detail_resp.json()["class_names"] == ["bracket", "bolt"]

    def test_download_weights_best_and_last(self, client, auth_headers, trained_model_job):
        best = client.get(
            f"/api/v1/models/{trained_model_job.id}/download?weights_type=best",
            headers=auth_headers,
        )
        assert best.status_code == status.HTTP_200_OK
        assert best.content == b"fake-best-weights"

        last = client.get(
            f"/api/v1/models/{trained_model_job.id}/download?weights_type=last",
            headers=auth_headers,
        )
        assert last.status_code == status.HTTP_200_OK
        assert last.content == b"fake-last-weights"

        bad = client.get(
            f"/api/v1/models/{trained_model_job.id}/download?weights_type=invalid",
            headers=auth_headers,
        )
        assert bad.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    def test_export_and_download_coreml_package_zip(
        self, client, auth_headers, trained_model_job, tmp_path, monkeypatch
    ):
        from app.training.runner import YOLOTrainer

        # Simulate Ultralytics producing a .mlpackage directory
        mlpkg = tmp_path / "runs" / "proj" / "weights" / "best.mlpackage"
        (mlpkg / "Data").mkdir(parents=True, exist_ok=True)
        (mlpkg / "Manifest.json").write_text('{"version": 1}')
        (mlpkg / "Data" / "weights.bin").write_bytes(b"\x01\x02\x03\x04")

        monkeypatch.setattr(
            YOLOTrainer, "export_model", lambda self, model_path, format, **kw: Path(mlpkg)
        )

        exp = client.post(
            f"/api/v1/models/{trained_model_job.id}/export",
            json={"format": "coreml", "imgsz": 640},
            headers=auth_headers,
        )
        assert exp.status_code == status.HTTP_200_OK
        assert exp.json()["success"] is True

        dl = client.get(
            f"/api/v1/models/{trained_model_job.id}/export/coreml/download",
            headers=auth_headers,
        )
        assert dl.status_code == status.HTTP_200_OK
        assert dl.headers["content-type"] == "application/zip"
        with zipfile.ZipFile(io.BytesIO(dl.content)) as zf:
            names = zf.namelist()
            assert "best.mlpackage/Manifest.json" in names
            assert "best.mlpackage/Data/weights.bin" in names

    def test_export_download_rejects_invalid_format_glob_injection(
        self, client, auth_headers, trained_model_job
    ):
        bad = client.get(
            f"/api/v1/models/{trained_model_job.id}/export/*pt*/download",
            headers=auth_headers,
        )
        assert bad.status_code == status.HTTP_400_BAD_REQUEST

        bad_post = client.post(
            f"/api/v1/models/{trained_model_job.id}/export",
            json={"format": "evil"},
            headers=auth_headers,
        )
        assert bad_post.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    def test_labels_returns_attachment_header(self, client, auth_headers, trained_model_job):
        resp = client.get(
            f"/api/v1/models/{trained_model_job.id}/labels", headers=auth_headers
        )
        assert resp.status_code == status.HTTP_200_OK
        assert "attachment" in resp.headers.get("content-disposition", "")
        assert resp.text.strip().splitlines() == ["bracket", "bolt"]

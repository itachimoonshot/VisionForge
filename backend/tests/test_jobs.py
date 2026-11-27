"""
Tests for job management endpoints.
"""
import uuid
import pytest
from fastapi import status
from unittest.mock import Mock, patch

from app.models.training_job import TrainingJob


class TestJobCreation:
    """Tests for job creation endpoint."""

    @patch("app.workers.tasks.echo_task.delay")
    def test_create_test_job(self, mock_task, client, auth_headers, test_project):
        """Test creating a test job."""
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {"message": "Test message"}
        }

        # Mock Celery task
        mock_task.return_value.id = "mock-task-id"

        response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_201_CREATED
        data = response.json()
        assert data["project_id"] == test_project["id"]
        assert data["stage"] == "test"
        assert data["status"] == "PENDING"
        assert data["progress"] == 0
        assert "id" in data

    @patch("app.workers.tasks.render_synthetic_data.delay")
    def test_create_render_job(self, mock_task, client, auth_headers, test_project):
        """Test creating a render job."""
        job_data = {
            "project_id": test_project["id"],
            "job_type": "render",
            "config": {"num_renders": 100}
        }

        mock_task.return_value.id = "mock-task-id"

        response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_201_CREATED
        assert response.json()["stage"] == "render"

    @patch("app.workers.tasks.train_yolo_model.delay")
    def test_create_train_job(self, mock_task, client, auth_headers, test_project):
        """Test creating a training job."""
        job_data = {
            "project_id": test_project["id"],
            "job_type": "train",
            "config": {"epochs": 50}
        }

        mock_task.return_value.id = "mock-task-id"

        response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_201_CREATED
        assert response.json()["stage"] == "train"

    def test_create_job_invalid_type(self, client, auth_headers, test_project):
        """Test creating job with invalid type fails."""
        job_data = {
            "project_id": test_project["id"],
            "job_type": "invalid_type",
            "config": {}
        }

        with patch("app.workers.tasks.echo_task.delay") as mock:
            mock.return_value.id = "mock-task-id"
            response = client.post(
                "/api/v1/jobs/",
                json=job_data,
                headers=auth_headers
            )

        assert response.status_code == status.HTTP_400_BAD_REQUEST
        assert "invalid job type" in response.json()["detail"].lower()

    def test_create_job_nonexistent_project(self, client, auth_headers):
        """Test creating job for non-existent project fails."""
        job_data = {
            "project_id": "00000000-0000-0000-0000-000000000000",
            "job_type": "test",
            "config": {}
        }

        response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND

    def test_create_job_without_auth(self, client, test_project):
        """Test creating job without authentication fails."""
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {}
        }

        response = client.post("/api/v1/jobs/", json=job_data)

        assert response.status_code == status.HTTP_401_UNAUTHORIZED


class TestJobList:
    """Tests for listing jobs."""

    def test_list_jobs_empty(self, client, auth_headers):
        """Test listing jobs when none exist."""
        response = client.get("/api/v1/jobs/", headers=auth_headers)

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert data["total"] == 0
        assert len(data["jobs"]) == 0

    @patch("app.workers.tasks.echo_task.delay")
    def test_list_jobs_with_data(self, mock_task, client, auth_headers, test_project):
        """Test listing jobs returns created jobs."""
        mock_task.return_value.id = "mock-task-id"

        # Create a job
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {}
        }
        create_response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )
        job_id = create_response.json()["id"]

        # List jobs
        response = client.get("/api/v1/jobs/", headers=auth_headers)

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert data["total"] == 1
        assert len(data["jobs"]) == 1
        assert data["jobs"][0]["id"] == job_id

    def test_list_jobs_pagination(self, client, auth_headers):
        """Test job list pagination."""
        response = client.get(
            "/api/v1/jobs/?page=1&page_size=10",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert "page" in data
        assert "page_size" in data
        assert "total_pages" in data

    @patch("app.workers.tasks.echo_task.delay")
    def test_list_jobs_filter_by_project(self, mock_task, client, auth_headers, test_project):
        """Test filtering jobs by project ID."""
        mock_task.return_value.id = "mock-task-id"

        # Create a job
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {}
        }
        client.post("/api/v1/jobs/", json=job_data, headers=auth_headers)

        # Filter by project
        response = client.get(
            f"/api/v1/jobs/?project_id={test_project['id']}",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert data["total"] == 1

    def test_list_jobs_without_auth(self, client):
        """Test listing jobs without authentication fails."""
        response = client.get("/api/v1/jobs/")

        assert response.status_code == status.HTTP_401_UNAUTHORIZED


class TestJobDetail:
    """Tests for getting job details."""

    @patch("app.workers.tasks.echo_task.delay")
    def test_get_job_success(self, mock_task, client, auth_headers, test_project):
        """Test getting job details by ID."""
        mock_task.return_value.id = "mock-task-id"

        # Create a job
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {"message": "test"}
        }
        create_response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )
        job_id = create_response.json()["id"]

        # Get job details
        response = client.get(
            f"/api/v1/jobs/{job_id}",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert data["id"] == job_id
        assert data["project_id"] == test_project["id"]

    def test_get_nonexistent_job(self, client, auth_headers):
        """Test getting non-existent job returns 404."""
        fake_id = "00000000-0000-0000-0000-000000000000"
        response = client.get(
            f"/api/v1/jobs/{fake_id}",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND

    def test_get_job_without_auth(self, client):
        """Test getting job without authentication fails."""
        fake_id = "00000000-0000-0000-0000-000000000000"
        response = client.get(f"/api/v1/jobs/{fake_id}")

        assert response.status_code == status.HTTP_401_UNAUTHORIZED


class TestJobCancellation:
    """Tests for job cancellation."""

    @patch("app.workers.tasks.echo_task.delay")
    def test_cancel_job_success(self, mock_task, client, auth_headers, test_project):
        """Test successful job cancellation."""
        mock_task.return_value.id = "mock-task-id"

        # Create a job
        job_data = {
            "project_id": test_project["id"],
            "job_type": "test",
            "config": {}
        }
        create_response = client.post(
            "/api/v1/jobs/",
            json=job_data,
            headers=auth_headers
        )
        job_id = create_response.json()["id"]

        # Cancel job
        response = client.delete(
            f"/api/v1/jobs/{job_id}",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_204_NO_CONTENT

        # Verify job is cancelled
        get_response = client.get(
            f"/api/v1/jobs/{job_id}",
            headers=auth_headers
        )
        assert get_response.json()["status"] == "CANCELLED"

    def test_cancel_nonexistent_job(self, client, auth_headers):
        """Test cancelling non-existent job."""
        fake_id = "00000000-0000-0000-0000-000000000000"
        response = client.delete(
            f"/api/v1/jobs/{fake_id}",
            headers=auth_headers
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND


class TestJobStream:
    """Tests for SSE job progress streaming."""

    @patch("app.workers.tasks.echo_task.delay")
    def test_stream_job_progress_terminal(self, mock_task, client, auth_headers, test_project, db):
        """Test SSE stream emits progress and stops on terminal status."""
        mock_task.return_value.id = "mock-task-id"

        create_response = client.post(
            "/api/v1/jobs/",
            json={
                "project_id": test_project["id"],
                "job_type": "test",
                "config": {},
            },
            headers=auth_headers,
        )
        job_id = create_response.json()["id"]

        job = db.query(TrainingJob).filter(TrainingJob.id == uuid.UUID(job_id)).first()
        job.status = "SUCCESS"
        job.progress = 100
        db.commit()

        with client.stream(
            "GET",
            f"/api/v1/jobs/{job_id}/stream",
            headers=auth_headers,
        ) as response:
            assert response.status_code == status.HTTP_200_OK
            assert response.headers["content-type"].startswith("text/event-stream")

            body = "".join(response.iter_text())
            assert "event: progress" in body
            assert '"status": "SUCCESS"' in body
            assert '"progress": 100' in body

    def test_stream_nonexistent_job(self, client, auth_headers):
        """Test streaming non-existent job returns 404."""
        fake_id = "00000000-0000-0000-0000-000000000000"
        response = client.get(
            f"/api/v1/jobs/{fake_id}/stream",
            headers=auth_headers,
        )

        assert response.status_code == status.HTTP_404_NOT_FOUND

    def test_stream_job_without_auth(self, client):
        """Test streaming job without authentication fails."""
        fake_id = "00000000-0000-0000-0000-000000000000"
        response = client.get(f"/api/v1/jobs/{fake_id}/stream")

        assert response.status_code == status.HTTP_401_UNAUTHORIZED


class TestJobFinalizationFixes:
    """Tests for up-front config validation, real Celery revoke, timestamps, and cancellation guard."""

    def test_create_render_job_rejects_invalid_config(self, client, auth_headers, test_project):
        resp = client.post(
            "/api/v1/jobs/",
            json={
                "project_id": test_project["id"],
                "job_type": "render",
                "config": {"num_renders": 0},
            },
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    def test_create_train_job_rejects_invalid_config(self, client, auth_headers, test_project):
        resp = client.post(
            "/api/v1/jobs/",
            json={
                "project_id": test_project["id"],
                "job_type": "train",
                "config": {"epochs": 0},
            },
            headers=auth_headers,
        )
        assert resp.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    @patch("app.api.jobs.celery_app.control.revoke")
    @patch("app.workers.tasks.echo_task.delay")
    def test_cancel_job_revokes_celery_task_and_blocks_recancel(
        self, mock_delay, mock_revoke, client, auth_headers, test_project
    ):
        mock_delay.return_value.id = "celery-task-123"
        created = client.post(
            "/api/v1/jobs/",
            json={"project_id": test_project["id"], "job_type": "test", "config": {}},
            headers=auth_headers,
        )
        job_id = created.json()["id"]

        resp = client.delete(f"/api/v1/jobs/{job_id}", headers=auth_headers)
        assert resp.status_code == status.HTTP_204_NO_CONTENT
        mock_revoke.assert_called_once_with("celery-task-123", terminate=True)

        # Cancelling an already-CANCELLED terminal job returns 400
        again = client.delete(f"/api/v1/jobs/{job_id}", headers=auth_headers)
        assert again.status_code == status.HTTP_400_BAD_REQUEST

    def test_update_job_status_populates_timestamps_errors_and_respects_cancelled(
        self, db, test_project
    ):
        from app.workers.tasks import update_job_status

        job = TrainingJob(
            id=uuid.uuid4(),
            project_id=uuid.UUID(test_project["id"]),
            stage="train",
            status="PENDING",
            progress=0,
            config_json={},
            metrics_json={"celery_task_id": "t-1"},
        )
        db.add(job)
        db.commit()

        # RUNNING sets started_at
        assert update_job_status(db, str(job.id), "RUNNING", progress=25) is True
        db.refresh(job)
        assert job.started_at is not None
        assert job.completed_at is None

        # FAILED sets completed_at and error_message
        assert (
            update_job_status(
                db, str(job.id), "FAILED", progress=0, result_data={"error": "boom"}
            )
            is True
        )
        db.refresh(job)
        assert job.completed_at is not None
        assert job.error_message == "boom"
        assert job.metrics_json["celery_task_id"] == "t-1"

        # CANCELLED cannot be overwritten by worker
        job.status = "CANCELLED"
        db.commit()
        assert update_job_status(db, str(job.id), "SUCCESS", progress=100) is False
        db.refresh(job)
        assert job.status == "CANCELLED"

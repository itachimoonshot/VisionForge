"""
Jobs API endpoints - Create and manage async training jobs.
"""
import asyncio
import json
import uuid
import math
from datetime import datetime
from typing import Optional
from fastapi import APIRouter, Depends, HTTPException, Request, status, Query
from fastapi.responses import StreamingResponse
from pydantic import ValidationError
from sqlalchemy.orm import Session, joinedload, sessionmaker
from sqlalchemy.orm.attributes import flag_modified
from sqlalchemy import func
from loguru import logger

from app.api.deps import get_db, get_current_active_user
from app.blender.config import BlenderRenderConfig
from app.celery_app import celery_app
from app.models.user import User
from app.models.assembly_project import AssemblyProject
from app.models.training_job import TrainingJob
from app.schemas.job import JobCreate, JobResponse, JobListResponse
from app.training.config import YOLOTrainingConfig
from app.workers.tasks import echo_task, render_synthetic_data, train_yolo_model

router = APIRouter()

TERMINAL_JOB_STATUSES = frozenset({"SUCCESS", "FAILED", "CANCELLED"})
SSE_POLL_INTERVAL_SECONDS = 1.5
SSE_KEEPALIVE_INTERVAL_TICKS = 10


def _format_sse_event(event: str, data: dict) -> str:
    return f"event: {event}\ndata: {json.dumps(data, default=str)}\n\n"


def _job_progress_payload(job: TrainingJob) -> dict:
    return {
        "id": str(job.id),
        "status": job.status,
        "progress": job.progress,
        "stage": job.stage,
        "metrics": job.metrics_json,
        "error_message": job.error_message,
    }


async def _job_event_generator(
    job_id: uuid.UUID, session_factory, request: Optional[Request] = None
):
    """Poll TrainingJob and yield SSE progress events until terminal state or disconnect."""
    last_snapshot: Optional[str] = None
    idle_ticks = 0

    while True:
        if request is not None and await request.is_disconnected():
            break

        db = session_factory()
        try:
            job = (
                db.query(TrainingJob)
                .options(joinedload(TrainingJob.project))
                .filter(TrainingJob.id == job_id)
                .first()
            )
            if not job:
                yield _format_sse_event("error", {"message": "Job not found"})
                break

            payload = _job_progress_payload(job)
            snapshot = json.dumps(payload, sort_keys=True, default=str)
            if snapshot != last_snapshot:
                yield _format_sse_event("progress", payload)
                last_snapshot = snapshot
                idle_ticks = 0
            else:
                idle_ticks += 1
                if idle_ticks >= SSE_KEEPALIVE_INTERVAL_TICKS:
                    yield ": keepalive\n\n"
                    idle_ticks = 0

            if job.status in TERMINAL_JOB_STATUSES:
                break
        finally:
            db.close()

        await asyncio.sleep(SSE_POLL_INTERVAL_SECONDS)


@router.post("/", response_model=JobResponse, status_code=status.HTTP_201_CREATED)
def create_job(
    job_data: JobCreate,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Create a new async job.

    Job types:
    - test: Simple echo task for testing
    - render: Generate synthetic data with Blender
    - train: Train YOLO model

    Args:
        job_data: Job creation data
        db: Database session
        current_user: Authenticated user

    Returns:
        Created job data

    Raises:
        HTTPException: If project not found or invalid job type
    """
    # Verify project exists and user owns it
    project = (
        db.query(AssemblyProject)
        .filter(AssemblyProject.id == job_data.project_id)
        .first()
    )

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to create jobs for this project",
        )

    valid_job_types = {"test", "render", "train"}
    if job_data.job_type not in valid_job_types:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Invalid job type: {job_data.job_type}. Valid types: test, render, train",
        )

    # Validate job config up front so invalid payloads fail fast with 422
    job_config = dict(job_data.config or {})
    if job_data.job_type == "render":
        try:
            BlenderRenderConfig(**job_config)
        except ValidationError as exc:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                detail=f"Invalid render configuration: {exc.errors()}",
            )
    elif job_data.job_type == "train":
        try:
            validated_train = YOLOTrainingConfig(**job_config)
            if "model" in job_config:
                job_config["model"] = validated_train.model.value
        except ValidationError as exc:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                detail=f"Invalid training configuration: {exc.errors()}",
            )

    # Create job in database
    job_id = uuid.uuid4()
    job = TrainingJob(
        id=job_id,
        project_id=job_data.project_id,
        stage=job_data.job_type,  # Store job_type in stage field
        status="PENDING",
        progress=0,
        config_json=job_config,
    )

    db.add(job)
    db.commit()
    db.refresh(job)

    # Dispatch appropriate Celery task
    try:
        if job_data.job_type == "test":
            task = echo_task.delay(
                message=job_config.get("message", "Hello from Celery!") if job_config else "Hello!",
                job_id=str(job_id),
            )
        elif job_data.job_type == "render":
            task = render_synthetic_data.delay(
                project_id=str(job_data.project_id),
                job_id=str(job_id),
                config=job_config,
            )
        elif job_data.job_type == "train":
            task = train_yolo_model.delay(
                project_id=str(job_data.project_id),
                job_id=str(job_id),
                config=job_config,
            )
        # Refresh and merge Celery task ID without clobbering concurrent worker updates
        db.refresh(job)
        merged_metrics = dict(job.metrics_json or {})
        merged_metrics["celery_task_id"] = task.id
        job.metrics_json = merged_metrics
        flag_modified(job, "metrics_json")
        db.commit()
        db.refresh(job)

        logger.info(
            f"Job {job_id} created: type={job_data.job_type}, celery_task={task.id}"
        )

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Failed to create Celery task: {e}")
        db.rollback()
        try:
            stale = db.query(TrainingJob).filter(TrainingJob.id == job_id).first()
            if stale:
                db.delete(stale)
                db.commit()
        except Exception as cleanup_exc:
            logger.warning(f"Failed to clean up job {job_id}: {cleanup_exc}")
            db.rollback()
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to create background task",
        )

    return job


@router.get("/", response_model=JobListResponse)
def list_jobs(
    page: int = Query(1, ge=1, description="Page number"),
    page_size: int = Query(10, ge=1, le=100, description="Items per page"),
    project_id: Optional[uuid.UUID] = Query(None, description="Filter by project ID"),
    status: Optional[str] = Query(None, description="Filter by status"),
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    List all jobs for the current user with pagination.

    Args:
        page: Page number
        page_size: Items per page
        project_id: Optional project ID filter
        status: Optional status filter
        db: Database session
        current_user: Authenticated user

    Returns:
        Paginated list of jobs
    """
    # Build query - filter by user through project relationship
    query = (
        db.query(TrainingJob)
        .join(AssemblyProject)
        .filter(AssemblyProject.user_id == current_user.id)
    )

    if project_id:
        query = query.filter(TrainingJob.project_id == project_id)

    if status:
        query = query.filter(TrainingJob.status == status)

    # Get total count
    total = query.count()

    # Calculate pagination
    offset = (page - 1) * page_size
    total_pages = math.ceil(total / page_size) if total > 0 else 1

    # Get jobs for current page
    jobs = (
        query.order_by(TrainingJob.created_at.desc())
        .offset(offset)
        .limit(page_size)
        .all()
    )

    return JobListResponse(
        jobs=jobs,
        total=total,
        page=page,
        page_size=page_size,
        total_pages=total_pages,
    )


@router.get("/{job_id}", response_model=JobResponse)
def get_job(
    job_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Get job details by ID.

    Args:
        job_id: UUID of the job
        db: Database session
        current_user: Authenticated user

    Returns:
        Job details

    Raises:
        HTTPException: If job not found or unauthorized
    """
    job = (
        db.query(TrainingJob)
        .options(joinedload(TrainingJob.project))
        .filter(TrainingJob.id == job_id)
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Job not found",
        )

    # Check ownership through project
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this job",
        )

    return job


def _get_owned_job_previews_dir(
    job_id: uuid.UUID, db: Session, current_user: User
):
    """Resolve the previews directory for a job the user owns, or raise."""
    from pathlib import Path
    from app.services.preview import PREVIEW_DIR_NAME

    job = (
        db.query(TrainingJob)
        .options(joinedload(TrainingJob.project))
        .filter(TrainingJob.id == job_id)
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Job not found",
        )

    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this job",
        )

    output_dir = (job.metrics_json or {}).get("output_dir")
    if not output_dir:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Job has no rendered output",
        )

    previews_dir = Path(output_dir) / PREVIEW_DIR_NAME
    if not previews_dir.is_dir():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="No previews available for this job",
        )

    return previews_dir


@router.get("/{job_id}/previews")
def list_job_previews(
    job_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    List annotated preview images for a render job.

    Previews show the rendered images with their auto-generated YOLO
    boxes drawn on, for visual verification of the dataset.
    """
    previews_dir = _get_owned_job_previews_dir(job_id, db, current_user)
    names = sorted(p.name for p in previews_dir.glob("*.png"))
    return {"job_id": str(job_id), "count": len(names), "previews": names}


@router.get("/{job_id}/previews/{filename}")
def get_job_preview(
    job_id: uuid.UUID,
    filename: str,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """Download a single annotated preview image."""
    from fastapi.responses import FileResponse
    from pathlib import Path

    # Reject anything that isn't a bare PNG filename (no path traversal)
    if Path(filename).name != filename or not filename.endswith(".png"):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail="Invalid preview filename",
        )

    previews_dir = _get_owned_job_previews_dir(job_id, db, current_user)
    path = previews_dir / filename
    if not path.is_file():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Preview not found",
        )

    return FileResponse(path=str(path), media_type="image/png", filename=filename)


@router.get("/{job_id}/stream")
async def stream_job_progress(
    job_id: uuid.UUID,
    request: Request,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Stream job progress via Server-Sent Events.

    Polls the TrainingJob record every 1-2 seconds and emits status,
    progress, metrics, and error_message until a terminal state is reached.
    """
    job = (
        db.query(TrainingJob)
        .options(joinedload(TrainingJob.project))
        .filter(TrainingJob.id == job_id)
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Job not found",
        )

    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this job",
        )

    session_factory = sessionmaker(bind=db.get_bind())

    return StreamingResponse(
        _job_event_generator(job_id, session_factory, request=request),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


@router.delete("/{job_id}", status_code=status.HTTP_204_NO_CONTENT)
def cancel_job(
    job_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Cancel a pending or running job and revoke its Celery task.

    Raises:
        HTTPException: If job not found, unauthorized, or already in a terminal state
    """
    job = (
        db.query(TrainingJob)
        .options(joinedload(TrainingJob.project))
        .filter(TrainingJob.id == job_id)
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Job not found",
        )

    # Check ownership through project
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to cancel this job",
        )

    if job.status in TERMINAL_JOB_STATUSES:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Cannot cancel job in {job.status} state",
        )

    celery_task_id = (job.metrics_json or {}).get("celery_task_id")
    if celery_task_id:
        try:
            celery_app.control.revoke(celery_task_id, terminate=True)
        except Exception as exc:
            logger.warning(f"Failed to revoke Celery task {celery_task_id}: {exc}")

    job.status = "CANCELLED"
    job.completed_at = datetime.utcnow()
    db.commit()

    logger.info(f"Job cancelled: {job_id} (celery_task={celery_task_id})")

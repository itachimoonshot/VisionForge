"""
Celery tasks for async job processing.
"""
import os
import json
import time
import asyncio
import concurrent.futures
from datetime import datetime
from pathlib import Path
from typing import Dict, Any, List, Optional
from celery import Task
from loguru import logger
from sqlalchemy.orm import Session
from sqlalchemy.orm.attributes import flag_modified
from uuid import UUID

from app.celery_app import celery_app
from app.database import SessionLocal
from app.models.training_job import TrainingJob
from app.models.assembly_project import AssemblyProject
from app.models.part_feature import PartFeature, FEATURE_CLASS_ORDER
from app.models.user import User
from app.blender.runner import BlenderRunner
from app.blender.config import BlenderRenderConfig, get_blender_path
from app.services.webhooks import webhook_service
from app.services.storage import STEP_EXTENSIONS, MESH_EXTENSIONS
from app.services.step_parser import STEPParser
from app.config import get_settings


class DatabaseTask(Task):
    """Base task with database session support."""

    _db: Session = None

    @property
    def db(self) -> Session:
        if self._db is None:
            self._db = SessionLocal()
        return self._db

    def after_return(self, *args, **kwargs):
        """Close database session after task completion."""
        if self._db is not None:
            self._db.close()
            self._db = None


def _to_uuid(value) -> UUID:
    """Coerce string or UUID into a UUID instance for portable ORM queries."""
    return value if isinstance(value, UUID) else UUID(str(value))


def get_user_webhook_urls(db: Session, project_id: str) -> List[str]:
    """
    Get webhook URLs for a project's user.

    Args:
        db: Database session
        project_id: UUID of the project

    Returns:
        List of webhook URLs
    """
    project = db.query(AssemblyProject).filter(
        AssemblyProject.id == _to_uuid(project_id)
    ).first()

    if not project:
        return []

    user = db.query(User).filter(User.id == project.user_id).first()
    if not user or not user.webhook_urls or not isinstance(user.webhook_urls, list):
        return []

    urls: List[str] = []
    for item in user.webhook_urls:
        if isinstance(item, str) and item.strip():
            urls.append(item.strip())
        elif isinstance(item, dict) and item.get("url"):
            urls.append(str(item["url"]).strip())
    return urls


def _run_async(coro):
    """Run an async coroutine safely from sync Celery tasks even if a loop is active."""
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        return asyncio.run(coro)
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        return pool.submit(asyncio.run, coro).result()


def is_job_cancelled(db: Session, job_id: str) -> bool:
    """Return True if the job has been marked CANCELLED or deleted in the database."""
    try:
        uid = _to_uuid(job_id)
        job = db.query(TrainingJob).filter(TrainingJob.id == uid).first()
        if not job:
            return True
        db.refresh(job)
        return job.status == "CANCELLED"
    except Exception as exc:
        logger.debug(f"Could not check cancellation state for job {job_id}: {exc}")
        return False


def send_webhook_notification(
    db: Session,
    job_id: str,
    job_type: str,
    status: str,
    result_data: Dict[str, Any] = None,
    error_message: str = None
):
    """
    Send webhook notification for job completion.

    Args:
        db: Database session
        job_id: UUID of the job
        job_type: Type of job (render, train, etc.)
        status: Job status (SUCCESS, FAILED)
        result_data: Optional result data
        error_message: Optional error message
    """
    try:
        # Get job to find project
        job = db.query(TrainingJob).filter(TrainingJob.id == _to_uuid(job_id)).first()
        if not job:
            return

        # Get webhook URLs from user
        webhook_urls = get_user_webhook_urls(db, str(job.project_id))

        if not webhook_urls:
            logger.debug(f"No webhook URLs configured for job {job_id}")
            return

        # Send webhook notifications asynchronously (safe whether or not an event loop is running)
        _run_async(
            webhook_service.notify_job_completed(
                webhook_urls=webhook_urls,
                job_id=str(job_id),
                job_type=job_type,
                status=status,
                result_data=result_data,
                error_message=error_message
            )
        )

        logger.info(f"Webhook notifications sent for job {job_id} to {len(webhook_urls)} URLs")

    except Exception as e:
        # Don't fail the task if webhook fails
        logger.error(f"Error sending webhook notification for job {job_id}: {e}")


TERMINAL_STATUSES = frozenset({"SUCCESS", "FAILED", "CANCELLED"})


def update_job_status(
    db: Session,
    job_id: str,
    status: str,
    progress: int = None,
    result_data: Dict[str, Any] = None,
    error_message: Optional[str] = None,
) -> bool:
    """
    Update job status, timestamps, error_message, and metrics in database.

    Does not overwrite a job that has already been marked CANCELLED.

    Returns:
        True if updated, False if job was missing or already CANCELLED.
    """
    uid = UUID(job_id) if isinstance(job_id, str) else job_id
    job = db.query(TrainingJob).filter(TrainingJob.id == uid).first()
    if not job:
        return False

    # Refresh to see concurrent API cancellation
    db.refresh(job)
    if job.status == "CANCELLED" and status != "CANCELLED":
        logger.info(f"Job {job_id} is CANCELLED; ignoring status update to {status}")
        return False

    now = datetime.utcnow()
    job.status = status
    if status == "RUNNING" and job.started_at is None:
        job.started_at = now
    if status in TERMINAL_STATUSES:
        job.completed_at = now

    if progress is not None:
        job.progress = progress

    if error_message is not None:
        job.error_message = str(error_message)
    elif status == "FAILED" and result_data and result_data.get("error"):
        job.error_message = str(result_data["error"])

    if result_data:
        # Merge result_data into metrics_json (preserving celery_task_id)
        merged = dict(job.metrics_json or {})
        merged.update(result_data)
        job.metrics_json = merged  # Assign new dict to trigger SQLAlchemy change detection
        flag_modified(job, "metrics_json")

    db.commit()
    logger.info(f"Job {job_id} status updated: {status} (progress: {progress}%)")
    return True


def resolve_training_class_names(
    config: Dict[str, Any],
    render_metrics: Optional[Dict[str, Any]],
    features: Optional[list] = None,
) -> tuple:
    """
    Resolve class names for a training run.

    Priority: explicit job config > render job output > STEP part features.
    The render job's class_names match the YOLO label indices it generated,
    so they take priority for .blend datasets.

    Returns:
        (class_names or None, source) where source is one of
        'config', 'render_job', 'part_features', or 'none'.
    """
    if config.get("class_names"):
        return list(config["class_names"]), "config"

    if render_metrics and render_metrics.get("class_names"):
        return list(render_metrics["class_names"]), "render_job"

    if features:
        present_indices = sorted({f.class_index for f in features})
        names = [
            FEATURE_CLASS_ORDER[i] for i in present_indices if i < len(FEATURE_CLASS_ORDER)
        ]
        if names:
            return names, "part_features"

    return None, "none"


@celery_app.task(bind=True, base=DatabaseTask, name="app.workers.tasks.echo_task")
def echo_task(self, message: str, job_id: str = None) -> Dict[str, Any]:
    """
    Simple echo task for testing Celery.

    Args:
        message: Message to echo back
        job_id: Optional job ID to update status

    Returns:
        Dict with echoed message and task info
    """
    logger.info(f"Echo task started: {message}")

    # Update job status if job_id provided
    if job_id:
        if not update_job_status(self.db, job_id, "RUNNING", progress=0):
            return {"status": "cancelled"}

    # Simulate work with progress updates
    for i in range(1, 6):
        time.sleep(1)
        progress = i * 20
        logger.info(f"Echo task progress: {progress}%")

        if job_id:
            if not update_job_status(self.db, job_id, "RUNNING", progress=progress):
                return {"status": "cancelled"}

    result = {
        "message": f"Echo: {message}",
        "task_id": self.request.id,
        "timestamp": time.time(),
    }

    # Mark job as complete
    if job_id:
        if not update_job_status(self.db, job_id, "SUCCESS", progress=100, result_data=result):
            return {"status": "cancelled"}

    logger.info(f"Echo task completed: {result}")
    return result


@celery_app.task(bind=True, base=DatabaseTask, name="app.workers.tasks.render_synthetic_data")
def render_synthetic_data(
    self, project_id: str, job_id: str, config: Dict[str, Any]
) -> Dict[str, Any]:
    """
    Render synthetic data using Blender.

    Args:
        project_id: UUID of the assembly project
        job_id: UUID of the training job
        config: Rendering configuration

    Returns:
        Dict with rendering results
    """
    logger.info(f"Rendering task started for project {project_id}")

    try:
        if not update_job_status(self.db, job_id, "RUNNING", progress=0):
            logger.info(f"Render job {job_id} already cancelled before start; aborting")
            return {"status": "cancelled"}

        project = self.db.query(AssemblyProject).filter(
            AssemblyProject.id == _to_uuid(project_id)
        ).first()
        if not project:
            error_msg = f"Project {project_id} not found"
            if update_job_status(self.db, job_id, "FAILED", result_data={"error": error_msg}, error_message=error_msg):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        if not os.path.exists(project.file_path):
            error_msg = f"Project file not found: {project.file_path}"
            if update_job_status(self.db, job_id, "FAILED", result_data={"error": error_msg}, error_message=error_msg):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        try:
            render_config = BlenderRenderConfig(**config)
        except Exception as e:
            error_msg = f"Invalid render configuration: {e}"
            if update_job_status(self.db, job_id, "FAILED", result_data={"error": error_msg}, error_message=error_msg):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        output_dir = (
            Path(get_settings().DATASET_DIR) / str(project_id) / f"render_{job_id}"
        ).resolve()
        output_dir.mkdir(parents=True, exist_ok=True)

        try:
            blender_path = get_blender_path()
        except FileNotFoundError as e:
            error_msg = f"Blender not found: {e}"
            if update_job_status(self.db, job_id, "FAILED", result_data={"error": error_msg}, error_message=error_msg):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        def _is_cancelled() -> bool:
            return is_job_cancelled(self.db, job_id)

        # ── Branch on file type ───────────────────────────────────────────────
        file_ext = Path(project.file_path).suffix.lower()
        is_step  = file_ext in STEP_EXTENSIONS
        is_mesh  = file_ext in MESH_EXTENSIONS

        if is_step:
            render_result, extra = _run_step_pipeline(
                db=self.db,
                project_id=project_id,
                job_id=job_id,
                file_path=project.file_path,
                output_dir=output_dir,
                render_config=render_config,
                blender_path=blender_path,
                project_metadata=project.metadata_json,
                cancel_check=_is_cancelled,
            )
        elif is_mesh:
            extra = {}

            def _progress(p: int):
                update_job_status(self.db, job_id, "RUNNING", progress=p)

            runner = BlenderRunner(
                blender_path=blender_path,
                progress_callback=_progress,
                cancel_check=_is_cancelled,
            )
            render_result = runner.render_mesh_geometry(
                mesh_file_path=project.file_path,
                output_dir=str(output_dir),
                config=render_config,
                project_metadata=project.metadata_json,
            )
            if render_result.class_names:
                extra["class_names"] = render_result.class_names
            if render_result.class_map_source:
                extra["class_map_source"] = render_result.class_map_source
        else:
            extra = {}

            def _progress(p: int):
                update_job_status(self.db, job_id, "RUNNING", progress=p)

            runner = BlenderRunner(
                blender_path=blender_path,
                progress_callback=_progress,
                cancel_check=_is_cancelled,
            )
            render_result = runner.render_synthetic_data(
                blend_file_path=project.file_path,
                output_dir=str(output_dir),
                config=render_config,
                project_id=UUID(project_id),
                job_id=UUID(job_id),
                project_metadata=project.metadata_json,
            )
            if render_result.class_names:
                extra["class_names"] = render_result.class_names
            if render_result.class_map_source:
                extra["class_map_source"] = render_result.class_map_source

        if _is_cancelled():
            logger.info(f"Render job {job_id} was cancelled; exiting cleanly")
            return {"status": "cancelled"}

        # ── Handle result ─────────────────────────────────────────────────────
        if render_result.success:
            # Annotated previews are a convenience — never fail the job on them
            try:
                from app.services.preview import generate_render_previews
                extra["preview_count"] = generate_render_previews(
                    render_result.output_dir,
                    class_names=extra.get("class_names"),
                )
            except Exception as exc:
                logger.warning(f"Preview generation failed: {exc}")

            result = {
                "project_id":      project_id,
                "output_dir":      render_result.output_dir,
                "images_generated": render_result.images_generated,
                "labels_generated": render_result.labels_generated,
                "status":          "completed",
                **extra,
            }
            if update_job_status(self.db, job_id, "SUCCESS", progress=100, result_data=result):
                logger.info(f"Rendering completed: {result}")
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="SUCCESS", result_data=result,
                )
            return result
        else:
            error_msg = render_result.error_message
            logger.error(f"Rendering failed: {error_msg}")
            if update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={
                    "error":       error_msg,
                    "blender_log": (render_result.blender_log or "")[-500:],
                },
            ):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="render",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg,
                    "images_generated": render_result.images_generated}

    except Exception as e:
        error_msg = f"Unexpected error during rendering: {e}"
        logger.exception(error_msg)
        if update_job_status(self.db, job_id, "FAILED", progress=0,
                             result_data={"error": error_msg}):
            send_webhook_notification(
                db=self.db, job_id=job_id, job_type="render",
                status="FAILED", error_message=error_msg,
            )
        return {"status": "failed", "error": error_msg}


def _run_step_parts_pipeline(
    db: Session,
    job_id: str,
    assembly,
    output_dir: Path,
    render_config: BlenderRenderConfig,
    blender_path: str,
    project_metadata: Optional[Dict[str, Any]],
    parts_dir: Path,
    cancel_check=None,
) -> tuple:
    """
    Part-name rendering for multi-component STEP assemblies (DAW-118):
    each named component is its own YOLO class. Class names come from the
    CAD assembly tree (Fusion 360 / SolidWorks / Inventor component names),
    overridable via project metadata class_map.
    """
    from app.blender.class_map import (
        auto_class_map,
        class_names_from_map,
        parse_metadata_class_map,
    )

    names = [c.name for c in assembly.components]

    parsed = parse_metadata_class_map(project_metadata)
    if parsed is not None and any(n in parsed[0] for n in names):
        obj_map, class_names = parsed
        source = "metadata"
        # Components missing from an explicit map are left unlabelled
        components = [c for c in assembly.components if c.name in obj_map]
    else:
        obj_map = auto_class_map(names)
        class_names = class_names_from_map(obj_map)
        source = "step_part_names"
        components = assembly.components

    manifest = {
        "parts": [
            {
                "name": c.name,
                "stl_path": c.stl_path,
                "class_index": obj_map[c.name],
            }
            for c in components
        ],
        "class_names": class_names,
        "source": source,
    }
    parts_json = parts_dir / "parts.json"
    parts_json.write_text(json.dumps(manifest, indent=2))

    logger.info(
        f"STEP part mode ({source}): {len(components)} components, "
        f"classes {class_names}"
    )
    update_job_status(db, job_id, "RUNNING", progress=20)

    def _progress(p: int):
        update_job_status(db, job_id, "RUNNING", progress=20 + int(p * 0.80))

    runner = BlenderRunner(
        blender_path=blender_path,
        progress_callback=_progress,
        cancel_check=cancel_check,
    )
    render_result = runner.render_step_parts(
        parts_json_path=str(parts_json),
        output_dir=str(output_dir),
        config=render_config,
    )

    extra = {
        "class_names":      class_names,
        "class_map_source": source,
        "components":       [c.name for c in components],
    }
    return render_result, extra


def _run_step_pipeline(
    db: Session,
    project_id: str,
    job_id: str,
    file_path: str,
    output_dir: Path,
    render_config: BlenderRenderConfig,
    blender_path: str,
    project_metadata: Optional[Dict[str, Any]] = None,
    cancel_check=None,
) -> tuple:
    """
    STEP rendering sub-pipeline (module-level so Celery serialisation is clean):
      0. Read assembly tree — ≥2 named components → part-name mode (DAW-118)
      1. Otherwise: parse STEP → features + STL
      2. Persist PartFeature records to DB
      3. Render with generic step_render_script.py

    Returns (BlenderExecutionResult, extra_result_dict).
    """
    from app.blender.config import BlenderExecutionResult as BER

    # ── Phase 0: assembly part names (DAW-118) ──────────────────────────
    update_job_status(db, job_id, "RUNNING", progress=3)

    from app.services.step_assembly import read_step_assembly

    parts_dir = output_dir / "step_parts"
    assembly = read_step_assembly(file_path, str(parts_dir))

    if cancel_check and cancel_check():
        return BER(
            success=False, output_dir=str(output_dir),
            images_generated=0, labels_generated=0,
            error_message="Job cancelled",
        ), {}

    if assembly.success and len(assembly.components) >= 2:
        return _run_step_parts_pipeline(
            db=db,
            job_id=job_id,
            assembly=assembly,
            output_dir=output_dir,
            render_config=render_config,
            blender_path=blender_path,
            project_metadata=project_metadata,
            parts_dir=parts_dir,
            cancel_check=cancel_check,
        )

    if assembly.success:
        logger.info(
            f"STEP has {len(assembly.components)} component(s); "
            f"using feature recognition for labels"
        )
    else:
        logger.warning(f"Assembly read unavailable: {assembly.error}")

    # ── Phase 1: feature recognition (5%) ───────────────────────────────
    update_job_status(db, job_id, "RUNNING", progress=5)

    parse_dir = output_dir / "step_parse"
    parse_dir.mkdir(parents=True, exist_ok=True)

    logger.info(f"Parsing STEP: {file_path}")
    parse_result = STEPParser().parse(file_path, str(parse_dir))

    if not parse_result.success:
        return BER(
            success=False, output_dir=str(output_dir),
            images_generated=0, labels_generated=0,
            error_message=f"STEP parse failed: {parse_result.error}",
        ), {}

    update_job_status(db, job_id, "RUNNING", progress=15)

    # ── Phase 2: persist features to DB (15→30%) ────────────────────────
    db.query(PartFeature).filter(
        PartFeature.project_id == UUID(project_id)
    ).delete()

    for feat in parse_result.features:
        db.add(PartFeature(
            project_id=UUID(project_id),
            feature_type=feat.feature_type,
            class_index=feat.class_index,
            center_x=feat.center_x,
            center_y=feat.center_y,
            center_z=feat.center_z,
            normal_x=feat.normal_x,
            normal_y=feat.normal_y,
            normal_z=feat.normal_z,
            radius=feat.radius,
            depth=feat.depth,
            width=feat.width,
            length=feat.length,
            properties_json=feat.properties,
        ))
    db.commit()
    logger.info(
        f"Saved {len(parse_result.features)} features "
        f"({parse_result.stats.get('by_type', {})})"
    )

    # Write features.json for the Blender script
    features_json = parse_dir / "features.json"
    features_json.write_text(json.dumps({
        "features":    [f.to_dict() for f in parse_result.features],
        "class_names": parse_result.class_names,
    }, indent=2))

    update_job_status(db, job_id, "RUNNING", progress=30)

    # ── Phase 3: render (30→100%) ────────────────────────────────────────
    def _progress(p: int):
        update_job_status(db, job_id, "RUNNING", progress=30 + int(p * 0.70))

    runner = BlenderRunner(
        blender_path=blender_path,
        progress_callback=_progress,
        cancel_check=cancel_check,
    )
    render_result = runner.render_step_geometry(
        stl_path=parse_result.stl_path,
        features_json_path=str(features_json),
        output_dir=str(output_dir),
        config=render_config,
    )

    extra = {
        "features_recognised": len(parse_result.features),
        "feature_types":       parse_result.stats.get("by_type", {}),
        "class_names":         parse_result.class_names,
        "stl_path":            parse_result.stl_path,
    }
    return render_result, extra


@celery_app.task(bind=True, base=DatabaseTask, name="app.workers.tasks.train_yolo_model")
def train_yolo_model(
    self, project_id: str, job_id: str, config: Dict[str, Any]
) -> Dict[str, Any]:
    """
    Train YOLO model on synthetic dataset.

    Args:
        project_id: UUID of the assembly project
        job_id: UUID of the training job
        config: Training configuration

    Returns:
        Dict with training results
    """
    logger.info(f"Training task started for project {project_id}")

    try:
        # Update job status (abort early if already cancelled or deleted)
        if not update_job_status(self.db, job_id, "RUNNING", progress=0):
            logger.info(f"Training job {job_id} already cancelled before start; aborting")
            return {"status": "cancelled"}

        # Get job from database to find dataset
        job_uid = _to_uuid(job_id)
        project_uid = _to_uuid(project_id)
        job = self.db.query(TrainingJob).filter(
            TrainingJob.id == job_uid
        ).first()

        if not job:
            error_msg = f"Job {job_id} not found"
            logger.error(error_msg)
            update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={"error": error_msg}
            )
            return {"status": "failed", "error": error_msg}

        # Find the rendering job to get dataset location
        # Look for the most recent successful render job for this project
        render_job = (
            self.db.query(TrainingJob)
            .filter(
                TrainingJob.project_id == project_uid,
                TrainingJob.stage == "render",
                TrainingJob.status == "SUCCESS"
            )
            .order_by(TrainingJob.created_at.desc())
            .first()
        )

        if not render_job or not render_job.metrics_json:
            error_msg = "No successful rendering found for this project. Please render dataset first."
            logger.error(error_msg)
            if update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={"error": error_msg},
                error_message=error_msg,
            ):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="train",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        # Get dataset directory from render job (stored in metrics_json)
        output_dir_val = render_job.metrics_json.get("output_dir")
        if not output_dir_val:
            error_msg = "Render job has no output_dir recorded"
            logger.error(error_msg)
            update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={"error": error_msg},
                error_message=error_msg,
            )
            send_webhook_notification(
                db=self.db, job_id=job_id, job_type="train",
                status="FAILED", error_message=error_msg,
            )
            return {"status": "failed", "error": error_msg}

        dataset_dir = Path(output_dir_val)
        if not dataset_dir.exists():
            error_msg = f"Dataset directory not found: {dataset_dir}"
            logger.error(error_msg)
            update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={"error": error_msg},
                error_message=error_msg,
            )
            send_webhook_notification(
                db=self.db, job_id=job_id, job_type="train",
                status="FAILED", error_message=error_msg,
            )
            return {"status": "failed", "error": error_msg}

        logger.info(f"Found dataset at: {dataset_dir}")

        features = (
            self.db.query(PartFeature)
            .filter(PartFeature.project_id == project_uid)
            .all()
        )
        class_names, source = resolve_training_class_names(
            config, render_job.metrics_json, features
        )
        if class_names:
            config = {**config, "class_names": class_names}
            logger.info(f"Using class names from {source}: {class_names}")
        else:
            logger.warning(
                f"No class names from config, render job, or PartFeatures for project "
                f"{project_id}; data.yaml will use auto-detected names"
            )

        # Validate training configuration
        try:
            from app.training.config import YOLOTrainingConfig
            training_config = YOLOTrainingConfig(**config)
        except Exception as e:
            error_msg = f"Invalid training configuration: {str(e)}"
            logger.error(error_msg)
            if update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={"error": error_msg},
                error_message=error_msg,
            ):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="train",
                    status="FAILED", error_message=error_msg,
                )
            return {"status": "failed", "error": error_msg}

        # Create output directory for trained models
        output_base = Path(get_settings().MODEL_DIR)
        output_dir = output_base / str(project_id) / f"train_{job_id}"
        output_dir.mkdir(parents=True, exist_ok=True)

        logger.info(f"Training config: {training_config}")
        logger.info(f"Output directory: {output_dir}")

        def _is_cancelled() -> bool:
            return is_job_cancelled(self.db, job_id)

        # Progress callback for real-time updates
        def progress_callback(progress: int, message: str):
            """Update job progress in database."""
            update_job_status(self.db, job_id, "RUNNING", progress=progress)
            logger.info(f"Training: {message} ({progress}%)")

        # Initialize YOLO trainer
        from app.training.runner import YOLOTrainer
        trainer = YOLOTrainer(
            config=training_config,
            output_dir=output_dir,
            progress_callback=progress_callback,
            cancel_check=_is_cancelled,
        )

        # Execute training
        logger.info(f"Starting YOLO training on dataset: {dataset_dir}")
        training_result = trainer.train(
            dataset_dir=dataset_dir,
            project_name=f"project_{project_id}"
        )

        if _is_cancelled():
            logger.info(f"Training job {job_id} was cancelled; exiting cleanly")
            return {"status": "cancelled"}

        # Handle training result
        if training_result.success:
            result = {
                "project_id": project_id,
                "model_path": training_result.model_path,
                "best_model_path": training_result.best_model_path,
                "output_dir": training_result.output_dir,
                "epochs_completed": training_result.epochs_completed,
                "best_epoch": training_result.best_epoch,
                "training_time_seconds": training_result.training_time_seconds,
                "model_size": training_result.model_size.value if training_result.model_size else "unknown",
                "num_classes": training_result.num_classes,
                "class_names": training_result.class_names,
                "metrics": training_result.final_metrics,
                "status": "completed",
            }

            if update_job_status(self.db, job_id, "SUCCESS", progress=100, result_data=result):
                logger.info(f"Training completed successfully: {result}")
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="train",
                    status="SUCCESS", result_data=result,
                )
            return result
        else:
            error_msg = training_result.error_message or "Training failed"
            logger.error(f"Training failed: {error_msg}")

            if update_job_status(
                self.db, job_id, "FAILED", progress=0,
                result_data={
                    "error": error_msg,
                    "training_log": training_result.training_log,
                    "epochs_completed": training_result.epochs_completed,
                },
                error_message=error_msg,
            ):
                send_webhook_notification(
                    db=self.db, job_id=job_id, job_type="train",
                    status="FAILED", error_message=error_msg,
                )
            return {
                "status": "failed",
                "error": error_msg,
                "epochs_completed": training_result.epochs_completed
            }

    except Exception as e:
        error_msg = f"Unexpected error during training: {str(e)}"
        logger.exception(error_msg)

        if update_job_status(
            self.db, job_id, "FAILED", progress=0,
            result_data={"error": error_msg},
            error_message=error_msg,
        ):
            send_webhook_notification(
                db=self.db, job_id=job_id, job_type="train",
                status="FAILED", error_message=error_msg,
            )
        return {"status": "failed", "error": error_msg}

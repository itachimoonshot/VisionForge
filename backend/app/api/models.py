"""
Models API endpoints - Manage trained YOLO models.
"""
import os
import tempfile
import uuid
import math
import zipfile
from pathlib import Path
from typing import Optional
from fastapi import APIRouter, Depends, HTTPException, status, Query
from fastapi.responses import FileResponse, PlainTextResponse
from starlette.background import BackgroundTask
from sqlalchemy.orm import Session
from sqlalchemy.orm.attributes import flag_modified
from loguru import logger

from app.api.deps import get_db, get_current_active_user
from app.models.user import User
from app.models.assembly_project import AssemblyProject
from app.models.training_job import TrainingJob
from app.schemas.model import (
    ModelResponse,
    ModelListResponse,
    ModelExportRequest,
    ModelExportResponse,
)
from app.training.runner import YOLOTrainer

router = APIRouter()

ALLOWED_EXPORT_FORMATS = frozenset({"onnx", "tflite", "coreml", "torchscript"})
_EXPORT_GLOB_PATTERNS = {
    "onnx": "*.onnx",
    "tflite": "*.tflite",
    "torchscript": "*.torchscript",
    "coreml": "*.mlpackage",
}


def _path_size_bytes(path: Path) -> int:
    if path.is_dir():
        return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())
    return path.stat().st_size


def _zip_directory_to_temp(directory: Path, prefix: str) -> str:
    tmp = tempfile.NamedTemporaryFile(suffix=".zip", delete=False, prefix=prefix)
    tmp_path = tmp.name
    tmp.close()
    try:
        with zipfile.ZipFile(tmp_path, "w", zipfile.ZIP_DEFLATED) as zf:
            for item in sorted(directory.rglob("*")):
                if item.is_file():
                    arcname = f"{directory.name}/{item.relative_to(directory)}"
                    zf.write(item, arcname=arcname)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return tmp_path


def _unlink_silent(path: str) -> None:
    try:
        os.unlink(path)
    except OSError:
        pass


def _create_model_response(job: TrainingJob) -> ModelResponse:
    """
    Create ModelResponse from TrainingJob.

    Args:
        job: Training job with completed training

    Returns:
        ModelResponse object
    """
    result_data = job.result_data or {}

    return ModelResponse(
        id=job.id,
        project_id=job.project_id,
        model_path=result_data.get("model_path") or "",
        best_model_path=result_data.get("best_model_path"),
        model_size=result_data.get("model_size") or "unknown",
        num_classes=result_data.get("num_classes") or 0,
        class_names=result_data.get("class_names"),
        metrics=result_data.get("metrics"),
        epochs_completed=result_data.get("epochs_completed") or 0,
        best_epoch=result_data.get("best_epoch"),
        training_time_seconds=result_data.get("training_time_seconds") or 0.0,
        created_at=job.created_at,
        status=job.status,
    )


@router.get("/", response_model=ModelListResponse)
def list_models(
    page: int = Query(1, ge=1, description="Page number"),
    page_size: int = Query(10, ge=1, le=100, description="Items per page"),
    project_id: Optional[uuid.UUID] = Query(None, description="Filter by project ID"),
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    List all trained models for the current user.

    Args:
        page: Page number
        page_size: Items per page
        project_id: Optional project ID filter
        db: Database session
        current_user: Authenticated user

    Returns:
        Paginated list of trained models
    """
    # Build query - filter training jobs with type="train" and status="SUCCESS"
    query = (
        db.query(TrainingJob)
        .join(AssemblyProject)
        .filter(
            AssemblyProject.user_id == current_user.id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
    )

    if project_id:
        query = query.filter(TrainingJob.project_id == project_id)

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

    # Convert to ModelResponse
    models = [_create_model_response(job) for job in jobs]

    return ModelListResponse(
        models=models,
        total=total,
        page=page,
        page_size=page_size,
        total_pages=total_pages,
    )


@router.get("/{model_id}", response_model=ModelResponse)
def get_model(
    model_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Get trained model details by ID.

    Args:
        model_id: UUID of the training job (model ID)
        db: Database session
        current_user: Authenticated user

    Returns:
        Model details

    Raises:
        HTTPException: If model not found or unauthorized
    """
    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model not found",
        )

    # Check ownership through project
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this model",
        )

    return _create_model_response(job)


@router.get("/{model_id}/download")
def download_model(
    model_id: uuid.UUID,
    weights_type: str = Query("best", pattern="^(best|last)$", description="Weights to download (best or last)"),
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Download trained model weights.

    Args:
        model_id: UUID of the training job (model ID)
        weights_type: Type of weights to download ('best' or 'last')
        db: Database session
        current_user: Authenticated user

    Returns:
        Model weights file (.pt)

    Raises:
        HTTPException: If model not found, unauthorized, or weights don't exist
    """
    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model not found",
        )

    # Check ownership
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this model",
        )

    # Get weights path
    result_data = job.result_data or {}
    if weights_type == "best":
        weights_path = result_data.get("best_model_path")
    else:
        weights_path = result_data.get("model_path")

    if not weights_path:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"{weights_type.capitalize()} weights not found for this model",
        )

    # Verify file exists
    weights_file = Path(weights_path)
    if not weights_file.exists():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model weights file not found on disk",
        )

    # Return file
    filename = f"model_{model_id}_{weights_type}.pt"
    return FileResponse(
        path=str(weights_file),
        media_type="application/octet-stream",
        filename=filename,
    )


@router.post("/{model_id}/export", response_model=ModelExportResponse)
def export_model(
    model_id: uuid.UUID,
    export_request: ModelExportRequest,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Export trained model to different format (ONNX, TFLite, CoreML, etc.).

    Args:
        model_id: UUID of the training job (model ID)
        export_request: Export configuration
        db: Database session
        current_user: Authenticated user

    Returns:
        Export result with path to exported model

    Raises:
        HTTPException: If model not found, unauthorized, or export fails
    """
    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model not found",
        )

    # Check ownership
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this model",
        )

    # Get best model path (fall back to last weights if best.pt wasn't written)
    result_data = job.result_data or {}
    best_model_path = result_data.get("best_model_path") or result_data.get("model_path")

    if not best_model_path or not Path(best_model_path).is_file():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model weights not found",
        )

    logger.info(f"Exporting model {model_id} to {export_request.format}")

    try:
        # Create temporary trainer for export functionality
        trainer = YOLOTrainer(
            config=None,  # Not needed for export
            output_dir=Path(result_data.get("output_dir") or "models"),
        )

        # Build export arguments
        export_kwargs = {
            "imgsz": export_request.imgsz,
            "optimize": export_request.optimize,
            "half": export_request.half,
            "int8": export_request.int8,
            "simplify": export_request.simplify,
            "batch": export_request.batch,
        }

        # Execute export
        export_path = trainer.export_model(
            model_path=Path(best_model_path),
            format=export_request.format,
            **export_kwargs,
        )

        # Compute file or package directory size
        file_size_mb = _path_size_bytes(export_path) / (1024 * 1024)

        # Persist exported artifact path in metrics_json for reliable download lookup
        updated_metrics = dict(job.metrics_json or {})
        exports_map = dict(updated_metrics.get("exports") or {})
        exports_map[export_request.format] = str(export_path)
        updated_metrics["exports"] = exports_map
        job.metrics_json = updated_metrics
        flag_modified(job, "metrics_json")
        db.commit()

        logger.info(f"Model exported successfully to {export_path}")

        return ModelExportResponse(
            success=True,
            export_path=str(export_path),
            format=export_request.format,
            file_size_mb=round(file_size_mb, 2),
            error_message=None,
        )

    except Exception as e:
        error_msg = f"Export failed: {str(e)}"
        logger.error(error_msg)

        return ModelExportResponse(
            success=False,
            export_path=None,
            format=export_request.format,
            file_size_mb=None,
            error_message=error_msg,
        )


@router.get("/{model_id}/export/{format}/download")
def download_exported_model(
    model_id: uuid.UUID,
    format: str,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Download previously exported model.

    Args:
        model_id: UUID of the training job (model ID)
        format: Export format (onnx, tflite, coreml, etc.)
        db: Database session
        current_user: Authenticated user

    Returns:
        Exported model file

    Raises:
        HTTPException: If model or exported file not found
    """
    fmt = format.lower()
    if fmt not in ALLOWED_EXPORT_FORMATS:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Invalid export format '{format}'. Supported: {', '.join(sorted(ALLOWED_EXPORT_FORMATS))}",
        )

    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Model not found",
        )

    # Check ownership
    if job.project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this model",
        )

    # Prefer recorded export path from metrics_json["exports"]
    result_data = job.result_data or {}
    exported_file: Optional[Path] = None
    recorded_path = (result_data.get("exports") or {}).get(fmt)
    if recorded_path:
        candidate = Path(recorded_path)
        if candidate.exists():
            exported_file = candidate

    if exported_file is None:
        output_dir = Path(result_data.get("output_dir") or "models")
        runs_dir = output_dir / "runs"
        if not runs_dir.exists():
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Exported models directory not found",
            )
        pattern = _EXPORT_GLOB_PATTERNS[fmt]
        exported_files = list(runs_dir.rglob(pattern))
        if not exported_files:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"No exported {fmt} model found. Please export first.",
            )
        exported_file = max(exported_files, key=lambda p: p.stat().st_mtime)

    # If a TFLite export recorded a saved_model directory, serve the .tflite binary inside it
    if fmt == "tflite" and exported_file.is_dir():
        tflite_candidates = sorted(exported_file.rglob("*.tflite"))
        if tflite_candidates:
            exported_file = tflite_candidates[0]

    # CoreML (.mlpackage) is a directory bundle — zip it on the fly and clean up after send
    if exported_file.is_dir():
        zip_path = _zip_directory_to_temp(exported_file, prefix=f"export_{model_id}_{fmt}_")
        filename = f"model_{model_id}.{fmt}.zip"
        return FileResponse(
            path=zip_path,
            media_type="application/zip",
            filename=filename,
            background=BackgroundTask(_unlink_silent, zip_path),
        )

    filename = f"model_{model_id}.{fmt}"
    media_type = {
        "onnx": "application/octet-stream",
        "tflite": "application/octet-stream",
        "torchscript": "application/octet-stream",
        "coreml": "application/zip",
    }.get(fmt, "application/octet-stream")

    return FileResponse(
        path=str(exported_file),
        media_type=media_type,
        filename=filename,
    )


@router.get("/{model_id}/class-names")
def get_model_class_names(
    model_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Get class names for a trained model as JSON, ordered by class index.

    Same data as /labels but consumable by UIs (e.g. annotation screens)
    without downloading a file.
    """
    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Model not found")

    if job.project.user_id != current_user.id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Not authorized")

    result_data = job.result_data or {}
    class_names = result_data.get("class_names") or []

    if not class_names:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="No class names recorded for this model",
        )

    return {"model_id": str(model_id), "class_names": class_names}


@router.get("/{model_id}/labels")
def download_model_labels(
    model_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Download class labels for a trained model as a plain text file.

    One label per line, ordered by class index. Intended to be saved
    alongside the TFLite model so the inference engine can load it.
    """
    job = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.id == model_id,
            TrainingJob.stage == "train",
            TrainingJob.status == "SUCCESS",
        )
        .first()
    )

    if not job:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Model not found")

    if job.project.user_id != current_user.id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Not authorized")

    result_data = job.result_data or {}
    class_names = result_data.get("class_names") or []

    if not class_names:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="No class names recorded for this model",
        )

    return PlainTextResponse(
        content="\n".join(class_names) + "\n",
        headers={
            "Content-Disposition": f'attachment; filename="labels_{model_id}.txt"'
        },
    )

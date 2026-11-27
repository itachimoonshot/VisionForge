"""
Projects API endpoints - File upload and project management.
"""
import uuid
from typing import Optional
from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    status,
    UploadFile,
    File,
    Form,
    Query,
)
from fastapi.responses import FileResponse
from sqlalchemy.orm import Session
from sqlalchemy.orm.attributes import flag_modified
from sqlalchemy import func
from loguru import logger
import math

from app.api.deps import get_db, get_current_active_user
from app.models.user import User
from app.models.assembly_project import AssemblyProject
from app.schemas.project import (
    ProjectCreate,
    ProjectUpdate,
    ProjectResponse,
    ProjectListResponse,
    ProjectClassMapResponse,
    PartFeatureResponse,
    PartFeatureListResponse,
)
from app.blender.class_map import parse_metadata_class_map
from app.services.storage import storage_service, sanitize_download_filename
from app.celery_app import celery_app
from app.models.training_job import TrainingJob

router = APIRouter()


@router.post("/upload", response_model=ProjectResponse, status_code=status.HTTP_201_CREATED)
async def upload_project(
    file: UploadFile = File(..., description="3D model file (.step, .stp, .blend, .obj, .stl, .fbx)"),
    name: str = Form(..., min_length=1, max_length=255, description="Project name"),
    description: Optional[str] = Form(None, max_length=1000, description="Project description"),
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Upload a new assembly project file.

    Args:
        file: 3D model file (Blender, OBJ, STL, FBX)
        name: Project name
        description: Optional project description
        db: Database session
        current_user: Authenticated user

    Returns:
        Created project data

    Raises:
        HTTPException: If file validation fails or storage quota exceeded
    """
    clean_name = name.strip()
    if not clean_name:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail="Project name cannot be empty",
        )

    # Check storage quota (and pass remaining quota into streaming save)
    used_bytes = storage_service.get_user_storage_used(current_user.id)
    quota_bytes = current_user.storage_quota_mb * 1024 * 1024
    remaining_bytes = quota_bytes - used_bytes
    if remaining_bytes <= 0:
        raise HTTPException(
            status_code=status.HTTP_413_CONTENT_TOO_LARGE,
            detail=f"Storage quota exceeded. Current quota: {current_user.storage_quota_mb}MB",
        )

    # Generate project ID
    project_id = uuid.uuid4()

    try:
        # Save file to storage
        file_path, file_size = await storage_service.save_upload_file(
            file, current_user.id, project_id, remaining_quota_bytes=remaining_bytes
        )

        # Get file type
        file_type = storage_service.get_file_extension(file.filename)

        # Convert file size from bytes to MB
        file_size_mb = file_size / (1024 * 1024)

        # Create project in database
        project = AssemblyProject(
            id=project_id,
            user_id=current_user.id,
            name=clean_name,
            description=description,
            file_path=file_path,
            file_size_mb=file_size_mb,
            file_type=file_type,
            status="uploaded",
        )

        db.add(project)
        db.commit()
        db.refresh(project)

        logger.info(
            f"Project created: {project.id} by user {current_user.email} (size: {file_size} bytes)"
        )

        return project

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Error creating project: {e}")
        db.rollback()
        # Clean up file if database operation fails
        storage_service.delete_project_directory(current_user.id, project_id)
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Failed to create project",
        )


@router.post("/", response_model=ProjectResponse, status_code=status.HTTP_201_CREATED)
def create_project(
    project_data: ProjectCreate,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Create a new project with JSON data (for testing/existing blend files).

    Args:
        project_data: Project creation data
        db: Database session
        current_user: Authenticated user

    Returns:
        Created project data
    """
    project_id = uuid.uuid4()

    project = AssemblyProject(
        id=project_id,
        user_id=current_user.id,
        name=project_data.name,
        description=project_data.description,
        file_path=f"placeholder/{project_id}.blend",  # Placeholder for JSON-created projects
        file_size_mb=0.0,  # No file uploaded yet
        file_type="blend",  # Default type
        status="created",
    )

    db.add(project)
    db.commit()
    db.refresh(project)

    logger.info(f"Project created: {project.id} - {project.name}")
    return project


@router.get("/", response_model=ProjectListResponse)
def list_projects(
    page: int = Query(1, ge=1, description="Page number"),
    page_size: int = Query(10, ge=1, le=100, description="Items per page"),
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    List all projects for the current user with pagination.

    Args:
        page: Page number (starts at 1)
        page_size: Number of items per page (max 100)
        db: Database session
        current_user: Authenticated user

    Returns:
        Paginated list of projects
    """
    # Get total count
    total = db.query(func.count(AssemblyProject.id)).filter(
        AssemblyProject.user_id == current_user.id
    ).scalar()

    # Calculate pagination
    offset = (page - 1) * page_size
    total_pages = math.ceil(total / page_size) if total > 0 else 1

    # Get projects for current page
    projects = (
        db.query(AssemblyProject)
        .filter(AssemblyProject.user_id == current_user.id)
        .order_by(AssemblyProject.created_at.desc())
        .offset(offset)
        .limit(page_size)
        .all()
    )

    return ProjectListResponse(
        projects=projects,
        total=total,
        page=page,
        page_size=page_size,
        total_pages=total_pages,
    )


@router.get("/{project_id}", response_model=ProjectResponse)
def get_project(
    project_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Get project details by ID.

    Args:
        project_id: UUID of the project
        db: Database session
        current_user: Authenticated user

    Returns:
        Project details

    Raises:
        HTTPException: If project not found or unauthorized
    """
    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    # Check ownership
    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this project",
        )

    return project


@router.patch("/{project_id}", response_model=ProjectResponse)
def update_project(
    project_id: uuid.UUID,
    project_update: ProjectUpdate,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Update project metadata (name, description).

    Args:
        project_id: UUID of the project
        project_update: Updated project data
        db: Database session
        current_user: Authenticated user

    Returns:
        Updated project details

    Raises:
        HTTPException: If project not found or unauthorized
    """
    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    # Check ownership
    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to modify this project",
        )

    # Update fields if provided
    if project_update.name is not None:
        project.name = project_update.name
    if project_update.description is not None:
        project.description = project_update.description
    if project_update.class_map is not None:
        try:
            parsed = parse_metadata_class_map({"class_map": project_update.class_map})
        except (TypeError, ValueError, AttributeError):
            parsed = None
        if parsed is None:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                detail=(
                    "Invalid class_map: expected {object_name: class_index} or "
                    "{'object_to_class': {...}, 'class_names': [...]}"
                ),
            )
        # Reassign a new dict so SQLAlchemy detects the JSONB change
        metadata = dict(project.metadata_json or {})
        metadata["class_map"] = project_update.class_map
        project.metadata_json = metadata
        flag_modified(project, "metadata_json")

    db.commit()
    db.refresh(project)

    logger.info(f"Project updated: {project.id}")

    return project


@router.get("/{project_id}/class-map", response_model=ProjectClassMapResponse)
def get_project_class_map(
    project_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Get the class map configured for a project via PATCH /projects/{id}.

    Returns 404 if no explicit class map is set — in that case rendering
    falls back to desk-preset detection or auto-mapping per mesh object.
    """
    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this project",
        )

    try:
        parsed = parse_metadata_class_map(project.metadata_json)
    except (TypeError, ValueError, AttributeError):
        parsed = None
    if parsed is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="No class map set for this project",
        )

    object_to_class, class_names = parsed
    return ProjectClassMapResponse(
        project_id=project.id,
        object_to_class=object_to_class,
        class_names=class_names,
        source="metadata",
    )


@router.delete("/{project_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_project(
    project_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Delete a project and its associated file.

    Args:
        project_id: UUID of the project
        db: Database session
        current_user: Authenticated user

    Raises:
        HTTPException: If project not found or unauthorized
    """
    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    # Check ownership
    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to delete this project",
        )

    # Revoke any active Celery jobs for this project before deletion
    active_jobs = (
        db.query(TrainingJob)
        .filter(
            TrainingJob.project_id == project.id,
            TrainingJob.status.in_(["PENDING", "RUNNING", "QUEUED"]),
        )
        .all()
    )
    for job in active_jobs:
        celery_task_id = (job.metrics_json or {}).get("celery_task_id")
        if celery_task_id:
            try:
                celery_app.control.revoke(celery_task_id, terminate=True)
            except Exception as exc:
                logger.warning(f"Could not revoke Celery task {celery_task_id}: {exc}")

    # Delete uploaded files and rendered/trained artifacts from storage
    storage_service.delete_project_directory(current_user.id, project.id)
    storage_service.delete_project_artifacts(project.id)

    # Delete from database
    db.delete(project)
    db.commit()

    logger.info(f"Project deleted: {project_id}")


@router.get("/{project_id}/file")
def download_project_file(
    project_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """
    Download the project file.

    Args:
        project_id: UUID of the project
        db: Database session
        current_user: Authenticated user

    Returns:
        File response with the project file

    Raises:
        HTTPException: If project not found, unauthorized, or file missing
    """
    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()

    if not project:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )

    # Check ownership
    if project.user_id != current_user.id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to access this project",
        )

    # Check if file exists
    from pathlib import Path

    file_path = Path(project.file_path)
    if not file_path.is_file():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project file not found on server",
        )

    # Return file with sanitized filename
    safe_name = sanitize_download_filename(project.name, fallback=str(project.id))
    ext = project.file_type if project.file_type.startswith(".") else f".{project.file_type}"
    return FileResponse(
        path=str(file_path),
        filename=f"{safe_name}{ext}",
        media_type="application/octet-stream",
    )


@router.get("/{project_id}/features", response_model=PartFeatureListResponse)
def get_project_features(
    project_id: uuid.UUID,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_active_user),
):
    """Return all recognized manufacturing features for a project."""
    from app.models.part_feature import PartFeature, FEATURE_CLASS_ORDER

    project = db.query(AssemblyProject).filter(AssemblyProject.id == project_id).first()
    if not project:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Project not found")
    if project.user_id != current_user.id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Not authorized")

    features = (
        db.query(PartFeature)
        .filter(PartFeature.project_id == project_id)
        .order_by(PartFeature.class_index, PartFeature.created_at)
        .all()
    )

    present_indices = sorted({f.class_index for f in features})
    class_names = [
        FEATURE_CLASS_ORDER[i] for i in present_indices if 0 <= i < len(FEATURE_CLASS_ORDER)
    ]

    feature_responses = [
        PartFeatureResponse(
            id=f.id,
            feature_type=f.feature_type,
            class_index=f.class_index,
            center=[f.center_x, f.center_y, f.center_z],
            normal=[f.normal_x, f.normal_y, f.normal_z],
            radius=f.radius,
            depth=f.depth,
            width=f.width,
            length=f.length,
            properties=f.properties_json or {},
        )
        for f in features
    ]

    return PartFeatureListResponse(
        project_id=project_id,
        features=feature_responses,
        total=len(feature_responses),
        class_names=class_names,
    )

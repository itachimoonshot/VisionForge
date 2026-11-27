"""
File storage service - Handle file uploads, validation, and storage.
"""
import os
import re
import shutil
import time
from pathlib import Path
from typing import Optional, Tuple
from uuid import UUID
from fastapi import UploadFile, HTTPException, status
from loguru import logger

from app.config import get_settings


def _get_allowed_extensions() -> set[str]:
    return {ext.lower() for ext in get_settings().ALLOWED_EXTENSIONS}


def _get_max_file_size() -> int:
    return get_settings().MAX_UPLOAD_SIZE_MB * 1024 * 1024


# Allowed file types for 3D models (synced with settings.ALLOWED_EXTENSIONS)
ALLOWED_EXTENSIONS = _get_allowed_extensions()
MAX_FILE_SIZE = _get_max_file_size()

# STEP formats that go through the feature-recognition pipeline
STEP_EXTENSIONS = {".step", ".stp"}

# Non-.blend mesh formats supported via Blender import
MESH_EXTENSIONS = {".obj", ".stl", ".fbx"}


def sanitize_download_filename(name: str, fallback: str = "download") -> str:
    """Sanitize a filename stem for safe Content-Disposition headers."""
    if not name:
        return fallback
    # Strip path separators, quotes, newlines, and control characters
    cleaned = re.sub(r'[\r\n"\\/]+', "_", name.strip())
    cleaned = re.sub(r"[^\w\-. ]+", "_", cleaned).strip(" .")
    return cleaned or fallback


class StorageService:
    """Service for managing file storage operations."""

    def __init__(self, base_upload_dir: str = "uploads"):
        """
        Initialize storage service.

        Args:
            base_upload_dir: Base directory for file uploads
        """
        self.base_upload_dir = Path(base_upload_dir)
        self.base_upload_dir.mkdir(parents=True, exist_ok=True)

    def validate_file_type(self, filename: Optional[str]) -> bool:
        """
        Validate file extension.

        Args:
            filename: Name of the file to validate

        Returns:
            True if file type is allowed, False otherwise
        """
        if not filename:
            return False
        file_ext = self.get_file_extension(filename)
        return file_ext in _get_allowed_extensions()

    def validate_file_size(self, file_size: int) -> bool:
        """
        Validate file size.

        Args:
            file_size: Size of file in bytes

        Returns:
            True if file size is within limit, False otherwise
        """
        return file_size <= _get_max_file_size()

    def get_file_extension(self, filename: Optional[str]) -> str:
        """
        Get file extension from filename.

        Args:
            filename: Name of the file

        Returns:
            File extension (e.g., ".blend")
        """
        if not filename:
            return ""
        # Normalize Windows-style backslashes before parsing
        normalized = filename.replace("\\", "/")
        return Path(normalized).suffix.lower()

    def generate_file_path(
        self, user_id: UUID, project_id: UUID, original_filename: str
    ) -> Path:
        """
        Generate unique file path for storage.

        Directory structure: uploads/{user_id}/{project_id}/filename.ext
        """
        normalized = (original_filename or "model").replace("\\", "/")
        base_name = Path(normalized).name
        file_ext = Path(base_name).suffix.lower()
        safe_stem = sanitize_download_filename(Path(base_name).stem, fallback="model")

        # Create directory structure
        user_dir = self.base_upload_dir / str(user_id)
        project_dir = user_dir / str(project_id)
        project_dir.mkdir(parents=True, exist_ok=True)

        filename = f"{safe_stem}{file_ext}"
        file_path = project_dir / filename

        return file_path

    async def save_upload_file(
        self,
        upload_file: UploadFile,
        user_id: UUID,
        project_id: UUID,
        remaining_quota_bytes: Optional[int] = None,
    ) -> Tuple[str, int]:
        """
        Save uploaded file to disk.

        Args:
            upload_file: FastAPI UploadFile object
            user_id: UUID of the user
            project_id: UUID of the project
            remaining_quota_bytes: Optional remaining storage quota in bytes

        Returns:
            Tuple of (file_path, file_size)

        Raises:
            HTTPException: If file validation fails or quota is exceeded
        """
        if not upload_file.filename:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Filename is required",
            )

        # Validate file type
        allowed = _get_allowed_extensions()
        if not self.validate_file_type(upload_file.filename):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"File type not allowed. Allowed types: {', '.join(sorted(allowed))}",
            )

        max_size = _get_max_file_size()

        # Generate file path
        file_path = self.generate_file_path(user_id, project_id, upload_file.filename)

        try:
            # Save file in chunks to handle large files
            file_size = 0
            with file_path.open("wb") as f:
                while chunk := await upload_file.read(8192):  # Read 8KB chunks
                    file_size += len(chunk)

                    # Check file size during upload
                    if file_size > max_size:
                        f.close()
                        self.delete_project_directory(user_id, project_id)
                        raise HTTPException(
                            status_code=status.HTTP_413_CONTENT_TOO_LARGE,
                            detail=f"File size exceeds maximum limit of {max_size // (1024*1024)}MB",
                        )

                    if remaining_quota_bytes is not None and file_size > remaining_quota_bytes:
                        f.close()
                        self.delete_project_directory(user_id, project_id)
                        raise HTTPException(
                            status_code=status.HTTP_413_CONTENT_TOO_LARGE,
                            detail="Upload would exceed user storage quota",
                        )

                    f.write(chunk)

            if file_size == 0:
                self.delete_project_directory(user_id, project_id)
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="Uploaded file cannot be empty",
                )

            logger.info(
                f"File saved successfully: {file_path} (size: {file_size} bytes)"
            )
            return str(file_path), file_size

        except HTTPException:
            raise
        except Exception as e:
            # Clean up on error
            self.delete_project_directory(user_id, project_id)
            logger.error(f"Error saving file: {e}")
            raise HTTPException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                detail="Failed to save file",
            )

    def delete_file(self, file_path: str) -> bool:
        """
        Delete file from storage.

        Args:
            file_path: Path to the file

        Returns:
            True if file was deleted, False otherwise
        """
        try:
            path = Path(file_path)
            if path.exists():
                path.unlink()
                logger.info(f"File deleted: {file_path}")

                # Clean up empty directories
                # Remove project directory if empty
                project_dir = path.parent
                if project_dir.exists() and not any(project_dir.iterdir()):
                    project_dir.rmdir()
                    logger.info(f"Empty project directory removed: {project_dir}")

                    # Remove user directory if empty
                    user_dir = project_dir.parent
                    if user_dir.exists() and not any(user_dir.iterdir()):
                        user_dir.rmdir()
                        logger.info(f"Empty user directory removed: {user_dir}")

                return True
            return False
        except Exception as e:
            logger.error(f"Error deleting file {file_path}: {e}")
            return False

    def delete_project_directory(self, user_id: UUID, project_id: UUID) -> bool:
        """
        Delete entire project directory.

        Args:
            user_id: UUID of the user
            project_id: UUID of the project

        Returns:
            True if directory was deleted, False otherwise
        """
        try:
            project_dir = self.base_upload_dir / str(user_id) / str(project_id)
            if project_dir.exists():
                shutil.rmtree(project_dir)
                logger.info(f"Project directory deleted: {project_dir}")

                # Clean up empty user directory
                user_dir = project_dir.parent
                if user_dir.exists() and not any(user_dir.iterdir()):
                    user_dir.rmdir()
                    logger.info(f"Empty user directory removed: {user_dir}")

                return True
            return False
        except Exception as e:
            logger.error(f"Error deleting project directory: {e}")
            return False

    def delete_project_artifacts(self, project_id: UUID) -> None:
        """Delete rendered datasets and trained models for a project."""
        cfg = get_settings()
        for base_dir in (cfg.DATASET_DIR, cfg.MODEL_DIR):
            target = Path(base_dir) / str(project_id)
            for attempt in range(3):
                try:
                    if target.exists():
                        shutil.rmtree(target)
                        logger.info(f"Project artifact directory deleted: {target}")
                    break
                except OSError as e:
                    if attempt < 2:
                        time.sleep(0.1)
                        continue
                    logger.error(f"Error deleting artifact directory {target}: {e}")
                except Exception as e:
                    logger.error(f"Error deleting artifact directory {target}: {e}")
                    break

    def get_user_storage_used(self, user_id: UUID) -> int:
        """
        Calculate total storage used by a user.

        Args:
            user_id: UUID of the user

        Returns:
            Total storage used in bytes
        """
        user_dir = self.base_upload_dir / str(user_id)
        if not user_dir.exists():
            return 0

        total_size = 0
        for file_path in user_dir.rglob("*"):
            if file_path.is_file():
                total_size += file_path.stat().st_size

        return total_size

    def check_storage_quota(self, user_id: UUID, quota_mb: int) -> bool:
        """
        Check if user has exceeded storage quota.

        Args:
            user_id: UUID of the user
            quota_mb: Storage quota in megabytes

        Returns:
            True if within quota, False if exceeded
        """
        used_bytes = self.get_user_storage_used(user_id)
        quota_bytes = quota_mb * 1024 * 1024
        return used_bytes < quota_bytes


# Global storage service instance — use settings.UPLOAD_DIR so files land in the mounted volume
storage_service = StorageService(base_upload_dir=get_settings().UPLOAD_DIR)

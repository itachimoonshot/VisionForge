@echo off
cd /d "%~dp0..\.."
echo ========================================
echo VisionForge - Podman Shutdown
echo ========================================
echo.

echo Stopping all services...
echo.

REM Stop all services
podman-compose --profile tools down

echo.
echo ========================================
echo All services stopped
echo ========================================
echo.
echo To start services again, run: scripts\podman\PODMAN_START.bat
echo To completely remove containers: scripts\podman\PODMAN_CLEANUP.bat
echo.
pause

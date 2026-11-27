@echo off
cd /d "%~dp0..\.."
echo ========================================
echo VisionForge - Docker Shutdown
echo ========================================
echo.

echo Stopping all Docker services...
echo.

REM Stop all services
docker compose --profile tools down

echo.
echo ========================================
echo All Docker services stopped
echo ========================================
echo.
echo To start services again, run: scripts\docker\DOCKER_START.bat
echo To completely remove containers and volumes: scripts\docker\DOCKER_CLEANUP.bat
echo.
pause

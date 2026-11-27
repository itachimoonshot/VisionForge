@echo off
cd /d "%~dp0..\.."
echo ========================================
echo VisionForge - Podman Startup
echo ========================================
echo.

REM Check if Podman is running
podman info >nul 2>&1
if %errorlevel% neq 0 (
    echo Podman machine is not running. Starting it...
    podman machine start
    timeout /t 5 /nobreak > nul
)

echo Starting all services with Podman...
echo.

REM Start all services with podman-compose
podman-compose up -d

echo.
echo ========================================
echo Waiting for services to be healthy...
echo ========================================
echo.

REM Wait for services to be ready
timeout /t 10 /nobreak > nul

echo Checking service status...
podman-compose ps

echo.
echo ========================================
echo Services Started Successfully!
echo ========================================
echo.
echo Backend API:   http://localhost:8002
echo API Docs:      http://localhost:8002/docs
echo PostgreSQL:    localhost:5433
echo Redis:         localhost:6379
echo.
echo Optional Portainer UI: podman-compose --profile tools up -d
echo To stop services, run: scripts\podman\PODMAN_STOP.bat
echo.

REM Open API docs in browser
echo Opening API documentation...
timeout /t 2 /nobreak > nul
start http://localhost:8002/docs

echo.
echo Press any key to close this window...
echo (Services will keep running in background)
pause > nul

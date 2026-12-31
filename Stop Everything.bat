@echo off
rem Double-click: stops the Hermes services and Basalt. The bridge keeps
rem running, so your phone can start everything again.
title NexCore - Stop everything
echo This stops the model and the Hermes services. Running work is lost.
choice /c YN /n /m "Stop everything? [Y/N] "
if errorlevel 2 exit /b 0
if not exist "%~dp0bridge\nexcore.exe" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ops\get-nexcore.ps1"
"%~dp0bridge\nexcore.exe" down
if errorlevel 1 (
    echo.
    pause
) else (
    timeout /t 5 >nul
)

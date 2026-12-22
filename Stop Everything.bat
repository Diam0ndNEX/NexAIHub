@echo off
rem Double-click: stops the Hermes services and Basalt. The bridge keeps
rem running, so your phone can start everything again.
title NexCore - Stop everything
echo This stops the model and the Hermes services. Running work is lost.
choice /c YN /n /m "Stop everything? [Y/N] "
if errorlevel 2 exit /b 0
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ops\start-all.ps1" -Stop
if errorlevel 1 (
    echo.
    pause
) else (
    timeout /t 5 >nul
)

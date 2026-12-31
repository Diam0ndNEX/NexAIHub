@echo off
rem Double-click: starts the bridge, Basalt, the Hermes gateway and the
rem Hermes dashboard. Anything already running is left alone.
rem Choose what is included in the app: Control > Start everything > Edit.
title NexCore - Start everything
if not exist "%~dp0bridge\nexcore.exe" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ops\get-nexcore.ps1"
"%~dp0bridge\nexcore.exe" up %*
if errorlevel 1 (
    echo.
    pause
) else (
    timeout /t 8 >nul
)

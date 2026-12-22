@echo off
rem Double-click: starts the bridge, Basalt, the Hermes gateway and the
rem Hermes dashboard. Anything already running is left alone.
rem Choose what is included in the app: Control > Start everything > Edit.
title NexCore - Start everything
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ops\start-all.ps1" %*
if errorlevel 1 (
    echo.
    pause
) else (
    timeout /t 8 >nul
)

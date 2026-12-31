@echo off
rem Double-click: shows the address and the PIN to connect a phone.
title NexCore - Connect a phone
if not exist "%~dp0bridge\nexcore.exe" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ops\get-nexcore.ps1"
"%~dp0bridge\nexcore.exe" pin
echo.
pause

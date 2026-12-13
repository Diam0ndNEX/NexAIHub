@echo off
rem Put a "Nex Bridge" shortcut into the Windows Startup folder so the
rem bridge starts automatically on login. Run once; needs no admin.
setlocal
set "STARTUP=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
set "SHORTCUT=%STARTUP%\NexBridge.lnk"
set "TARGET=%~dp0start_bridge.bat"
powershell -NoProfile -Command "$ws = New-Object -ComObject WScript.Shell; $sc = $ws.CreateShortcut('%SHORTCUT%'); $sc.TargetPath = '%TARGET%'; $sc.WorkingDirectory = '%~dp0.'; $sc.Description = 'Nex Bridge (LM Studio bridge for NexAIHub)'; $sc.Save()"
if exist "%SHORTCUT%" (
    echo Installed: %SHORTCUT%
) else (
    echo FAILED to create the shortcut.
)
pause
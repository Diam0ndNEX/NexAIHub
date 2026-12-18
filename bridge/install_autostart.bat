@echo off
rem M17: install the login autostart for the HIDDEN Nex Bridge.
rem Puts a "NexBridge" shortcut in the Startup folder that runs
rem ops\start-bridge.ps1 (hidden, detached, never a second copy) when
rem you sign in. Run once; needs no administrator rights.
setlocal
for %%I in ("%~dp0..") do set "ROOT=%%~fI"
set "PS1=%ROOT%\ops\start-bridge.ps1"
set "SHORTCUT=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\NexBridge.lnk"
powershell -NoProfile -Command "$ws = New-Object -ComObject WScript.Shell; $sc = $ws.CreateShortcut('%SHORTCUT%'); $sc.TargetPath = 'powershell.exe'; $sc.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%PS1%\"'; $sc.WorkingDirectory = '%ROOT%'; $sc.WindowStyle = 7; $sc.Description = 'Nex Bridge (hidden, started at login)'; $sc.Save()"
if exist "%SHORTCUT%" (
    echo Installed: %SHORTCUT%
    echo The hidden bridge will start when you sign in.
) else (
    echo FAILED to create the shortcut.
)
pause
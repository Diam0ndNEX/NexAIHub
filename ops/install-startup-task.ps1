# Register the Nex Bridge as a Windows scheduled task that runs at
# STARTUP - before any login (M21 bug 3).
#
# Why: restarting or shutting down the laptop from the phone used to
# leave it at the login screen with nothing running - the bridge only
# started from the Startup folder, i.e. AFTER login, so the app could
# not come back until someone typed a password. With this task the
# bridge starts at boot, and the phone can reach it again.
#
# Run this YOURSELF, from an elevated PowerShell:
#   powershell -NoProfile -ExecutionPolicy Bypass -File ops\install-startup-task.ps1
#
# It needs admin, and it asks for your Windows password once. Windows
# stores that password inside the task definition; it is never written
# to the repo, printed, or logged.
#
# The script also rewrites the Startup-folder shortcut so it marks
# itself (NEX_BRIDGE_STARTUP=startup-folder) - the bridge reports in
# Settings whether THIS copy was started before login (task) or after
# login (shortcut).

$ErrorActionPreference = "Stop"
$TaskName = "NexBridge"

# --- admin? ----------------------------------------------------------------
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "This script needs admin. Re-run it from an elevated PowerShell:"
    Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 1
}

$Root      = Split-Path $PSScriptRoot -Parent
$BridgeDir = Join-Path $Root "bridge"
$Script    = Join-Path $PSScriptRoot "start-bridge.ps1"
if (-not (Test-Path $Script)) {
    Write-Host "start-bridge.ps1 was not found next to this script."
    exit 1
}

# --- the task action: mark the startup mode, then run start-bridge.ps1 -----
# start-bridge.ps1 is idempotent (it pings the port first), so a task
# copy and a manual start never collide.
$actionCommand = "`$env:NEX_BRIDGE_STARTUP = 'scheduled-task'; & '$Script'"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"$actionCommand`"" `
    -WorkingDirectory $BridgeDir

$trigger = New-ScheduledTaskTrigger -AtStartup

$user = "$env:USERDOMAIN\$env:USERNAME"
Write-Host ""
Write-Host "Registering task '$TaskName': the bridge starts at boot, before login."
Write-Host "Windows will store the password of $user inside the task."
Write-Host "(It is never written to the repo, printed, or logged.)"
$secure = Read-Host -AsSecureString "Windows password for $user (empty = no password)"
$plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))

$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

if ($plain) {
    $principalObj = New-ScheduledTaskPrincipal -UserId $user `
        -LogonType Password -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action `
        -Trigger $trigger -Principal $principalObj -Password $plain `
        -Settings $settings -Force | Out-Null
} else {
    # No password: run with the service-for-logon accounts - no stored
    # password, no network credentials (the bridge needs none).
    $principalObj = New-ScheduledTaskPrincipal -UserId $user `
        -LogonType S4U -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action `
        -Trigger $trigger -Principal $principalObj `
        -Settings $settings -Force | Out-Null
}

# --- refresh the Startup-folder shortcut so the two starts stay apart -----
$startupDir = [Environment]::GetFolderPath("Startup")
$lnk = Join-Path $startupDir "NexBridge.lnk"
$ws = New-Object -ComObject WScript.Shell
$shortcut = $ws.CreateShortcut($lnk)
$shortcut.TargetPath = "powershell.exe"
$shortcut.Arguments = ("-NoProfile -ExecutionPolicy Bypass -Command " +
    "`"`$env:NEX_BRIDGE_STARTUP = 'startup-folder'; & '$Script'`"")
$shortcut.WorkingDirectory = $BridgeDir
$shortcut.Description = "Nex Bridge (starts after login)"
$shortcut.Save()

Write-Host ""
Write-Host "Done. The bridge now starts at boot, before login."
Write-Host ""
Write-Host "Verify:   schtasks /Query /TN $TaskName /V /FO LIST"
Write-Host "Test:     restart the laptop, do NOT log in, wait a minute,"
Write-Host "          and check the NexCore app (Settings > Laptop shows"
Write-Host "          how this bridge copy was started)."
Write-Host "Undo:     ops\uninstall-startup-task.ps1"
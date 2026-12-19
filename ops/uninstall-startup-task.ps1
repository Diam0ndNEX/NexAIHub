# Remove the before-login scheduled task (M21 bug 3).
#
# Run from an elevated PowerShell:
#   powershell -NoProfile -ExecutionPolicy Bypass -File ops\uninstall-startup-task.ps1
#
# The bridge keeps starting after login from the Startup-folder
# shortcut, exactly like before this was installed. The task's stored
# Windows password disappears with the task.

$ErrorActionPreference = "Stop"
$TaskName = "NexBridge"

$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "This script needs admin. Re-run it from an elevated PowerShell:"
    Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 1
}

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed the '$TaskName' scheduled task."
} else {
    Write-Host "The '$TaskName' task was not installed - nothing to remove."
}

# The Startup-folder shortcut stays: it is the after-login fallback.
Write-Host "The Startup-folder shortcut is kept - the bridge still starts"
Write-Host "after login. Reinstall the task any time with:"
Write-Host "  ops\install-startup-task.ps1"
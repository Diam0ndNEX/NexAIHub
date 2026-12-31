# Starts the bridge hidden, with its guard. The Startup folder and the
# scheduled task call this file; by hand, "bridge\nexcore.exe start" does the
# same. Never starts a second copy.
param(
    [int]$Port = 0,
    [string]$DataDir = "",
    [string]$ExtraArgs = ""
)
$ErrorActionPreference = "Stop"
& (Join-Path $PSScriptRoot "get-nexcore.ps1")
if ($LASTEXITCODE) { exit 1 }
$list = @("start")
if ($Port) { $list += @("--port", [string]$Port) }
if ($DataDir.Trim()) { $list += @("--data-dir", $DataDir) }
if ($ExtraArgs.Trim()) { $list += ($ExtraArgs -split '\s+' | Where-Object { $_ }) }
& (Join-Path (Split-Path $PSScriptRoot -Parent) "bridge\nexcore.exe") @list
exit $LASTEXITCODE

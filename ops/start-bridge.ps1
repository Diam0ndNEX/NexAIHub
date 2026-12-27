# Start the Nex Bridge hidden and detached (M17 item 6).
# - never starts a second copy (checks 127.0.0.1:<port> /ping first)
# - console output (PIN boxes; never the token) -> <datadir>\bridge.log
# - fixes ONLY the "engine" key when it is missing or stale (M17 rule:
#   missing, or "lmstudio" while LM Studio is unreachable and
#   llama-server answers; everything else stays exactly as it is,
#   UTF-8 without a BOM)
#
# 4.8: starts nex_guard.py, which starts the bridge, starts it again after a
# crash and takes back an update that does not run. If the guard itself does
# not start, the bridge is started without it, as before.
#
# M21: parameters so the bridge can restart itself through this script
# (bug 7) and the startup task / tests can start it anywhere:
#   -Port <n>        the port to run on (default 8765)
#   -DataDir <path>  config.json lives here; when empty the script uses
#                    the repo layout (bridge\config.json, bridge\data)
#   -ExtraArgs <s>   extra nex_bridge.py flags, e.g. "--fake-llm"
param(
    [int]$Port = 8765,
    [string]$DataDir = "",
    [string]$ExtraArgs = ""
)
$ErrorActionPreference = "Stop"
$Root      = Split-Path $PSScriptRoot -Parent
$BridgeDir = Join-Path $Root "bridge"
$UseDataDir = [bool]$DataDir.Trim()
if (-not $UseDataDir) { $DataDir = Join-Path $BridgeDir "data" }
$Config    = if ($UseDataDir) { Join-Path $DataDir "config.json" }
             else { Join-Path $BridgeDir "config.json" }
$Log       = Join-Path $DataDir "bridge.log"
$ErrLog    = Join-Path $DataDir "bridge.err.log"

# Already up? (the real bridge, not something else on the port)
try {
    $ping = Invoke-RestMethod "http://127.0.0.1:$Port/ping" -TimeoutSec 3
    if ($ping.app -eq "nex-bridge") {
        Write-Host "Nex Bridge is already running on port $Port."
        exit 0
    }
} catch { }

if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
    Write-Host "python is not on PATH - cannot start the bridge."
    exit 1
}

# Surgical config fix (engine key only). Runs from bridge/ so the
# nexbridge package resolves.
if (Test-Path $Config) {
    Push-Location $BridgeDir
    try {
        $verdict = & python -m nexbridge.fixconfig engine $Config 2>&1
    } finally {
        Pop-Location
    }
    if ($verdict -eq "fixed") {
        Write-Host 'config.json: "engine" was missing or stale -> fixed to "llamacpp".'
    } elseif ($verdict -eq "no-file") {
        Write-Host "config.json unreadable - engine check skipped."
    }
}

if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }

# Hidden + detached: survives this shell and the agent's restarts.
# The redirected console is where the PIN boxes go; the token only lives in
# config.json, so bridge.log never contains it. The guard writes the logs
# (it adds to them, so what was said before a crash is still there).
$argList = @("--port", [string]$Port)
if ($UseDataDir) { $argList += @("--data-dir", "`"$DataDir`"") }
if ($ExtraArgs.Trim()) {
    $argList += ($ExtraArgs -split '\s+' | Where-Object { $_.Trim() })
}

$guard = Start-Process -FilePath "python" `
    -ArgumentList (@("nex_guard.py") + $argList) `
    -WorkingDirectory $BridgeDir `
    -RedirectStandardError (Join-Path $DataDir "guard.err.log") `
    -WindowStyle Hidden -PassThru
$null = $guard.Handle   # without this, ExitCode stays empty
Start-Sleep -Seconds 2
if (-not $guard.HasExited) {
    Write-Host "Nex Bridge started, guarded by PID $($guard.Id), hidden. Log: $Log"
    exit 0
}
if ($guard.ExitCode -eq 3) {
    Write-Host "The guard is already there and starts the bridge now."
    exit 0
}
Write-Host "The guard did not start (code $($guard.ExitCode)), see guard.err.log. Starting the bridge without it."

$proc = Start-Process -FilePath "python" `
    -ArgumentList (@("nex_bridge.py") + $argList) `
    -WorkingDirectory $BridgeDir `
    -RedirectStandardOutput $Log `
    -RedirectStandardError $ErrLog `
    -WindowStyle Hidden -PassThru

Start-Sleep -Seconds 2
if ($proc.HasExited) {
    Write-Host "Bridge exited immediately (code $($proc.ExitCode)) - see $Log"
    exit 1
}
Write-Host "Nex Bridge started (PID $($proc.Id)), hidden. Log: $Log"
# Start (or with -Stop, stop) the whole AI setup: what the two .bat files
# in the project folder run.
#
# 1. makes sure the bridge is up and is this version
# 2. asks it to start everything (POST /v1/stack/start) - the same code as
#    the app's button, so the phone shows the same progress
# 3. shows each service until it is ready
#
# The token is read from bridge\config.json and only ever sent to
# 127.0.0.1. Exit code 0 = everything is up.
param(
    [switch]$Stop,
    [int]$Port = 8765
)
$ErrorActionPreference = "Stop"
$Root    = Split-Path $PSScriptRoot -Parent
$Config  = Join-Path $Root "bridge\config.json"
$Base    = "http://127.0.0.1:$Port"

function Get-Wanted {
    # The version this folder has, e.g. 4.0.0
    $init = Get-Content (Join-Path $Root "bridge\nexbridge\__init__.py") -Raw
    if ($init -match 'VERSION = "([^"]+)"') { return $Matches[1] }
    return ""
}

function Get-Ping {
    try {
        $ping = Invoke-RestMethod "$Base/ping" -TimeoutSec 3
        if ($ping.app -eq "nex-bridge") { return $ping }
    } catch { }
    return $null
}

function Get-Headers {
    $cfg = Get-Content $Config -Raw -Encoding UTF8 | ConvertFrom-Json
    return @{ Authorization = "Bearer $($cfg.token)" }
}

function Start-Bridge {
    & (Join-Path $PSScriptRoot "start-bridge.ps1") -Port $Port | Out-Null
    for ($i = 0; $i -lt 30; $i++) {
        if (Get-Ping) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Restart-Bridge {
    & (Join-Path $PSScriptRoot "stop-bridge.ps1") | Out-Null
    Start-Sleep -Seconds 1
    return (Start-Bridge)
}

function Say($mark, $color, $text) {
    Write-Host "  $mark " -ForegroundColor $color -NoNewline
    Write-Host $text
}

Write-Host ""
Write-Host "  NexCore" -ForegroundColor DarkYellow
Write-Host ""

# --- 1. the bridge ---------------------------------------------------------
$wanted = Get-Wanted
$ping = Get-Ping
if (-not $ping) {
    if (-not (Start-Bridge)) {
        Say "x" Red "Bridge did not start - see bridge\data\bridge.err.log"
        exit 1
    }
} elseif ($wanted -and $ping.version -ne $wanted) {
    Say "-" DarkYellow "Bridge $($ping.version) is running, switching to $wanted"
    if (-not (Restart-Bridge)) {
        Say "x" Red "Bridge did not start - see bridge\data\bridge.err.log"
        exit 1
    }
}
$headers = $null
$stack = $null
foreach ($attempt in 1, 2) {
    try {
        $headers = Get-Headers
        $stack = Invoke-RestMethod "$Base/v1/stack" -Headers $headers -TimeoutSec 20
        break
    } catch {
        # A bridge running with another config refuses this token. Starting
        # it from here gives it the right one.
        if ($attempt -eq 1) { Restart-Bridge | Out-Null }
    }
}
if (-not $stack) {
    Say "x" Red "The bridge is up but did not accept the request."
    exit 1
}
Say "+" Green "Bridge is running"

if (-not $Stop) {
    if (Get-Process -Name "tailscaled" -ErrorAction SilentlyContinue) {
        Say "+" Green "Tailscale is running"
    } else {
        Say "!" DarkYellow "Tailscale is off - open it, or your phone only works at home"
    }
}

# --- 2. everything else ----------------------------------------------------
$action = "start"
if ($Stop) { $action = "stop" }
if (-not $stack.running) {
    $stack = Invoke-RestMethod "$Base/v1/stack/$action" -Method Post `
        -Headers $headers -Body "{}" -ContentType "application/json" -TimeoutSec 20
}

# --- 3. progress -----------------------------------------------------------
$shown = @{}
$deadline = (Get-Date).AddMinutes(15)
while ($true) {
    foreach ($step in $stack.steps) {
        if ($shown[$step.id]) { continue }
        if ($step.state -eq "done") {
            Say "+" Green "$($step.name): $($step.message)              "
            $shown[$step.id] = $true
        } elseif ($step.state -eq "failed") {
            Say "x" Red "$($step.name): $($step.message)              "
            $shown[$step.id] = $true
        } elseif ($step.state -eq "skipped") {
            Say "-" DarkGray "$($step.name): skipped              "
            $shown[$step.id] = $true
        } elseif ($step.state -eq "working") {
            Write-Host "`r  . $($step.name) $($step.message)          `r" -NoNewline
        }
    }
    if (-not $stack.running) { break }
    if ((Get-Date) -gt $deadline) {
        Say "x" Red "Gave up waiting."
        exit 1
    }
    Start-Sleep -Seconds 1
    try {
        $stack = Invoke-RestMethod "$Base/v1/stack" -Headers $headers -TimeoutSec 20
    } catch { }
}

Write-Host ""
if ($stack.ok -eq $false) {
    Write-Host "  Not everything worked. The log of each service is in the app." -ForegroundColor Red
    exit 1
}
if ($Stop) {
    Write-Host "  Everything is stopped. Your phone can start it again."
} else {
    Write-Host "  Everything is up." -ForegroundColor Green
}
exit 0

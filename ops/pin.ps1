# Print the public address + the current pairing PIN (M17 item 3).
# The PIN is read from the newest "Nex Bridge pairing PIN" box in
# bridge\data\bridge.log — the bridge prints a new one every 10 minutes
# and after 5 wrong tries. The PIN is valid for about 10 minutes.
$Root      = Split-Path $PSScriptRoot -Parent
$BridgeDir = Join-Path $Root "bridge"
$Config    = Join-Path $BridgeDir "config.json"
$Log       = Join-Path $BridgeDir "data\bridge.log"
$Port      = 8765
$ServePort = 8443

# --- is the bridge running? ----------------------------------------------------
$running = $false
try {
    $ping = Invoke-RestMethod "http://127.0.0.1:$Port/ping" -TimeoutSec 3
    $running = ($ping.app -eq "nex-bridge")
} catch { }
if (-not $running) {
    Write-Host "Nex Bridge is NOT running (nothing on 127.0.0.1:$Port)."
    Write-Host "Start it:  powershell -NoProfile -File ops\start-bridge.ps1"
    # Fall through anyway: the last PIN box is still in the log.
}

# --- address --------------------------------------------------------------------
$address = $null
if (Test-Path $Config) {
    $cfg = Get-Content $Config -Raw | ConvertFrom-Json
    $public = [string]$cfg.public_url
    if (-not [string]::IsNullOrWhiteSpace($public)) { $address = $public }
}
if (-not $address -and (Get-Command tailscale -ErrorAction SilentlyContinue)) {
    $ts = & tailscale serve status 2>&1 | Out-String
    if ($ts -match "(https://[^\s:]+:$ServePort)") { $address = $Matches[1] }
}
if (-not $address) {
    $address = "(no public address yet - run ops\doctor.ps1)"
}

# --- PIN (newest box in the bridge log) ------------------------------------------
$pin = $null
if (Test-Path $Log) {
    Push-Location $BridgeDir
    try { $pin = & python -m nexbridge.pinlog $Log 2>$null }
    finally { Pop-Location }
    if ($LASTEXITCODE -ne 0 -or -not $pin) { $pin = $null }
}
if (-not $pin) {
    Write-Host "No PIN box found in $Log (the bridge prints one at startup)."
    exit 1
}

Write-Host ""
Write-Host "Address : $address"
Write-Host "PIN     : $pin   (valid for about 10 minutes)"
Write-Host ""
Write-Host "On the phone: Manual connect ->"
if ($address -match "^https://([^:/]+):(\d+)") {
    Write-Host "  host $($Matches[1]), port $($Matches[2]), HTTPS on, PIN $pin"
} else {
    Write-Host "  host/port as above, PIN $pin"
}
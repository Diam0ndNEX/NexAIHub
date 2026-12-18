# Doctor for the Nex Bridge (M17 item 6). Reports: config values (token
# masked, never printed), the ports, the local /ping, the tailscale serve
# entries and what the bridge's status says about the engine.
# May CREATE the missing 8443 serve entry (exact command, tailnet only,
# never funnel) and fill an empty "public_url" in config.json.
$ErrorActionPreference = "Continue"
$Root      = Split-Path $PSScriptRoot -Parent
$BridgeDir = Join-Path $Root "bridge"
$Config    = Join-Path $BridgeDir "config.json"
$Port      = 8765
$ServePort = 8443

Write-Host "=== Nex Bridge doctor ==="
Write-Host "Repo: $Root"
Write-Host ""

# --- config (token masked, never printed) ---------------------------------
Write-Host "--- config.json ---"
$cfg = $null
if (Test-Path $Config) {
    $cfg = Get-Content $Config -Raw | ConvertFrom-Json
    foreach ($prop in $cfg.PSObject.Properties) {
        $value = $prop.Value
        if ($prop.Name -eq "token") {
            $value = "***"
        } elseif ($prop.Name -eq "roots") {
            $value = (($value | ForEach-Object { "{0}={1}" -f $_.name, $_.path }) -join "; ")
        }
        Write-Host ("{0,-20} {1}" -f $prop.Name, $value)
    }
} else {
    Write-Host "(missing - the bridge creates it on first start)"
}
Write-Host ""

# --- ports ------------------------------------------------------------------
Write-Host "--- ports ---"
$portList = @(
    @{ n = "bridge";           port = $Port },
    @{ n = "tailscale serve";  port = $ServePort },
    @{ n = "llama-server";     port = 8080 },
    @{ n = "LM Studio";        port = 1234 },
    @{ n = "hermes dashboard"; port = 9119 }
)
foreach ($p in $portList) {
    $open = (Get-NetTCPConnection -State Listen -LocalPort $p.port `
             -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0
    $state = if ($open) { "LISTENING" } else { "closed" }
    Write-Host ("{0,-18} :{1,-6} {2}" -f $p.n, $p.port, $state)
}
Write-Host ""

# --- local /ping -------------------------------------------------------------
Write-Host "--- bridge /ping ---"
try {
    $ping = Invoke-RestMethod "http://127.0.0.1:$Port/ping" -TimeoutSec 3
    if ($ping.app -eq "nex-bridge") {
        Write-Host "OK: Nex Bridge answers on 127.0.0.1:$Port (version $($ping.version), device '$($ping.name)')."
    } else {
        Write-Host "Something else answers on :$Port (app '$($ping.app)') - not the Nex Bridge."
    }
} catch {
    Write-Host "Bridge is OFF (nothing on 127.0.0.1:$Port). Start it: ops\start-bridge.ps1"
}
Write-Host ""

# --- tailscale serve ----------------------------------------------------------
Write-Host "--- tailscale serve ---"
$ts = $null
$hasServe = $false
if (Get-Command tailscale -ErrorAction SilentlyContinue) {
    $ts = & tailscale serve status 2>&1 | Out-String
    if ($ts -match "https://[^\s:]+:$ServePort") {
        $hasServe = $true
        Write-Host "Serve entry on :$ServePort exists."
    } else {
        Write-Host ($ts.Trim())
    }
} else {
    Write-Host "tailscale CLI not on PATH - skipping."
}

if (-not $hasServe -and (Get-Command tailscale -ErrorAction SilentlyContinue)) {
    Write-Host "Creating the serve entry (tailnet only, never funnel):"
    Write-Host "  tailscale serve --bg --https=$ServePort http://127.0.0.1:$Port"
    & tailscale serve --bg --https=$ServePort "http://127.0.0.1:$Port"
    Start-Sleep -Seconds 1
}
Write-Host ""

# --- public_url ----------------------------------------------------------------
if ($cfg) {
    $public = [string]$cfg.public_url
    if ([string]::IsNullOrWhiteSpace($public)) {
        $detected = $null
        if ($ts -and $ts -match "(https://[^\s:]+:$ServePort)") {
            $detected = $Matches[1]
        }
        if (-not $detected -and (Get-Command tailscale -ErrorAction SilentlyContinue)) {
            $fresh = & tailscale serve status 2>&1 | Out-String
            if ($fresh -match "(https://[^\s:]+:$ServePort)") {
                $detected = $Matches[1]
            }
        }
        if ($detected) {
            Push-Location $BridgeDir
            try {
                $verdict = & python -m nexbridge.fixconfig public-url $Config $detected 2>&1
            } finally {
                Pop-Location
            }
            Write-Host "public_url was empty -> set to $detected ($verdict)."
        } else {
            Write-Host 'public_url is empty and no serve address could be detected.'
        }
    } else {
        Write-Host "public_url: $public"
    }
}
Write-Host ""

# --- what the bridge says --------------------------------------------------------
Write-Host "--- bridge /v1/status ---"
if ($cfg -and $cfg.token) {
    try {
        $hdr = @{ Authorization = "Bearer $($cfg.token)" }
        $status = Invoke-RestMethod "http://127.0.0.1:$Port/v1/status" -Headers $hdr -TimeoutSec 5
        Write-Host ("Engine: {0}  (backend reachable: {1})" -f $status.lmstudio.engine, $status.lmstudio.reachable)
        $issues = @($status.issues)
        if ($issues.Count -gt 0) {
            Write-Host "Issues:"
            foreach ($i in $issues) { Write-Host "  - $i" }
        } else {
            Write-Host "No issues reported."
        }
    } catch {
        Write-Host "Bridge not answering /v1/status (off, or token mismatch)."
    }
} else {
    Write-Host "(no token in config - cannot query status)"
}
Write-Host ""
Write-Host "Done."
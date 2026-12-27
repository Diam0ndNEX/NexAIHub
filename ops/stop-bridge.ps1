# Stop ONLY the Nex Bridge (M17 item 6): python + nex_bridge.py in the command
# line, and first its guard (4.8), which would start it again. Anything else
# (the agent, llama-server, LM Studio, the Hermes dashboard) keeps running.
function Get-Own($script) {
    Get-CimInstance Win32_Process -Filter "Name = 'python.exe' OR Name = 'pythonw.exe'" |
        Where-Object { $_.CommandLine -match $script }
}

$found = $false
foreach ($p in Get-Own "nex_guard\.py") {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
foreach ($p in Get-Own "nex_bridge\.py") {
    $found = $true
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped Nex Bridge (PID $($p.ProcessId))."
}
if (-not $found) { Write-Host "Nex Bridge is not running." }
exit 0

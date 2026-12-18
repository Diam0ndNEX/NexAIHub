# Stop ONLY the Nex Bridge process (M17 item 6): python + nex_bridge.py in
# the command line. Anything else (the agent, llama-server, LM Studio, the
# Hermes dashboard) keeps running.
$Root = Split-Path $PSScriptRoot -Parent

$procs = Get-CimInstance Win32_Process -Filter "Name = 'python.exe' OR Name = 'pythonw.exe'" |
    Where-Object { $_.CommandLine -match "nex_bridge\.py" }

if (-not $procs) {
    Write-Host "Nex Bridge is not running."
    exit 0
}
foreach ($p in $procs) {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped Nex Bridge (PID $($p.ProcessId))."
}
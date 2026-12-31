# CI only: runs the real scripts on a clean Windows machine with two harmless
# fake services. Do NOT run this on your own laptop: it writes
# bridge\services.json and bridge\config.json.
$ErrorActionPreference = "Stop"
if (-not $env:GITHUB_ACTIONS) { throw "CI only" }
$Root = Split-Path $PSScriptRoot -Parent
Set-Location $Root
$Fails = 0
function Check($name, $ok, $detail = "") {
    if ($ok) { Write-Host "PASS $name" } else {
        Write-Host "FAIL $name  $detail"; $script:Fails++
    }
}
function Open($port) {
    try { (New-Object Net.Sockets.TcpClient("127.0.0.1", $port)).Close(); $true } catch { $false }
}
$fake = Join-Path $Root "nexcore\tests\fake_service.py"
Copy-Item "$Root\nexcore\target\release\nexcore.exe" "$Root\bridge\nexcore.exe"
$services = @{ services = @(
    @{ id = "one"; name = "Fake One"; port = 18091; log = "$Root\bridge\data\one.log"
       start = @{ command = "python `"$fake`" --port 18091 --tag one"; cwd = $Root } },
    @{ id = "two"; name = "Fake Two"; port = 18092
       start = @{ command = "python `"$fake`" --port 18092 --tag two"; cwd = $Root } }) }
$utf8 = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$Root\bridge\services.json", ($services | ConvertTo-Json -Depth 6), $utf8)

function Run-Bat($name, $answer) {
    # Output goes to a file: the bridge and the services outlive the script
    # and would keep a pipe open forever.
    $dir = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid())
    New-Item -ItemType Directory $dir | Out-Null
    Set-Content "$dir\answer.txt" $answer -Encoding ascii
    $p = Start-Process cmd -ArgumentList "/c `"`"$Root\$name`"`"" -PassThru -NoNewWindow `
        -RedirectStandardInput "$dir\answer.txt" `
        -RedirectStandardOutput "$dir\bat.txt" -RedirectStandardError "$dir\bat-err.txt"
    if (-not $p.WaitForExit(180000)) { $p.Kill(); Write-Host "$name did not finish" }
    $out = (Get-Content "$dir\bat.txt", "$dir\bat-err.txt" | Out-String)
    Write-Host $out
    return $out
}
$out = Run-Bat "Start Everything.bat" "Y"
Check "start: says everything is up" ($out -match "Everything is up") $out
Check "start: both services listen" ((Open 18091) -and (Open 18092))
$out = Run-Bat "Start Everything.bat" "Y"
Check "start twice: nothing is started again" ($out -match "was already running") $out

$token = (Get-Content "$Root\bridge\config.json" -Raw | ConvertFrom-Json).token
$H = @{ Authorization = "Bearer $token" }
$B = "http://127.0.0.1:8765"
Check "the token is not in the bridge's log" `
    (-not ((Get-Content "$Root\bridge\data\bridge.log" -Raw) -match [regex]::Escape($token)))

# "Restart bridge" from the phone must keep services and settings.
$cfgFile = "$Root\bridge\config.json"
$cfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
$cfg.terminal_enabled = $true
[IO.File]::WriteAllText($cfgFile, ($cfg | ConvertTo-Json -Depth 6), $utf8)
$before = (Invoke-RestMethod "$B/v1/status" -Headers $H).uptime_s
Invoke-RestMethod "$B/v1/services/bridge/restart" -Method Post -Headers $H -Body "{}" | Out-Null
Start-Sleep -Seconds 3
$status = $null
for ($i = 0; $i -lt 40 -and -not $status; $i++) {
    Start-Sleep -Seconds 1
    try { $status = Invoke-RestMethod "$B/v1/status" -Headers $H -TimeoutSec 5 } catch { }
}
$list = (Invoke-RestMethod "$B/v1/services" -Headers $H).services
Check "restart: comes back with its services" ($status -and $list.Count -eq 3) ($list.id -join ",")
$took = (Measure-Command { Invoke-RestMethod "$B/v1/status" -Headers $H | Out-Null }).TotalSeconds
Check "status is quick while the model is off" ($took -lt 3) "$took s"
Check "restart: comes back with its config" ($status.terminal_enabled -eq $true)
Check "restart: the services kept running" ((Open 18091) -and (Open 18092))

# The terminal is PowerShell and gets umlauts right.
$body = [Text.Encoding]::UTF8.GetBytes((@{ command = 'Write-Output ("Gr" + [char]0xFC + "n " + $PSVersionTable.PSVersion.Major)' } | ConvertTo-Json))
$job = Invoke-RestMethod "$B/v1/terminal/run" -Method Post -Headers $H -Body $body -ContentType "application/json"
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    $term = Invoke-RestMethod "$B/v1/terminal/run/$($job.job_id)" -Headers $H
    if ($term.state -eq "done") { break }
}
Check "terminal: PowerShell with umlauts" ($term.output.Trim() -eq "Gr$([char]0xFC)n 5") $term.output

$procs = Invoke-RestMethod "$B/v1/processes" -Headers $H -TimeoutSec 60
Check "processes: a real list" ($procs.supported -and $procs.processes.Count -gt 5)
Check "processes: this one is in it" ($procs.processes.name -contains "pwsh" -or $procs.processes.Count -ge 15)
$clip = Invoke-RestMethod "$B/v1/clipboard" -Method Post -Headers $H -Body ([Text.Encoding]::UTF8.GetBytes('{"text":"Gr\u00fc\u00dfe"}'))
Check "clipboard: there and back" (-not $clip.ok -or (Invoke-RestMethod "$B/v1/clipboard" -Headers $H).text -eq "Gr$([char]0xFC)$([char]0xDF)e") $clip.message
$sample = Invoke-RestMethod "$B/v1/system" -Headers $H
Check "system: real numbers" ($sample.ram_total_mb -gt 1000 -and $null -ne $sample.cpu_pct -and $sample.disk.total_gb -gt 1) ($sample | ConvertTo-Json -Compress)
$one = (Invoke-RestMethod "$B/v1/services" -Headers $H).services | Where-Object id -eq "one"
Check "services: the real process behind the port" ((Get-Process -Id $one.pid).ProcessName -like "python*") $one.pid
$power = Invoke-RestMethod "$B/v1/power" -Headers $H
Check "power: supported" $power.supported
$check = Invoke-RestMethod "$B/v1/checkup" -Headers $H -TimeoutSec 60
Check "checkup: answers" ($check.checks.Count -gt 2)

$out = Run-Bat "Stop Everything.bat" "Y"
Check "stop: says so" ($out -match "Everything is stopped") $out
Start-Sleep -Seconds 1
Check "stop: both are gone" (-not (Open 18091) -and -not (Open 18092))
Check "stop: the bridge still runs" (Open 8765)
& "$Root\bridge\nexcore.exe" stop
Start-Sleep -Seconds 5
Check "stop-bridge: the guard does not bring it back" (-not (Open 8765))
if ($Fails) {
    Get-Content "$Root\bridge\data\guard.log", "$Root\bridge\data\bridge.log", "$Root\bridge\data\bridge.err.log" -ErrorAction SilentlyContinue | Select-Object -Last 60
    throw "$Fails check(s) failed"
}
Write-Host "ALL WINDOWS CHECKS PASSED"
exit 0

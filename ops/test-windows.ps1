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
$fake = Join-Path $Root "bridge\fake_service.py"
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
$power = Invoke-RestMethod "$B/v1/power" -Headers $H
Check "power: supported" $power.supported
$check = Invoke-RestMethod "$B/v1/checkup" -Headers $H -TimeoutSec 60
Check "checkup: answers" ($check.checks.Count -gt 2)

# --- 4.8: the guard ---------------------------------------------------------
function Bridge-Pid {
    try { (Invoke-RestMethod "$B/v1/services" -Headers $H -TimeoutSec 10).services[0].pid } catch { $null }
}
function Wait-Bridge($old) {
    for ($i = 0; $i -lt 90; $i++) {
        $now = Bridge-Pid
        if ($now -and $now -ne $old) { return $now }
        Start-Sleep -Seconds 1
    }
    return $null
}
Check "guard: the bridge has one" ((Invoke-RestMethod "$B/v1/status" -Headers $H).guarded -eq $true)
$old = Bridge-Pid
Stop-Process -Id $old -Force
$new = Wait-Bridge $old
Check "guard: a killed bridge comes back" ([bool]$new) "$old -> $new"
Check "guard: the services did not notice" ((Open 18091) -and (Open 18092))
$log = Get-Content "$Root\bridge\data\bridge.log" -Raw
Check "guard: the log from before is still there" (([regex]::Matches($log, "Nex Bridge \S+ on port")).Count -ge 3)

# An update that loads but does not run: the way back, with real git.
$before = (git rev-parse HEAD)
$server = "$Root\bridge\nexbridge\server.py"
$text = [IO.File]::ReadAllText($server)
$broken = $text -replace '(?m)^    store = Store\(data_directory\)', "    raise RuntimeError('broken on purpose')`n    store = Store(data_directory)"
Check "guard: the test breaks the bridge" ($broken -ne $text)
[IO.File]::WriteAllText($server, $broken, $utf8)
git -c user.name=ci -c user.email=ci@ci commit -q -am "broken"
$after = (git rev-parse HEAD)
[IO.File]::WriteAllText("$Root\bridge\data\update-pending.json", (@{ before = $before; after = $after } | ConvertTo-Json), $utf8)
$old = Bridge-Pid
Invoke-RestMethod "$B/v1/services/bridge/restart" -Method Post -Headers $H -Body "{}" | Out-Null
Start-Sleep -Seconds 2
$new = Wait-Bridge $old
Check "guard: a broken update is taken back" ($new -and (git rev-parse HEAD) -eq $before) "$old -> $new"
$events = (Invoke-RestMethod "$B/v1/timeline" -Headers $H).events
Check "guard: and the timeline says so" (($events.text -join "|") -match "the old one is back.*|.*broken on purpose")
Check "guard: the services still run" ((Open 18091) -and (Open 18092))

$out = Run-Bat "Stop Everything.bat" "Y"
Check "stop: says so" ($out -match "Everything is stopped") $out
Start-Sleep -Seconds 1
Check "stop: both are gone" (-not (Open 18091) -and -not (Open 18092))
Check "stop: the bridge still runs" (Open 8765)
& "$PSScriptRoot\stop-bridge.ps1"
Start-Sleep -Seconds 5
Check "stop-bridge: the guard does not bring it back" (-not (Open 8765))
if ($Fails) {
    Get-Content "$Root\bridge\data\guard.log", "$Root\bridge\data\bridge.log", "$Root\bridge\data\bridge.err.log" -ErrorAction SilentlyContinue | Select-Object -Last 60
    throw "$Fails check(s) failed"
}
Write-Host "ALL WINDOWS CHECKS PASSED"
exit 0

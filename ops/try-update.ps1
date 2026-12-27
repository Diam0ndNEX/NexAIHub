# Temporary: a running 4.7.0 updates itself to this version, then to a broken one.
$ErrorActionPreference = "Stop"
$Fails = 0
function Check($name, $ok, $detail = "") { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name  $detail"; $script:Fails++ } }
$new = (git rev-parse HEAD)
git fetch -q --unshallow origin
$T = Join-Path $env:RUNNER_TEMP "upd test"
New-Item -ItemType Directory $T | Out-Null
$origin = "$T\origin.git"; $lap = "$T\laptop"; $work = "$T\work"
git clone -q --bare . $origin
git -C $origin branch -f main $new
git -C $origin symbolic-ref HEAD refs/heads/main
git clone -q $origin $lap
git clone -q $origin $work
git -C $lap reset -q --hard 490bad5
& "$lap\ops\start-bridge.ps1" | Write-Host
$B = "http://127.0.0.1:8765"
Start-Sleep 3
$H = @{ Authorization = "Bearer $((Get-Content "$lap\bridge\config.json" -Raw | ConvertFrom-Json).token)" }
$s = Invoke-RestMethod "$B/v1/status" -Headers $H
Check "old version runs" ($s.version -eq "4.7.0") $s.version
function Update-It($until) {
    Invoke-RestMethod "$B/v1/updates/run" -Method Post -Headers $H -Body '{"ids":["bridge"]}' -ContentType "application/json" | Out-Null
    $start = Get-Date
    for ($i = 0; $i -lt 200; $i++) {
        Start-Sleep 1
        try { $j = (Invoke-RestMethod "$B/v1/updates" -Headers $H -TimeoutSec 10).job } catch { continue }
        if (-not $j.running) { break }
    }
    Write-Host "took $([int]((Get-Date) - $start).TotalSeconds) s: $($j | ConvertTo-Json -Depth 5 -Compress)"
    return $j
}
$j = Update-It
$s = Invoke-RestMethod "$B/v1/status" -Headers $H
Check "4.7.0 -> 4.8.0, guarded" ($j.ok -and $s.version -eq "4.8.0" -and $s.guarded) ($s | ConvertTo-Json -Depth 4)
# 4.8.0 -> a good one
Set-Content "$work\note.txt" "x"
git -C $work add -A; git -C $work -c user.name=c -c user.email=c@c commit -qm good; git -C $work push -q origin main
$good = git -C $work rev-parse HEAD
$j = Update-It
Check "4.8.0 -> a good one" ($j.ok -and (git -C $lap rev-parse HEAD) -eq $good) ($j | ConvertTo-Json -Depth 4)
# -> a broken one
$f = "$work\bridge\nexbridge\server.py"
$t = [IO.File]::ReadAllText($f) -replace '(?m)^    store = Store\(data_directory\)', "    raise RuntimeError('broken on purpose')"
[IO.File]::WriteAllText($f, $t)
git -C $work -c user.name=c -c user.email=c@c commit -qam broken; git -C $work push -q origin main
$j = Update-It
Check "-> a broken one is taken back" ($j.ok -eq $false -and $j.message -match "old one is back" -and (git -C $lap rev-parse HEAD) -eq $good) ($j | ConvertTo-Json -Depth 4)
& "$lap\ops\stop-bridge.ps1" | Write-Host
Start-Sleep 5
$up = $true; try { Invoke-RestMethod "$B/ping" -TimeoutSec 3 | Out-Null } catch { $up = $false }
Check "stopped for good" (-not $up)
Get-Content "$lap\bridge\data\guard.log"
if ($Fails) { Get-Content "$lap\bridge\data\bridge.err.log" -Tail 40; throw "$Fails failed" }
exit 0

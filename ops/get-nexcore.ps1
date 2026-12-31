# Makes sure bridge\nexcore.exe is there: downloads the newest finished one
# from the GitHub releases and compares its checksum. Later updates happen in
# the app (Settings > Updates). ASCII only.
param([switch]$Force)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$Exe = Join-Path (Split-Path $PSScriptRoot -Parent) "bridge\nexcore.exe"
if ((Test-Path $Exe) -and -not $Force) { exit 0 }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try {
    Write-Host "  Downloading nexcore.exe ..."
    $releases = Invoke-RestMethod "https://api.github.com/repos/Diam0ndNEX/NexCore/releases?per_page=20" -TimeoutSec 30
    $asset = $releases | ForEach-Object { $_.assets } |
        Where-Object { $_.name -match '^nexcore-\d+\.\d+\.\d+-windows-x64\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw "GitHub has no finished program yet" }
    Invoke-WebRequest $asset.browser_download_url -OutFile "$Exe.part" -UseBasicParsing -TimeoutSec 300
    $sum = "sha256:" + (Get-FileHash "$Exe.part" -Algorithm SHA256).Hash.ToLower()
    if ($sum -ne $asset.digest) { throw "the downloaded file is damaged" }
    Move-Item "$Exe.part" $Exe -Force
    Write-Host "  $($asset.name) is ready."
} catch {
    Remove-Item "$Exe.part" -ErrorAction SilentlyContinue
    Write-Host "  Could not get nexcore.exe: $_" -ForegroundColor Red
    exit 1
}

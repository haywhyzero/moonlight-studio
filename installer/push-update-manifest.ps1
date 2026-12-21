<#
.SYNOPSIS
Publishes the Windows update manifest (latest.json) to R2 so installed
apps can discover new releases.

.EXAMPLE
.\push-update-manifest.ps1 -Version 1.1.9
.\push-update-manifest.ps1 -Version 1.1.9 -Notes "Beatrice auto-pitch, update manager"
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$Notes = '',

    [string]$ExePath = (Join-Path $PSScriptRoot 'dist\MoonlightStudio-setup.exe'),

    [string]$Bucket = 'moonlight-downloads',

    [string]$PublicBase = 'https://moonlight-download.aerovyx.net'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $ExePath)) {
    throw "Installer not found: $ExePath"
}

$hash = (Get-FileHash -Algorithm SHA256 -Path $ExePath).Hash
$size = (Get-Item $ExePath).Length

# Versioned object name: the bare MoonlightStudio-setup.exe URL is edge
# cached and can keep serving an old installer after an update lands.
$objectName = "windows/MoonlightStudio-$Version-setup.exe"

$manifest = [ordered]@{
    version    = $Version
    url        = "$PublicBase/$objectName"
    sha256     = $hash.ToLowerInvariant()
    sizeBytes  = $size
    notes      = $Notes
    releasedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTH:mm:ssZ')
} | ConvertTo-Json

$manifestFile = Join-Path $env:TEMP 'moonlight-latest.json'
[System.IO.File]::WriteAllText($manifestFile, $manifest, [System.Text.UTF8Encoding]::new($false))

Write-Host "Manifest for $Version (sha256 $hash, $size bytes):"
Write-Host $manifest

# Retry: R2 puts via wrangler occasionally time out.
for ($i = 1; $i -le 3; $i++) {
    & wrangler r2 object put "$Bucket/$objectName" --file $ExePath --content-type application/octet-stream --remote
    if ($LASTEXITCODE -eq 0) { break }
    Write-Host "Attempt $i failed; retrying..."
    Start-Sleep -Seconds 3
}
if ($LASTEXITCODE -ne 0) { throw "wrangler upload of $objectName failed after 3 attempts" }

for ($i = 1; $i -le 3; $i++) {
    & wrangler r2 object put "$Bucket/windows/latest.json" --file $manifestFile --remote
    if ($LASTEXITCODE -eq 0) { break }
    Write-Host "Manifest attempt $i failed; retrying..."
    Start-Sleep -Seconds 3
}
if ($LASTEXITCODE -ne 0) { throw 'wrangler manifest upload failed after 3 attempts' }

# Verify what landed, since the edge cache can be stale.
$check = Invoke-RestMethod -Uri "$PublicBase/windows/latest.json?v=$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
if ($check.version -ne $Version) {
    Write-Warning "Manifest at the public URL still shows version '$($check.version)'; the edge cache may need a purge or the ?v= cache-buster."
} else {
    Write-Host "Verified: public manifest reports $Version"
}
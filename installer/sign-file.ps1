# Signs one file with signtool.exe. Used by build-installer.ps1 for the app
# payload and by Inno Setup for the setup executable and uninstaller.
#
# Configure one of:
#   MOONLIGHT_SIGN_PFX + MOONLIGHT_SIGN_PFX_PASSWORD
#   MOONLIGHT_SIGN_SUBJECT
# Optional: MOONLIGHT_SIGN_TIMESTAMP (RFC 3161 URL)

param(
    [Parameter(Mandatory = $true)]
    [string]$File
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $File)) {
    throw "File to sign was not found: $File"
}

$timestamp = $env:MOONLIGHT_SIGN_TIMESTAMP
$skipTimestamp = $false
if ($timestamp -eq '-' -or $timestamp -eq 'none') {
    $skipTimestamp = $true
    $timestamp = ''
}
if (-not $timestamp -and -not $skipTimestamp) {
    $timestamp = 'http://timestamp.digicert.com'
}

$pfx = $env:MOONLIGHT_SIGN_PFX
$subject = $env:MOONLIGHT_SIGN_SUBJECT
if (-not $pfx -and -not $subject) {
    Write-Warning 'No signing certificate configured; leaving the file unsigned.'
    exit 0
}

$signtool = $null
$command = Get-Command signtool.exe -ErrorAction SilentlyContinue
if ($command) {
    $signtool = $command.Source
}
if (-not $signtool) {
    $kits = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'),
        (Join-Path $env:ProgramFiles 'Windows Kits\10\bin')
    ) | Where-Object { $_ -and (Test-Path $_) }
    foreach ($kit in $kits) {
        $found = Get-ChildItem -Path $kit -Filter signtool.exe -Recurse `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\signtool\.exe$' } |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) {
            $signtool = $found.FullName
            break
        }
    }
}
if (-not $signtool) {
    throw 'signtool.exe was not found. Install the Windows SDK signing tools.'
}

$arguments = @('sign', '/fd', 'sha256')
if (-not $skipTimestamp) {
    $arguments += @('/tr', $timestamp, '/td', 'sha256')
}
if ($pfx) {
    $arguments += @('/f', $pfx)
    if ($env:MOONLIGHT_SIGN_PFX_PASSWORD) {
        $arguments += @('/p', $env:MOONLIGHT_SIGN_PFX_PASSWORD)
    }
}
else {
    $arguments += @('/n', $subject)
}
$arguments += $File

& $signtool @arguments
if ($LASTEXITCODE -ne 0) {
    throw "signtool failed for $File with exit code $LASTEXITCODE."
}
Write-Host "Signed $File" -ForegroundColor Green

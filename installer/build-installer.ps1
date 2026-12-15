# Stages the Flutter release build, the Python worker scripts, the native
# virtual camera, and the Inno Setup script into a single Windows installer.
#
# Model weights, the portable Python runtime, and FFmpeg are NOT bundled: the
# in-app model manager downloads them per user into
# %LOCALAPPDATA%\Moonlight Studio\engines.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1
#   powershell ... -SkipFlutterBuild -SkipVcamBuild
#   powershell ... -SelfSign     # local certificate, no purchased cert needed
#
# Code signing is optional. Set either:
#   MOONLIGHT_SIGN_PFX + MOONLIGHT_SIGN_PFX_PASSWORD
#   MOONLIGHT_SIGN_SUBJECT   (subject name in the certificate store)
# and optionally:
#   MOONLIGHT_SIGN_TIMESTAMP (defaults to a public RFC 3161 endpoint)
#
# -SelfSign generates/reuses installer\certs\self-signed.pfx when no real
# certificate is configured. It proves the files were not modified after
# signing, but SmartScreen still warns unless the certificate is trusted.
#
# Requires Inno Setup 6.6+ or 7 (https://jrsoftware.org/isinfo.php) and, for the
# virtual camera, Visual Studio C++ build tools.

param(
    [string]$Version = '',
    [switch]$SkipFlutterBuild,
    [switch]$SkipVcamBuild,
    [string]$VcamDll = '',
    [string]$InnoCompiler = '',
    [switch]$SelfSign,
 # M14: release builds must be signed with a CA-backed certificate. Without it
 # the installer, and the elevated moonlight-vcam.dll registration, run as
 # unverified code. Pass -AllowUnsigned for local debug builds only.
 [switch]$AllowUnsigned
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$app = Join-Path $root 'app'
$stage = Join-Path $PSScriptRoot 'stage'
$iss = Join-Path $PSScriptRoot 'moonlight-studio.iss'
$releaseExeName = 'moonlight_studio.exe'
$vcamName = 'moonlight-vcam.dll'

function Get-RepoVersion {
    $match = Select-String -Path (Join-Path $app 'pubspec.yaml') `
        -Pattern '^version:\s*(\S+)' | Select-Object -First 1
    if (-not $match) { return '1.0.0' }
    return $match.Matches[0].Groups[1].Value.Split('+')[0]
}

function Get-QuadVersion([string]$value) {
    $parts = @($value.Split('.') | ForEach-Object {
            $number = 0
            [void][int]::TryParse($_, [ref]$number)
            [Math]::Max(0, [Math]::Min(65535, $number))
        })
    while ($parts.Count -lt 4) { $parts += 0 }
    if ($parts.Count -gt 4) { $parts = $parts[0..3] }
    return ($parts -join '.')
}

function Find-SignTool {
    $command = Get-Command signtool.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $kits = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'),
        (Join-Path $env:ProgramFiles 'Windows Kits\10\bin')
    ) | Where-Object { $_ -and (Test-Path $_) }
    foreach ($kit in $kits) {
        $found = Get-ChildItem -Path $kit -Filter signtool.exe -Recurse `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\signtool\.exe$' } |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

if (-not $Version) { $Version = Get-RepoVersion }
$versionQuad = Get-QuadVersion $Version
Write-Host "Moonlight Studio installer $Version ($versionQuad)" -ForegroundColor Cyan

# 1. Native DirectShow virtual camera.
if (-not $VcamDll) {
    $VcamDll = Join-Path $root "native\moonlight-vcam\build\$vcamName"
}
if (-not $SkipVcamBuild -and -not (Test-Path $VcamDll)) {
    Write-Host 'Building the Moonlight virtual camera...' -ForegroundColor Yellow
    & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $root 'native\moonlight-vcam\build.ps1') `
        -Configuration Release
    if ($LASTEXITCODE -ne 0) { throw 'Virtual camera build failed.' }
}
if (-not (Test-Path $VcamDll)) {
    throw "Virtual camera DLL not found: $VcamDll. Build it first or pass -VcamDll."
}

# 2. Flutter release bundle.
if (-not $SkipFlutterBuild) {
    Write-Host 'Building the Flutter Windows release...' -ForegroundColor Yellow
    Push-Location $app
    try {
        # Bake the release version into the UI (AppVersion in branding.dart) so the
# sidebar/About text can never drift from pubspec.yaml again.
& flutter build windows --release "--dart-define=APP_VERSION=$Version"
        if ($LASTEXITCODE -ne 0) { throw 'flutter build windows failed.' }
    }
    finally { Pop-Location }
}

$buildRoot = Join-Path $app 'build\windows'
if (-not (Test-Path $buildRoot)) {
    throw "No Flutter Windows build at $buildRoot. Build the app first or omit -SkipFlutterBuild."
}
$releaseExe = Get-ChildItem -Path $buildRoot `
    -Filter $releaseExeName -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\Release\\' } |
    Select-Object -First 1
if (-not $releaseExe) {
    throw "Could not find $releaseExeName under app\build\windows. Build the app first."
}
$releaseDir = $releaseExe.Directory.FullName

# 3. Fresh staging directory.
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
Copy-Item -Path (Join-Path $releaseDir '*') -Destination $stage -Recurse -Force
Copy-Item -Path $VcamDll -Destination (Join-Path $stage $vcamName) -Force
foreach ($name in @('LICENSE', 'LICENSE.txt', 'NOTICE')) {
    $source = Join-Path $root $name
    if (Test-Path $source) { Copy-Item $source (Join-Path $stage $name) -Force }
}
if (-not (Test-Path (Join-Path $stage 'data'))) {
    throw 'The staged bundle has no data folder; the Flutter build did not complete.'
}

# 3b. Python worker code. The setup ships the scripts so relative
#     "python/workers/..." paths resolve from {app}, but not the model weights:
#     checkpoints are installed per user by the model manager, and the 2.6 GB
#     LivePortrait set would otherwise dominate the download.
$pythonSource = Join-Path $root 'python'
if (-not (Test-Path $pythonSource)) {
    throw "Python worker sources not found: $pythonSource"
}
$pythonTarget = Join-Path $stage 'python'
$excludedDirs = @(
    '__pycache__',
    '.git',
    (Join-Path $pythonSource 'tests'),
    (Join-Path $pythonSource 'workers\liveportrait_worker\liveportrait\pretrained_weights'),
    (Join-Path $pythonSource 'workers\wav2lip_worker\wav2lip\checkpoints')
)
$robocopyArgs = @(
    $pythonSource, $pythonTarget,
    '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP',
    '/XF', '*.pyc',
    '/XD'
) + $excludedDirs
& robocopy @robocopyArgs | Out-Null
$robocopyExit = $LASTEXITCODE
if ($robocopyExit -gt 7) {
    throw "Could not stage python/ (robocopy exit code $robocopyExit)."
}
$stagedWorker = Join-Path $pythonTarget 'workers\motion_worker\main.py'
if (-not (Test-Path $stagedWorker)) {
    throw "The staged bundle is missing $stagedWorker."
}
$pythonMb = (Get-ChildItem $pythonTarget -Recurse -File |
        Measure-Object Length -Sum).Sum / 1MB
Write-Host ('Staged Python worker code ({0:N1} MB).' -f $pythonMb) -ForegroundColor Green

$stagedExe = Join-Path $stage $releaseExeName
$stagedVcam = Join-Path $stage $vcamName
$info = (Get-Item $stagedExe).VersionInfo
Write-Host "Staged $($info.ProductName) $($info.ProductVersion) - $($info.CompanyName)" `
    -ForegroundColor Green

# 4. Optional payload signing. Inno Setup signs the setup and uninstaller
#    through the same script when a certificate is configured.
if ($SelfSign -and
    -not $env:MOONLIGHT_SIGN_PFX -and
    -not $env:MOONLIGHT_SIGN_SUBJECT) {
    Write-Host 'Preparing a self-signed code-signing certificate...' -ForegroundColor Yellow
    & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $PSScriptRoot 'create-self-signed-cert.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'Self-signed certificate creation failed.' }
    $env:MOONLIGHT_SIGN_PFX = Join-Path $PSScriptRoot 'certs\self-signed.pfx'
    if (-not $env:MOONLIGHT_SIGN_PFX_PASSWORD) {
        # M14: the previous 'moonlight-dev' default was public knowledge, so it
 # gave no protection at all. Read the password the helper generated.
 $pwFile = Join-Path $PSScriptRoot 'certs\self-signed.pfx.password'
 if (-not (Test-Path $pwFile)) {
 throw "MOONLIGHT_SIGN_PFX_PASSWORD is not set and $pwFile was not found."
 }
 $env:MOONLIGHT_SIGN_PFX_PASSWORD = (Get-Content $pwFile -Raw).Trim()
    }
    # A timestamp only proves when a trusted signature was made; for a local
    # self-signed build it adds a network round-trip and can hang offline.
    if (-not $env:MOONLIGHT_SIGN_TIMESTAMP) {
        $env:MOONLIGHT_SIGN_TIMESTAMP = 'none'
    }
    Write-Host 'Signing with a self-signed certificate: the files are tamper-' -ForegroundColor Yellow
    Write-Host 'evident, but SmartScreen still warns until the certificate is trusted.' -ForegroundColor Yellow
}

$hasSigning = [bool]($env:MOONLIGHT_SIGN_PFX -or $env:MOONLIGHT_SIGN_SUBJECT)
if (-not $hasSigning) {
  # M14: an unsigned installer registers an elevated DLL with regsvr32, so
  # shipping it unverified is not acceptable for a release. Fail closed and
  # require an explicit opt-out for local debug builds.
  if (-not $AllowUnsigned) {
    throw @'
Refusing to build an unsigned installer (M14).

Set a CA-backed code-signing certificate:
  MOONLIGHT_SIGN_PFX + MOONLIGHT_SIGN_PFX_PASSWORD
  or MOONLIGHT_SIGN_SUBJECT (name in the certificate store)

A self-signed certificate does not satisfy this: SmartScreen warns and no
other machine trusts it. For a local debug build only, pass -AllowUnsigned.
'@
  }
  Write-Host 'WARNING: building an UNSIGNED installer. Do not distribute this.' -ForegroundColor Red
}
if ($hasSigning) {
    $signScript = Join-Path $PSScriptRoot 'sign-file.ps1'
    if (-not (Find-SignTool)) {
        throw 'Signing was requested but signtool.exe was not found. Install the Windows SDK.'
    }
    Write-Host 'Signing the app payload...' -ForegroundColor Yellow
    foreach ($file in @($stagedExe, $stagedVcam)) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signScript -File $file
        if ($LASTEXITCODE -ne 0) { throw "Signing failed for $file." }
    }
}

# 5. Locate Inno Setup and compile.
if (-not $InnoCompiler) {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 7\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 7\ISCC.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 7\ISCC.exe')
    ) | Where-Object { $_ -and (Test-Path $_) }
    $InnoCompiler = $candidates | Select-Object -First 1
}
if (-not $InnoCompiler) {
    $command = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($command) { $InnoCompiler = $command.Source }
}
if (-not $InnoCompiler -or -not (Test-Path $InnoCompiler)) {
    throw 'Inno Setup 6 or 7 was not found. Install it from https://jrsoftware.org/isinfo.php or pass -InnoCompiler.'
}

$innoArgs = @(
    "/DAppVersion=$Version",
    "/DAppVersionQuad=$versionQuad",
    "/DStageDir=$stage"
)
if ($hasSigning) {
    # $q and $f are Inno placeholders: $q becomes a double quote, $f the file
    # being signed. Keep them literal so paths with spaces survive.
    $signCommand = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File $q' +
        (Join-Path $PSScriptRoot 'sign-file.ps1') + '$q -File $f'
    $innoArgs = @('/DSignToolName=moonlight', "/Smoonlight=$signCommand") + $innoArgs
}
$innoArgs += $iss

Write-Host 'Compiling the installer...' -ForegroundColor Yellow
& $InnoCompiler @innoArgs
if ($LASTEXITCODE -ne 0) { throw 'Inno Setup compilation failed.' }

$output = Join-Path $PSScriptRoot "dist\MoonlightStudio-$Version-setup.exe"
if (-not (Test-Path $output)) {
    throw "ISCC finished but $output was not produced."
}
if ($hasSigning) {
    Write-Host "Built and signed: $output" -ForegroundColor Green
}
else {
    Write-Host "Built (unsigned): $output" -ForegroundColor Green
    Write-Host 'Re-run with -SelfSign, or set MOONLIGHT_SIGN_PFX / MOONLIGHT_SIGN_SUBJECT, to sign it.'
}

# Builds the DirectShow verification probe (x64).
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File native\moonlight-vcam\build-probe.ps1
#
# Produces native\moonlight-vcam\build\vcam_probe.exe. The probe is a
# development tool: it enumerates video devices and can run a real capture
# graph against the virtual camera.

$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $here 'src'
$tools = Join-Path $here 'tools'
$out = Join-Path $here 'build'
New-Item -ItemType Directory -Force -Path $out | Out-Null

$candidates = @(
    "$env:ProgramFiles\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat",
    "$env:ProgramFiles\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat",
    "$env:ProgramFiles\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
    "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
)
$vcvars = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $vcvars) {
    throw "Could not find vcvars64.bat. Install Visual Studio C++ build tools, or add the path to this script."
}

$exe = Join-Path $out 'vcam_probe.exe'
Remove-Item $exe -ErrorAction SilentlyContinue

$command = "`"$vcvars`" >nul && cl /nologo /EHsc /std:c++17 /O2 /MT /DNDEBUG " +
    "/DWIN32_LEAN_AND_MEAN /DNOMINMAX /DUNICODE /D_UNICODE " +
    "`"$(Join-Path $tools 'vcam_probe.cpp')`" /Fo:`"$out\\`" " +
    "/link /SUBSYSTEM:CONSOLE /OUT:`"$exe`" ole32.lib oleaut32.lib strmiids.lib uuid.lib"

cmd /c $command
if ($LASTEXITCODE -ne 0) { throw "Probe build failed with exit code $LASTEXITCODE" }

Write-Host ""
Write-Host "Built: $exe"
Write-Host "Enumerate: $exe list"
Write-Host "Grab:      $exe grab `"Moonlight Studio Camera`" 3000 640 360"

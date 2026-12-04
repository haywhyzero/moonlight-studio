# Builds the Moonlight Studio DirectShow virtual camera (x64).
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File native\moonlight-vcam\build.ps1
#   powershell ... -File ... -Configuration Debug
#
# Requires Visual Studio (Build Tools or Community) with the C++ workload and
# a Windows SDK. The DLL is produced in native\moonlight-vcam\build\.

param(
    [ValidateSet('Release', 'Debug')]
    [string]$Configuration = 'Release'
)

$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $here 'src'
$out = Join-Path $here 'build'
New-Item -ItemType Directory -Force -Path $out | Out-Null

# Locate vcvars64.bat without depending on vswhere being installed.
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

$dll = Join-Path $out 'moonlight-vcam.dll'
$pdb = Join-Path $out 'moonlight-vcam.pdb'
# Link to a staging name first: a failed compile must not delete a working
# DLL, and a locked DLL can be reported together with the processes holding
# it (the linker's LNK1104 does not name them).
$stagedDll = Join-Path $out 'moonlight-vcam.build.dll'
$stagedPdb = Join-Path $out 'moonlight-vcam.build.pdb'
Remove-Item $stagedDll, $stagedPdb -ErrorAction SilentlyContinue

$defines = '/DWIN32_LEAN_AND_MEAN /DNOMINMAX /DUNICODE /D_UNICODE /D_WIN32_WINNT=0x0601'
$warnings = '/W3 /WX-'
if ($Configuration -eq 'Debug') {
    $flags = '/Od /Zi /MDd /RTC1'
} else {
    $flags = '/O2 /MT /DNDEBUG'
}

$sources = @(
    (Join-Path $src 'vcam_filter.cpp'),
    (Join-Path $src 'vcam_dll.cpp')
)
$def = Join-Path $src 'vcam.def'

$command = "`"$vcvars`" >nul && cl /nologo /LD /EHsc /std:c++17 $flags $defines $warnings " +
    "$($sources -join ' ') /Fo:`"$out\\`" /link /DEF:`"$def`" /OUT:`"$stagedDll`" /PDB:`"$stagedPdb`" /IMPLIB:`"$out\\vcam_filter.lib`" ole32.lib oleaut32.lib advapi32.lib strmiids.lib quartz.lib uuid.lib"

cmd /c $command
if ($LASTEXITCODE -ne 0) { throw "Build failed with exit code $LASTEXITCODE" }

function Get-DllHolders([string]$Path) {
    $holders = @()
    foreach ($process in Get-Process -ErrorAction SilentlyContinue) {
        try {
            $module = $process.Modules | Where-Object { $_.FileName -eq $Path }
            if ($module) { $holders += "$($process.ProcessName) (pid $($process.Id))" }
        } catch {
            # Protected processes cannot enumerate their modules; skip them.
        }
    }
    return $holders
}

# Browsers keep the DirectShow filter mapped after a page used the virtual
# camera, and Windows refuses to replace a mapped image.
if (Test-Path $dll) {
    try {
        $probe = [System.IO.File]::Open($dll, 'Open', 'Write', 'None')
        $probe.Close()
    } catch {
        $holders = Get-DllHolders $dll
        $detail = if ($holders.Count -gt 0) { $holders -join ', ' } else { 'an unidentified process' }
        throw "The new filter was built at $stagedDll, but $dll is loaded by $detail. Close those apps (a browser, OBS, or Moonlight Studio) and run the build again."
    }
    Remove-Item $dll -Force
}
Move-Item $stagedDll $dll -Force
# Release builds link with /MT and no /Zi, so the linker produces no PDB.
# Only stage it when it actually exists.
if (Test-Path $stagedPdb) {
    Remove-Item $pdb -ErrorAction SilentlyContinue
    Move-Item $stagedPdb $pdb -Force
}

Write-Host ""
Write-Host "Built: $dll"
Write-Host "Register for the current user (no admin):"
Write-Host "  regsvr32 /s `"$dll`""
Write-Host "Register for all users (elevated prompt):"
Write-Host "  Start-Process regsvr32 -ArgumentList '/s `"$dll`"' -Verb RunAs"

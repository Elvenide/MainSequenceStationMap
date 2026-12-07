$ErrorActionPreference = "Stop"

$vswhere = "C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) {
    Write-Error "Visual Studio Build Tools not found. Install via an elevated PowerShell:`n  winget install -e --id Microsoft.VisualStudio.2022.BuildTools --override `"--passive --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended`""
    exit 1
}

$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) {
    Write-Error "MSVC x64 C++ Build Tools workload not installed in Visual Studio."
    exit 1
}

$vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"
$cmake = "C:\Program Files\CMake\bin\cmake.exe"
if (-not (Test-Path $cmake)) {
    $cmakeCmd = Get-Command cmake -ErrorAction SilentlyContinue
    if ($cmakeCmd) { $cmake = $cmakeCmd.Source } else { Write-Error "cmake.exe not found"; exit 1 }
}

$cppDir = $PSScriptRoot
$buildDir = Join-Path $cppDir "build"
$cmdLine = "call `"$vcvars`" && `"$cmake`" -S `"$cppDir`" -B `"$buildDir`" -G `"NMake Makefiles`" -DCMAKE_BUILD_TYPE=Release && `"$cmake`" --build `"$buildDir`""
cmd /c $cmdLine
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$outDll = Join-Path (Split-Path $cppDir -Parent) "dlls\main.dll"
if (Test-Path $outDll) {
    $fi = Get-Item $outDll
    Write-Host "SUCCESS: Built $($fi.FullName) ($($fi.Length) bytes)"
} else {
    Write-Error "Build succeeded but dlls\main.dll was not found!"
    exit 1
}

<#
.SYNOPSIS
    Package ParaAir Windows binaries and WinFsp FLOSS attribution into a distributable archive (and optional MSI).
.EXAMPLE
    pwsh -File scripts/windows/package.ps1 -Version 0.2.0
#>
[CmdletBinding()]
param(
    [string]$Version = "0.2.0",
    [string]$WinFspDir = "${env:ProgramFiles(x86)}\WinFsp",
    [string]$SqliteDir = "",
    [switch]$BuildMsi
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$DistRoot = Join-Path $RepoRoot ".build-windows\dist"
$StageDir = Join-Path $DistRoot "ParaAir-$Version-windows"

& (Join-Path $PSScriptRoot "build.ps1") -Configuration release -WinFspDir $WinFspDir -SqliteDir $SqliteDir

Push-Location $RepoRoot
try {
    $BinPath = (& swift build -c release --show-bin-path).Trim()
} finally {
    Pop-Location
}

if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

foreach ($bin in @("paraair.exe", "paraair-winfsp.exe")) {
    $src = Join-Path $BinPath $bin
    if (-not (Test-Path $src)) { throw "Expected built binary missing: $src" }
    Copy-Item $src $StageDir -Force
}

# Include licence and WinFsp FLOSS exception notices (required by WinFsp License.txt).
Copy-Item (Join-Path $RepoRoot "LICENSE") $StageDir -Force
Copy-Item (Join-Path $RepoRoot "NOTICE") $StageDir -Force
Copy-Item (Join-Path $RepoRoot "windows\THIRD-PARTY-NOTICES-WINDOWS.md") $StageDir -Force

$ZipPath = Join-Path $DistRoot "ParaAir-$Version-windows.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ZipPath
Write-Host "Staged portable archive: $ZipPath"

if ($BuildMsi) {
    $wix = Get-Command wix -ErrorAction SilentlyContinue
    if (-not $wix) {
        throw "WiX v4 toolset not found. Install with 'dotnet tool install --global wix'."
    }
    $MsiOut = Join-Path $DistRoot "ParaAir-$Version-windows.msi"
    & wix build (Join-Path $RepoRoot "windows\installer\ParaAir.wxs") `
        -d "ProductVersion=$Version" `
        -d "StageDir=$StageDir" `
        -o $MsiOut
    if ($LASTEXITCODE -ne 0) { throw "WiX MSI build failed" }
    Write-Host "Built MSI installer: $MsiOut"
}

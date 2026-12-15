<#
.SYNOPSIS
    Package ParaAir Windows binaries, Swift runtime DLLs, quick-start guide, and WinFsp
    FLOSS attribution into a self-contained ZIP archive (and optional WiX v4 MSI) with SHA-256 files.
.EXAMPLE
    pwsh -File scripts/windows/package.ps1 -Version 0.1.0-win-alpha.1 -BuildMsi
#>
[CmdletBinding()]
param(
    [string]$Version = "0.1.0-win-alpha.1",
    [string]$WinFspDir = "${env:ProgramFiles(x86)}\WinFsp",
    [string]$SqliteDir = "",
    [switch]$SkipBuild,
    [switch]$BuildMsi
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$DistRoot = Join-Path $RepoRoot ".build-windows\dist"
$Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$StageName = "ParaAir-$Version-windows-$Arch"
$StageDir = Join-Path $DistRoot $StageName

if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot "build.ps1") -Configuration release -Version $Version -WinFspDir $WinFspDir -SqliteDir $SqliteDir -RequireVersionInfo
}

Push-Location $RepoRoot
try {
    $BinPath = (& swift build -c release --show-bin-path).Trim()
} finally {
    Pop-Location
}

if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

foreach ($bin in @("ParaAir.exe", "paraair-cli.exe", "paraair-winfsp.exe")) {
    $src = Join-Path $BinPath $bin
    if (-not (Test-Path $src)) { throw "Expected built binary missing: $src" }
    # Without VERSIONINFO and a build number the app sends X-ParaAir-Client win/dev, which the service refuses
    # outside dev mode: never ship that (build.ps1 -RequireVersionInfo).
    $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($src)
    if ($info.ProductPrivatePart -le 0 -or ($info.ProductMajorPart + $info.ProductMinorPart + $info.ProductBuildPart) -le 0) {
        throw "$bin has no VERSIONINFO build number ($($info.ProductMajorPart).$($info.ProductMinorPart).$($info.ProductBuildPart).$($info.ProductPrivatePart)); rebuild with build.ps1 -RequireVersionInfo."
    }
    Copy-Item $src $StageDir -Force
}

# Copy any DLLs produced alongside the binaries in SwiftPM's bin directory.
Get-ChildItem -Path $BinPath -Filter "*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
    Copy-Item $_.FullName $StageDir -Force
}

# Bundle Swift Windows runtime DLLs so end users do not need Swift installed.
$swiftExe = (Get-Command swift -ErrorAction Stop).Source
$swiftRoot = Split-Path (Split-Path (Split-Path (Split-Path $swiftExe -Parent) -Parent) -Parent) -Parent
$runtimeDirs = @()
$candidateParents = @(
    (Join-Path $swiftRoot "Runtimes"),
    "${env:LOCALAPPDATA}\Programs\Swift\Runtimes",
    "C:\Program Files\Swift\Runtimes",
    "C:\Library\Developer\Runtimes"
)
foreach ($parent in $candidateParents) {
    if (Test-Path $parent) {
        Get-ChildItem -Path $parent -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object {
            $binDir = Join-Path $_.FullName "usr\bin"
            if (Test-Path $binDir) { $runtimeDirs += $binDir }
        }
    }
}
# Also include the toolchain usr\bin for auxiliary DLLs (e.g. swift-crypto / libcurl / zlib) if missing.
$toolchainBin = Split-Path $swiftExe -Parent
$runtimeCopied = 0
if ($runtimeDirs.Count -gt 0) {
    $primaryRuntime = $runtimeDirs[0]
    Write-Host "Bundling Swift runtime DLLs from: $primaryRuntime"
    Get-ChildItem -Path $primaryRuntime -Filter "*.dll" | ForEach-Object {
        Copy-Item $_.FullName $StageDir -Force
        $runtimeCopied++
    }
}
# Ensure libcurl / zlib / libxml2 / icu DLLs required by FoundationNetworking are present.
foreach ($extraPattern in @("swift*.dll", "Foundation*.dll", "BlocksRuntime.dll", "dispatch.dll", "libcurl*.dll", "zlib*.dll", "libxml2*.dll", "icu*.dll", "concrt*.dll", "msvcp*.dll", "vcruntime*.dll")) {
    Get-ChildItem -Path $toolchainBin -Filter $extraPattern -ErrorAction SilentlyContinue | ForEach-Object {
        $dst = Join-Path $StageDir $_.Name
        if (-not (Test-Path $dst)) {
            Copy-Item $_.FullName $dst -Force
            $runtimeCopied++
        }
    }
}
Write-Host "Bundled $runtimeCopied runtime DLL(s) into $StageDir"

# Include licences, WinFsp FLOSS attribution, and quick-start guide.
Copy-Item (Join-Path $RepoRoot "LICENSE") $StageDir -Force
Copy-Item (Join-Path $RepoRoot "NOTICE") $StageDir -Force
Copy-Item (Join-Path $RepoRoot "windows\THIRD-PARTY-NOTICES-WINDOWS.md") $StageDir -Force

$QuickStart = @"
ParaAir for Windows ($Version, $Arch)
=====================================

Quick start:

1. Install WinFsp 2.2 (required user-mode filesystem driver):
   https://github.com/winfsp/winfsp/releases/tag/v2.2
   Download and run winfsp-2.2.26323.msi with default options.

2. Launch ParaAir:
   - MSI install: open "ParaAir" from the Start Menu.
   - Portable ZIP: double-click ParaAir.exe in this folder.

   ParaAir opens a clean control panel and stays in the system tray when closed.
   Click "Sign in to ParaAir Cloud", pick your drive and drive letter, and click
   "Connect Drive" to open your streaming cloud drive in File Explorer.

3. Command-line usage (optional):
   .\paraair-winfsp.exe sign-in
   .\paraair-winfsp.exe mount --profile <profile-name> --mount-point P:

Notes:
- Code signing: https://paraair.parafield.ai/code-signing says whether this release
  is signed. An unsigned build may get a SmartScreen warning ("More info" -> "Run anyway").
- Privacy: ParaAir sends your files, their names and your sign-in only to the storage
  you sign in to or connect, and sends no usage statistics or crash reports.
  Privacy policy: https://paraair.parafield.ai/privacy
- Files stream on demand (only touched blocks download); edits journal locally and
  upload automatically in the background.
- Run .\paraair-winfsp.exe notice (or choose "About ParaAir & WinFsp" in the tray
  menu) for Apache-2.0 and WinFsp FLOSS licence notices.
"@
Set-Content -Path (Join-Path $StageDir "README-WINDOWS.txt") -Value $QuickStart -Encoding utf8

# Writes "<hash>  <name>" and a single LF, ASCII with no BOM, so `shasum -a 256 -c` on macOS and
# Linux reads it. Set-Content would end the line with CRLF, and shasum then looks for "<name>\r".
function Write-Sha256File([string]$FilePath) {
    $hash = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $name = Split-Path $FilePath -Leaf
    [System.IO.File]::WriteAllText("$FilePath.sha256", "$hash  $name`n", [System.Text.UTF8Encoding]::new($false))
}

$ZipPath = Join-Path $DistRoot "$StageName.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ZipPath
Write-Sha256File $ZipPath
Write-Host "Staged portable archive: $ZipPath"

if ($BuildMsi) {
    $wix = Get-Command wix -ErrorAction SilentlyContinue
    if (-not $wix) {
        throw "WiX v4 toolset not found. Install with 'dotnet tool install --global wix'."
    }
    # MSI ProductVersion requires numeric Major.Minor.Patch[.Build].
    $MsiVersion = ($Version -replace '-.*$', '')
    if ($MsiVersion -notmatch '^\d+\.\d+\.\d+(\.\d+)?$') { $MsiVersion = "0.1.0" }
    $MsiOut = Join-Path $DistRoot "$StageName.msi"
    $ResourceDir = Join-Path $RepoRoot "windows\resources"
    & wix build (Join-Path $RepoRoot "windows\installer\ParaAir.wxs") `
        -arch $Arch `
        -d "ProductVersion=$MsiVersion" `
        -d "StageDir=$StageDir" `
        -d "ResourceDir=$ResourceDir" `
        -o $MsiOut
    if ($LASTEXITCODE -ne 0) { throw "WiX MSI build failed" }
    Write-Sha256File $MsiOut
    Write-Host "Built MSI installer: $MsiOut"
}

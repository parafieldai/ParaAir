<#
.SYNOPSIS
    Build and optionally test ParaAir for Windows (Swift 6 + WinFsp + SQLite3).
.DESCRIPTION
    Builds StreamDriveCore, StreamDriveWinFsp, paraair.exe, and paraair-winfsp.exe
    on Windows x64 or ARM64. Automatically fetches and compiles SQLite3 from the
    official amalgamation into .build-windows\sqlite3 when -SqliteDir is not supplied.
.EXAMPLE
    pwsh -File scripts/windows/build.ps1 -Configuration release -Test
#>
[CmdletBinding()]
param(
    [ValidateSet("debug", "release")]
    [string]$Configuration = "debug",
    [string]$Version = "0.1.0",
    [string]$WinFspDir = "${env:ProgramFiles(x86)}\WinFsp",
    [string]$SqliteDir = "",
    [switch]$Test,
    # A build that ships (package.ps1): fail instead of building executables without VERSIONINFO or a build number.
    # Those send X-ParaAir-Client win/dev, which the service refuses outside dev mode.
    [switch]$RequireVersionInfo
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$BuildWork = Join-Path $RepoRoot ".build-windows"
New-Item -ItemType Directory -Force -Path $BuildWork | Out-Null

# 1. Verify Swift toolchain
$swiftCmd = Get-Command swift -ErrorAction SilentlyContinue
if (-not $swiftCmd) {
    throw "Swift toolchain not found on PATH. Install Swift 6.4+ for Windows (winget install Swift.Toolchain)."
}
& swift --version

# 2. Verify WinFsp SDK headers and import library
$WinFspInc = Join-Path $WinFspDir "inc"
$WinFspLib = Join-Path $WinFspDir "lib"
$Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "a64" } else { "x64" }
$WinFspImportLib = Join-Path $WinFspLib "winfsp-$Arch.lib"
if (-not (Test-Path (Join-Path $WinFspInc "winfsp\winfsp.h")) -or -not (Test-Path $WinFspImportLib)) {
    throw "WinFsp SDK not found at '$WinFspDir'. Install WinFsp 2.x with the 'Developer' feature enabled from https://winfsp.dev/rel/."
}
Write-Host "Using WinFsp SDK: $WinFspDir ($WinFspImportLib)"

# 3. Ensure SQLite3 header and static library
if ([string]::IsNullOrWhiteSpace($SqliteDir)) {
    $SqliteDir = Join-Path $BuildWork "sqlite3"
}
$SqliteHeader = Join-Path $SqliteDir "sqlite3.h"
$SqliteLib = Join-Path $SqliteDir "sqlite3.lib"

if (-not (Test-Path $SqliteHeader) -or -not (Test-Path $SqliteLib)) {
    Write-Host "Preparing SQLite3 static library in $SqliteDir ..."
    New-Item -ItemType Directory -Force -Path $SqliteDir | Out-Null
    $SqliteUrl = "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip"
    $SqliteZip = Join-Path $BuildWork "sqlite-amalgamation.zip"
    $SqliteExtract = Join-Path $BuildWork "sqlite-src"
    if (Test-Path $SqliteExtract) { Remove-Item -Recurse -Force $SqliteExtract }
    Invoke-WebRequest -Uri $SqliteUrl -OutFile $SqliteZip -UseBasicParsing
    Expand-Archive -Path $SqliteZip -DestinationPath $SqliteExtract -Force
    $SrcDir = (Get-ChildItem -Directory $SqliteExtract | Select-Object -First 1).FullName
    Copy-Item (Join-Path $SrcDir "sqlite3.h") $SqliteHeader -Force
    Copy-Item (Join-Path $SrcDir "sqlite3ext.h") (Join-Path $SqliteDir "sqlite3ext.h") -Force
    $SqliteObj = Join-Path $SqliteDir "sqlite3.obj"
    $SqliteC = Join-Path $SrcDir "sqlite3.c"

    $clangCl = Get-Command clang-cl -ErrorAction SilentlyContinue
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    $cl = Get-Command cl -ErrorAction SilentlyContinue
    if ($clangCl) {
        & clang-cl /nologo /O2 /MD /c $SqliteC /Fo"$SqliteObj" /DSQLITE_THREADSAFE=1 /DSQLITE_ENABLE_FTS5=1
        & llvm-lib /nologo /OUT:"$SqliteLib" "$SqliteObj"
    } elseif ($clang) {
        & clang -O2 -c $SqliteC -o "$SqliteObj" -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5=1
        if (Get-Command llvm-lib -ErrorAction SilentlyContinue) {
            & llvm-lib /nologo /OUT:"$SqliteLib" "$SqliteObj"
        } else {
            & llvm-ar rcs "$SqliteLib" "$SqliteObj"
        }
    } elseif ($cl) {
        & cl /nologo /O2 /MD /c $SqliteC /Fo"$SqliteObj" /DSQLITE_THREADSAFE=1 /DSQLITE_ENABLE_FTS5=1
        & lib /nologo /OUT:"$SqliteLib" "$SqliteObj"
    } else {
        throw "No C compiler (clang-cl, clang, or cl) found on PATH to build sqlite3.lib"
    }
    if ($LASTEXITCODE -ne 0) { throw "Failed to compile sqlite3.lib" }
}
Write-Host "Using SQLite3: $SqliteDir"

# 3b. Compile a Windows resource (.res: icon, DPI/VisualStyles manifest and VERSIONINFO) for each shipped executable.
# Every executable carries ProductName "ParaAir" and the release's ProductVersion, which Windows shows under
# Properties > Details (and which a code-signing service such as SignPath checks; docs/windows-code-signing.md).
$ResDir = Join-Path $BuildWork "resources"
New-Item -ItemType Directory -Force -Path $ResDir | Out-Null
$RcDir = Join-Path $RepoRoot "windows\resources"
$RcSource = Join-Path $RcDir "paraair.rc"
$CleanVer = $Version -replace '^v', ''
# The numeric version is MAJOR,MINOR,PATCH,BUILD. BUILD is the commit count, as the Mac's build number is (release.yml),
# for every build, releases included: it only ever grows, whatever the marketing version or prerelease number says.
# The app sends X-ParaAir-Client win/MAJOR.MINOR.BUILD from it, so the service's Windows version floor can refuse every
# build before a broken one (ParaAirCloudConfiguration.VersionInfo.windowsInfo; docs/windows-support.md).
$VerMatch = [regex]::Match($CleanVer, '^(\d+)\.(\d+)\.(\d+)')
if (-not $VerMatch.Success) {
    if ($RequireVersionInfo) { throw "Version '$Version' does not start with MAJOR.MINOR.PATCH." }
    Write-Warning "Version '$Version' does not start with MAJOR.MINOR.PATCH; using 0.0.0."
}
$VerNums = if ($VerMatch.Success) { @(1..3 | ForEach-Object { [int]$VerMatch.Groups[$_].Value }) } else { @(0, 0, 0) }
if (@($VerNums | Where-Object { $_ -gt 65535 }).Count -gt 0) { throw "Version '$Version' has a number above 65535." }
$BuildNumber = 0
$Shallow = "$(& git -C $RepoRoot rev-parse --is-shallow-repository 2>$null)".Trim()
$ShallowExit = $LASTEXITCODE
$CommitCount = "$(& git -C $RepoRoot rev-list --count HEAD 2>$null)".Trim()
if ($ShallowExit -eq 0 -and $LASTEXITCODE -eq 0 -and $Shallow -eq "false" -and $CommitCount -match '^\d+$') {
    $BuildNumber = [int]$CommitCount
} elseif ($RequireVersionInfo) {
    throw "No build number: this needs the git history (a full clone, or actions/checkout with fetch-depth: 0)."
} else {
    Write-Warning "No git history for a build number; VERSIONINFO gets build 0."
}
if ($BuildNumber -gt 65535) { throw "Build number $BuildNumber is above VERSIONINFO's 65535." }
$VerNums += $BuildNumber
$VerComma = "$($VerNums[0]),$($VerNums[1]),$($VerNums[2]),$($VerNums[3])"
Write-Host "VERSIONINFO $($VerNums -join '.') (build $BuildNumber)"
$VerStr = $CleanVer -replace '[^0-9A-Za-z._+-]', ''
if ([string]::IsNullOrWhiteSpace($VerStr)) { $VerStr = "0.1.0.0" }
# Product name -> (file description, internal name, original file name).
$ResTargets = [ordered]@{
    "ParaAir"        = @("ParaAir Streaming Cloud Drive", "ParaAir", "ParaAir.exe")
    "paraair-cli"    = @("ParaAir command-line tool", "paraair-cli", "paraair-cli.exe")
    "paraair-winfsp" = @("ParaAir WinFsp drive service", "paraair-winfsp", "paraair-winfsp.exe")
}
$ResFiles = @{}
if ($RequireVersionInfo -and -not (Test-Path $RcSource)) { throw "Missing $($RcSource): a shipped build needs its VERSIONINFO." }
if (Test-Path $RcSource) {
    $llvmRc = Get-Command llvm-rc -ErrorAction SilentlyContinue
    $winRc = Get-Command rc -ErrorAction SilentlyContinue
    if (-not $llvmRc -and -not $winRc) {
        if ($RequireVersionInfo) { throw "Neither llvm-rc nor rc.exe found: a shipped build needs its VERSIONINFO." }
        Write-Warning "Neither llvm-rc nor rc.exe found; building without embedded Windows icon/VERSIONINFO resources."
    } else {
        Push-Location $RcDir
        try {
            foreach ($product in $ResTargets.Keys) {
                $desc, $internal, $original = $ResTargets[$product]
                $GeneratedRc = Join-Path $ResDir "$product-versioned.rc"
                $ProductRes = Join-Path $ResDir "$product.res"
                $RcHeader = @(
                    "#define PARAAIR_VERSION_NUM $VerComma",
                    "#define PARAAIR_VERSION_STR `"$VerStr`"",
                    "#define PARAAIR_FILE_DESC `"$desc`"",
                    "#define PARAAIR_INTERNAL_NAME `"$internal`"",
                    "#define PARAAIR_ORIGINAL_FILENAME `"$original`"",
                    "#include `"paraair.rc`""
                ) -join "`r`n"
                Set-Content -Path $GeneratedRc -Value $RcHeader -Encoding ascii
                if ($llvmRc) {
                    & llvm-rc -I "$RcDir" /fo "$ProductRes" "$GeneratedRc"
                } else {
                    & rc /nologo /I "$RcDir" /fo "$ProductRes" "$GeneratedRc"
                }
                if ($LASTEXITCODE -ne 0) { throw "Failed to compile Windows resource file for $product" }
                $ResFiles[$product] = $ProductRes
            }
        } finally {
            Pop-Location
        }
    }
}

# 4. Build Swift targets, then relink each shipped executable with its own resource ($ResFiles)
# Visual Studio 2026 (MSVC 14.52) enforces STL1000 for Clang < 22 while Swift 6.4.3 bundles Clang 21.
# Defining _ALLOW_COMPILER_AND_STL_VERSION_MISMATCH lets swift-crypto's C++ sources compile cleanly.
$SwiftFlags = @(
    "-c", $Configuration,
    "-Xcc", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH",
    "-Xcxx", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH",
    "-Xcc", "-I$WinFspInc",
    "-Xcc", "-I$SqliteDir",
    "-Xlinker", "-L$WinFspLib",
    "-Xlinker", "-L$SqliteDir"
)

Push-Location $RepoRoot
try {
    Write-Host "Running: swift build $($SwiftFlags -join ' ')"
    & swift build @SwiftFlags
    if ($LASTEXITCODE -ne 0) { throw "swift build failed (exit $LASTEXITCODE)" }

    if ($ResFiles.Count -gt 0) {
        $BinDir = (& swift build -c $Configuration --show-bin-path).Trim()
        foreach ($product in $ResFiles.Keys) {
            $ProductRes = $ResFiles[$product]
            $ProductExe = Join-Path $BinDir "$product.exe"
            if (Test-Path $ProductExe) { Remove-Item -Force $ProductExe }
            $ProductFlags = $SwiftFlags + @("--product", $product, "-Xlinker", $ProductRes)
            Write-Host "Linking $product.exe with Windows resource ($VerStr): $ProductRes"
            & swift build @ProductFlags
            if ($LASTEXITCODE -ne 0) { throw "swift build --product $product failed (exit $LASTEXITCODE)" }
        }
    }

    if ($Test) {
        Write-Host "Running: swift test --filter StreamDriveWinFspTests"
        & swift test @SwiftFlags --filter StreamDriveWinFspTests
        if ($LASTEXITCODE -ne 0) { throw "StreamDriveWinFspTests failed (exit $LASTEXITCODE)" }
    }
} finally {
    Pop-Location
}

Write-Host "Windows build succeeded ($Configuration)."

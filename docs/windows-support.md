# ParaAir on Windows (WinFsp Streaming Drive)

Last updated: 2026-12-15

ParaAir for Windows reuses the shared Swift `StreamDriveCore` engine (1 MiB/4 MiB block cache, durable SQLite write journal, background chunked uploader, conflict handling, change feed) and pairs it with a thin Windows WinFsp filesystem shell (`StreamDriveWinFsp` + `CWinFspBridge` + `paraair-winfsp`).

## Architecture

| Component | Path | Responsibility |
|---|---|---|
| Portable core & platform layer | `Sources/StreamDriveCore/Platform/` | Isolates OS primitives across macOS, Windows, and Linux: Win32 durable file I/O (`FlushFileBuffers`, `MoveFileExW`), `LockFileEx` cross-process locks, Windows Credential Manager + DPAPI vault (`WindowsCredentialVault`), WinSock2 loopback PKCE OAuth server, `BCryptGenRandom`, `swift-crypto`, `FoundationNetworking`. |
| WinFsp C bridge | `Sources/CWinFspBridge/` | Thin C-ABI shim over `<winfsp/winfsp.h>` (`FspLoad`, `FspFileSystemCreate`, `FspFileSystemStartDispatcher`, `FspFileSystemNotify`, `FspServiceCreate`/`FspServiceLoop`, SDDL security descriptors). Compiles as a stub on macOS/Linux so Swift targets and unit tests build everywhere. |
| WinFsp filesystem shell | `Sources/StreamDriveWinFsp/` | `WinFspVolume` (bounded byte-range streaming reads, journaled writes, constrained paging writes, `SetAllocationSize` vs `SetEndOfFile`, three-phase delete, rename + replace-if-exists, directory pagination), `WindowsNameMapping` (SFM PUA bijection, reserved DOS device names, case-conflict disambiguation, NFC normalization), `WindowsErrorMap` (contract-verified NTSTATUS table), `WindowsTime` (FILETIME conversion). |
| Windows mount CLI / service | `Sources/StreamDriveWinFspCLI/` | `paraair-winfsp` executable (`mount`, `service`, `status`, `notice`, `version`). Supports both interactive console runs and Windows Service / WinFsp.Launcher hosting. |
| NTSTATUS error contract | `contract/paraair-cloud-v1/errors-ntstatus.json` | Maps every POSIX errno in `errors.json` to its Windows NTSTATUS code, verified by `scripts/check-contract.mjs` and `StreamDriveWinFspTests`. |

## Prerequisites (Windows 10/11 x64 or ARM64)

1. **Swift 6.4+ for Windows** (`winget install Swift.Toolchain`) with Visual Studio Build Tools (C++ workload).
2. **WinFsp 2.x** installed with both **Core** and **Developer** features from https://winfsp.dev/rel/.
3. **SQLite3** (automatically fetched and compiled from the official amalgamation by `scripts/windows/build.ps1` unless `-SqliteDir` is provided).

## Quick start (pre-built Windows alpha download)

Download `ParaAir-<version>-windows-x64.zip` (portable, includes Swift runtime DLLs) or `ParaAir-<version>-windows-x64.msi` from GitHub Releases (produced by `.github/workflows/windows-release.yml`):

```powershell
# 1. Install WinFsp 2.2 (winfsp-2.2.26323.msi from https://github.com/winfsp/winfsp/releases/tag/v2.2)

# 2. Sign in to ParaAir Cloud (opens default browser, saves tokens in Windows Credential Manager).
#    If the account is new (no storage yet), sign-in displays the 7-day free trial terms right away.
paraair-winfsp sign-in

# 3. Start your 7-day free trial (if your workspace has no plan yet):
#    First review the plan terms and consent text:
paraair-winfsp plan
#    Then confirm explicit agreement to open Stripe Checkout directly (no second sign-in),
#    or open the web link printed by `plan` if you have a promo code:
paraair-winfsp plan --agree --trial-days 7 --disclosure-version <version-shown-above>

# 4. If you have multiple drives, attach one by ID:
paraair-winfsp attach --drive <drive-id>

# 5. Mount your streaming drive (assign drive letter P: in disk mode; refuses an unpaid 0-byte workspace until the trial starts)
paraair-winfsp mount --profile ParaAir-Cloud --mount-point P:

# Automatic free drive letter (Z: downward) in network-drive mode
paraair-winfsp mount --profile my-drive --mount-point * --network --volume-prefix \paraair\my-drive

# Run under Windows Service Control Manager / WinFsp.Launcher
paraair-winfsp service --profile my-drive --mount-point P:
```

## Building and running from source on Windows

```powershell
# Build and run StreamDriveWinFspTests
pwsh -File scripts/windows/build.ps1 -Configuration debug -Test

# Stage self-contained portable ZIP + SHA-256 (add -BuildMsi if WiX v4/v5 is installed)
pwsh -File scripts/windows/package.ps1 -Version 0.1.0-win-alpha.1 -BuildMsi
```

## Service-side compatibility & follow-ups (`ParaAir/cloud`)

For immediate alpha compatibility with live `https://cloud.parafield.ai`, Windows builds default to `clientID = "paraair-macos"` and send no `X-ParaAir-Client` header: the live `checkClient` accepts a request without one and refuses every prefix but `mac/` with 400. Once `ParaAir/cloud` deploys dedicated Windows support:

1. **`X-ParaAir-Client` header** (audit 2026-12-15 AB-2): the app is ready to send `win/<major>.<minor>.<build>`, so the service's version floor can stop a broken Windows build, but `ParaAirCloudConfiguration.serviceAcceptsWindowsHeader` keeps it off until `checkClient` in `ParaAir/cloud` (`src/index.ts`) accepts `win/<version>` (and `win/dev` in dev mode only) with its own Windows floor (a Mac floor must not refuse Windows builds). Order: deploy that service change first, then turn the switch on in the next Windows release. `PARAAIR_CLOUD_CLIENT_HEADER` replaces the header on Windows for testing: `auto` sends the build's own `win/<version>`, `none` sends none, anything else is sent as given.

   The version comes from the executable's VERSIONINFO, which `scripts/windows/build.ps1` writes as MAJOR.MINOR.PATCH.BUILD, where BUILD is the commit count, as the Mac's build number is. It grows with every commit whatever the tag says, so `0.1.0-alpha.23` built at commit 140 sends `win/0.1.140` and every later build, a final `0.1.0` or a `0.1.1-alpha.1` included, sends more. A floor such as `0.1.141` therefore refuses exactly the builds before commit 141. `package.ps1` builds with `-RequireVersionInfo`: it fails without a resource compiler or git history (CI checks out with `fetch-depth: 0`) and refuses to package an executable without a build number, because that one would send `win/dev`, which the service refuses outside dev mode. A plain `swift build` has no VERSIONINFO and sends `win/dev`.
2. **OAuth client ID**: Allow public PKCE client `paraair-windows` alongside `paraair-macos` in `src/auth/tokens.ts` and `src/auth/oauth.ts`. Override with `PARAAIR_CLOUD_CLIENT_ID=paraair-windows`.
3. **Shared-workspace portable names & timestamps**: Add case-folded sibling uniqueness (`name_fold`) for new team drives and accept optional client modification times on upload commit so Explorer/robocopy preserve timestamps.

## WinFsp FLOSS licence compliance

WinFsp is licensed under GPLv3 with a FLOSS exception. Because ParaAir is Apache-2.0 and ships no proprietary components linked with WinFsp, ParaAir qualifies for the FLOSS exception provided that:

- User-facing UI/CLI (`paraair-winfsp notice`) and documentation (`windows/THIRD-PARTY-NOTICES-WINDOWS.md`) display the WinFsp copyright notice and https://github.com/winfsp/winfsp.
- Any installer redistributing WinFsp chains the unmodified official WinFsp MSI.

## Code signing

Windows releases publish unsigned. SignPath Foundation declined ParaAir's application for free open source code signing on 2026-12-02, and there is no other signing arrangement yet. Because the files are unsigned, SmartScreen shows the publisher as unknown and may say "Windows protected your PC": check the file's SHA-256 against its `.sha256` file on the release, then choose **More info** and **Run anyway**. The public policy page is <https://paraair.parafield.ai/code-signing>. How signing was set up and how to restore it: [windows-code-signing.md](windows-code-signing.md).

## Live Windows runtime verification checklist

Verified locally on macOS via `swift test` (unit + contract + C-ABI callback round-trips); still requires live verification on a Windows 11 machine with WinFsp 2.x installed:

1. Run `pwsh -File scripts/windows/build.ps1 -Test` on Windows 11 (x64 and ARM64) to verify WinSDK, WinSock2, CredReadW/DPAPI, SQLite3, and WinFsp linking.
2. Mount a ParaAir Cloud drive via `paraair-winfsp mount` in both disk mode and `--network` mode.
3. Play and seek a multi-gigabyte video in VLC and Media Player while measuring bytes fetched (confirm Defender real-time scanning and Explorer thumbnails do not force whole-file hydration).
4. Open, edit, and save Word/Excel files (verifying temporary file + rename + `~$` owner file stay clean and sync to macOS).
5. Verify remote changes from macOS trigger `FspFileSystemNotify` refreshes in Windows Explorer.

# ParaAir macOS client

Last updated: 2026-12-15

This folder holds the macOS app, its FSKit file system extension and the pieces packaged with them. The shared engine (`StreamDriveCore`), the command-line tool (`StreamDriveCLI`) and the Windows client live in the Swift package at the repository root. Release builds are universal (Apple silicon and Intel) and run on macOS 15.6 or later. Intel support is new and has not yet been tested on real Intel hardware.

To build and test, follow the root [README](../README.md#build-and-local-validation) and [CONTRIBUTING.md](../CONTRIBUTING.md). This page explains how the macOS pieces fit together and what you need to know to change them or to sign your own copy.

## What is in this folder

| Path | What it is |
| --- | --- |
| `App/` | The menu-bar app (`ParaAir.app`, target `StreamDrive`): setup, sign-in, connections, drive appearance, Finder sidebar, updates (Sparkle) and the mount routes below. |
| `Extension/` | The FSKit file system extension (`StreamDriveFS.appex`). It implements `FSVolume.Operations`, `ReadWriteOperations` and `OpenCloseOperations` against `StreamDriveCore.Engine`. |
| `CLI/` | `Info.plist` for the CLI helper bundle. Its code is `Sources/StreamDriveCLI` at the repository root. |
| `VolumesHelper/` | The small root helper that makes folders in `/Volumes` on macOS 27 without the mount entitlement (`main.swift` and its `launchd.plist`). |
| `CFinderSidebar/` | A C module map that exposes the Finder sidebar API to Swift. |
| `Resources/` | App and drive icons and the extension-switch picture. [Branding.md](Resources/Branding.md) describes the artwork. |
| `Tests/` | Test harnesses, each run by a script. `scripts/build-app.sh` runs the FSKit callbacks (`VolumeCallbacks.swift`), the native mount lifecycle (`NativeMountLifecycle.swift`, through `scripts/test-native-mount.sh`) and drive appearance (`DriveAppearanceTests.swift`, through `scripts/test-drive-appearance.sh`) when the build Mac's architecture is one of the built ones; none of them registers, mounts or launches anything. `scripts/test-finder-sidebar.sh STATE_ROOT MOUNTED_PATH` runs Finder sidebar registration (`FinderSidebarRegistration.swift`) against a drive that is already mounted; CI does not run it. `scripts/render-ui-snapshots.sh` renders the UI snapshots (`UISnapshots.swift`). `NativeMountProposal.swift` is an unused draft of the native mount call that no script compiles or runs. |
| `project.yml` | XcodeGen spec. `build-app.sh` generates `ParaAir.xcodeproj` from it; the project file is not checked in. |

## The built app

`scripts/build-app.sh` writes `.build/xcode/Build/Products/Release/ParaAir.app`. Xcode builds only the extension; the script compiles the app, CLI, launcher and helper with `swiftc`, once per architecture that `native/lib/libstreamdrive.dylib` carries, and joins them with `lipo`.

| Inside `ParaAir.app/Contents` | Role |
| --- | --- |
| `MacOS/ParaAir` | The app. |
| `Extensions/StreamDriveFS.appex` | The FSKit extension, sandboxed, with its own copy of `libstreamdrive.dylib`. |
| `Helpers/ParaAirCLI.app/Contents/MacOS/paraair` | The CLI. It lives in its own bundle so it has its own bundle identifier and provisioning profile. |
| `Helpers/paraair` | A small C launcher (`scripts/cli-launcher.c`) that executes the nested CLI. A symlink would lose the CLI's bundle identity. |
| `Helpers/ParaAirVolumes` | The `/Volumes` helper, built only from `Sources/StreamDriveCore/VolumesFolder.swift` and `VolumesHelper/main.swift`. |
| `Library/LaunchDaemons/<app id>.volumes.plist` | The helper's launchd job, registered with `SMAppService.daemon`. |
| `Frameworks/` | `libstreamdrive.dylib` and `Sparkle.framework` (without its XPC services; the app is not sandboxed). |

The script never installs or registers the app with Launch Services and creates no simulators. Building the app target directly in Xcode does register it, which can leave stale registrations behind.

## Bundle identifiers

`Sources/StreamDriveCore/ParaAirBundle.swift` defines them.

| Build | App | Extension | CLI | Volume type |
| --- | --- | --- | --- | --- |
| Signed (release) | `dev.streamdrive.app` | `dev.streamdrive.app.filesystem` | `dev.streamdrive.app.cli` | `streamdrive` |
| Unsigned (development) | `dev.streamdrive.app.dev` | `dev.streamdrive.app.dev.filesystem` | `dev.streamdrive.app.dev.cli` | `streamdrive-dev` |

A development build has different identifiers so macOS never confuses it with an installed release on the same Mac. Module names, environment variables (`STREAMDRIVE_*`) and the default state folder (`~/Library/Application Support/StreamDrive`) keep their older StreamDrive names for compatibility.

## How a drive is mounted

The drive's source is ParaAir's **state folder**, not a folder of user files. The state folder holds the drive's profile, cache, local journal and metadata. FSKit hands it to the extension as a security-scoped `FSPathURLResource`, and the extension holds that access until it unloads. A state folder used for a Finder mount must contain exactly one profile; a folder with several fails with an explicit error.

The route depends on the macOS version:

- **macOS 27 and later, with the FSKit Mounter entitlement.** The app calls [`FSClient.mountSingleVolume`](https://developer.apple.com/documentation/fskit/fsclient/mountsinglevolume(resource:bundleid:options:completionhandler:)), which mounts at `/Volumes/<name>`. The resource is a transient security-scoped bookmark of the state folder; the bookmark data is never saved or logged. The options array is empty, because forwarding the CLI's `mount` options made the final mount fail with `EINVAL`, and FSKit applies `nodev` and `nosuid` itself. If FSKit has not answered after 40 seconds the app reports the mount as still in progress, does not start a second one, and still records a late success. Before saving the mount point it checks the actual `/Volumes` path and mount source. `ParaAirUseNativeMount` in `App/Info.plist` turns this route on; the app also checks the OS version and the live entitlement.
- **macOS 15.6 to 26.** ParaAir attaches a 1 MiB raw disk image that starts with a marker naming the drive's state folder, and Disk Arbitration probes it and mounts the volume at `/Volumes/<name>` (`StandInDisk.swift`, `StandInMount.swift`). No root helper is needed. FSKit on macOS 15 accepts only block-device resources. macOS 26 also has path resources, but its `/sbin/mount -F` opens the argument as a block device whenever the extension declares `FSSupportsBlockResources`, which macOS 15 needs, so a state folder failed with "No such file or directory" (exit 69) before the extension ran. The app runs its CLI as the user with `PARAAIR_MOUNT_ROUTE=direct`. A state folder in ParaAir's app group container (the default on macOS 15) is named by its path there; macOS 15 accepts only that. One anywhere else, such as `~/Library/Application Support/StreamDrive` on macOS 26, is named by a plain bookmark that the unsandboxed CLI makes for each mount; resolving it gives the sandboxed extension access to that folder, until the Mac restarts. The image is `.standin-<name>.img` in the state folder, readable only by the user.
- **macOS 27 without the entitlement.** The CLI calls `/sbin/mount -F -t streamdrive -o nosuid,nodev,-p=PROFILE <state folder> <mount point>`. This route is not tested since the extension began to support block resources. FSKit mounts must not run as root. A user cannot create folders in `/Volumes`, so the root helper `ParaAirVolumes` makes `/Volumes/<name>` and hands it to the calling user. It accepts XPC calls only from this app signed by the same team, refuses anything that is not one plain path component, links, other users' folders, non-empty folders and mount points, and the app has the folder removed if the mount then fails. The user turns the helper on once under **System Settings > General > Login Items & Extensions > App Background Activity**; the home window shows that step. Development (ad hoc) builds cannot register the helper. `mount -F` reports the resource as not writable even when it is, so the extension checks with a create-and-delete probe (`StateRootAccess`) and mounts read-only only when the folder really cannot be written or read-only was requested.

The CLI never calls the root helper. When `paraair mount` is asked for a drive with no mount point, or one under `/Volumes`, it asks the app to mount it. For another folder it mounts itself (the stand-in disk before macOS 27, `/sbin/mount -F` after), after checking that the mount point is an empty directory that does not overlap the state folder or a fixture root. The CLI passes arguments as an array, never through a shell, and profile names are limited to letters, digits, dots, underscores and hyphens, so a name cannot add options to `mount -o`, which splits on commas.

Unmounting uses Disk Arbitration's non-forced `DADiskUnmount` (a plain `/sbin/umount` fails for FSKit-created mounts), waits up to 30 seconds and checks the mount table before reporting success.

## Sandbox and credentials

- The extension is sandboxed with the FSKit Module entitlement, network client access, user-selected file access and the app group. It has no blanket disk access. A native library or local test backend outside the app bundle must be inside the granted state folder.
- Sign-in tokens and storage keys are kept in the macOS Keychain. All Keychain calls disallow password dialogs: `SecKeychainSetUserInteractionAllowed(false)` for the legacy keychain and an `LAContext` with `interactionNotAllowed` for the data-protection keychain. If that cannot be set up, the call fails before touching an item; there is no interactive retry. A denied read pauses that connection until its record changes, for example after reconnecting.
- Signed builds set `ParaAirKeychainAccessGroup` and use the data-protection keychain with the shared group `<TEAM ID>.dev.streamdrive.credentials`, so the app, CLI and extension read the same items. Unsigned builds use the legacy login keychain. There is no automatic migration between the two.

## File system behaviour

- The engine owns the cache, pinning, pending writes and process locking. FSKit operations run on a serial queue so item identities and renames stay consistent.
- Reads fetch only the requested byte range. Mounting, listing and metadata lookups never download whole files.
- A write is acknowledged once it is durable in the local journal and uploads in the background. An explicit sync waits for the upload and returns its error if it fails. A forced unmount or crash leaves pending data in the journal for the next start; neither deactivation nor cache eviction deletes it.
- Allocated size comes from the engine's local storage accounting. When the storage capacity is unknown, the volume reports it as unknown instead of an invented size.
- Item identifiers stay stable across the engine's atomic uploads. Replaced or removed items become tombstones until FSKit releases them, and stale operations return `ESTALE`.
- `.DS_Store`, AppleDouble `._name` files and `.paraair-refresh` are kept in the local journal and never uploaded. Root `.fseventsd` and `.Spotlight-V100` are refused with `EACCES`. Because the volume has no native extended attributes, macOS stores them as `._name` files, so extended attributes stay on that Mac.
- Directory enumeration uses bounded snapshots with opaque cookies. An expired snapshot fails with FSKit's invalid-cookie error so the caller can retry.
- The volume root reports the hidden flag (`UF_HIDDEN`), which keeps the drive off the desktop. It still appears under Locations in the Finder sidebar, with an eject button that no app-side setting removes. A drive mounted with `--mount-point` in a visible folder therefore does not show in that folder's Finder listing; the sidebar and `ls` still show it.

## Drive appearance and the Finder sidebar

**Settings > Drive > Customize** sets a Finder name and icon without changing the profile name, storage target, state folder or volume UUID. The name is used from the next mount. A custom image (up to 8 MiB) is decoded through ImageIO, reduced to a 256-pixel PNG and saved as `appearance/<profile>.png` in the state folder. The default icon is `ParaAirDriveIcon.png`.

After a mount is confirmed, the app adds the drive to Finder's Favorites through `LSSharedFileList`. Apple deprecated that API in macOS 10.11, so it is best effort: an app-owned marker records each successful registration, a favorite the user removes stays removed, and **Add to Sidebar** retries. The app does not edit Finder's preferences. Finder may keep showing a generic sidebar icon instead of the drive icon.

ParaAir uses FSKit rather than a File Provider extension because File Provider downloads a whole file before many document apps can open it, which defeats streaming.

## Signing your own copy

Without signing variables, `build-app.sh` makes an ad hoc development build with the development identifiers above. That is enough to compile, package and run the callback, mount lifecycle and appearance harnesses. Whether macOS activates an ad hoc extension, and how it then behaves in Finder, is not verified. Rebuilding an ad hoc bundle can require enabling the extension again, because its signing identity changes ([Apple DTS on locally signed FSKit builds](https://developer.apple.com/forums/thread/831843)).

A signed build needs a Developer ID Application certificate and three Developer ID provisioning profiles, one per bundle:

```sh
STREAMDRIVE_SIGN_IDENTITY=<40-character SHA-1 of the certificate> \
STREAMDRIVE_TEAM_ID=<team ID> \
STREAMDRIVE_APP_PROVISIONING_PROFILE=/path/to/app.provisionprofile \
STREAMDRIVE_EXTENSION_PROVISIONING_PROFILE=/path/to/extension.provisionprofile \
STREAMDRIVE_CLI_PROVISIONING_PROFILE=/path/to/cli.provisionprofile \
STREAMDRIVE_CLOUDFLARE_CLIENT_ID=<public OAuth client ID> \
scripts/build-app.sh
```

- `scripts/prepare-signing.py validate` runs first, before Xcode or any private-key use. For each profile it checks the macOS platform, validity dates, that it is a Developer ID profile for all devices without `get-task-allow`, the team, the exact App ID, that the certificate is included, and the shared Keychain group. The extension profile must grant FSKit Module (`com.apple.developer.fskit.fsmodule`) and the app profile FSKit Mounter (`com.apple.developer.fskit.mount`). It snapshots the profiles so the build embeds exactly the bytes it validated, and writes the entitlements to `.build/signing/`.
- The bundle identifiers and the app group `3LHSL95J9H.dev.streamdrive.app` are hard-coded. To sign under another team, change them to App IDs and a group your team owns in these files:
  - Bundle identifiers: `Sources/StreamDriveCore/ParaAirBundle.swift` (`releaseApp` and `developmentApp`), `macOS/project.yml` (`PRODUCT_BUNDLE_IDENTIFIER` of the app and the extension), `macOS/CLI/Info.plist`, `scripts/build-app.sh` (`app_id`, from which it derives the extension, CLI and `.volumes` helper identifiers and rewrites the helper's launchd plist) and `scripts/prepare-signing.py` (`BUNDLES` and `development_identifier`).
  - App group: `macOS/App/StreamDrive.entitlements`, `macOS/Extension/StreamDriveFS.entitlements`, the CLI entitlements in `scripts/prepare-signing.py` (`preflight`) and `StandInDiskConfig.appGroup` in `Sources/StreamDriveCore/StandInDisk.swift`.
  - Tests that expect the current values: `Tests/StreamDriveCoreTests/ParaAirBundleTests.swift`, `FinderSetupTests.swift`, `StandInDiskTests.swift`, `Tests/StreamDriveCLITests/CLIApplicationTests.swift` and `scripts/test_prepare_signing.py`.
  - The shared Keychain group, `<TEAM ID>.dev.streamdrive.credentials`, is built from `STREAMDRIVE_TEAM_ID`, so it follows your team without an edit; your provisioning profiles must allow it.
  - Other `dev.streamdrive` strings can stay: the `Logger` subsystems in `macOS/App` and `macOS/Extension`, the Keychain service names, log subsystems, queue labels and the transaction marker in `Sources/`, the default `macOS/VolumesHelper/launchd.plist` (rewritten at build time), `macOS/Tests/NativeMountProposal.swift` (not built), the team ID used as test data in `Tests/StreamDriveCoreTests/SharedKeychainTests.swift`, comments in `.github/workflows/release.yml` and the log command in `.github/ISSUE_TEMPLATE/bug_report.yml`. `git grep -n -e dev.streamdrive -e 3LHSL95J9H -- ':!*.md'` lists every match.
- A signed build refuses to start without `STREAMDRIVE_CLOUDFLARE_CLIENT_ID`, because without it Cloudflare R2 sign-in cannot renew. Set `STREAMDRIVE_ALLOW_UNBUNDLED_OAUTH_CLIENT=1` to build without it.
- `STREAMDRIVE_SIGNING_MODE` defaults to `noninteractive`, which runs each `codesign` through `scripts/codesign-without-ui.py` in a separate launchd Security session and never falls back to a password dialog. `interactive` calls `codesign` directly so macOS may ask for access to the signing key. Either way, the app's own Keychain use never shows dialogs.
- `build-app.sh` signs with the hardened runtime and a secure timestamp, and verifies the result with `codesign --verify --deep --strict`. It does not notarize or package. Release builds are notarized, stapled and packaged by `.github/workflows/release.yml`; see [docs/ci-cd.md](../docs/ci-cd.md).

## Trying a development build

1. Build the native library and the app as described in [CONTRIBUTING.md](../CONTRIBUTING.md).
2. Create a disposable profile whose state, cache and any local metadata live in one state folder, for example with `paraair --state-dir /absolute/test-state connect ...`.
3. Open the app with that state folder: `open .build/xcode/Build/Products/Release/ParaAir.app --args --state-dir /absolute/test-state`.
4. Turn on the extension under **System Settings > General > Login Items & Extensions > File System Extensions**. The app never turns it on itself.
5. Mount with the app, or with `paraair --state-dir /absolute/test-state mount PROFILE --mount-point /absolute/test-mount` using an empty folder outside the state folder.

`paraair doctor` reports the extension and signature state. Set `PARAAIR_APP_PATH` to the built app when it is not installed in `/Applications`. Its signature check reports an ad hoc build as a failure; `mount` does not require that check to pass. If activation fails, record the extension's error before changing signing or packaging, and do not weaken system security settings to work around it.

## Known limitations

- Hard links, symbolic links, extended attributes (other than through `._name` files), BSD flags, `chmod` and `chown` are not implemented. Link operations return `ENOTSUP`; unsupported attribute changes are left unconsumed. Applications that rely on these need testing first.
- `fsgetpath` returns `ENOTSUP`. Ordinary Foundation bookmarks to files on the drive resolve.
- FSKit's open-unlink emulation is on, but full POSIX behaviour for files held open while they are replaced elsewhere has not been validated.
- The drive shows an eject button in the Finder sidebar, and Finder may show a generic icon there.
- Adding the drive to Favorites uses a deprecated API and can fail; dragging the mounted volume into the sidebar works as a fallback.
- Ad hoc development builds cannot use the `/Volumes` helper, and their extension activation is not verified.
- Intel Macs are supported but not yet tested on real Intel hardware.

## References

- [Apple's FSKit passthrough sample](https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system), whose launch-and-enable workflow the development steps follow
- [`FSPathURLResource`](https://developer.apple.com/documentation/fskit/fspathurlresource)
- [Signing a daemon with a restricted entitlement](https://developer.apple.com/documentation/xcode/signing-a-daemon-with-a-restricted-entitlement), which the CLI bundle layout follows
- [TN3137: On Mac keychain APIs and implementations](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)
- `mount(8)` and the FSKit headers in the macOS SDK

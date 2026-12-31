# ParaAir

Last updated: 2026-12-15

**Cloud storage as a real local drive on macOS and Windows — open 100 GB videos, project folders, and datasets in Finder or File Explorer without downloading them first.**

- **Website & downloads:** [paraair.parafield.ai](https://paraair.parafield.ai) · [Latest GitHub Release](https://github.com/parafieldai/ParaAir/releases/latest)
- **macOS (`15.6 Sequoia` and later; Apple silicon, and Intel from alpha 20):** Native user-space Apple **FSKit** file system extension (no kernel extension, no macFUSE) + menu-bar app, signed with Developer ID and notarized by Apple.
- **Windows (`Windows 10 / 11 x64`):** Native Win32 system-tray app (`ParaAir.exe`), `paraair-winfsp` / `paraair-cli` tools, and WiX MSI installer built on [WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2).
- **Two storage modes:**
  1. **Bring your own bucket (Free, Apache-2.0):** Connect Cloudflare R2, Backblaze B2, Amazon S3, or any HTTPS S3-compatible NAS directly from your Mac using [JuiceFS](https://github.com/juicedata/juicefs)'s open format. Your files and credentials never pass through Parafield's servers.
  2. **ParaAir Cloud ([cloud.parafield.ai](https://cloud.parafield.ai)):** Managed zero-setup streaming drive on macOS and Windows ($10/month or $100/year for 1 TB, starting with a 7-day free trial) with multi-device sync, WebSocket push change feeds, 30–90 day version history, conflict copies, folder permissions, and folder-scoped agent service credentials.
- **No tracking:** Neither the app nor the website includes third-party analytics, advertising trackers, or AI content scanning. The website counts page views, downloads and the app's daily update checks in aggregate (page, country, app version), with no cookies, IP addresses or identifiers. Licensed under [Apache License 2.0](LICENSE) (see [NOTICE](NOTICE) and [Windows third-party notices](windows/THIRD-PARTY-NOTICES-WINDOWS.md)).

---

## Install

### macOS (macOS 15.6 or later)
The app is universal from alpha 20: it runs on Apple silicon and Intel Macs. Intel support has not yet been tested on real Intel hardware.

1. Download the notarized `.dmg` from [paraair.parafield.ai](https://paraair.parafield.ai) or [GitHub Releases](https://github.com/parafieldai/ParaAir/releases/latest) and open **ParaAir**.
2. Click **Open System Settings** in ParaAir and switch on **ParaAir file system** under **System Settings → General → Login Items & Extensions → By Category → File System Extensions**.
3. Sign in to **ParaAir Cloud** (passwordless 8-digit email code) or choose **Connections…** to link your own Cloudflare R2, Backblaze B2, or S3 bucket.

### Windows 10 / 11 (x64)
1. Install **[WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2)** (`winfsp-2.2.26323.msi`, default options).
2. Run the `ParaAir-<version>-windows-x64.msi` installer (or extract the portable `.zip`) from [paraair.parafield.ai](https://paraair.parafield.ai) and open **ParaAir** from the Start Menu.
3. Click **Sign in to ParaAir Cloud**, choose your drive and drive letter (`P:`, `Q:`, …), and click **Connect Drive** to open your streaming drive in File Explorer.

---

## Build and local validation

### macOS build
Requirements: an Apple silicon Mac running macOS 27, Xcode 27 (macOS 27 SDK), Swift 6+, Go 1.25+, and XcodeGen (`brew install xcodegen`). macOS 26 Tahoe is the last macOS for Intel Macs, so building needs Apple silicon even though the app runs on Intel. The build is universal (arm64 and x86_64) by default; `STREAMDRIVE_NATIVE_ARCHS=arm64` builds only one slice. `scripts/build-juicefs.sh` and `scripts/build-app.sh` stop if the volume that holds the repository has less than 10 GiB free; set `PARAAIR_MIN_FREE_GIB` to change that floor.

```sh
scripts/build-juicefs.sh --test
CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache" \
STREAMDRIVE_NATIVE_LIBRARY="$PWD/native/lib/libstreamdrive.dylib" \
swift test --cache-path .build/pm-cache --disable-sandbox
scripts/build-app.sh
```

The built app is `.build/xcode/Build/Products/Release/ParaAir.app`, with its CLI helper at `Contents/Helpers/ParaAirCLI.app/Contents/MacOS/paraair`. On macOS 27+ (when provisioned with the native mount entitlement), ParaAir mounts directly via `FSPathURLResource`; on macOS 15.6–26 it attaches a lightweight 1 MiB stand-in raw disk image probed by Disk Arbitration so `StreamDriveFS.appex` serves the volume without macFUSE.

### Windows build
Requirements: Windows 10/11 (x64 or ARM64), Swift 6.4+ toolchain for Windows, WinFsp 2.2 SDK (`Developer` feature enabled), and optional WiX v4/v5 CLI (`dotnet tool install --global wix`) for MSI packaging:

```powershell
pwsh -File scripts/windows/build.ps1 -Configuration release -Test
pwsh -File scripts/windows/package.ps1 -Version 0.1.0 -BuildMsi
```

## App setup, Finder, and File Explorer

Open ParaAir on macOS and follow its setup steps: turn **ParaAir file system** on in System Settings, connect storage or sign in to ParaAir Cloud, and open your drive in Finder at `/Volumes/<DriveName>`.

- **Automatic `/Applications` install & atomic swap:** Launched from a downloaded `.dmg` or quarantined folder, ParaAir copies itself to `/Applications/ParaAir.app` (or `~/Applications`) and swaps over older versions atomically (`renamex_np` `RENAME_SWAP`, matching Sparkle) so the FSKit extension never disappears from disk across updates.
- **Drive appearance:** Rename the visible Finder volume or set a custom local icon without changing the underlying profile or bucket layout.
- **Render UI snapshots headlessly:**
```sh
bash scripts/render-ui-snapshots.sh .runtime/ui-snapshots
```

## ParaAir Cloud client

ParaAir Cloud is Parafield Inc.'s hosted streaming storage service at `https://cloud.parafield.ai` (the Cloudflare Worker + Durable Object backend lives in a private repository; the complete macOS, Windows, and CLI client lives here under `Sources/StreamDriveCore/Cloud/`). Clients authenticate over HTTPS with OAuth 2.0 + PKCE tokens stored in the macOS Keychain or Windows Credential Manager: no bucket keys or database credentials ever touch the client.

Files are cut into 4 MiB content-addressed SHA-256 chunks:
- **Streaming reads & negative/listing caches:** Reads fetch only touched 4 MiB chunks using short-lived read tokens, with sequential readahead, immutable manifest caching, and cross-process SQLite metadata/absence caching invalidated live by the drive's WebSocket change stream.
- **Local-first durable writes & 4-lane uploads:** Writes commit to a local `F_FULLFSYNC` / `FlushFileBuffers` journal first and upload in the background — up to 4 small files in parallel (`UploadPolicy.background` and `UploadPolicy.sync`) or 4 parallel chunk PUTs for large files, with bounded retry/lease backoff and automatic quota-reservation fencing.
- **Trial during setup & account controls:** New accounts without storage yet are offered their 7-day free trial directly during setup before mounting a 0-byte volume. On Mac, signing out cleanly ejects the account's mounted drives across all state folders on the machine unless open files are in use. On Windows, signing out disconnects the drive immediately without checking for open files, so save and close your files first.

## CLI workflow

`connect` saves a non-secret profile for an **existing, formatted JuiceFS volume**. It never formats or imports a user's storage. Examples use placeholders:

```sh
# This SQLite database must already describe a formatted cloud-backed volume.
# Keep it inside the state directory for the extension's scoped access.
export STREAMDRIVE_HOME=/absolute/path/to/state
paraair connect cloud --metadata-url sqlite3:///absolute/path/to/state/metadata/cloud.db \
  --library /absolute/path/to/libstreamdrive.dylib \
  --mount-point /absolute/path/to/empty-mountpoint
paraair doctor cloud
paraair ls cloud /media
paraair status cloud --json
paraair mount cloud
paraair reveal cloud /media
paraair pin cloud /media/project
paraair uploads cloud --json
paraair uploads cloud --retry
paraair cache cloud --evict
paraair unpin cloud /media/project
paraair unmount cloud
```

Global `--state-dir PATH` or `STREAMDRIVE_HOME` selects state; the default is `~/Library/Application Support/StreamDrive`. `connect --fixture-root PATH` explicitly selects the test-only local-directory adapter. It is not a production NAS or object-storage substitute. `connect --replace` only makes deliberate configuration changes; state must never be repointed at another backend while old journals/cache exist.

Credential-bearing URLs are rejected in public profiles and command arguments. Use `--credential-id NAME` and the app's secure credential-entry UI to store the authenticated metadata URI in Keychain. The URI must address the configured volume. Shared Keychain access is verified in the Developer ID signed app and packaged CLI; the sandboxed extension still needs runtime validation. The separate Connections window stores OAuth tokens and S3 keys in Keychain. `paraair connections --json` lists nonsecret references; `connect --connection ID --metadata-url URI` attaches a saved connection to an existing formatted volume. It does not start sign-in or accept storage secrets.

Mounting requires an installed, signed and enabled FSKit extension. See [the macOS build and activation guide](macOS/README.md). The mount resource is the state directory, granting scoped access to its cache and journal. A development library or local fixture outside that directory is unsuitable for the sandboxed extension; the packaged native library is embedded in the app.

### Setup by another app

Another app on the Mac can walk a person through ParaAir setup with the CLI at `ParaAir.app/Contents/Helpers/ParaAirCLI.app/Contents/MacOS/paraair`. It never handles a sign-in code: sign-in happens in ParaAir's own window and the person's browser. What such an app may rely on (the CLI's JSON and exit codes, the `paraair://` URLs and the mounted drive) is published as a versioned contract, [`contract/paraair-cli-v1/`](contract/paraair-cli-v1/README.md): within v1 only fields, commands and codes are added. `setup-status` reports `contractVersion`; gate on that rather than on the app's build.

```sh
paraair setup-status --json        # app, File System Extension, accounts and drives; local only, no network
paraair cloud-sign-in --wait 300 --json   # opens ParaAir's ParaAir Cloud sign-in, waits until an account is signed in
paraair cloud-drives --cloud-account ID --json
paraair --state-dir DIR connect Team --cloud-account ID --cloud-drive-name Team --json
paraair --state-dir DIR mount Team --json   # the app mounts it at /Volumes/Team
```

- `setup-status` returns `{contractVersion, app: {installed, path?, running, version?, build?}, extension: {state, otherCopies}, accounts: [{id, email, issuer, state, stateDirectory, workspaceIds}], profiles: [{profile, stateDirectory, backend, cloudAccountId?, cloudDriveId?, workspaceId?, mountPoint?, mounted, healthy, conflictCopies, knownToApp}]}`. Missing values are left out. `contractVersion` is the CLI contract the build follows (1); a build without it predates the contract. `build` is CFBundleVersion, which grows with every release, while `version` stays `0.1.0` through the 0.1.0 alphas. `extension.state` is `enabled`, `disabled`, `notDiscovered` or `unknown`. A profile is `healthy` when it is mounted, with no failing uploads and not in use on another Mac (connectivity lives in the mounted drive's process and isn't read here). It looks in the default state folder and every folder the app remembers, including the folder of a sign-in whose drive is still being chosen, and the folders under "Cloud Drives" (`knownToApp` says whether the app has learned one yet); `--state-dir` or `STREAMDRIVE_HOME` narrows it to one, and `stateDirectory` tells you which to pass to `connect` and `mount`. `workspaceIds` come from drives attached on this Mac; `cloud-drives` asks the service.
- A state folder holds one drive. For another drive of an account already signed in (a team's drive for someone whose folder holds their own drive), `connect … --new-state-folder` attaches it in a new folder, `~/Library/Application Support/ParaAir/Cloud Drives/<uuid>/`, and prints it as `stateDirectory`; then `paraair --state-dir <stateDirectory> mount Team`. The folder shares the sign-in of the folder the account is in (only the account's public record is copied; the tokens stay one Keychain item, and signing out in one folder signs out both, ejecting both drives and marking both folders signed out). The app learns a folder it doesn't know from a mount request only if it is a folder of this user directly in "Cloud Drives", holding one valid ParaAir Cloud drive of an account it is already signed in to, so a link on a web page can't add one; it then renews it, mounts the drive (and at every login while **Mount when ParaAir opens** is on), and follows its change feed. `setup-status` lists such folders too, each profile with `knownToApp`. A drive name used in another folder is refused (both would mount at the same `/Volumes` point).
- `cloud-sign-in` answers at once with the signed-in account if there is one. Otherwise it opens `paraair://cloud/sign-in`; with `--wait` it returns the account once one is signed in, or exits 11.
- `mount` without `--mount-point`, or with one under `/Volumes`, asks the app (`paraair://drive/mount?profile=NAME&folder=STATE_FOLDER`) to mount the drive through FSKit at `/Volumes/<Finder name>` (the drive's display name, else the profile name), as its Connect button does, and waits up to `--wait` seconds (default 90). It counts as mounted only once the app has saved that point to this drive's profile, which the app does after checking the volume serves this state folder; a volume already at that point is refused. The app only mounts a drive already saved in a state folder it knows. On macOS 27 the app uses FSKit's own mount (it needs the mount entitlement). Before macOS 27 it attaches the drive's stand-in disk through its bundled CLI and macOS mounts it at `/Volumes/<Finder name>` (or `<name> 1` … when another volume has the name). That CLI run is marked `PARAAIR_MOUNT_ROUTE=direct`, which never asks the app back. A `--mount-point` outside `/Volumes` always mounts directly, with no app and no helper.
- Exit codes: 0 success, 1 failed, 2 usage, 3 uploads left after `uploads --retry`, 10 the app isn't installed, 11 not signed in, 12 the account's role or workspace doesn't allow it, 13 the File System Extension isn't turned on, 14 no such ParaAir Cloud drive or workspace (15–17: see Shared drives). With `--json` an error prints `{"error", "exitCode", "code"}`, `code` being `failed`, `usage`, `app_not_installed`, `not_signed_in`, `forbidden`, `extension_disabled`, `drive_not_found`, `not_mounted`, `version_conflict` or `not_found`.

### Shared drives

Several Macs editing one ParaAir Cloud drive. Every command takes `PROFILE PATH` (a drive path such as `/projects/plan.md`) or one path under the mounted drive, such as `/Volumes/Team/projects/plan.md`: the profile is the one mounted there, looked up in the default state folder and those the app remembers (`--state-dir` narrows it). All take `--json`; the exact shapes are in [the CLI contract](contract/paraair-cli-v1/README.md#shared-drives).

```sh
paraair connect Team --cloud-account ID --cloud-drive-name Team --conflict-copies --json   # or later:
paraair settings Team --conflict-copies on --json              # {profile, conflictCopies, mounted, appliesAtNextMount}
paraair versions /Volumes/Team/projects/plan.md --json         # [--before CURSOR] [--limit N]
paraair cat-version /Volumes/Team/projects/plan.md pv:123 > old.md
paraair restore-version /Volumes/Team/projects/plan.md pv:123 --expected-version pv:130 --json
paraair conflict-info "/Volumes/Team/projects/plan (conflict 2026-11-23).md" --json
paraair changes /Volumes/Team --follow --json                  # [--since CURSOR] [--interval SECONDS]
paraair access set /Volumes/Team/inbox --role members --level create --json
```

- **Conflict copies** (a profile setting, off by default; a mounted drive takes a change at its next mount): when this Mac's save of a file meets a newer version from another device, the path keeps that version and this Mac's change is saved beside it as `<stem> (conflict YYYY-MM-DD).<ext>` (then `… 2`, `… 3`), uploaded in the same background pass. Nothing is merged, whatever the type. Without the setting the change waits for Review… (or `conflicts`/`resolve`) as before.
- `versions` → `{path, versions: [{version, size, createdAt, author, current, expiresAt}], nextBefore}`, newest first; pass `nextBefore` (a number, or null at the end) as `--before`. `author` is `{userId, email}`, or `{credential, name, createdBy: {userId, email}}` for a service credential.
- `cat-version` writes the version's bytes to standard output unchanged (exit 0 only when all were written; 17 when the version isn't one of the file's).
- `restore-version` → `{path, restoredVersion, version, size}`: the old contents become a new current `version`. With `--expected-version`, exit 16 (`version_conflict`) when the file's current version is another; 17 when the version is no longer kept.
- `conflict-info` → `{path, original, baseVersion, theirsVersion, createdAt, source}` (plus `author` from the service). `baseVersion` is the version the losing change was based on (null for a file new on that Mac), `theirsVersion` the version it lost to; `source` is `this-mac` or `service` (sent by the Mac that made the copy once the copy uploaded). Exit 17 for a file that isn't a known conflict copy.
- `changes --json` prints one JSON object per line, flushed as it comes: with `--follow`, first `{"following": true, "cursor": N}`, then each change as the service sends it, `{cursor, change, kind, path, fromPath?, rescan?, version, at, author}` (`change`: create, write, delete, move, restore, mkdir, purge; `version` is null for deletes; `rescan: true` means list that folder's subtree again), and `{"reset": true, "cursor": N}` when changes after your cursor were pruned (30 days): rescan, then go on. Without `--since` or `--follow` it prints `{"cursor": N}`. Only changes at or under the given folder are printed. Before printing a page it drops ParaAir's own cached metadata for those paths; what macOS caches for a mounted file is refreshed as described below on macOS 27, and only at the next mount on macOS 26. Offline or with a busy service, `--follow` waits (up to a minute between tries) and goes on once it has printed `following`; without `--since`, failing to get the first cursor ends it.
- `access list` → `{path, rules: [{role | userId, email | credential, name, path, access, updatedAt}]}` (rules on, above and inside the folder); `access set … --level none|read|create|write` → `{rule}`; `access remove` → `{path, principal, removed}`. Owners and admins only (exit 12 otherwise).
- Changes from other devices also reach Finder on their own: while a ParaAir Cloud drive is mounted, the app keeps a connection open on which ParaAir Cloud says when a change was made, then reads the drive's change feed (usually within a second; while that connection is down it reads every 3 seconds while changes arrive and for a minute after, then up to a minute apart while nothing changes), drops cached metadata for what changed and creates and removes `.paraair-refresh` in each changed folder through the mount, so FSEvents reports the folder.
- Changed files read as their new version on macOS 27 and later (FSKit's `DataCacheHandler`).
  - The kernel caches no file data for ParaAir drives. Every read reaches the engine, whose own block cache is keyed by storage version.
  - When a listing, or the refresh marker the app creates, shows that a file the kernel already knows has a new version or is gone, the extension revokes the kernel's item, so its next use reads fresh size, dates and contents.
  - The same goes for a known file or folder that a listing no longer has (renamed or deleted elsewhere). A file open on this Mac is revoked once it is fully closed. This Mac’s own uploads don’t count as changes.
  - On macOS 26 the kernel keeps a file's cached size and contents until the drive is remounted.
- A large folder is listed a page at a time, and each app reading it goes through a listing of its own (`DirectoryListings`). Another app reading the same folder, other folders being listed, and files saved, renamed or deleted in it meanwhile don't end it: what is gone by then is left out, and what changed is given as it is now.
- A save the drive's folder rules or the member's role refuse (403) waits for a decision like a read-only drive's change: Review… can save it as a new file (a `create` folder accepts that), export or discard it. It is retried at most every 15 minutes, so a rule granted later lets it through.
- More exit codes: 15 `not_mounted` (the path isn't on a mounted ParaAir drive, or no known profile is mounted there), 16 `version_conflict`, 17 `not_found`.

### Service credentials

A service credential is a login for a backend (a job that collects records, a relay) to one workspace, limited to the folders you give it. Any workspace's owners and admins can make them, Personal or Team, with their own sign-in on this Mac. Give each backend its own credential and only the folder it needs, never your own sign-in.

In the Mac app the same credentials are **Settings > Agent Logins**, listed for a workspace's owners and admins: New Agent Login names one, picks its folder on this Mac's ParaAir Cloud drive and its access (Read, Add files or Full write, the `read`, `create` and `write` levels below), then shows the token once with a Copy button. The list shows when each was made and last used and its folders; its menu gives a login another folder or revokes it after asking. The app keeps no copy of the token either, and sends a new login once, as the command does. Rules at `none` and removing one folder rule stay in `paraair access`. The Windows app has no such page yet.

```sh
paraair cloud-drives --cloud-account ID --json                      # the drive's workspaceId
paraair credentials create --cloud-account ID --workspace WS --name "report collector" --json
paraair access set MyDrive /shared/reports --credential cred_… --level write --json   # or --level create
paraair credentials list --cloud-account ID --workspace WS --json
paraair credentials revoke --cloud-account ID --workspace WS --id cred_… --json
```

1. `credentials create` → `{workspaceId, credential: {id, name, createdAt, createdBy, lastUsedAt, revokedAt}, token}`. The token, `pcs_cred_….<secret>`, is in this output only, once, on standard output (the text form prints it on a line of its own with a warning). The service keeps a hash and ParaAir keeps no copy, in the state folder, Keychain or logs, so it can't be shown again: pipe it straight into the backend's secret store (`… --json | jq -r .token`), and if it is lost, revoke the credential and make another. It is never sent again after an answer that may mean the credential was made (a timeout, a server error, a lost or malformed reply), so a failure can't leave a second credential behind; the error then says to check `credentials list` and revoke any you have no token for. Only a 401 (sent again with a renewed sign-in) or a 429 makes it send again; the service gives those answers before making anything. A `--name` that looks like a token is refused (exit 2) without being repeated. At most 20 active credentials per workspace.
2. A new credential sees nothing. `access set … --credential ID --level write` lets it read and change everything at and under one folder (`/shared/reports` here); `--level create` lets it read, add files and folders and change only files it wrote, without moving or deleting anything; `read` only reads. Only its own rules apply (rules for `members` or `viewers` don't), and it can't manage credentials or rules or purge. `--credential` takes the id (`cred_…`); a token there is refused (exit 2) without being repeated.
3. The backend sends the token as `Authorization: Bearer` on that workspace's drive routes (`/v1/drives/{d}/…`, see the service's API). Versions it writes show `author: {credential, name, createdBy}` in `versions`, and `access list` shows its rules as `credential:cred_… (name)`.
4. `credentials list` → `{workspaceId, credentials: [...]}`, revoked ones included, never a token; the text form prints `id, active or revoked <time>, last used, name`. `credentials revoke --id ID` → `{workspaceId, id, revoked}`: the token stops working at once and the credential's folder rules are deleted in every drive of the workspace. Revoking twice succeeds.

Exit codes: 11 the account isn't signed in on this Mac, 12 not an owner or admin of the workspace, 14 the account isn't in that workspace, 17 the workspace has no credential with that id.

### Team members

Owners and admins of a ParaAir Cloud workspace add, re-role and remove its members with their own sign-in; the service's operator isn't involved. `WS` is a drive's `workspaceId` from `cloud-drives`. All take `--json`.

```sh
paraair members list --cloud-account ID --workspace WS --json
paraair members add --cloud-account ID --workspace WS --email person@example.com --role member --notify --json
paraair members role --cloud-account ID --workspace WS --email person@example.com --role admin --json
paraair members remove --cloud-account ID --workspace WS --email person@example.com --json
```

- `list` → `{workspace: {id, name, kind, plan, seats, seatsUsed}, members: [{userId, email, role, addedAt, status}]}`. `status` is `active` (signed in since being added), `invited` (not yet) or `disabled`.
- `add` → `{member, added, notified}`: the person is a member at once, as `member` unless `--role` says otherwise. An address without an account gets one and can then sign in with it. With `--notify`, ParaAir Cloud emails a newly added person an invitation that says how to start, and `notified` is true. Without it, or when the service sent nothing, `notified` is false and the text output says to tell them to sign in with that address. A service that predates `--notify` ignores it, so `notified` stays false. `added` is false when they already were a member with that role; with another role it exits 1 (use `role`). It also exits 1 when no seat is free.
- `role` → `{member}`; `remove` → `{userId, email, removed}`. Both find the member by email and exit 17 (`not_found`) when there is none. A removed member loses access to the workspace's drives on their next request.
- Only owners make owners. Admins can't change or remove an owner, and members and viewers can't manage members (exit 12). The last owner can't be demoted or removed (exit 1). A workspace the account isn't in exits 14.
- `add` and `remove` are sent once. When the answer is lost (a server error or a dropped connection) they exit 1 with an error ending in "check members list", since the change may have happened: run `members list` before trying again.

In the app, Settings has a **Members** page for a team drive, with the same routes and rules: its owners and admins see the workspace's seats ("4 of 5 seats used") and its members, invite by email (with or without the invitation email), change roles and remove people; members and viewers see who manages it. Your own row isn't changed there, and admins can't change or remove owners or make new ones. Invitations and removals are sent once; when the answer is lost the list reloads and the app says to check it before trying again. A full Team with a live subscription asks before an invitation adds a paid seat (the service bills it at once); any other full workspace offers no invitation.

## Storage, cache and write semantics

```mermaid
flowchart LR
  Finder[Finder / Quick Look / applications] --> FS[FSKit extension]
  CLI[CLI] --> Engine[Swift cache and journal]
  FS --> Engine
  Engine --> JuiceFS[Pinned JuiceFS library]
  JuiceFS --> Metadata[Local SQLite or shared metadata service]
  JuiceFS --> Objects[Cloud S3-compatible bucket or optional NAS endpoint]
```

- JuiceFS owns the remote managed layout. Import ordinary files through a mounted volume; do not put them directly into JuiceFS's object prefix.
- The default read cache budget is **1 GiB**, block size **1 MiB**, journal ceiling **4 GiB**, and free-space reserve **5 GiB**. Native memory buffers are bounded separately. Read cache, pinned blocks and pending writes have separate accounting. Pins can exceed the evictable-cache budget but respect free-space reserve. Interrupted pins remain visibly incomplete.
- Directory listing reads metadata only. Reads fetch individual blocks and use a one-second metadata cache; native prefetch and sequential readahead are disabled for the first measurable baseline. JuiceFS's object block boundaries can amplify a small read. There is no automatic whole-file warmup.
- A successful write means its immutable local payload and SQLite journal are persisted. SQLite FULL synchronization and macOS full-sync requests are used. Explicit `fsync`/filesystem synchronization means remote publication completed, or returns an error. A filesystem synchronization doesn't resend a file whose upload failed before its retry time; it returns the error instead. A mounted uploader retries pending files in the background.
- Publication seals a transaction, clones the remote base without downloading the whole file, applies changed extents, fsyncs, and atomically renames the stage. A transaction marker recognizes retries after a lost reply. A subsequent edit of the same file waits for that sealed transaction to resolve. Independent publication uses a separate connection and does not hold the local state lock throughout upload.
- Cache eviction never deletes pending writes. A journal limit or low free-space condition rejects a new write before acknowledgment. Shrink/extend operations zero the newly exposed region; deleted data is not resurrected.
- Cooperative clients take a distributed mutation lock and compare file versions. A stale edit becomes a retained conflict instead of silently overwriting the winner. Conflicts, and changes storage refuses because another Mac took over the drive, wait for a decision: the home window's **Review…** button (or `paraair conflicts` and `paraair resolve`) saves this Mac's copy as a new file beside the original, exports it to a folder outside the drive, or discards it. Until then the file and its folders can't be renamed or removed. A partially edited copy still shares bytes with the version it was based on; when neither the cache nor storage has that version any more, only the version in storage can be kept. Automatic merge is not implemented; a drive with conflict copies on saves the losing change beside the file at once instead (see Shared drives). Ordinary external JuiceFS writers must be quiesced because they do not acquire this adapter's mutation lock.
- macOS housekeeping stays on this Mac: Finder's `.DS_Store`, AppleDouble `._name` files (how macOS stores extended attributes such as Finder tags and quarantine on a volume without native ones) and the `.paraair-refresh` name live only in the local journal and never upload, so Finder tags do not sync between Macs. Creating `.fseventsd` or `.Spotlight-V100` at the root is refused; macOS works without them. Copies of any of these already in storage are hidden. See `Housekeeping.swift`.
- Completed pins describe an offline snapshot. Observed remote changes invalidate completion; re-pin to refresh. Offline operation uses previously cached metadata and blocks. Uncached data and new namespace operations require connectivity.
- `status --json` reports allocated cache/pin/journal/state bytes separately from logical sizes. `objectReadBytes` and `objectGetRequests` count observed object payload transfers through this client, excluding metadata traffic and protocol overhead; a crash mid-request may undercount. Finder's allocated-size field cannot by itself prove total SSD usage.

The initial implementation intentionally serializes metadata/cache work and each pin operation. Large directory scans or pins can delay other commands. Repeated edits of one file can accumulate journal extents until upload, reaching the configured bound. Parallel prefetch, journal compaction and directory-index scaling need workload measurements before adding complexity.

## Cloud storage and optional NAS deployment

Cloud storage is the primary acceptance path. Validate **Cloudflare R2 Standard first** as the candidate default for frequent streaming: its [pricing](https://developers.cloudflare.com/r2/pricing/) includes free internet egress, with storage and request charges. Keep [Backblaze B2](https://www.backblaze.com/cloud-storage/pricing) as a lower storage-cost alternative with an included egress allowance, and [Amazon S3 Standard](https://aws.amazon.com/s3/pricing/) as a regional compatibility reference. Use their S3 APIs and ordinary online storage rather than a tier requiring an archive restore. The existing R2 connection has the bounded validation described below; the other providers remain interoperability targets. Measure first reads, distant seeks, previews, uploads and recovery on an actual cloud bucket before recommending a provider on speed. NAS availability must not block this work.

The pinned JuiceFS documentation contains an older warning about R2's unordered object listings. Its source already disables the sorted-list requirement for `gc`, `fsck` and `destroy`; the [v1.4.0 release notes](https://github.com/juicedata/juicefs/releases/tag/v1.4.0) describe the unordered-listing fix for maintenance operations. Do not treat the old warning as a demonstrated current blocker. Remote compatibility and backup/restoration still require validation.

This client connects to an existing JuiceFS **metadata URL**; it does not take an S3 bucket URL as its filesystem root. For the first single-Mac cloud test, use local SQLite metadata inside the ParaAir state directory with cloud object storage. This needs no NAS or separate metadata server. The database is authoritative filesystem metadata, not an evictable cache: back it up and test restoration alongside the referenced cloud objects. For multiple Macs sharing a volume, use a supported shared metadata service such as PostgreSQL or Redis. See [JuiceFS metadata options](https://juicefs.com/docs/community/databases_for_metadata/).

## Separate storage connection manager

R2 Standard's published monthly free allowance, checked October 2, 2026, is 10 GB-month of storage, one million Class A requests and ten million Class B requests. Direct R2 download bandwidth is free; the request allowance still applies. Infrequent Access does not receive these free allowances. [Cloudflare pricing](https://developers.cloudflare.com/r2/pricing/). The live smoke test uses only generated data and enforces cumulative limits of 64 MiB uploaded payload, 128 MiB downloaded payload and 200 object requests across its native handles. These are test-run limits, not an account-wide billing cap. The initial account dashboard showed 0 B stored, zero Class A/B operations and no billable usage.

Open **Connections…** in the menu bar app. Authorization and secure key entry happen there; the CLI consumes a saved connection ID. The app renews expiring credentials every 30 seconds while running. Active storage backends detect replacement credentials between operations, verify the same metadata volume identity, and keep cumulative transfer counters. Offline failures preserve credentials and pending writes. Disconnect blocks future remote operations; reconnect must match the same provider, account, bucket and region.

| Provider | Implemented connection method | Prerequisite / verification limit |
|---|---|---|
| Cloudflare R2 | External-browser Authorization Code + PKCE, account/bucket selection, Keychain refresh | Live sign-in, shared Keychain access, bounded 32 MiB fixture test, mounted range integrity, Finder listing and sidebar navigation verified |
| Amazon S3 | AWS IAM Identity Center device browser sign-in, explicit account and role, renewable role credentials | Organization SSO start URL/region and S3-enabled role; ordinary consumer AWS login is not an Identity Center setup |
| Backblaze B2 | Native secure S3 key entry, regional endpoint validation, signed bucket HEAD | Existing bucket and application key with suitable read/write permissions; HEAD checks access, not write authorization |
| Custom S3 / NAS | Native secure S3 key entry, explicit HTTPS origin, bucket and signing region | Trusted TLS endpoint; supports private/Tailscale hosts; no automatic TLS bypass or claimed vendor-wide compatibility |

After verifying a connection, **Create drive** explicitly initializes a fresh local SQLite metadata database and a random managed object prefix, then attempts mounting and sidebar registration. Existing bucket objects are not imported or deleted, and there is no automatic bucket creation. The R2 form also offers **Create Standard bucket**, which requires an explicit confirmation naming the account, bucket and provider charges. R2 activation/billing setup still happens in Cloudflare. The database plus cloud objects are both required for recovery, so the drive backs its database up into its own bucket: after changes reach storage (two minutes after they stop, or 15 minutes after the first one, and at most once an hour, JuiceFS's own default), the mounted drive uploads a JuiceFS metadata dump to `<prefix>/meta/dump-<UTC time>.json.gz`, without credentials or trash, and prunes older dumps with JuiceFS's rotation (all from the last 2 days, then daily for 2 weeks, weekly for 2 months, monthly for 2 years). `status` shows the last backup and any failure. Connections made with Cloudflare sign-in cannot list objects, so they keep only the newest dump, and their 8 MiB object limit fails the backup of a very large index (an R2 API token has neither limit). Each backup also writes `<prefix>/meta/latest`, naming the newest dump. To open the drive on another Mac, or on this one after losing its state folder, add the same connection there and run `paraair recover PROFILE --connection ID --volume NAME` in an empty state folder (`paraair stored-drives --connection ID` lists the drives in a bucket; Cloudflare sign-in connections cannot list, so take the folder name from the bucket). It loads the newest dump into a new local database, so changes made after that backup, up to about an hour, are missing. `juicefs load` reads the same dumps. One Mac writes a drive at a time, because each Mac's database hands out the IDs that name data objects: the drive's owner is recorded at `<prefix>/meta/owner`, `recover` refuses a drive another Mac used within a day unless `--take-over` is given, and a Mac that finds another one owns its drive refuses writes and backups with `EROFS` (rechecking at most every 10 seconds while writing), keeping its unsaved changes. In the app, the Create Drive dialog offers **Use Existing Drive…**, which lists the bucket's drives by their Finder names (or asks for the folder on a Cloudflare sign-in connection) and asks before taking a drive over; a Mac that lost its drive shows **Read-only on this Mac** and counts the changes that won't upload. Advanced shows when the index was last backed up, and a notice appears while backups fail. Use a separate state directory for each Finder drive; the native unary FSKit container supports one profile per mount resource. Standard CLI-only profiles can still be stored together when not mounted.

### Cloudflare developer registration

A real client ID is required before a working OAuth link can be generated. A dashboard login link does not connect the app. The development registration fields are:

- Client name: `StreamDrive Development`; private visibility for same-account testing.
- Response type: `code`; grant types: `authorization_code` and `refresh_token`.
- Token endpoint authentication: `none`; PKCE: `S256`.
- Exact callback: `http://127.0.0.1:49731/oauth/callback`.
- Required permission scopes: `account-settings.read`, `workers-r2.write`; the authorization request also requests `offline_access` for renewal.

Register using [Cloudflare's OAuth client page](https://dash.cloudflare.com/?to=%2F%3Aaccount%2Foauth-clients), following its [public PKCE client documentation](https://developers.cloudflare.com/fundamentals/oauth/create-an-oauth-client/). Enter the resulting **public client ID** in Connections → Development OAuth registration. There is no client secret. Public distribution additionally needs Cloudflare client-domain verification; end users should receive the registered client ID bundled in a release, rather than register their own app. The development build reads a nonsecret state-directory override. Set `STREAMDRIVE_CLOUDFLARE_CLIENT_ID` when running `scripts/build-app.sh` to bundle the registered public client ID for every user of the release; no developer registration entry is then needed on their Macs.

The live OAuth scope inventory on October 2, 2026 included R2 access but no Account API Tokens Write scope. This implementation therefore does not claim to mint bucket-scoped S3 keys from OAuth. R2 uses the [authenticated REST object API](https://developers.cloudflare.com/api/resources/r2/subresources/buckets/subresources/objects/methods/get/). The OAuth grant is account-wide R2 permission; application-level bucket binding is not a server-enforced bucket-only grant.

The R2 adapter fetches a complete bounded JuiceFS chunk (normally up to 4 MiB, hard ceiling 8 MiB), then serves the requested range. It does not download a full large file and does not claim undocumented server-side Range or HEAD behavior. Metrics count all object bytes fetched, including this amplification. REST API rate limits and sustained/concurrent WAN performance need further measurement. This new `cloudflare-oauth` format requires ParaAir's bridge; stock JuiceFS maintenance commands do not know this driver, and its object listing/copy/multipart maintenance operations are not implemented. Back up the bucket and metadata using provider-aware procedures.

Live validation on October 2, 2026 completed registration, consent, PKCE token exchange, account/bucket discovery and Keychain persistence. After explicit approval, the private Standard bucket `streamdrive-test-20261002` was created. The standalone test helper successfully used the saved connection through Keychain without exporting credentials. Its 32 MiB synthetic file passed partial reads, distant seeking, a cached read and full SHA-256 verification. The run uploaded 33,554,432 bytes and downloaded 41,945,472 response-body bytes (40 MiB of file chunks plus 2,432 bytes of API replies), with 18 object requests: eight PUTs and ten GETs. Conservative download reservations totaled 84,410,386 bytes, below the 128 MiB cap. No remote deletion was performed. The dashboard still reported $0 billable usage immediately afterward, while its operation/storage counters had not yet caught up with the test.

| Live R2 check | Observed result |
|---|---|
| Upload 32 MiB and wait for remote acknowledgment | 1.768 s |
| Metadata directory listing | 1.36 ms; zero object requests/bytes |
| First 64 KiB read | 522 ms; one 4 MiB object fetched |
| Distant 64 KiB seek near the end | 399 ms; one more 4 MiB object fetched, still only 8 MiB fetched from a 32 MiB file |
| Repeat first range from ParaAir cache | 1.43 ms; zero additional object requests/bytes |
| Full integrity read | 4.011 s; eight additional GETs; SHA-256 matched |

This is one run, not a playback or Finder benchmark. The strict test transport uses fresh HTTP/1.1 connections without keepalive/replays; provider caches are uncontrolled. The ordinary client retains connection reuse. Limits apply to this test process, not all account activity. The report is [report.json](.runtime/connected-smoke-e65d88f9-a9c2-4bdf-b2a6-013143621d84/report.json); its directory retains local SQLite metadata, the generated payload and a 2 MiB read cache. The bucket retains 32 MiB of test chunks, safely below the initially unused free storage allowance. Nothing repeats automatically.

Build the runner with `scripts/build-connected-smoke.sh`; invoking the resulting `connected-smoke` without `--run` is a no-network dry run. Live mode requires an explicit saved connection ID, fixes the 32 MiB file and 64/128 MiB plus 200-request caps, and has a 300-second watchdog. It refuses an older native library without pre-dispatch reservation metrics. Each new process is a new test budget: review account headroom and previous runs before deliberately repeating it.

The app opens the default external browser and also displays a read-only **Browser sign-in link** with a Copy link button while authorization is pending. Disable **Open default browser automatically** before sign-in to open the link only in a chosen browser profile. Use that original authorization link in the profile signed into the desired account. A redirected Cloudflare login-challenge URL is tied to its originating browser session and must not be transferred between profiles. The original link clears on completion, cancellation or failure and is not logged or saved. Failed bucket discovery is distinguished from a successfully loaded empty list; HTTP 403 suggests checking R2 activation and account permissions without discarding the completed sign-in. All 16 focused provider tests passed after this live-discovered onboarding correction.

For the optional NAS backend, place a supported metadata service and a JuiceFS-compatible S3 endpoint near the disks. Reach both through Tailscale DNS/IP and keep credentials outside CLI history. Avoid relayed Tailscale paths for throughput testing and record direct/relay status, round-trip latency, uplink speed, object service and disk configuration. An ordinary SMB share is not the backend used by this adapter.

The current native build includes `file`, S3 and bounded `cloudflare-oauth` object adapters and uses supported metadata drivers from the pinned JuiceFS release. It rejects unsupported sharded, nondefault/multiple-tier, RSA-encrypted or Kerberos configurations. An S3-compatible endpoint is a compatibility target, not a guarantee that every vendor's semantics work. See [native engine details and backup tests](native/README.md).

For a coherent backup, quiesce writers and capture both metadata and its referenced objects. Object-only backup cannot reconstruct names and filesystem metadata. Local tests cover metadata dump plus object-copy restoration into fresh metadata; production backup procedures must be tested against the actual provider and its versioning/retention settings.

## Limitations and what ParaAir isn't for

- **Filesystem primitives not persisted remotely:** Symbolic links, hard links, POSIX ownership (`chown`), macOS extended attributes (`._*` AppleDouble files stay local to the Mac that wrote them), and NTFS alternate data streams are not stored in the cloud.
- **Workloads that belong on local SSD:** Do not store Apple Photos libraries, Time Machine / system backups, heavy multi-thousand-object live databases, or `node_modules`-heavy build caches directly inside a network-backed drive. Always keep an independent backup of files you cannot afford to lose.
- **Compare mount performance locally:**
```sh
python3 scripts/compare-mounts.py \
  --candidate paraair=/Volumes/MyDrive/video.mp4 \
  --candidate rclone=/path/to/rclone/video.mp4 \
  --quick-look --video-seek 120
```

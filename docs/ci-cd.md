# ParaAir CI/CD

Last updated: 2026-12-15

How ParaAir is built, tested, released and deployed on GitHub Actions, for the public app repository [parafieldai/ParaAir](https://github.com/parafieldai/ParaAir). The hosted ParaAir Cloud service lives in a separate private repository with its own pipeline, documented there. This is the canonical document for this repository; [CONTRIBUTING.md](../CONTRIBUTING.md) is the contributor-facing summary.

Status: committed on 2026-10-13. The first pull request is the first real run. See [Known gaps](#known-gaps).

## Pipeline

```text
 PUBLIC parafieldai/ParaAir
 ──────────────────────────
 issue ──> fork PR ──> CI waits ──> maintainer reads the diff ──> approves run
                                                                     │
          .github/workflows/ci.yml  (pull_request, push to main; no secrets, read-only token)
          ├── swift     xcode-27   swift build + swift test + CLI acceptance
          ├── native    xcode-27   build-juicefs.sh --test --race, swift test with the real dylib
          ├── app       xcode-27   ad hoc build-app.sh (+3 harnesses), UI snapshots -> artifact
          ├── contract  ubuntu     generate-manifests.mjs --check, check-contract.mjs
          └── site      ubuntu     check-site.py, check-signup.mjs
                                                                     │ all 5 required
                                                                     v
                                                     squash merge to main (ruleset "main")
                                                                     │
          push to main ──> ci.yml again (saves caches)                │
          push to main touching site/** ──> pages.yml ──[production: reviewer]──> Worker "paraair-site"
          admin pushes tag v* (ruleset "release tags")
             └──> release.yml ──[release: reviewer]──> sign, notarize, staple ──> DRAFT GitHub Release
          operator writes the notes and publishes the release
             └──> offer.yml ──[release: reviewer]──> sign the feed, point the site at it ──> PR site/offer-<tag>
                                                                       (+ ci.yml dispatched on that branch)
          operator merges the PR ──> pages.yml ──[production: reviewer]──> live feed and download links
```

## Public repository CI (`.github/workflows/ci.yml`)

Runs on every `pull_request` (including forks) and every push to `main`. Pull request runs of the same PR cancel each other; pushes to `main` never cancel. There are no `paths:` filters: a required check that never starts would block the merge, so every job runs on every pull request.

| Job (required check) | Runner | Runs | Why |
|---|---|---|---|
| `swift` | `xcode-27` | `swift build --build-system native --jobs 4`, `swift test --build-system native --jobs 4`, `scripts/acceptance.sh` on the built CLI | Package and unit tests without the native library (those tests skip themselves), plus the CLI's profile/pin/cache/uploads guards on a disposable local fixture |
| `native` | `xcode-27` | `scripts/build-juicefs.sh --test --race`, then `swift test` with `STREAMDRIVE_NATIVE_LIBRARY` | The pinned, checksum-verified, patched JuiceFS bridge builds; its Go tests pass; the whole bridge package passes under the race detector except `TestMetadataAndObjectBackupRestore`, whose intermittent DATA RACE is inside JuiceFS `pkg/meta.(*dbMeta).dumpDir` (pre-existing upstream, reproduced on the untouched bridge, see `.runtime/cloud-build-20261009/engine.md`); then every Swift test, including the native-backend ones, runs against the real dylib |
| `app` | `xcode-27` | `scripts/build-juicefs.sh`, `brew install xcodegen`, ad hoc `scripts/build-app.sh`, `scripts/render-ui-snapshots.sh` | The app, CLI helper and FSKit extension build and verify; `build-app.sh` itself runs the FSKit callback harness, the native mount lifecycle test and the drive appearance test (no registration, mount or launch); the snapshot harness checks presentation logic and renders the home window, menu panel and Storage Settings in light and dark mode as PNGs, uploaded as the `ui-snapshots` artifact (14 days) |
| `contract` | `ubuntu-24.04` | `node contract/paraair-cloud-v1/generate-manifests.mjs --check`, `node scripts/check-contract.mjs` | `manifests.json` is current; `errors.json` codes are unique snake_case with 4xx/5xx statuses, boolean `fences` and Darwin errno names whose values match Darwin; `paths.json` results are canonical paths or known errnos. The Swift side of the contract (`ParaAirCloudContractTests`) runs in `swift` |
| `site` | `ubuntu-24.04` | `python3 scripts/check-site.py site` | `index.html`, `pricing.html`, `get-started.html`, `styles.css`, `motion.js`, `signup.js`, `_headers` exist; on every `*.html` page, local links and `#fragments` (including cross-page ones) resolve, an extensionless path resolving to its `.html` file as the Worker serves it; no em dash in visible copy, `motion.js`, `signup.js` or `styles.css`; the word "unlimited" never appears in visible copy outside the legal pages, which use it to rule it out; no inline script, `<style>`, `style=` or `on*=` handler that the `_headers` CSP would block; copy saying nobody is charged only inside an element marked `data-billing="off"` and written hidden, never in a meta tag. Then `node scripts/check-signup.mjs` runs `signup.js` against each `/signup/status` answer: the billing-off copy shows only when the service answers with billing off |

### Runners

Checked on 2026-10-13 against the live [runner-images README](https://github.com/actions/runner-images/blob/main/README.md), the [xcode-27 image readme](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md), the [macos-26 image readme](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md) and [GitHub-hosted runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners):

- `macos-26` exists (arm64, macOS 26.6, Xcode 26.6 default with macOS SDK 26.5). It **cannot build the app**: `NativeMount.swift` and `StreamDriveApp.swift` call `FSClient.mountSingleVolume` and `openFileSystemExtensionsSettings`, which FSKit declares `FSKIT_API_AVAILABILITY_V3`, that is `API_AVAILABLE(macos(27.0))`, present only in the macOS 27 SDK.
- `xcode-27` is a public preview image ([announcement](https://github.com/actions/runner-images/issues/14404)): arm64 M1, 3 cores, 7 GB RAM, 14 GB SSD, macOS 27.0.1, Xcode 27.0 (27A266a, default), 27.1 and 27.2 beta. 27A266a is the same Xcode build used on the development Mac. All three macOS jobs use it for one toolchain, and pin `DEVELOPER_DIR=/Applications/Xcode_27.0.app/Contents/Developer`.
- Each macOS job starts with a toolchain check that fails with an explicit message if that Xcode or the macOS 27 SDK is missing, so an image change shows up as one clear error rather than compiler noise. A required check is never skipped silently.
- Go is only in the image's tool cache, so `actions/setup-go` selects Go 1.25 (the JuiceFS `go.mod` asks for 1.25.10; `build-juicefs.sh` keeps `GOTOOLCHAIN=auto`).
- `build-juicefs.sh`, `build-app.sh` and the smoke and acceptance scripts stop unless the volume holding the repository has at least 10 GiB free. `PARAAIR_MIN_FREE_GIB` sets a different floor anywhere. CI still sets the older `PARAAIR_CI_MIN_FREE_GIB=8`, which the scripts honour only when `CI=true`.
- actionlint does not know the `xcode-27` label yet; `.github/actionlint.yaml` declares it.

To move to another image: change `runs-on` and `DEVELOPER_DIR` in `ci.yml` and `release.yml` together, from the image readme.

### Caches

`native` and `app` restore `.build-native/juicefs.tar.gz`, `.build-native/gomodcache` and `.build-native/gocache`, keyed on the hash of `scripts/build-juicefs.sh` and `scripts/patch-juicefs.py` (pinned revision, checksum, patch) plus the bridge sources, with a prefix fallback. Only `native` on a push to `main` saves the cache. Caches written by a pull request are scoped to that pull request anyway; saving only from `main` keeps the shared cache built from reviewed code. Release builds use no cache. The tarball is checksum-verified and modules are verified against `go.sum` on every run regardless.

## Outside contributions

Issues and pull requests are open to everyone (`has_issues`, `has_pull_requests`, `pull_request_creation_policy: all`). Blank issues are off; the bug and feature forms collect version, macOS and storage, and the issue chooser links security reports to the private advisory form.

1. **Issue.** The contributor opens or comments on an issue.
2. **Fork pull request.** CI is triggered with the `pull_request` event: the fork's code, read-only `GITHUB_TOKEN`, no secrets.
3. **CI waits.** The repository's fork pull request approval policy is `all_external_contributors`: every run from anyone who is not a member or owner of the repository waits for approval, not only first-time contributors. The stricter setting matters here because the `first_time_contributors` policies stop asking once a person has had one pull request merged, and one merged typo fix would then let later pull requests run modified workflows unreviewed.
4. **Maintainer reviews the diff before approving.** Read every change under `.github/`, `scripts/`, `Package.swift`, `macOS/project.yml`, `native/` and anything a job executes. Approve only if the change does nothing but build and test. Each new push needs approval again. Pending approvals expire after 30 days.
5. **Checks.** All five required checks must pass. Review threads must be resolved.
6. **Squash merge.** The only allowed merge method; the head branch is deleted afterwards.

Dependabot's pull requests come from branches in this repository, not forks, so they run without approval, also with a read-only token and no secrets.

## Security model

- **No secrets in pull request CI.** `ci.yml` references none. Secrets live only in the `release` and `production` environments and are read only by jobs that passed the environment's required reviewer.
- **Never `pull_request_target`.** Workflows triggered by `pull_request_target` run in the base repository's context with secrets and bypass the approval policy ([GitHub docs](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository)). No workflow here uses it, nor `workflow_run`.
- **Read-only token.** The repository default is `read` and every workflow sets `permissions: contents: read`. The release job raises it to `contents: write` to create the draft release. The offer job raises it to `contents: write`, `pull-requests: write` and `actions: write` to push `site/offer-<tag>`, open its pull request and start CI on it. Both run only after the `release` reviewer approves. Actions may not approve pull requests; offer.yml needs Actions to be allowed to open them (see Known gaps).
- **Pinned actions.** Every `uses:` is a full commit SHA with the tag in a comment, resolved from the GitHub API on 2026-10-13. The repository requires SHA pinning (`sha_pinning_required`) and allows only GitHub-owned actions plus the explicit list the workflows use. Dependabot proposes updates weekly with a 7-day cooldown. All checkouts use `persist-credentials: false`; offer.yml passes the token to its one `git push` as a header, as `actions/checkout` would.
- **Pinned deploy tooling.** `pages.yml` installs Wrangler from `.github/deploy-tools/package-lock.json` with `npm ci --ignore-scripts`, so no unpinned package runs next to the Cloudflare token. The private repository deploys with its own locked `wrangler` devDependency.
- **Environments.** `release` (tags `v*` only) and `production` (branch `main` only) require the operator's approval; self-review stays allowed because there is one maintainer. Deployment refs are custom policies naming `main` and `v*`, both protected by rulesets, rather than "protected branches only", which does not cover tags.
- **Refs.** `main` needs a pull request, the five checks and linear history; no force push or deletion. `v*` tags can be created, moved or deleted only by repository admins, so only the operator can start a release.
- **Repository security.** Secret scanning and push protection on; private vulnerability reporting on ([SECURITY.md](../SECURITY.md)).
- **Release signing.** The Developer ID identity is imported into a temporary keychain with a random password, given a partition list so `codesign` needs no prompt, and deleted at the end of the job, with the `.p12`, profiles and notary key files. The Sparkle key is written to a file only the runner user can read, in the runner's temporary directory, for `sign_update --ed-key-file`, and deleted as soon as the feed is signed.

## Continuous delivery

### Mac app release (`.github/workflows/release.yml`)

Trigger: pushing a `v*` tag, or **Run workflow** with **Use workflow from: Tags > vX.Y.Z** to rebuild an existing tag. The job waits for approval on the `release` environment. **Run workflow** is a dry run unless **publish** is ticked: everything is built, signed, notarized and stapled, and the four files become a workflow artifact (7 days) instead of touching the release. Tick **extension identity change** only to release an intended change of the file system extension's identity.

Steps on `xcode-27`: tag format check (`vMAJOR.MINOR.PATCH[-PRERELEASE]`, prerelease tags make a prerelease), configuration check (fails listing every missing secret or variable), `check-extension-identity.py` against the previous release tag, `build-juicefs.sh --test` from an empty cache, XcodeGen, temporary keychain, `build-app.sh` with the signing variables it already supports, a check that the app's `CFBundleShortVersionString` equals the tag's version, a check that the app, the extension, the `paraair` tool and `ParaAirVolumes` are universal (arm64 and x86_64, `lipo -archs`), then:

1. zip the app, `notarytool submit --wait`, print the notary log on rejection, `stapler staple`, `stapler validate`, `spctl --assess`
2. `ParaAir-<version>.zip` of the stapled app
3. `ParaAir-<version>.dmg` (app plus an Applications link, UDZO), signed with the same identity, notarized, stapled, assessed
4. `.sha256` for both, then a **draft** GitHub Release with all four files and the checksums in its notes (or, in a dry run, the workflow artifact). An existing draft gets its assets replaced; a published release is never touched.

This is the artifact layout of the hand-made `v0.1.0-alpha.1` release. Write the release notes in the draft, then publish it: that starts Offer.

Signing variables passed to `build-app.sh`: `STREAMDRIVE_SIGN_IDENTITY` (SHA-1 of the imported identity), `STREAMDRIVE_TEAM_ID`, `STREAMDRIVE_APP_PROVISIONING_PROFILE`, `STREAMDRIVE_EXTENSION_PROVISIONING_PROFILE`, `STREAMDRIVE_CLI_PROVISIONING_PROFILE` (decoded to the runner's temp directory), `STREAMDRIVE_SIGNING_MODE=interactive`, `STREAMDRIVE_CLOUDFLARE_CLIENT_ID`, and `PARAAIR_CLOUD_BASE_URL` when set. `interactive` makes the script call `/usr/bin/codesign` directly; the default `noninteractive` mode re-launches each `codesign` in a new launchd Security session in the `gui/<uid>` domain, which has only been validated on the operator's Mac. The temporary keychain's partition list already prevents any prompt.

The disk image is built by `scripts/make-dmg.sh` for both hand-made and CI releases: [dmgbuild](https://github.com/dmgbuild/dmgbuild) 1.6.7 lays out the app, an Applications link and the background from `scripts/dmg-background.swift` (a sage mid tone on which Finder's black or white icon labels both read at about 4.5:1; everything sits in the top 300 points because Finder on macOS 27 adds a toolbar band and a bottom bar).

### Offer (`.github/workflows/offer.yml`)

Puts a published release in the update feed and on the site. Trigger: publishing a GitHub Release (pre-releases too; alphas are offered), or **Run workflow** with **Use workflow from: Tags > vX.Y.Z** to offer it again. Windows-only tags (`-win-`) are skipped. The job waits for approval on the `release` environment, which holds `SPARKLE_ED_PRIVATE_KEY`.

Steps on `macos-26` (no build, so no Xcode 27), on top of `main`:

1. Checks that the release is published and has `ParaAir-<version>.zip`, `.dmg` and their `.sha256`, downloads them, checks the checksums, unzips the app and checks its signature (`codesign --verify --deep --strict`), its stapled ticket and that its team is `STREAMDRIVE_TEAM_ID`.
2. Turns the release notes into the update window's notes with `scripts/release-notes-html.py`: the list under the "**New in ...**" line, or else every paragraph before the checksums. It refuses release.yml's draft text.
3. `make-appcast.py --ed-key-file`, with the key in a temporary file deleted afterwards. Then the new entry must be first, and the zip's and the feed's EdDSA signatures must verify with `SUPublicEDKey` from the app (OpenSSL 3), the check the hand-made offers ran. A secret that is not that key's pair fails here, not on users' Macs.
4. `update-site-release.py` writes `site/downloads.json` (the release assets the site Worker's `/download/<platform>` routes redirect to; see [Site counters](#site-counters)) and updates the version, size and release-notes links in `site/index.html`, `site/pricing.html` and `site/get-started.html`, Windows too when the release has the Windows MSI and zip. Then `check-site.py`, `check-download.mjs` and `make-appcast.py --check`.
5. Commits the five files as github-actions[bot] on `site/offer-<tag>`, pushes it (force: the workflow owns these branches, so a re-run replaces the branch) and opens the pull request "Offer ParaAir <version> on the site and in the update feed" into `main`, or reuses the open one.
6. Starts `ci.yml` on that branch with `workflow_dispatch`. A pull request opened with `GITHUB_TOKEN` starts no `pull_request` workflows; the ruleset's required checks are check runs named `swift`, `native`, `app`, `contract` and `site` from GitHub Actions on the pull request's head commit, whatever event started them, so the dispatched run's checks count.

Before tagging a release, run `scripts/cloud-e2e.sh` from a tree that has the private service beside it (`cloud/`, or `PARAAIR_CLOUD_SOURCE`). CI can't: the service is a private repository, so plain `swift test` skips `ParaAirCloudE2ETests` and the billing catalog parity test (`ParaAirCloudBillingTests` with `PARAAIR_REQUIRE_CLOUD_SOURCE=1`). Both caught real drift in the 2026-12-15 audit (L9, L19).

The people in the loop, in order:

1. Approve `release` for release.yml (tag push).
2. Write the notes in the draft (a "**New in ...**" list) and publish it.
3. Approve `release` for offer.yml.
4. Read the pull request, especially the notes in `site/appcast.xml`, and merge it once the checks pass. To change the notes, edit the release and run Offer again from the tag; never edit `site/appcast.xml` by hand, which breaks the feed's signature.
5. Approve `production` for pages.yml, which deploys and checks the live feed.

By hand (the route before this workflow, still valid): from `main`, `python3 -I scripts/make-appcast.py --app <stapled app> --archive ParaAir-X.Y.Z.zip --tag vX.Y.Z --notes notes.html` (Keychain key) and `python3 scripts/update-site-release.py --tag vX.Y.Z --asset ParaAir-X.Y.Z.dmg [--windows-tag vX.Y.Z]`, then a pull request with the five files (`site/appcast.xml`, `site/downloads.json` and the three pages).

### In-app updates (Sparkle)

From v0.1.0-alpha.2 the app updates itself with [Sparkle](https://sparkle-project.org) 2.10.0. `scripts/fetch-sparkle.sh` downloads that exact release and checks its SHA-256. `build-app.sh` links it, embeds it without its XPC services (they exist for sandboxed apps; ParaAir isn't sandboxed) and signs its `Autoupdate` tool, `Updater.app` and the framework with the app's identity before the app itself. Builds without `PARAAIR_RELEASE_TAG` never start the updater.

- **Feed.** `https://paraair.parafield.ai/appcast.xml`, the file `site/appcast.xml`, deployed with the site. Builds up to alpha 6 have `https://paraair.pages.dev/appcast.xml` built in; that old Pages project (the owner's personal Cloudflare account) has to keep answering for them (see Site). Archives are the release zips on GitHub.
- **Signatures.** Every archive and the feed itself are signed with one EdDSA key (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`). The public key is `SUPublicEDKey` in `macOS/App/Info.plist`. The private key is in the release Mac's login Keychain under the Sparkle account `paraair`; its `generate_keys --account paraair -x <file>` export is the `release` environment secret `SPARKLE_ED_PRIVATE_KEY` and belongs in the password manager too (delete the file afterwards). Losing it means no installed copy can ever accept another update.
- **Publishing an update.** After the zip is notarized and stapled, run `python3 -I scripts/make-appcast.py --app <stapled app> --archive dist/ParaAir-<version>.zip --tag vX.Y.Z[-stage.N] --notes <notes.html>`. It reads the version and build from the app, signs the archive, puts the entry first, re-signs the feed and verifies it; `--check` validates a feed. `--ed-key-file <file>` signs with an exported key instead of the Keychain; Offer uses it. Publish the GitHub Release first, then deploy the site with the new feed, so the feed never points at a missing archive (Offer refuses a draft).
- **Drives during an update.** The file system extension serving every mounted drive runs from the bundle an update replaces. So ParaAir ejects all its drives before installing: when Sparkle relaunches the app, and on any quit while an update is waiting to install on quit (`applicationShouldTerminate`). A newer copy opened from the disk image ejects them too, before it replaces the installed one. A drive with open files keeps the update waiting and says so (`UpdateGate`). Files waiting to upload stay on the Mac and upload once the drive reconnects.
- **Reminders.** ParaAir is a menu bar app. When a scheduled check finds an update while ParaAir isn't in front, it shows a row in the menu bar panel and home window ("… is ready to install", **Install Update…**) instead of an alert behind other apps. This is Sparkle's gentle reminders (`SPUStandardUserDriverDelegate`). Sparkle still shows its own window when the check is user-initiated or ParaAir is in focus. Tested 2026-10-16 on build 21: a scheduled check (`SULastCheckTime` set to fall due 90 seconds after launch) found a newer test entry while ParaAir was in the background and showed the row, with no Sparkle window.
- **Development identity.** Unsigned builds use `dev.streamdrive.app.dev`, with extension `.dev.filesystem`, CLI `.dev.cli` and volume type `streamdrive-dev`. Signed builds keep the release identifiers. See `ParaAirBundle.swift`, `build-app.sh` and `prepare-signing.py configure --development`. A development copy can no longer be taken for the installed app.
- **Disk-image installs** unregister the copy they launched from (`lsregister -u`, `pluginkit -r`) right after copying into Applications, so macOS keeps no record of a copy that has gone away.
- **FSKit approval across updates (tested 2026-10-16, macOS 27.2).** On a clean Mac (restarted, one registered ParaAir copy, alpha.2 installed from the quarantined DMG) both update paths kept the file system extension enabled with no restart and no switch:
  - Install on quit, 16 to 17.
  - Install and Relaunch, 17 to 18.
  - Install on quit, 18 to 21 (the signed, notarized alpha.3 zip, from a local signed test feed).

  ParaAir never left FSKit's enabled list. A once-a-second watch saw 0 samples off. The drive was ejected before each install and remounted about 1 second after relaunch, and a 3 MB marker file kept its SHA-256. The failure seen on 2026-10-15 came from development debris: identical build copies in `.build`/`.runtime`, a mounted-then-ejected DMG, a 17-to-16 rollback and forced re-registrations. That left LaunchServices with stale data, which Apple DTS calls a LaunchServices bug that is much rarer on end-user Macs. Clearing it took a restart, because `fskitd` is protected by System Integrity Protection.
  - **Where FSKit enablement lives.** `~/Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist` (bundle IDs). On macOS 27.2 the per-app sheet in System Settings (ⓘ next to "ParaAir Extensions" → FSKit Modules) records an election but never writes this list, so its switch flips back. **General → Login Items & Extensions → By Category → File System Extensions** does write it; `FSClient.openFileSystemExtensionsSettings()` opens that view. Point users there, never at the per-app sheet. Seen again on 2026-11-24 with alpha.5: the owner used the sheet's switch and it flipped back, while `pluginkit -m` showed the extension as elected ("+") and `enabledModules.plist` still lacked it. The app's setup now puts this step first, warns about the sheet in the step itself, and explains it when someone comes back with the switch still off.
  - **Keeping the switch on across updates (2026-11-24).** macOS switched the extension off after a local install that removed `/Applications/ParaAir.app` before copying the new one, and kept it on after one that happened to be quick. Three rules make it a guarantee:
    1. CI's `contract` job runs `scripts/check-extension-identity.py`, which fails when the extension's Info.plist, entitlements or bundle identifier differ from the newest release tag. Write "[extension identity change]" in the pull request only when that is intended, and plan the release note and setup step with it.
    2. Every install path swaps atomically: Sparkle, the app's own move into Applications (`AppInstaller.install`, `renamex_np` with `RENAME_SWAP`) and `.runtime/install-swap.sh` for local test builds.
    3. If it still happens, the app knows it was on before (`extensionWasEnabled`), says "ParaAir’s switch is off again", opens its window once, and mounts by itself when the switch is back.
    - Before a release enters the update feed, install the previous release from its disk image, switch the extension on, update through Sparkle (Install and Relaunch, and on quit), and confirm `enabledModules.plist` still lists `dev.streamdrive.app.filesystem`.
  - **Keep this Mac clean.** Never leave unzipped ParaAir copies where macOS can register them (`.build` and `.runtime` carry `.metadata_never_index`), never install an older build over a newer one, and give development builds their own bundle ID.
  - **A drive lost on relaunch (seen once, 2026-10-16).** Just after `lsregister -u` removed other ParaAir copies, quitting and reopening the installed app while a drive was mounted: PlugInKit stopped the running extension, and the drive unmounted 5 seconds later. The new app had already seen the drive as mounted and didn't mount it again. A plain quit, or a relaunch with the drive mounted, kept it mounted. Follow-up: notice a drive that unmounts on its own and mount it again.
  - **Local fixture profiles** (`connect --fixture-root`) bind the folder's device number, which changes after a restart, so they refuse to attach afterwards with EXDEV. That affects tests only; make a new fixture profile.

### Site (`.github/workflows/pages.yml`)

Trigger: a push to `main` that changes `site/**`, `site.wrangler.jsonc`, `scripts/check-site.py`, `scripts/check-signup.mjs`, `.github/deploy-tools/**` or the workflow, or **Run workflow** on `main`. Runs `check-site.py`, `check-signup.mjs` and `check-site-worker.mjs`, then waits for approval on `production`, installs the pinned Wrangler, runs `wrangler deploy -c site.wrangler.jsonc` and checks that the live appcast equals `site/appcast.xml`.

- **Where it runs (since 2026-11-24).** `site/` is the static assets of the Worker `paraair-site` in Parafield's Cloudflare account, at the custom domain `https://paraair.parafield.ai`. Since 2026-12-15 the Worker script `site-worker/index.js` runs first (`run_worker_first`): a plain-HTTP request gets a 301 to HTTPS, and every asset response gets the security headers. Cloudflare does not apply `site/_headers` to responses from Worker code, so the Worker sets the same headers itself; `scripts/check-site-worker.mjs` (in the required `site` check and in pages.yml) fails when the two differ. Every request now runs the Worker and counts against the Cloudflare account's Workers request allowance (100,000 a day on the Free plan, including each installed app's daily appcast check); if traffic nears that, move the account to Workers Paid or switch to the zone's Always Use HTTPS setting and drop the script. Wrangler 4.135 no longer creates Pages projects, so a static-assets Worker replaces the old Pages project `paraair` (`paraair.pages.dev`, the owner's personal account).
- **By hand.** From public `main`, with the same pinned Wrangler the workflow uses and a wrangler login of Parafield's account: `npm ci --prefix .github/deploy-tools --ignore-scripts --no-audit --no-fund`, then `.github/deploy-tools/node_modules/.bin/wrangler deploy -c site.wrangler.jsonc`. Then check the live pages with curl, and the appcast byte for byte (`curl -fsS -o /tmp/appcast.xml https://paraair.parafield.ai/appcast.xml && cmp /tmp/appcast.xml site/appcast.xml`).
- **Legal pages.** `/terms`, `/cloud-terms`, `/subscription-policy`, `/privacy`, `/acceptable-use`, `/copyright`, `/law-enforcement`, `/legal` and `404.html` are generated from the markdown in the private repository's `docs/legal/`: `python3 -I scripts/build-legal-pages.py --source <paraair-cloud>/docs/legal --effective "<Month D, YYYY>"`. Change the markdown there, then regenerate. Exception: the Windows wording added in #113 and the 2026-12-15 privacy changes (Windows Credential Manager, "your computer", the `/signup/status` paragraph, and the aggregate counters of [Site counters](#site-counters)) were made in the HTML and are not in the private markdown yet; a patch for `docs/legal/privacy.md` is kept outside this repository. Bring the markdown up to date before regenerating, or those changes are lost. `site/code-signing.html` is written by hand; the generator only lists it in `/legal` and the footer. Unknown paths get `404.html` with status 404 (`not_found_handling` in `site.wrangler.jsonc`).
- **Links, previews and crawler files.** Pages link each other extensionless and root-relative (`/pricing`, `/terms#5`): the Worker answers `/pricing.html` with a 307 to `/pricing`. Every indexed page has a canonical link to its extensionless address, Open Graph and X card tags, and a line in `sitemap.xml` (named in `robots.txt`; Cloudflare may put its managed content signals above that file). `og-card.png` (1200x630, the shared link preview) and `favicon.ico` come from `scripts/build-site-images.sh`, the card from `scripts/og-card.html`. `.well-known/security.txt` publishes `SECURITY.md`'s private-reporting form; its `Expires` must be renewed before it passes, less than a year ahead. `check-site.py` fails on a `.html` page link, a missing canonical or preview tag, a sitemap that differs from the indexed pages, or an expired `security.txt`.
- **Sign-up switch.** `signup.js` asks `https://cloud.parafield.ai/signup/status` whether ParaAir Cloud's `SELF_SIGNUP` is on (the only `connect-src` beyond the site in `_headers`) and, if it is, swaps every `data-signup="invite"` element for its `data-signup="open"` twin: "Get started" and the free trial instead of "Ask for an invite". Without an answer the pages stay invite-only as written. `/get-started` is the path itself: download, turn on the drive, make the account, start the plan, sign in.
- **Old address.** alpha 3 to alpha 6 check `https://paraair.pages.dev/appcast.xml`. The old project must keep answering: with a `_redirects` of `/appcast.xml https://paraair.parafield.ai/appcast.xml 301` and `/* https://paraair.parafield.ai/:splat 301` if Sparkle follows a cross-host redirect for the feed, otherwise with a full copy of `site/`. Only the owner's personal Cloudflare login can deploy there.

#### Site counters

Since 2026-12-15 the site Worker counts three kinds of events, in aggregate, in the Workers Analytics Engine dataset `paraair_site` (binding `EVENTS` in `site.wrangler.jsonc`). No cookies, no tracking script in the pages, no third party: the Worker writes each event with `writeDataPoint`, which returns at once, inside `try`/`catch`, so a failed write never changes a response. `scripts/check-site-worker.mjs` tests all of it with a stub `EVENTS`.

| Event (`blob1`, also `index1`) | When | `blob2` | `blob3` | `blob4` | `blob5` | `blob6` |
|---|---|---|---|---|---|---|
| `pageview` | a `GET` answered 200 with `text/html` | the page, extensionless, without query (`/pricing`, `/`) | country (`request.cf.country`) | the referring site's host, only for another http(s) site, else empty | `human` or `bot` | empty |
| `download` | a `GET` of `/download/mac`, `/download/mac-zip`, `/download/windows` (MSI) or `/download/windows-zip` | the platform | country | the release version (`0.1.0-alpha.23`) | `human` or `bot` | empty |
| `update_check` | a `GET` of `/appcast.xml` whose user agent is Sparkle's, `ParaAir/<CFBundleShortVersionString> Sparkle/<version>` | the app version | country | the Sparkle version | `app` | the build, from a digits-only `?build=` parameter, else empty |

- **Not counted or stored:** IP addresses, user agent strings, full referrers (path or query), cookies, city or network, or any per-visitor or per-install identifier. The bot flag is a user-agent check (bot, crawl, spider, link-preview fetchers, headless browsers, command-line clients, and no user agent at all); only the flag is kept. Assets (CSS, images, the feed itself for non-Sparkle clients), errors, redirects and `HEAD` requests write nothing. A page served from the browser's cache never reaches the Worker and is not counted.
- **Downloads.** The pages link `/download/mac` (each button's `href`, so it works without JavaScript), `/download/windows` (`data-win-download`, which `download.js` swaps in on Windows) and `/download/windows-zip`. The Worker answers each with a 302 (`Cache-Control: no-store`) to the matching entry of `site/downloads.json`, which `scripts/update-site-release.py` writes, and follows only `https://github.com/parafieldai/ParaAir/releases/download/...` URLs; anything else, or a missing file, sends the visitor to the releases page and counts nothing. `check-site.py` and `check-download.mjs` fail when `downloads.json` does not name each platform's asset for a release tag, or when a page links a release asset directly.
- **Update checks** are a proxy for daily active installs: each running Mac app with automatic checks on fetches the feed about once a day (`SUScheduledCheckInterval` 86400), plus manual "Check for Updates". Sparkle sends `CFBundleShortVersionString`, which is `0.1.0` for every alpha so far, not the build. From alpha 26 the app adds its build as `?build=<CFBundleVersion>` (Sparkle's `feedParameters(for:sendingSystemProfile:)` delegate in `macOS/App/AppUpdater.swift`; nothing else is added and Sparkle's system profile stays off), and the Worker stores that digits-only build in `blob6`, so `site-metrics.mjs` can count checks per build. Older builds report an empty build.
- **Retention and cost.** Analytics Engine keeps data for three months. Each event is one data point; Workers Paid includes 10 million a month and 1 million SQL queries.
- **Reading the numbers.** `node scripts/site-metrics.mjs [days]` (default 7) uses Wrangler's sign-in (`wrangler auth token`; `wrangler login` as an account that can see Parafield's), whose OAuth scopes can read Analytics Engine. For an unattended job, set `CF_ANALYTICS_TOKEN` to an API token with **Account > Account Analytics > Read** on Parafield's account instead. It prints daily page views, the top pages, downloads by platform and version, and update checks by version per day; with neither it says what to do and exits 1. It reads the account from `CLOUDFLARE_ACCOUNT_ID`, else `site.wrangler.jsonc`. The same queries by hand, always weighting by `_sample_interval` in case Analytics Engine samples:

```bash
curl -fsS "https://api.cloudflare.com/client/v4/accounts/<account_id>/analytics_engine/sql" \
  --header "Authorization: Bearer $CF_ANALYTICS_TOKEN" --data "<query>"
```

```sql
-- Page views per day, people and bots
SELECT formatDateTime(timestamp, '%Y-%m-%d') AS day, blob5 AS visitor, SUM(_sample_interval) AS views
FROM paraair_site WHERE blob1 = 'pageview' AND timestamp > NOW() - INTERVAL '30' DAY
GROUP BY day, visitor ORDER BY day, visitor

-- Downloads by platform and version
SELECT blob2 AS platform, blob4 AS version, blob5 AS visitor, SUM(_sample_interval) AS downloads
FROM paraair_site WHERE blob1 = 'download' AND timestamp > NOW() - INTERVAL '30' DAY
GROUP BY platform, version, visitor ORDER BY platform, version, visitor

-- Update checks per day by app version and build
SELECT formatDateTime(timestamp, '%Y-%m-%d') AS day, blob2 AS version, blob6 AS build, SUM(_sample_interval) AS checks
FROM paraair_site WHERE blob1 = 'update_check' AND timestamp > NOW() - INTERVAL '30' DAY
GROUP BY day, version, build ORDER BY day, version, build

-- Page views by country, or by referring site (blob4), people only
SELECT blob3 AS country, SUM(_sample_interval) AS views
FROM paraair_site WHERE blob1 = 'pageview' AND blob5 = 'human' AND timestamp > NOW() - INTERVAL '30' DAY
GROUP BY country ORDER BY views DESC LIMIT 20
```

The dataset is created by the first write after the deploy; until then the SQL API reports an unknown table. `privacy.html` (sections 2, 4.1, 5.5, 5.11, 6, 12 and 16.3), the pricing FAQ and `README.md` describe this counting; change them with it.

### Secrets and variables

Set secrets with `gh`, reading from a file or pipe so values never appear in shell history, for example `base64 -i DeveloperID.p12 | gh secret set DEVELOPER_ID_P12_BASE64 --env release -R parafieldai/ParaAir`. Never commit any of them; `.gitignore` already excludes `*.p12` and provisioning profiles.

**parafieldai/ParaAir, environment `release`** (secrets)

| Name | Source |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | Developer ID Application certificate and private key exported as `.p12` from Keychain Access, base64 |
| `DEVELOPER_ID_P12_PASSWORD` | the export password chosen for that `.p12` |
| `APP_PROVISIONING_PROFILE_BASE64` | Developer ID provisioning profile for `dev.streamdrive.app` (FSKit Mounter, shared Keychain group), base64 |
| `EXTENSION_PROVISIONING_PROFILE_BASE64` | Developer ID profile for `dev.streamdrive.app.filesystem` (FSKit Module), base64 |
| `CLI_PROVISIONING_PROFILE_BASE64` | Developer ID profile for `dev.streamdrive.app.cli`, base64 |
| `NOTARY_API_KEY_P8_BASE64` | App Store Connect > Users and Access > Integrations > Team Keys: a key with Developer access, the `.p8` (downloadable once), base64 |
| `NOTARY_API_KEY_ID` | that key's Key ID |
| `NOTARY_API_ISSUER_ID` | the Issuer ID shown on the same page |
| `SPARKLE_ED_PRIVATE_KEY` | on the release Mac, `generate_keys --account paraair -x <file>` (Sparkle 2.10.0, `.build/sparkle/2.10.0/bin`): the base64 EdDSA key whose public half is `SUPublicEDKey`. `gh secret set SPARKLE_ED_PRIVATE_KEY --env release -R parafieldai/ParaAir < <file>`, then delete the file. Read only by offer.yml |

The three profiles are the ones `scripts/prepare-signing.py validate` already accepts locally: macOS, ProvisionsAllDevices, the signing certificate included, the `<team>.dev.streamdrive.credentials` Keychain group.

**parafieldai/ParaAir, repository variables**

| Name | Value |
|---|---|
| `STREAMDRIVE_TEAM_ID` | Apple team ID; the published v0.1.0-alpha.1 is signed by team `3LHSL95J9H` |
| `STREAMDRIVE_CLOUDFLARE_CLIENT_ID` | the public Cloudflare OAuth client ID (from `cloudflare-oauth-client.json`); required for signed builds so R2 sign-in can renew |
| `PARAAIR_CLOUD_BASE_URL` | `https://cloud.parafield.ai`, the ParaAir Cloud origin bundled into the app. Keep it set: the hand-built releases ship it |

**parafieldai/ParaAir, environment `production`** (secrets)

| Name | Source |
|---|---|
| `CLOUDFLARE_API_TOKEN` | Cloudflare > My Profile > API Tokens > custom token for Parafield's account only: Account > Workers Scripts > Edit, and Zone `parafield.ai` > Workers Routes > Edit. The account ID is in `site.wrangler.jsonc`. |

## Repository settings

`scripts/github-settings.sh` applies the settings as code. Without arguments it is a dry run: read-only GET requests, then every write it would make with its JSON body. `--apply` performs them. It is idempotent: rulesets are updated in place by name, deployment policies are added only when missing.

Public repository:

| Setting | Value |
|---|---|
| Issues, pull requests | on; anyone may open pull requests; discussions untouched |
| Merging | squash only, title from the PR title, body from the PR body; auto-merge off; head branches deleted on merge; "Update branch" offered |
| Actions | enabled; selected actions only: GitHub-owned plus `actions/cache`, `actions/checkout`, `actions/setup-go`, `actions/setup-node`, `actions/upload-artifact`; full-SHA pinning required |
| Workflow token | read-only by default; Actions cannot approve pull requests (nor open them, which offer.yml needs; see Known gaps) |
| Fork PR approval | `PUT /repos/{owner}/{repo}/actions/permissions/fork-pr-contributor-approval` with `approval_policy: all_external_contributors` (enum verified against GitHub's REST OpenAPI description on 2026-10-13: `first_time_contributors_new_to_github`, `first_time_contributors`, `all_external_contributors`) |
| Security | private vulnerability reporting, secret scanning, push protection |
| Ruleset `main` | default branch; pull request required (0 approvals, threads resolved, squash only); required checks `swift`, `native`, `app`, `contract`, `site` from the GitHub Actions app (id 15368); linear history; no force push or deletion; repository admin bypass |
| Ruleset `release tags` | `refs/tags/v*`: creation, update and deletion restricted; repository admin bypass |
| Environment `release` | required reviewer parafieldai; deployments from tags `v*` |
| Environment `production` | required reviewer parafieldai; deployments from branch `main` |

Why squash only: an outside contributor's branch history (fixups, merges from `main`) never lands on `main`; every change is one reviewed commit that `git revert` undoes; it satisfies the linear-history rule without asking contributors to rebase. Why zero required approvals: the only maintainer cannot approve their own pull requests, and merging an outside pull request is the review. Why admin bypass: a solo maintainer must not be locked out when, for example, the preview runner image is unavailable; GitHub records each bypass. `strict` up-to-date checks are off to avoid an extra approval round for every outside pull request when `main` moves; `main` is re-tested on every push.

## Runner cost

- Public repository: standard GitHub-hosted runners, macOS included, are free and unlimited ([billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions)). Estimated wall time per pull request: `swift` 10 to 15 minutes, `native` 20 to 30 cold or 10 to 15 with a warm cache, `app` 15 to 25, `contract` and `site` under a minute. A free account runs up to 5 macOS jobs at once. Release runs take 30 to 60 minutes, mostly notarization. All estimates until the first runs are measured.
## Known gaps

- **First runs.** The first pull request will show runner-specific problems: tests that touch the login Keychain, offscreen AppKit rendering and the FSKit harnesses on a hosted VM, real wall times, and whether `PARAAIR_CI_MIN_FREE_GIB=8` leaves enough room.
- **Preview image.** `xcode-27` is a public preview and may queue or change. The `app` check is required; the admin bypass is the escape hatch.
- **Release signing in CI.** The temporary-keychain route, notarization, DMG and stapling first ran on a hosted runner for v0.1.0-alpha.21. Every release up to alpha 20 was produced by hand on the operator's Mac (`.runtime/release-by-hand.sh`, not in git). `dmgbuild` is installed from the hash-locked `scripts/requirements-dmgbuild.txt` before the signing identity is imported.
- **Windows is unsigned.** SignPath Foundation declined ParaAir's application on 2026-12-02 and there is no other signing arrangement; `/code-signing` states the policy and `docs/windows-code-signing.md` keeps the restore steps. `windows-release.yml` builds with read-only permissions, checks the SHA-256 of the WinFsp and Swift installers it downloads, and publishes from a separate job behind the `release` environment that only creates drafts and never replaces files on a published release.
- **Offer.** It first ran for v0.1.0-alpha.21 and opened the feed and site pull request (#127). GitHub takes the workflow file from the tagged commit; releases before alpha 21 were offered by hand.
- **Opening the offer pull request needs a setting.** GitHub lets `GITHUB_TOKEN` open pull requests only with "Allow GitHub Actions to create and approve pull requests" on (Settings > Actions > General; `can_approve_pull_request_reviews` in the API, one switch for both). `scripts/github-settings.sh` sets it off. Until the owner turns it on there and applies it, Offer pushes `site/offer-<tag>`, starts CI on it, and puts the link that opens the pull request in one click in the run's summary (the run still succeeds); a pull request a person opens runs CI as usual too. With zero required approvals, turning it on lets Actions open pull requests but gives no way around the required checks.
- **Required checks from a dispatched run.** Matching by check name on the head commit is how GitHub evaluates required checks, but it has not been seen on a real offer pull request yet. If the checks do not show, close and reopen the pull request: that starts CI as a `pull_request` run.
- **Versioning.** Tags drive the version: `release.yml` passes `PARAAIR_VERSION` (the tag's numbers), `PARAAIR_RELEASE_TAG` and `PARAAIR_BUILD` (the commit count, so it only increases) to `build-app.sh`, which defaults to 0.1.0 (1) for local builds.
- **Architecture.** From alpha 20 builds are universal (arm64 and x86_64). `build-juicefs.sh` builds the Go library for both GOARCHes, with `MACOSX_DEPLOYMENT_TARGET=15.6`, and lipos them; `build-app.sh` builds the app, extension, CLI and helpers for exactly the slices the library carries. With `--test`, the x86_64 slice's Go tests run under Rosetta. Intel Macs had not been tested on real hardware when this shipped.
- **`swift build --build-system native`** prints a deprecation warning on Swift 6.4. CI uses it because the project's tests and notes do.
- **Snapshots are not compared.** The `ui-snapshots` artifact is for human review; there is no golden-image diff.
- **Static analysis of workflows** is actionlint (with shellcheck) only; zizmor was not run.

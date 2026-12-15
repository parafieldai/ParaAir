# Windows code signing (SignPath Foundation)

Last updated: 2026-12-15

> **Status (2026-12-15): not in use. Windows releases publish unsigned.** SignPath Foundation declined the application on 2026-12-02 (not enough stars or traction yet). There is no current signing arrangement for Windows. The signing steps were taken out of `.github/workflows/windows-release.yml`: the repository allows only GitHub's own actions plus a short list, and a workflow that names a disallowed action fails before any job starts, even when the step is skipped. That blocked the alpha 19 Windows release. `.signpath/artifact-configuration.xml` and the VERSIONINFO in `scripts/windows/build.ps1` stay, so signing can come back without rebuilding that groundwork.
>
> The rest of this page is the setup guide written for SignPath in #120 (commit `829bacb`), kept as the record of how to restore it if ParaAir applies again or moves to another free program. A paid certificate service would need its own workflow steps; the VERSIONINFO and the list of files to sign below still apply.

What users see today is on [site/code-signing.html](../site/code-signing.html) (`/code-signing`): Mac downloads are Developer ID signed and notarized, Windows downloads are unsigned, SmartScreen may warn ("More info", then "Run anyway"), and each release's `.sha256` files are how to check a download.

## How SignPath signing worked

[SignPath Foundation](https://signpath.org) signs open source projects for free with a certificate issued to the foundation, so Windows shows **SignPath Foundation** as the publisher. In #120 the workflow's signing steps ran only when the `SIGNPATH_ORGANIZATION_ID` variable was set; without it, releases built and published unsigned.

SignPath's conditions: <https://signpath.org/terms.html>. Its GitHub integration: <https://docs.signpath.io/trusted-build-systems/github>.

## Files involved

| File | Role | Today |
|---|---|---|
| `site/code-signing.html` | The **Code signing policy** page SignPath requires, linked from every legal page's footer and from `/legal`. While signing was planned it carried the credit line "Free code signing provided by SignPath.io, certificate by SignPath Foundation" and SignPath team roles. | Describes the current state: Mac signed and notarized, Windows unsigned, how to check a download, who builds and approves releases. Restoring SignPath means adding the credit line, the publisher and the SignPath roles and MFA back. |
| `.github/workflows/windows-release.yml` | In #120: after packaging, uploaded the unsigned ZIP and MSI as a GitHub artifact, submitted a signing request with `signpath/github-action-submit-signing-request` (v3.2, pinned), waited up to an hour for approval, replaced the files with the signed ones, checked every signature with `Get-AuthenticodeSignature`, and rewrote the `.sha256` files. | Signing steps removed; builds and publishes unsigned. |
| `.signpath/artifact-configuration.xml` | What SignPath signs: `ParaAir.exe`, `paraair-cli.exe` and `paraair-winfsp.exe` inside the ZIP and the MSI, then the MSI. Upstream DLLs (the Swift runtime) stay as published. Each program must have ProductName `ParaAir` and the release version. | Kept, unused. |
| `scripts/windows/build.ps1` | Embeds VERSIONINFO (ProductName `ParaAir`, ProductVersion = release version, a file description per program) in all three programs. SignPath Foundation requires this metadata on every file it signs. | Kept; still embedded in every build. |
| `scripts/windows/package.ps1` | `README-WINDOWS.txt`, installed with the app, links the policy page and states what ParaAir sends where. | Kept. |

## Why there was no privacy screen in the installer

SignPath Foundation requires a privacy policy shown during installation, plus an option to turn data transfer off, only for software that sends data to systems the user didn't choose. ParaAir sends files, names and sign-in only to the storage the user signs in to or connects, and has no telemetry or crash reporting (the Windows sources contain none). The policy page states this. If a future review asks for an installer screen anyway, add a WiX UI dialog that shows the privacy policy (WixToolset.UI.wixext).

## Restoring SignPath signing (owner steps)

These are the steps from #120. The application in step 1 ended in the 2026-12-02 rejection; a new application starts again at step 1.

1. **Apply.** Fill in the application at <https://signpath.org> (the "Apply" link on the home page) for `parafieldai/ParaAir`: open source under Apache-2.0, releases built on GitHub-hosted runners, download page <https://paraair.parafield.ai/get-started>, policy <https://paraair.parafield.ai/code-signing>. Put the SignPath credit line and roles back on the policy page first, so it is live when they review.
2. **Accept SignPath's terms** and turn on multi-factor authentication for every SignPath and GitHub account in the team roles.
3. **In SignPath**, once approved:
   - add the predefined trusted build system **GitHub.com** and link it to the ParaAir project;
   - install the SignPath GitHub App on the repository if asked (needed for audit log evaluation);
   - create the artifact configuration from `.signpath/artifact-configuration.xml`;
   - note the organization ID, project slug, signing policy slug (start with the test-signing policy, then the release one) and artifact configuration slug;
   - create an API token for a user with submitter permission on that signing policy.
4. **In GitHub** (`parafieldai/ParaAir` → Settings):
   - **Actions → General → Actions permissions:** add `signpath/github-action-submit-signing-request@*` to the allowed actions (the repository allows GitHub-owned actions plus a short list). Do this before restoring the workflow steps, or every Windows release run fails at startup;
   - **Secrets and variables → Actions → Secrets:** `SIGNPATH_API_TOKEN`;
   - **Variables:** `SIGNPATH_ORGANIZATION_ID`, `SIGNPATH_PROJECT_SLUG`, `SIGNPATH_SIGNING_POLICY_SLUG`, `SIGNPATH_ARTIFACT_CONFIGURATION_SLUG`.
5. **Restore the workflow steps** from #120 (commit `829bacb`) in `.github/workflows/windows-release.yml`.
6. **Test.** Put the signing steps from `829bacb` back in the `build` job of `windows-release.yml`, before "Upload release artifacts", so the signed files are what the publish job receives. Then run *Windows Release* from a branch with any version: a branch run is a dry run that touches no release. Use the test-signing policy, approve the request in SignPath, check that the "check their signatures" step passes, and inspect the signed MSI and ZIP in the run's workflow artifact. If SignPath reports that a path in the MSI matched nothing, adjust the `msi-file` paths in the artifact configuration.
7. **Switch to release signing.** Set `SIGNPATH_SIGNING_POLICY_SLUG` to the release-signing policy, and update section 1 of `site/code-signing.html` to say from which release Windows downloads are signed. Update `docs/windows-support.md`, `site/get-started.html` and the SmartScreen line in the release notes too.

With signing restored, each release needs one approval in SignPath while the *Windows Release* job waits (up to 60 minutes; raise the `build` job's `timeout-minutes`, now 90, to leave room for that wait).

## What signing does and doesn't change

A valid signature replaces "Unknown publisher" with the certificate's owner (SignPath Foundation, under this route), and the files can't be altered without breaking the signature. SmartScreen can still warn on a new release until it has built up a download history.

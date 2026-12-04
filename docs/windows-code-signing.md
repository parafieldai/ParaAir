# Windows code signing (SignPath Foundation)

Last updated: 2026-12-04

> **Status (2026-12-04): not in use.** SignPath Foundation declined the application on 2026-12-02 (not enough stars or traction yet). The signing steps were taken out of `.github/workflows/windows-release.yml`: the repository allows only GitHub's own actions plus a short list, and a workflow that names a disallowed action fails before any job starts, even when the step is skipped. That blocked the alpha 19 Windows release. To sign through SignPath later, restore the steps from #120 (commit `829bacb`) and add the action to the allowed list first. `.signpath/artifact-configuration.xml` and the VERSIONINFO in `scripts/windows/build.ps1` stay.

ParaAir for Windows can be signed for free through [SignPath Foundation](https://signpath.org), which signs open source projects with a certificate issued to the foundation. Windows then shows **SignPath Foundation** as the publisher. Until the application is approved, releases build and publish unsigned exactly as before. The workflow's signing steps run only when the `SIGNPATH_ORGANIZATION_ID` variable is set.

SignPath's conditions: <https://signpath.org/terms.html>. Its GitHub integration: <https://docs.signpath.io/trusted-build-systems/github>.

## What is in the repository

| File | Role |
|---|---|
| `site/code-signing.html` | The required **Code signing policy** page: the credit line "Free code signing provided by SignPath.io, certificate by SignPath Foundation", team roles, privacy. Linked from every page's footer and from `/legal`. Section 1 says the application is pending; update it when signed releases start. |
| `.github/workflows/windows-release.yml` | After packaging, uploads the unsigned ZIP and MSI as a GitHub artifact, submits a signing request with `signpath/github-action-submit-signing-request` (v3.2, pinned), waits up to an hour for approval, replaces the files with the signed ones, checks every signature with `Get-AuthenticodeSignature`, and rewrites the `.sha256` files. |
| `.signpath/artifact-configuration.xml` | What SignPath signs: `ParaAir.exe`, `paraair-cli.exe` and `paraair-winfsp.exe` inside the ZIP and the MSI, then the MSI. Upstream DLLs (the Swift runtime) stay as published. Each program must have ProductName `ParaAir` and the release version. |
| `scripts/windows/build.ps1` | Embeds VERSIONINFO (ProductName `ParaAir`, ProductVersion = release version, a file description per program) in all three programs. SignPath Foundation requires this metadata on every file it signs. |
| `scripts/windows/package.ps1` | `README-WINDOWS.txt`, installed with the app, links the policy and states what ParaAir sends where. |

## Why there is no privacy screen in the installer

SignPath Foundation requires a privacy policy shown during installation, plus an option to turn data transfer off, only for software that sends data to systems the user didn't choose. ParaAir sends files, names and sign-in only to the storage the user signs in to or connects, and has no telemetry or crash reporting (the Windows sources contain none). The policy page states this. If SignPath's review asks for an installer screen anyway, add a WiX UI dialog that shows the privacy policy (WixToolset.UI.wixext).

## Steps only the owner can do

1. **Apply.** Fill in the application at <https://signpath.org> (the "Apply" link on the home page) for `parafieldai/ParaAir`: open source under Apache-2.0, releases built on GitHub-hosted runners, download page <https://paraair.parafield.ai/get-started>, policy <https://paraair.parafield.ai/code-signing>. Merge the policy page first, so it is live when they review.
2. **Accept SignPath's terms** and turn on multi-factor authentication for every SignPath and GitHub account in the team roles.
3. **In SignPath**, once approved:
   - add the predefined trusted build system **GitHub.com** and link it to the ParaAir project;
   - install the SignPath GitHub App on the repository if asked (needed for audit log evaluation);
   - create the artifact configuration from `.signpath/artifact-configuration.xml`;
   - note the organization ID, project slug, signing policy slug (start with the test-signing policy, then the release one) and artifact configuration slug;
   - create an API token for a user with submitter permission on that signing policy.
4. **In GitHub** (`parafieldai/ParaAir` → Settings):
   - **Actions → General → Actions permissions:** add `signpath/github-action-submit-signing-request@*` to the allowed actions (the repository allows GitHub-owned actions plus a short list);
   - **Secrets and variables → Actions → Secrets:** `SIGNPATH_API_TOKEN`;
   - **Variables:** `SIGNPATH_ORGANIZATION_ID`, `SIGNPATH_PROJECT_SLUG`, `SIGNPATH_SIGNING_POLICY_SLUG`, `SIGNPATH_ARTIFACT_CONFIGURATION_SLUG`.
5. **Test.** Run *Windows Release* manually with a throwaway version and `draft` checked, against the test-signing policy. Approve the request in SignPath, check that the job's "check their signatures" step passes, and delete the draft release. If SignPath reports that a path in the MSI matched nothing, adjust the `msi-file` paths in the artifact configuration.
6. **Switch to release signing.** Set `SIGNPATH_SIGNING_POLICY_SLUG` to the release-signing policy, and update section 1 of `site/code-signing.html` to say from which release Windows downloads are signed.

Each release then needs one approval in SignPath while the *Windows Release* job waits (up to 60 minutes; the job times out after 180).

## What signing does and doesn't change

A valid signature replaces "Unknown publisher" with SignPath Foundation, and the files can't be altered without breaking the signature. SmartScreen can still warn on a new release until it has built up a download history.

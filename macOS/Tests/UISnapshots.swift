import SwiftUI
import AppKit
import StreamDriveCore

/// Offscreen checks for the app's presentation layer. Renders the home window, menu bar
/// panel and Storage Settings for fixed states into PNGs, and checks the state logic.
/// It never launches ParaAir, mounts, reads Keychain or writes the app's preferences.
@main
struct UISnapshots {
    @MainActor
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "ui-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // What an assistive app sets on a process (this one only): SwiftUI then builds its accessibility elements, which
        // checkViews reads.
        app.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        HomeImages.extensionSwitch = HomeImages.load(URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/ExtensionSwitch.png"))

        var failures = checkPresentation()
        failures += checkCloudPresentation()
        failures += checkBilling()
        failures += checkNaming()
        failures += checkLoginItem()
        failures += checkVersionText()
        failures += checkUpdateGate()
        failures += checkUpdateRequired()
        failures += checkButtonHeights()
        failures += checkGlance()
        failures += checkViews()
        failures += checkStorageForm()
        failures += checkReconnect()
        failures += checkLegalLinks()
        failures += checkLaunchGaps()
        failures += checkAppearanceSetting()
        failures += try checkDiagnosticsHelper()
        failures += try checkSignOutDrives()

        for (name, input) in homeScenarios {
            for appearance in [NSAppearance.Name.aqua, .darkAqua]
            where appearance == .aqua || name.hasPrefix("1-") || name.hasPrefix("5-") || name.hasPrefix("9-") || name.hasPrefix("26-")
                || name.hasPrefix("46-") {
                let view = DriveHomeContent(input: input, details: details(for: input), actions: HomeActions(), skipsWelcome: true)
                try render(view, size: CGSize(width: 440, height: 580), appearance: appearance,
                           to: output.appendingPathComponent("home-\(name)-\(suffix(appearance)).png"))
            }
        }
        // Setup's first screen, before its first question.
        let firstRun = Dictionary(uniqueKeysWithValues: homeScenarios)["24-turn-on-first"]!
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain([SetupView.welcomedKey: false], forName: UserDefaults.argumentDomain)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(DriveHomeContent(input: firstRun, details: details(for: firstRun), actions: HomeActions()),
                       size: CGSize(width: 440, height: 580), appearance: appearance,
                       to: output.appendingPathComponent("home-0-welcome-\(suffix(appearance)).png"))
        }
        for (name, input) in homeScenarios
        where ["1-first-run", "3-turn-on", "5-connected", "6-connected-sign-in", "10-cloud-quota-blocked", "11-cloud-signed-out",
               "14-cloud-past-due", "15-cloud-read-only", "16-cloud-pending-deletion", "17-owned-elsewhere",
               "19-uploads-failing", "20-conflicts", "22-cloud-no-storage", "26-drives-one-needs-sign-in", "28-drives-all-blocked",
               "29-drives-connecting", "31-drives-switch-off", "38-cloud-update-required", "39-drives-update-required", "41-cloud-start-trial",
               "8-connecting", "12-other-folder", "25-still-off", "36-couldnt-connect", "37-allow-login-items", "44-off-after-update",
               "46-off-after-update-mounted", "47-drives-off-after-update-mounted", "48-cloud-payment-pending"].contains(name) {
            let view = MenuBarPanel(input: input, details: details(for: input), actions: HomeActions())
            // Dark too for the states people see most: the menu bar panel follows the system appearance.
            for appearance in [NSAppearance.Name.aqua, .darkAqua]
            where appearance == .aqua || ["1-first-run", "5-connected", "6-connected-sign-in", "11-cloud-signed-out", "19-uploads-failing",
                                          "26-drives-one-needs-sign-in", "46-off-after-update-mounted"].contains(name) {
                try render(view, size: nil, appearance: appearance, to: output.appendingPathComponent("menu-\(name)-\(suffix(appearance)).png"))
            }
        }
        try renderLoginItem(output: output)
        try renderReview(output: output)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(AboutView(version: AppVersionText(title: "0.1.0 alpha 10", build: "59")), size: nil, appearance: appearance,
                       to: output.appendingPathComponent("about-\(suffix(appearance)).png"))
        }
        let appearanceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-appearance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appearanceRoot) }
        let footage = DriveProfile(name: "Client-Footage", backend: .paraairCloud, blockSize: 4_194_304, displayName: "Client Footage")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(DriveAppearanceView(profile: footage, stateRoot: appearanceRoot) { _ in }, size: nil, appearance: appearance,
                       to: output.appendingPathComponent("appearance-\(suffix(appearance)).png"))
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MemoryVault()
        try render(SettingsView(stateRoot: root, pageRequest: .constant(.storage), vault: vault), size: CGSize(width: 760, height: 560), appearance: .aqua,
                   to: output.appendingPathComponent("storage-empty-light.png"))
        try seedConnections(root: root, vault: vault)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(SettingsView(stateRoot: root, pageRequest: .constant(.storage), vault: vault), size: CGSize(width: 760, height: 560), appearance: appearance,
                       to: output.appendingPathComponent("storage-saved-\(suffix(appearance)).png"))
        }
        failures += try renderCloudStorage(output: output)
        failures += try renderBilling(output: output)
        failures += try renderMembers(output: output)
        failures += try renderAgentLogins(output: output)
        failures += try renderAccountDeletion(output: output)

        if failures.isEmpty {
            print("PASS: presentation logic and naming checks; snapshots in \(output.path)")
        } else {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
    }

    /// The legal pages the app links, on the site that publishes them (site/*.html), and the About panel's links.
    static func checkLegalLinks() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("legal links: " + message) } }
        let site = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("site", isDirectory: true)
        let pages = LegalLinks.signIn + LegalLinks.plans + LegalLinks.about
        for page in pages {
            expect(page.url.absoluteString == "https://paraair.parafield.ai/" + page.id, "\(page.id) is on paraair.parafield.ai")
            // The site serves /terms from site/terms.html. Skipped until the site has legal pages (they ship with it).
            if FileManager.default.fileExists(atPath: site.appendingPathComponent("legal.html").path) {
                expect(FileManager.default.fileExists(atPath: site.appendingPathComponent(page.id + ".html").path), "site has \(page.id).html")
            }
        }
        expect(AboutView.pages == LegalLinks.about, "the About window links every About page")
        return failures
    }

    /// Settings > General > Look: Match System by default, Light and Dark force the app's appearance, and an unknown stored value
    /// falls back to Match System.
    static func checkAppearanceSetting() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("appearance: " + message) } }
        let defaults = UserDefaults(suiteName: "paraair-appearance-check")!
        defaults.removePersistentDomain(forName: "paraair-appearance-check")
        expect(AppAppearance.stored(defaults) == .system, "nothing stored is Match System")
        defaults.set("dark", forKey: AppAppearance.defaultsKey)
        expect(AppAppearance.stored(defaults) == .dark, "a stored Dark is read back")
        defaults.set("sepia", forKey: AppAppearance.defaultsKey)
        expect(AppAppearance.stored(defaults) == .system, "an unknown value is Match System")
        defaults.removePersistentDomain(forName: "paraair-appearance-check")
        expect(AppAppearance.allCases.map(\.title) == ["Match System", "Light", "Dark"], "the menu's choices, in order")
        expect(AppAppearance.system.appearanceName == nil && AppAppearance.light.appearanceName == .aqua
               && AppAppearance.dark.appearanceName == .darkAqua, "each choice applies the right appearance")
        return failures
    }

    /// The release review of 2026-11-26: Team where the service doesn't sell it, Get Help… and Copy Diagnostics, the
    /// sign-out and account deletion wording about files still waiting to upload, and the Team seat default.
    static func checkLaunchGaps() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("launch gaps: " + message) } }

        // Get Help…: an email to support with the version and build filled in, every field percent-encoded.
        let mail = SupportLinks.helpEmail(version: AppVersionText(title: "0.1.0 alpha 11", build: "72"), system: "Version 27.3 (Build 27D60)")
        let parts = mail.absoluteString.split(separator: "?", maxSplits: 1).map(String.init)
        let fields = Dictionary(uniqueKeysWithValues: (parts.count == 2 ? parts[1] : "").split(separator: "&").map { field -> (String, String) in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            return (pair[0], pair.count == 2 ? pair[1].removingPercentEncoding ?? "" : "")
        })
        expect(SupportLinks.email == "support@parafield.ai" && parts.first == "mailto:support@parafield.ai", "Get Help… writes to support@parafield.ai")
        expect(Set(fields.keys) == ["subject", "body"], "the email has a subject and a body only")
        expect(fields["subject"] == "ParaAir help (0.1.0 alpha 11 (72))", "the subject names the version and build")
        expect(fields["body"]?.contains("ParaAir 0.1.0 alpha 11, build 72\r\nmacOS: Version 27.3 (Build 27D60)") == true, "the body names the version, build and macOS")
        expect(fields["body"]?.contains("Copy Diagnostics") == true, "the body says where Copy Diagnostics is")
        let tricky = SupportLinks.helpEmail(version: AppVersionText(title: "1.0 & more=yes?", build: nil), system: "x")
        expect(!tricky.absoluteString.dropFirst("mailto:".count).contains("& more") && tricky.query?.components(separatedBy: "&").count == 2,
               "a version can't add fields to the email")
        expect(DiagnosticsRow.line(.copied)?.hasPrefix("Diagnostics copied") == true && DiagnosticsRow.line(.idle) == nil, "copying says it worked")

        // Sign Out Anyway: the waiting files stay on this Mac, and only those that are waiting, need the sign-in or are being
        // retried resume uploading after signing in again. Conflicts, a full plan, another Mac or a role still need review.
        expect(CloudSignOutText.message(UploadActivity(waiting: 3)) == "3 files on this Mac haven’t uploaded yet. If you sign out anyway, they stay on this Mac "
               + "and resume uploading after you sign in again with this account.", "sign-out says waiting files stay and resume later")
        expect(CloudSignOutText.message(UploadActivity(blockedAuth: 1)) == "1 file on this Mac hasn’t uploaded yet. If you sign out anyway, it stays on this Mac "
               + "and resumes uploading after you sign in again with this account.", "one file is singular")
        expect(CloudSignOutText.message(UploadActivity(waiting: 1, blockedQuota: 1, blockedAuth: 1, blockedElsewhere: 1, conflicts: 2))
               == "6 files on this Mac haven’t uploaded yet. If you sign out anyway, they stay on this Mac. 2 of them resume uploading after you sign in "
               + "again with this account; the other 4 are blocked or conflict with other changes and still need your review.",
               "only the files that can upload are promised to; the rest need review")
        expect(CloudSignOutText.message(UploadActivity(waiting: 1, conflicts: 1)).hasSuffix("1 of them resumes uploading after you sign in again with this account; "
               + "the other one is blocked or conflicts with another change and still needs your review."), "one of each is singular")
        expect(CloudSignOutText.message(UploadActivity(blockedQuota: 1, conflicts: 2))
               == "3 files on this Mac haven’t uploaded yet. If you sign out anyway, they stay on this Mac. They’re blocked or conflict with other changes, "
               + "so they still need your review after you sign in again with this account.", "conflicts and a full plan aren't promised to upload")
        expect(CloudSignOutText.message(UploadActivity(conflicts: 1)).hasSuffix("It’s blocked or conflicts with another change, so it still needs your review "
               + "after you sign in again with this account."), "one blocked file is singular")
        let failingUploads = UploadActivity(failedOther: 1, failure: UploadFailureSummary(count: 2, errno: EIO, oldestChangeNanoseconds: 1))
        expect(CloudSignOutText.resumable(failingUploads) == 3 && CloudSignOutText.message(failingUploads).hasSuffix("and resume uploading after you sign in again with this account."),
               "uploads being retried resume after signing in again")
        expect(CloudSignOutText.message(UploadActivity()).hasPrefix("This Mac stops reaching ParaAir Cloud")
               && CloudSignOutText.message(nil).hasPrefix("This Mac stops reaching ParaAir Cloud"), "nothing waiting keeps the plain message")

        // Account deletion: files still waiting to upload to any of the account's drives on this Mac.
        expect(CloudAccountDeletionText.waitingUploads(2) == "2 files on this Mac haven’t uploaded yet. They can’t upload once the account is deleted: "
               + "wait for them to upload, or copy them out of the drive in Finder, before you confirm.", "deletion names the waiting files")
        expect(CloudAccountDeletionText.waitingUploads(1)?.hasPrefix("1 file on this Mac hasn’t uploaded yet. It can’t") == true, "one file is singular")
        expect(CloudAccountDeletionText.waitingUploads(0) == nil, "nothing waiting, no line")
        expect(CloudAccountDeletionText.waitingUploads(nil)?.hasPrefix("Files on this Mac that haven’t uploaded yet") == true, "an unknown count still warns")

        // Team where the service doesn't sell it (Stripe Managed Payments): no Team price in either period.
        let teamID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"
        let fullOffer = OfferBox().fixture(nil)
        let managed = OfferBox(provider: .stripe, managed: true, sellsTeam: false).fixture(nil)
        expect(!managed.sells(.team) && managed.sells(.personal), "the Managed Payments fixture sells Personal only")
        let personalWorkspace = fixtureMe(stored: 1, billing: billingBeta)
        let withTeam = fixtureMe(stored: 1, billing: billingBeta, extra: [fixtureTeam(billing: ParaAirCloudBilling(provider: .stripe, status: .none))])
        let notSoldChoice = CloudPlanChoice.make(withTeam, preferredWorkspaceID: fixtureWorkspaceID, offer: managed)
        expect(notSoldChoice.team.reason == "Team isn’t available yet." && !notSoldChoice.team.available, "Team isn't available yet")
        expect(CloudPlanChoice.make(personalWorkspace, preferredWorkspaceID: nil, offer: managed).team.reason == "Team isn’t available yet.",
               "not sold comes before having no team workspace")
        let notSoldCard = CloudPlanOffer.card(.team, interval: .month, seats: 1, available: false, offer: managed)
        expect(notSoldCard == .notSold(.team) && notSoldCard.price == "Not available yet" && !notSoldCard.detail.contains("other billing period"),
               "the Team card never says to try the other billing period when neither is sold")
        expect(CloudPlanOffer.card(.team, interval: .year, seats: 1, available: false, offer: managed) == .notSold(.team), "nor yearly")
        var yearlyTeam = fullOffer
        yearlyTeam.prices.removeAll { $0.item == "team_month" }
        expect(CloudPlanOffer.card(.team, interval: .month, seats: 1, available: false, offer: yearlyTeam).detail == "Try the other billing period",
               "a plan sold in the other period still says so")
        expect(CloudPlanOffer.card(.team, interval: .month, seats: 3, available: true, offer: fullOffer).price == "$48 per month", "a sold Team card keeps its price")

        // A team drive offers Choose a Plan… only when the team itself can check out, never the Personal-only sheet.
        func teamDrive(_ billing: ParaAirCloudBilling, unpaid: Bool = true, role: String = "owner", choice: Bool = true) -> CloudBillingPresentation {
            CloudBillingPresentation.make(fixtureMe(stored: unpaid ? 0 : 1, retained: 0, transfer: 0, billing: billing, kind: "team", role: role,
                                                    unpaid: unpaid).workspaces.first, state: .loaded, planChoiceAvailable: choice)
        }
        let teamOff = ParaAirCloudBilling(provider: .stripe, status: .none)
        let noTeam = teamDrive(teamOff)
        expect(noTeam.controls.isEmpty, "a team drive whose team can't buy a plan offers no Choose a Plan…")
        expect(noTeam.notice?.text == CloudBillingPresentation.teamUnavailable && noTeam.noStorageDetail == CloudBillingPresentation.teamUnavailable,
               "the team's owner is told Team isn't available and a Personal plan doesn't cover the team")
        expect(teamDrive(teamOff, unpaid: false).controls.isEmpty, "nor from a team drive with an admin-set plan")
        expect(teamDrive(teamOff, role: "member").notice?.text == "This workspace has no storage yet. Ask the workspace owner to choose a plan."
               && teamDrive(teamOff, role: "member").noStorageDetail == nil, "a member is still sent to the owner")
        // The owner already pays for Personal, so no workspace of the account can check out (`planChoiceAvailable` false):
        // still Team isn't sold, never "Choose a plan" with no button (review 2026-11-26).
        expect(teamDrive(teamOff, choice: false).notice?.text == CloudBillingPresentation.teamUnavailable
               && teamDrive(teamOff, choice: false).controls.isEmpty, "Team not sold, whatever the account's other workspaces can buy")
        // Billing off: not about Team, and the owner is told plans can't be bought now, not to ask the owner (audit AB-4).
        expect(teamDrive(ParaAirCloudBilling(provider: .none, status: .none), choice: false).noStorageDetail == CloudBillingPresentation.plansUnavailable,
               "billing off: not about Team")
        let teamOn = ParaAirCloudBilling(provider: .paddle, status: .none, checkoutAvailable: true)
        expect(teamDrive(teamOn).controls == [.init(action: .choosePlan, title: "Choose a Plan…", prominent: true)]
               && teamDrive(teamOn, unpaid: false).controls == [CloudBillingPresentation.choosePlan], "a team that can buy Team offers it")
        var home = Dictionary(uniqueKeysWithValues: homeScenarios)["22-cloud-no-storage"]!
        home.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 0, billing: teamOff, kind: "team", unpaid: true).workspaces.first, state: .loaded,
                                     planChoiceAvailable: true)
        let homeTeam = HomePresentation.make(home)
        expect(homeTeam.status.detail == CloudBillingPresentation.teamUnavailable && homeTeam.primary.action == .openInFinder,
               "the home window says Team isn't available instead of asking the owner to ask the owner")
        // The same team drive for an owner whose personal workspace already has a plan: nothing can check out.
        let paidPersonal = ParaAirCloudMe.Workspace(id: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YE", name: "Personal", kind: "personal", role: "owner",
                                                    status: "active", plan: fixturePlan(seats: 1), usage: fixtureUsage(stored: 1), billing: billingActive)
        let personalPaid = fixtureMe(stored: 0, billing: teamOff, kind: "team", unpaid: true, extra: [paidPersonal])
        let choiceWhenPaid = personalPaid.workspaces.contains { $0.billing?.checkoutAvailable == true }
        home.cloudUsage = CloudUsage(workspace: personalPaid.workspaces.first, state: .loaded, planChoiceAvailable: choiceWhenPaid)
        let homePaid = HomePresentation.make(home)
        expect(!choiceWhenPaid && home.cloudUsage?.billing.notice?.text == CloudBillingPresentation.teamUnavailable
               && homePaid.status.detail == CloudBillingPresentation.teamUnavailable && !homePaid.status.detail.contains("Ask the workspace owner"),
               "a team owner who already pays for Personal is told Team isn't available, not to choose a plan or ask the owner")

        // A team whose plan ended, where Team isn't sold: no Choose a Plan… button, so no "Choose a plan".
        let teamEnded = ParaAirCloudBilling(provider: .stripe, status: .readOnly, plan: .team, interval: .month, seats: 3,
                                           currentPeriodEnd: day("2026-10-05"), readOnlyAt: day("2026-10-05"), deletionAt: day("2026-11-04"),
                                           portalAvailable: true)
        let readOnlyTeam = teamDrive(teamEnded, unpaid: false, choice: false)
        expect(readOnlyTeam.notice?.text == "Your team’s plan ended, so this workspace is read-only until November 4, 2026 at 00:00 UTC. "
               + CloudBillingPresentation.teamPlanNotSold + " Copy the files you need out of the drive by then, or they’re deleted."
               && readOnlyTeam.controls == [CloudBillingPresentation.managePlan], "a read-only team says Team can't be bought, not to choose a plan")
        var teamPurge = teamEnded
        teamPurge.status = .pendingDeletion; teamPurge.portalAvailable = false
        let pendingTeam = teamDrive(teamPurge, unpaid: false, choice: true)
        expect(pendingTeam.notice?.text == "The read-only period ended on November 4, 2026 at 00:00 UTC, so this workspace’s files can be deleted at any time. "
               + CloudBillingPresentation.teamPlanNotSold + " Copy the files you need out of the drive now." && pendingTeam.controls.isEmpty,
               "a team pending deletion says Team can't be bought, not to choose a plan")
        expect(teamDrive(teamEnded, unpaid: false, role: "member").notice?.text.contains("Ask the workspace owner to choose a plan") == true,
               "a member of the ended team is still sent to the owner")
        // The service sends a reason for every billing read-only state (`cancelled` is its fallback): where Team isn't sold,
        // the reason still names why, and never says "choose a plan" with no button to do it.
        for (reason, why) in [(ParaAirCloudBilling.ReadOnlyReason.cancelled, "Your team’s plan was cancelled"),
                              (.paymentFailed, "Your last payment didn’t go through and the grace period ended"),
                              (.firstChargeDeclined, "Your first payment didn’t go through")] {
            var reasoned = teamEnded
            reasoned.readOnlyReason = reason
            let shown = teamDrive(reasoned, unpaid: false, choice: false)
            expect(shown.notice?.text == "\(why), so this workspace is read-only until November 4, 2026 at 00:00 UTC. "
                   + CloudBillingPresentation.teamPlanNotSold + " Copy the files you need out of the drive by then, or they’re deleted."
                   && shown.controls == [CloudBillingPresentation.managePlan],
                   "a read-only team with reason \(reason.rawValue) says Team can't be bought: \(shown.notice?.text ?? "nil")")
        }
        var teamEndedSold = teamEnded
        teamEndedSold.checkoutAvailable = true
        expect(teamDrive(teamEndedSold, unpaid: false).notice?.text.contains("Choose a plan by then") == true
               && teamDrive(teamEndedSold, unpaid: false).controls.first?.action == .choosePlan, "where Team is sold, the owner chooses a plan")

        // The sheet starts on the drive's own plan, and Team seats on what the members use.
        let both = CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta, extra: [fixtureTeam(billing: billingBeta)]),
                                        preferredWorkspaceID: teamID, offer: fullOffer)
        expect(CloudPlanChoice.initialPlan(both, driveKind: "team") == .team && CloudPlanChoice.initialPlan(both, driveKind: "personal") == .personal
               && CloudPlanChoice.initialPlan(both, driveKind: nil) == .personal, "a team drive starts on Team")
        expect(CloudPlanChoice.initialPlan(notSoldChoice, driveKind: "team") == .personal, "Team that can't be bought isn't pre-selected")
        let members = fixtureMembers()
        expect(CloudPlanChoice.defaultSeats(fixtureTeam(billing: billingBeta, id: members.workspace.id), members: members) == members.workspace.seatsUsed
               && members.workspace.seatsUsed == 4, "Team seats start at the seats the members use")
        expect(CloudPlanChoice.defaultSeats(fixtureTeam(billing: billingBeta), members: members) == 1, "another team's list doesn't count")
        expect(CloudPlanChoice.defaultSeats(nil, members: members) == 1, "no team, one seat")

        var copy = [CloudBillingPresentation.teamUnavailable, notSoldCard.price, notSoldCard.detail, CloudPlanOffer.notSold(.personal).detail,
                    CloudPlanChoice.notSold(.team), CloudSignOutText.message(UploadActivity(waiting: 1, conflicts: 2)), CloudAccountDeletionText.waitingUploads(2) ?? "",
                    CloudBillingPresentation.teamPlanNotSold,
                    SupportLinks.diagnosticsHint]
        copy += [DiagnosticsRow.CopyState.working, .copied, .failed].compactMap(DiagnosticsRow.line)
        expect(!copy.joined(separator: "\n").contains("\u{2014}"), "new copy avoids em dashes")
        return failures
    }

    /// Copy Diagnostics runs the bundled CLI (review 2026-11-26): what it prints is capped, a helper that hangs is
    /// stopped, and one that leaves a process holding its output open keeps nothing waiting on the pipe.
    static func checkDiagnosticsHelper() throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("diagnostics helper: " + message) } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func helper(_ name: String, _ script: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let run: (URL, [String], TimeInterval, Int) -> SupportDiagnostics.Part = SupportDiagnosticsCollector.run

        let failed = run(try helper("failed", #"printf '{"code":"failed","exitCode":1}'; exit 1"#), ["status", "Team", "--json"], 20, 4 << 20)
        expect(failed == .json(Data(#"{"code":"failed","exitCode":1}"#.utf8)), "a failing command's JSON is read: \(failed)")

        let big = run(try helper("big", "yes | head -c 5000000"), ["status", "Team", "--json"], 20, SupportDiagnosticsCollector.maxOutputBytes)
        expect(big == .unavailable("paraair status Team --json printed more than 4 MB, so it was left out."), "output past 4 MB is left out: \(big)")

        var started = Date()
        let lingering = run(try helper("lingering", "sleep 4 &\nprintf '{}'"), ["setup-status", "--json"], 20, 4 << 20)
        expect(lingering == .json(Data("{}".utf8)) && Date().timeIntervalSince(started) < 3,
               "a process left holding stdout delays the reply by about a second, not until it ends: \(lingering), \(Date().timeIntervalSince(started)) s")

        let pidFile = folder.appendingPathComponent("pid")
        started = Date()
        let hung = run(try helper("hung", "echo $$ > '\(pidFile.path)'\nexec sleep 30"), ["setup-status", "--json"], 1, 4 << 20)
        let pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        expect(hung == .unavailable("paraair setup-status --json didn’t finish within 1 second.") && Date().timeIntervalSince(started) < 4,
               "a helper that hangs is given up on: \(hung)")
        expect(pid.map { kill($0, 0) != 0 } == true, "and stopped")
        return failures
    }

    // MARK: Scenarios

    static let homeScenarios: [(String, HomeInputs)] = {
        var base = HomeInputs()
        base.credentialCheckFinished = true
        base.extensionState = .enabled
        var drive = base
        drive.driveName = "Client Footage"
        drive.storageSummary = "Cloudflare R2 · studio-footage"
        drive.mountPath = "/Volumes/Client Footage"

        var firstRun = base // the switch is already on: storage setup comes next
        var ready = base; ready.readyConnectionName = "Cloudflare R2"
        var turnOnFirst = base; turnOnFirst.extensionState = .disabled
        var stillOff = turnOnFirst; stillOff.extensionStillOff = true
        stillOff.otherCopies = ["/Users/maya/Downloads/ParaAir.app"]
        var turnOn = drive; turnOn.extensionState = .disabled
        var checking = drive; checking.credentialCheckFinished = false
        var connected = drive; connected.mounted = true
        connected.sidebarMessage = "Client Footage is in Finder’s Favorites."
        var mountedIssue = connected; mountedIssue.sidebarMessage = nil
        mountedIssue.connectionIssue = "Reconnect your saved storage connection in Storage settings."
        var issue = drive
        issue.connectionIssue = "Cloudflare sign-in expired. Sign in again in Storage Settings."
        var connecting = drive; connecting.mounting = true
        connecting.mountMessage = "macOS is still opening the drive. ParaAir will finish setup when it replies."
        var couldntConnect = base
        couldntConnect.driveName = "ParaAir Cloud"
        couldntConnect.storageSummary = "ParaAir Cloud · " + fixtureEmail
        couldntConnect.mountPath = "/Volumes/ParaAir Cloud"
        couldntConnect.mountFailed = true
        var allowLoginItems = couldntConnect
        allowLoginItems.mountFailed = false
        allowLoginItems.needsVolumesApproval = true
        var cloudReady = base
        cloudReady.driveName = "ParaAir Cloud"
        cloudReady.storageSummary = "ParaAir Cloud · " + fixtureEmail
        cloudReady.mountPath = "/Volumes/ParaAir Cloud"
        cloudReady.mounted = true
        cloudReady.storageKind = .paraairCloud
        cloudReady.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 212_000_000_000).workspaces.first, state: .loaded)
        cloudReady.uploadActivity = UploadActivity(waiting: 2, pendingBytes: 96_000_000)
        var quotaBlocked = cloudReady
        quotaBlocked.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 1_000_000_000_000).workspaces.first, state: .loaded)
        quotaBlocked.uploadActivity = UploadActivity(blockedQuota: 3, pendingBytes: 2_400_000_000)
        var cloudSignedOut = cloudReady
        cloudSignedOut.mounted = false
        cloudSignedOut.cloudUsage = nil
        cloudSignedOut.connectionIssue = "Sign in to ParaAir Cloud in Storage Settings."
        cloudSignedOut.uploadActivity = UploadActivity(blockedAuth: 2, pendingBytes: 12_000_000)
        var otherFolder = cloudReady
        otherFolder.uploadActivity = nil
        otherFolder.folderNotice = "“Client Footage” didn’t connect at login. Choose its state folder, "
            + "/Users/maya/Library/Application Support/StreamDrive, with Choose State Folder… to review it."
        var planActive = cloudReady
        planActive.uploadActivity = nil
        planActive.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 212_000_000_000, billing: billingActive).workspaces.first, state: .loaded)
        var pastDue = cloudReady
        pastDue.uploadActivity = nil
        pastDue.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 1_240_000_000_000, billing: billingPastDue, kind: "team", seats: 3).workspaces.first,
                                        state: .loaded)
        var readOnly = cloudReady
        readOnly.uploadActivity = nil
        readOnly.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 640_000_000_000, billing: billingReadOnly, status: "read_only").workspaces.first,
                                         state: .loaded)
        var pendingDeletion = readOnly
        pendingDeletion.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 640_000_000_000, billing: billingPendingDeletion,
                                                                     status: "read_only").workspaces.first, state: .loaded)
        var ownedElsewhere = connected
        ownedElsewhere.sidebarMessage = nil
        ownedElsewhere.ownedElsewhere = "Studio Mac"
        ownedElsewhere.uploadActivity = UploadActivity(blockedElsewhere: 2, decisions: [
            PendingDecision(path: "/Edits/cut-04.mov", kind: .refused(cloud: false), size: 40_000_000, modified: nil),
            PendingDecision(path: "/Edits/notes.txt", kind: .refused(cloud: false), size: 8_000_000, modified: nil)], pendingBytes: 48_000_000)
        var backupFailing = connected
        backupFailing.sidebarMessage = nil
        backupFailing.indexBackup = IndexBackupLine(value: "Backed up 3 hours ago", problem: IndexBackupLine.make(
            IndexBackupStatus(lastBackupNanoseconds: 1, pendingSinceNanoseconds: 2, lastError: "JuiceFS backupMeta failed: Network is down",
                              lastErrno: ENETDOWN), now: Date()).problem)
        var uploadsFailing = connected
        uploadsFailing.sidebarMessage = nil
        uploadsFailing.now = fixtureNow
        uploadsFailing.uploadActivity = UploadActivity(waiting: 1, failure: UploadFailureSummary(
            count: 3, errno: EACCES, oldestChangeNanoseconds: Int64((fixtureNow.timeIntervalSince1970 - 7_500) * 1e9)), pendingBytes: 310_000_000)
        var conflicts = connected
        conflicts.sidebarMessage = nil
        conflicts.uploadActivity = UploadActivity(conflicts: 2, decisions: fixtureDecisions.filter { $0.kind == .conflict }, pendingBytes: 1_200_000_000)
        var noStorage = cloudReady
        noStorage.uploadActivity = nil
        noStorage.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingUnpaid, unpaid: true).workspaces.first,
                                          state: .loaded, planChoiceAvailable: true)
        // Setup for a new drive with no storage yet: it waits to go into Finder and offers the trial (owner 2026-11-29).
        var startTrial = noStorage
        startTrial.mounted = false
        var trial = cloudReady
        trial.uploadActivity = nil
        trial.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 18_000_000_000, billing: billingTrial).workspaces.first, state: .loaded)
        var refusedByPlan = readOnly
        // A payment dispute: billing reads active, the workspace is read-only (audit PAY-4).
        var dispute = cloudReady
        dispute.uploadActivity = nil
        dispute.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 212_000_000_000, billing: billingDispute, status: "read_only").workspaces.first,
                                        state: .loaded)
        // The owner of a new personal workspace while plans can't be bought (audit AB-4).
        var nothingToBuy = cloudReady
        nothingToBuy.uploadActivity = nil
        nothingToBuy.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingNothingToBuy, unpaid: true)
                                                .workspaces.first, state: .loaded, planChoiceAvailable: false)
        refusedByPlan.uploadActivity = UploadActivity(blockedElsewhere: 1, decisions: [
            PendingDecision(path: "/Edits/cut-04.mov", kind: .refused(cloud: true), size: 2_100_000_000, modified: fixtureNow)])

        // Several drives. The Mac issue #35 describes: the selected folder holds an R2 drive whose Cloudflare sign-in
        // ended, and two ParaAir Cloud drives in folders of their own are mounted and working.
        var oneNeedsSignIn = drive
        oneNeedsSignIn.driveName = "R2 Test"
        oneNeedsSignIn.storageSummary = "Cloudflare R2 · paraair-test"
        oneNeedsSignIn.mountPath = "/Volumes/R2 Test"
        oneNeedsSignIn.connectionIssue = "Cloudflare sign-in expired. Sign in again in Storage Settings."
        oneNeedsSignIn.otherDrives = [fixtureParaOS, fixtureParaOSB]
        var allConnected = connected
        allConnected.sidebarMessage = nil
        allConnected.uploadActivity = UploadActivity(waiting: 2, pendingBytes: 96_000_000)
        allConnected.otherDrives = [fixtureParaOS]
        var allBlocked = issue
        var signedOut = fixtureParaOS
        signedOut.state = .needsSignIn; signedOut.mounted = false
        signedOut.issue = "Your ParaAir Cloud sign-in ended. Sign in again in Storage Settings."
        allBlocked.otherDrives = [signedOut]
        var oneConnecting = connected
        oneConnecting.sidebarMessage = nil
        var connectingOther = fixtureParaOS
        connectingOther.state = .connecting; connectingOther.mounted = false
        oneConnecting.otherDrives = [connectingOther]
        // macOS 26: another folder's drive (a login mount, or one the paraair CLI asked for) waits for the /Volumes helper.
        var otherNeedsLoginItems = oneConnecting
        otherNeedsLoginItems.volumesApprovalOther = connectingOther.name
        // macOS turned the switch off as ParaAir updated.
        var offAfterUpdate = turnOn
        offAfterUpdate.extensionTurnedOff = true; offAfterUpdate.extensionOffAfterUpdate = true
        var otherFailed = cloudReady
        otherFailed.uploadActivity = nil
        var failedOther = fixtureParaOSB
        failedOther.state = .off; failedOther.mounted = false; failedOther.issue = KnownDrive.didNotConnect
        otherFailed.otherDrives = [failedOther, fixtureArchiveOff]
        var switchOffSeveral = turnOn
        var paraOSOff = fixtureParaOS
        paraOSOff.state = .off; paraOSOff.mounted = false
        switchOffSeveral.otherDrives = [paraOSOff, fixtureArchiveOff]
        // A service without billing made the selected cloud workspace read-only; its row alone would say Connected.
        var readOnlyListed = cloudReady
        readOnlyListed.uploadActivity = nil
        readOnlyListed.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 640_000_000_000, status: "read_only").workspaces.first, state: .loaded)
        readOnlyListed.otherDrives = [fixtureParaOS]
        // ParaAir Cloud refuses this build (426 client_too_old, 2026-11-27): the plan summary failed, earlier changes wait.
        var updateRequired = cloudReady
        updateRequired.cloudUpdateRequired = true
        updateRequired.cloudUsage = CloudUsage(workspace: nil, state: .failed)
        var updateRequiredListed = updateRequired
        updateRequiredListed.uploadActivity = nil
        updateRequiredListed.otherDrives = [fixtureParaOS]
        var updateRequiredOff = updateRequired
        updateRequiredOff.mounted = false
        // The update turned the switch off while the drive stayed mounted (the real Mac, 2026-12-16): the drive reads
        // Connected, and a notice asks for the switch before the next mount needs it.
        var offAfterUpdateMounted = connected
        offAfterUpdateMounted.sidebarMessage = nil
        offAfterUpdateMounted.extensionState = .disabled
        offAfterUpdateMounted.extensionTurnedOff = true; offAfterUpdateMounted.extensionOffAfterUpdate = true
        var drivesOffAfterUpdate = allConnected
        drivesOffAfterUpdate.uploadActivity = nil
        drivesOffAfterUpdate.extensionState = .disabled
        drivesOffAfterUpdate.extensionTurnedOff = true; drivesOffAfterUpdate.extensionOffAfterUpdate = true
        var drivesStillOff = switchOffSeveral; drivesStillOff.extensionStillOff = true
        // A payment page is open and not paid yet: Finish Payment, not a new plan choice.
        var paymentPending = noStorage
        paymentPending.cloudUsage?.pendingCheckout = true
        return [("1-first-run", firstRun), ("2-storage-ready", ready), ("3-turn-on", turnOn),
                ("4-checking", checking), ("5-connected", connected), ("6-connected-sign-in", mountedIssue),
                ("7-sign-in-needed", issue), ("8-connecting", connecting),
                ("9-cloud-ready", cloudReady), ("10-cloud-quota-blocked", quotaBlocked), ("11-cloud-signed-out", cloudSignedOut),
                ("12-other-folder", otherFolder), ("13-cloud-plan-active", planActive), ("14-cloud-past-due", pastDue),
                ("15-cloud-read-only", readOnly), ("16-cloud-pending-deletion", pendingDeletion),
                ("17-owned-elsewhere", ownedElsewhere), ("18-index-backup-failing", backupFailing),
                ("19-uploads-failing", uploadsFailing), ("20-conflicts", conflicts), ("21-cloud-read-only-changes", refusedByPlan),
                ("22-cloud-no-storage", noStorage), ("23-cloud-trial", trial), ("24-turn-on-first", turnOnFirst),
                ("25-still-off", stillOff), ("26-drives-one-needs-sign-in", oneNeedsSignIn), ("27-drives-connected", allConnected),
                ("28-drives-all-blocked", allBlocked), ("29-drives-connecting", oneConnecting), ("30-drives-other-failed", otherFailed),
                ("31-drives-switch-off", switchOffSeveral), ("32-drives-cloud-read-only", readOnlyListed),
                ("36-couldnt-connect", couldntConnect), ("37-allow-login-items", allowLoginItems),
                ("38-cloud-update-required", updateRequired), ("39-drives-update-required", updateRequiredListed),
                ("40-cloud-update-required-off", updateRequiredOff), ("41-cloud-start-trial", startTrial),
                ("42-cloud-dispute", dispute), ("43-cloud-plans-unavailable", nothingToBuy),
                ("44-off-after-update", offAfterUpdate), ("45-drives-other-needs-login-items", otherNeedsLoginItems),
                ("46-off-after-update-mounted", offAfterUpdateMounted), ("47-drives-off-after-update-mounted", drivesOffAfterUpdate),
                ("48-cloud-payment-pending", paymentPending), ("49-drives-still-off", drivesStillOff)]
    }()

    /// Drives of other state folders (folders of their own under Cloud Drives, and an older one kept for login).
    static let fixtureParaOS = KnownDrive(id: "/Users/maya/Library/Application Support/ParaAir/Cloud Drives/0c62a737",
                                          name: "ParaOS", storage: "ParaAir Cloud · " + fixtureEmail, state: .connected, mounted: true)
    static let fixtureParaOSB = KnownDrive(id: "/Users/maya/Library/Application Support/ParaAir/Cloud Drives/5e1f9a20",
                                           name: "ParaOS-B", storage: "ParaAir Cloud · " + fixtureEmail, state: .connected, mounted: true)
    static let fixtureArchiveOff = KnownDrive(id: "/Users/maya/Library/Application Support/StreamDrive-archive",
                                              name: "Archive", storage: "Backblaze B2 · studio-archive", state: .off)

    static let fixtureNow = Date(timeIntervalSince1970: 2_000_000_000)
    /// Two conflicts and a change refused after another Mac took over.
    static let fixtureDecisions: [PendingDecision] = [
        PendingDecision(path: "/Projects/Client A/edit-v3.prproj", kind: .conflict, size: 48_200_000,
                        modified: fixtureNow.addingTimeInterval(-3_600)),
        PendingDecision(path: "/notes.txt", kind: .conflict, size: 2_400, modified: fixtureNow.addingTimeInterval(-86_400 * 2)),
        PendingDecision(path: "/Projects/Client A/Exports/final master with a very long name for layout.mov", kind: .refused(cloud: false),
                        size: 3_400_000_000, modified: fixtureNow.addingTimeInterval(-600)),
    ]

    // MARK: ParaAir Cloud fixtures (no network, no Keychain)

    static let fixtureEmail = "maya@example.com"
    static let fixtureIssuer = URL(string: "https://cloud.example.com")!
    static let fixtureUserID = "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YB"
    static let fixtureWorkspaceID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC"

    /// The drive's workspace first; `extra` workspaces follow it (for the plan sheet's Personal and Team choice).
    static func fixtureMe(stored: Int64, retained: Int64 = 3_100_000_000, transfer: Int64 = 48_300_000_000,
                          throttled: Bool = false, billing: ParaAirCloudBilling? = nil, kind: String = "personal", role: String = "owner",
                          seats: Int = 1, status: String = "active", manageUrl: URL? = nil, unpaid: Bool = false,
                          extra: [ParaAirCloudMe.Workspace] = []) -> ParaAirCloudMe {
        let now = Date(timeIntervalSince1970: 1_791_547_200)
        let usage = fixtureUsage(stored: stored, retained: retained, transfer: transfer, throttled: throttled)
        return ParaAirCloudMe(user: .init(id: fixtureUserID, email: fixtureEmail, createdAt: now),
                              session: .init(id: "grt_fixture", clientId: "paraair-macos", createdAt: now,
                                             expiresAt: now.addingTimeInterval(30 * 86_400)),
                              workspaces: [.init(id: fixtureWorkspaceID, name: kind == "team" ? "Studio" : "Personal", kind: kind, role: role,
                                                 status: status, plan: unpaid ? fixtureUnpaidPlan : fixturePlan(seats: seats, manageUrl: manageUrl), usage: usage,
                                                 billing: billing)] + extra)
    }

    static func fixturePlan(seats: Int, manageUrl: URL? = nil) -> ParaAirCloudMe.Plan {
        ParaAirCloudMe.Plan(id: "beta", name: "Beta", storageLimitBytes: 1_000_000_000_000 * Int64(seats),
                            transferAllowanceBytes: 3_000_000_000_000 * Int64(seats), retentionDays: seats > 1 ? 90 : 30,
                            retentionCapBytes: 150_000_000_000 * Int64(seats), seats: seats, manageUrl: manageUrl)
    }

    /// A self-serve workspace before its free trial: the Personal plan's name and no storage.
    static let fixtureUnpaidPlan = ParaAirCloudMe.Plan(id: "personal", name: "Personal", storageLimitBytes: 0, transferAllowanceBytes: 0,
                                                       retentionDays: 30, retentionCapBytes: 0, seats: 1, manageUrl: nil)

    static func fixtureUsage(stored: Int64, retained: Int64 = 3_100_000_000, transfer: Int64 = 48_300_000_000,
                             throttled: Bool = false) -> ParaAirCloudMe.Usage {
        ParaAirCloudMe.Usage(storedBytes: stored, retainedBytes: retained, reservedBytes: 0, transferBytes: transfer,
                             uploadedBytes: stored, periodStart: Date(timeIntervalSince1970: 1_790_812_800),
                             periodEnd: Date(timeIntervalSince1970: 1_793_491_200), throttled: throttled, reconciledAt: nil)
    }

    /// A second workspace (a team the user owns, by default) for the plan sheet.
    static func fixtureTeam(billing: ParaAirCloudBilling?, role: String = "owner", seats: Int = 3,
                            id: String = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD", name: String = "Studio") -> ParaAirCloudMe.Workspace {
        .init(id: id, name: name, kind: "team", role: role, status: "active", plan: fixturePlan(seats: seats),
              usage: fixtureUsage(stored: 420_000_000_000), billing: billing)
    }

    // MARK: Billing fixtures (UTC days, as the service sends them)

    static func day(_ value: String) -> Date { ISO8601DateFormatter().date(from: value + "T00:00:00Z")! }
    static let billingBeta = ParaAirCloudBilling(provider: .paddle, status: .none, checkoutAvailable: true)
    /// Stripe Managed Payments with free trials (operator decisions 2026-10-27): a new account, its trial, the trial cancelled.
    static let billingUnpaid = ParaAirCloudBilling(provider: .stripe, status: .none, checkoutAvailable: true, trialDays: 7)
    static let billingTrial = ParaAirCloudBilling(provider: .stripe, status: .active, plan: .personal, interval: .month, seats: 1,
                                                  currentPeriodEnd: day("2026-10-19"), portalAvailable: true, trialEndsAt: day("2026-10-19"))
    static let billingTrialCancelled = ParaAirCloudBilling(provider: .stripe, status: .active, plan: .personal, interval: .month, seats: 1,
                                                           currentPeriodEnd: day("2026-10-19"), cancelAtPeriodEnd: true,
                                                           readOnlyAt: day("2026-10-19"), deletionAt: day("2026-11-18"), portalAvailable: true,
                                                           trialEndsAt: day("2026-10-19"))
    static let billingActive = ParaAirCloudBilling(provider: .paddle, status: .active, plan: .personal, interval: .year, seats: 1,
                                                   currentPeriodEnd: day("2027-10-12"), portalAvailable: true)
    static let billingCancelled = ParaAirCloudBilling(provider: .paddle, status: .active, plan: .personal, interval: .month, seats: 1,
                                                      currentPeriodEnd: day("2026-11-12"), cancelAtPeriodEnd: true,
                                                      readOnlyAt: day("2026-11-12"), deletionAt: day("2026-12-12"), portalAvailable: true)
    static let billingPastDue = ParaAirCloudBilling(provider: .stripe, status: .pastDue, plan: .team, interval: .month, seats: 3,
                                                    currentPeriodEnd: day("2026-11-12"), graceEndsAt: day("2026-10-26"),
                                                    readOnlyAt: day("2026-10-26"), deletionAt: day("2026-11-25"), portalAvailable: true)
    static let billingReadOnly = ParaAirCloudBilling(provider: .paddle, status: .readOnly, plan: .personal, interval: .month, seats: 1,
                                                     currentPeriodEnd: day("2026-10-05"), readOnlyAt: day("2026-10-05"),
                                                     deletionAt: day("2026-11-04"), checkoutAvailable: true, portalAvailable: true)
    /// An ended Stripe plan after the service moved to Paddle: billing still names Stripe, the offer names Paddle.
    static let billingReadOnlyStripe = ParaAirCloudBilling(provider: .stripe, status: .readOnly, plan: .personal, interval: .month, seats: 1,
                                                           currentPeriodEnd: day("2026-10-05"), readOnlyAt: day("2026-10-05"),
                                                           deletionAt: day("2026-11-04"), checkoutAvailable: true)
    static let billingPendingDeletion = ParaAirCloudBilling(provider: .paddle, status: .pendingDeletion, plan: .personal, interval: .year,
                                                            seats: 1, currentPeriodEnd: day("2026-09-01"), readOnlyAt: day("2026-09-10"),
                                                            deletionAt: day("2026-10-10"), checkoutAvailable: true)
    static let billingDeleting = ParaAirCloudBilling(provider: .paddle, status: .deleting, plan: .personal, interval: .year, seats: 1,
                                                     currentPeriodEnd: day("2026-09-01"), readOnlyAt: day("2026-09-10"),
                                                     deletionAt: day("2026-10-10"))
    static let billingDeleted = ParaAirCloudBilling(provider: .paddle, status: .deleted, plan: .personal, interval: .year, seats: 1,
                                                    currentPeriodEnd: day("2026-09-01"), readOnlyAt: day("2026-09-10"),
                                                    deletionAt: day("2026-10-10"), checkoutAvailable: true)
    /// Past due after the processor ended the subscription over the payment: the service offers checkout again.
    static let billingPastDueEnded = ParaAirCloudBilling(provider: .stripe, status: .pastDue, plan: .personal, interval: .month, seats: 1,
                                                         currentPeriodEnd: day("2026-11-12"), graceEndsAt: day("2026-10-26"),
                                                         readOnlyAt: day("2026-10-26"), deletionAt: day("2026-11-25"), checkoutAvailable: true,
                                                         portalAvailable: true)
    /// Cancelled at once outside the app (link.com, Stripe support): the service keeps the period paid for, can't resume
    /// it, and sells a new plan over it. A trial ending at 16:00 UTC shows that hour.
    static let billingCancelledElsewhere = ParaAirCloudBilling(provider: .stripe, status: .active, plan: .personal, interval: .month, seats: 1,
                                                               currentPeriodEnd: day("2026-12-03").addingTimeInterval(16 * 3600), cancelAtPeriodEnd: true,
                                                               readOnlyAt: day("2026-12-03").addingTimeInterval(16 * 3600),
                                                               deletionAt: day("2027-01-02").addingTimeInterval(16 * 3600), checkoutAvailable: true,
                                                               portalAvailable: true)
    /// A team member's view of the owner's failed payment: the service offers members neither checkout nor the portal.
    static let billingMemberPastDue = ParaAirCloudBilling(provider: .stripe, status: .pastDue, plan: .team, interval: .month, seats: 3,
                                                          currentPeriodEnd: day("2026-11-12"), graceEndsAt: day("2026-10-26"),
                                                          readOnlyAt: day("2026-10-26"), deletionAt: day("2026-11-25"))
    /// The ended Stripe plan with the reason the service gives (`readOnlyReason`, added 2026-12-15; audit PAY-4, AB-5).
    static func billingReadOnly(_ reason: ParaAirCloudBilling.ReadOnlyReason?) -> ParaAirCloudBilling {
        var billing = billingReadOnly
        billing.provider = .stripe; billing.readOnlyReason = reason
        return billing
    }
    /// An open dispute: the plan still reads active while the workspace itself is read-only (audit PAY-4).
    static let billingDispute = ParaAirCloudBilling(provider: .stripe, status: .active, plan: .personal, interval: .month, seats: 1,
                                                    currentPeriodEnd: day("2026-11-12"), portalAvailable: true, readOnlyReason: .dispute)
    /// Past due, and the owner cancelled during the retries; the processor hasn't ended the subscription yet (audit AB-3).
    static let billingPastDueCancelled = ParaAirCloudBilling(provider: .stripe, status: .pastDue, plan: .personal, interval: .month, seats: 1,
                                                             currentPeriodEnd: day("2026-11-12"), cancelAtPeriodEnd: true, graceEndsAt: day("2026-10-26"),
                                                             readOnlyAt: day("2026-10-26"), deletionAt: day("2026-11-25"), portalAvailable: true)
    /// A new sign-up's personal workspace while plans can't be bought (billing off or not set up; audit AB-4).
    static let billingNothingToBuy = ParaAirCloudBilling(provider: .stripe, status: .none)

    static let fixtureDrives = [
        ParaAirCloudDrive(id: "3f0c2a7e-6b1d-4e0a-9c2f-1d2e3f4a5b6c", workspaceId: fixtureWorkspaceID, name: "ParaAir Cloud",
                          role: "owner", writable: true, chunkSize: 4_194_304, createdAt: Date(timeIntervalSince1970: 1_791_547_200)),
        ParaAirCloudDrive(id: "8d2b4f61-0c3a-4e7b-9a15-6f2e8c1d0b97", workspaceId: fixtureWorkspaceID, name: "Client Footage",
                          role: "owner", writable: true, chunkSize: 4_194_304, createdAt: Date(timeIntervalSince1970: 1_788_000_000)),
    ]

    /// Storage Settings with ParaAir Cloud signed out, signed in, choosing a drive and with
    /// usage unavailable. Account records are real files in a temporary folder; tokens stay
    /// in memory and the summary loader returns fixtures.
    @MainActor
    static func renderCloudStorage(output: URL) throws -> [String] {
        var failures: [String] = []
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-cloud-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral,
                                                  cloudPolicy: .init(allowsLoopbackHTTP: false))
        func model(_ root: URL, summary: Result<ParaAirCloudMe, Error>) -> CloudAccountModel {
            CloudAccountModel(stateRoot: root, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                              summaryLoader: { _ in (try summary.get(), fixtureWorkspaceID) },
                              uploader: { _, _ in UploadActivity() },
                              driveLister: { _, _ in (fixtureDrives, try summary.get()) },
                              membersService: MembersBox(fixtureMembers()).service, deletionService: DeletionBox(nil).service)
        }
        func signedIn(_ name: String, drive: Bool) throws -> URL {
            try seedSignedIn(base.appendingPathComponent(name, isDirectory: true), vault: vault, drive: drive)
        }
        let size = CGSize(width: 760, height: 560)

        let signedOutRoot = base.appendingPathComponent("signed-out", isDirectory: true)
        let signedOut = model(signedOutRoot, summary: .success(fixtureMe(stored: 0)))
        if signedOut.phase != .signedOut { failures.append("a configured build without an account is signed out") }
        try render(SettingsView(stateRoot: signedOutRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: signedOut), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-signed-out-light.png"))

        let readyRoot = try signedIn("signed-in", drive: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let ready = model(readyRoot, summary: .success(fixtureMe(stored: 212_000_000_000)))
            ready.reloadSummary()
            settle { ready.summaryState == .loaded }
            if ready.summaryState != .loaded || ready.hasDrive == false { failures.append("signed-in fixture loads its summary and drive") }
            try render(SettingsView(stateRoot: readyRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: ready), size: size,
                       appearance: appearance, to: output.appendingPathComponent("storage-cloud-signed-in-\(suffix(appearance)).png"))
        }

        let chooseRoot = try signedIn("choose", drive: false)
        let choosing = model(chooseRoot, summary: .success(fixtureMe(stored: 212_000_000_000)))
        choosing.chooseDrive()
        settle { if case .choosingDrive = choosing.phase { return true } else { return false } }
        if case .choosingDrive(let drives) = choosing.phase, drives.count == 2 {} else {
            failures.append("Create Drive… lists the account's drives")
        }
        try render(SettingsView(stateRoot: chooseRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: choosing), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-choose-drive-light.png"))

        let throttledRoot = try signedIn("throttled", drive: true)
        let throttled = model(throttledRoot, summary: .success(fixtureMe(stored: 640_000_000_000, transfer: 3_000_000_000_000,
                                                                         throttled: true)))
        throttled.reloadSummary()
        settle { throttled.summaryState == .loaded }
        try render(SettingsView(stateRoot: throttledRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: throttled), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-throttled-light.png"))

        // A real loopback PKCE listener; the sign-in link is shown but never opened or fetched.
        let signingRoot = base.appendingPathComponent("signing-in", isDirectory: true)
        let signing = model(signingRoot, summary: .success(fixtureMe(stored: 0)))
        signing.openDefaultBrowserAutomatically = false
        signing.signIn()
        settle { signing.authorizationURL != nil }
        if signing.phase != .signingIn || signing.authorizationURL == nil { failures.append("sign-in shows the browser link while waiting") }
        try render(SettingsView(stateRoot: signingRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: signing), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-signing-in-light.png"))
        signing.cancelSignIn()

        // The same from setup's own window: it shows the sign-in, starting one doesn't end it, and closing the window does.
        let setupRoot = base.appendingPathComponent("setup-sign-in", isDirectory: true)
        let setupAccount = model(setupRoot, summary: .success(fixtureMe(stored: 0)))
        setupAccount.openDefaultBrowserAutomatically = false
        let first = Dictionary(uniqueKeysWithValues: homeScenarios)["1-first-run"]!
        let setup = DriveHomeContent(input: first, details: details(for: first), actions: HomeActions(),
                                     cloud: SetupCloud(account: setupAccount, driveReady: { _ in }, chosen: true), skipsWelcome: true)
        try render(setup, size: CGSize(width: 440, height: 580), appearance: .aqua, to: output.appendingPathComponent("home-setup-sign-in-light.png"))
        let setupWindow = host(setup)
        setupAccount.signIn(from: .setup)
        settle { setupAccount.authorizationURL != nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        if setupAccount.phase != .signingIn { failures.append("setup keeps a sign-in it started: \(setupAccount.phase)") }
        // Closing Settings, on any page, leaves a sign-in setup started alone.
        let settingsWindow = host(SettingsView(stateRoot: setupRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: setupAccount))
        settingsWindow.contentView = nil; settingsWindow.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        if setupAccount.phase != .signingIn { failures.append("closing Settings doesn't end a sign-in setup started: \(setupAccount.phase)") }
        setupWindow.contentView = nil; setupWindow.close()
        settle { setupAccount.phase != .signingIn }
        if setupAccount.phase == .signingIn { failures.append("closing setup ends its sign-in") }

        // This build refuses loopback HTTP, so sign-in fails before any request.
        let refusedRoot = base.appendingPathComponent("refused", isDirectory: true)
        let refused = CloudAccountModel(stateRoot: refusedRoot, dependencies: dependencies,
                                        baseURL: { _ in URL(string: "http://127.0.0.1:8787")! })
        refused.signIn()
        settle { if case .failed = refused.phase { return true } else { return false } }
        if case .failed = refused.phase {} else { failures.append("a refused service address fails sign-in") }
        try render(DriveHomeContent(input: first, details: details(for: first), actions: HomeActions(),
                                    cloud: SetupCloud(account: refused, driveReady: { _ in }, chosen: true), skipsWelcome: true),
                   size: CGSize(width: 440, height: 580), appearance: .aqua, to: output.appendingPathComponent("home-setup-sign-in-failed-light.png"))
        try render(SettingsView(stateRoot: refusedRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: refused), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-sign-in-failed-light.png"))

        let unavailableRoot = try signedIn("unavailable", drive: true)
        let unavailable = model(unavailableRoot, summary: .failure(DriveError(ENETDOWN, "offline", disposition: .attemptNotDispatched)))
        unavailable.reloadSummary()
        settle { unavailable.summaryState == .failed }
        if unavailable.summaryState != .failed { failures.append("a failing summary loader ends in the failed state") }
        try render(SettingsView(stateRoot: unavailableRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: unavailable), size: size,
                   appearance: .aqua, to: output.appendingPathComponent("storage-cloud-usage-unavailable-light.png"))
        settle { unavailable.summaryState == .failed }
        if unavailable.summaryState != .failed { failures.append("usage stays unavailable after Storage Settings appears") }
        return failures
    }

    /// A state folder signed in to the fixture account; tokens stay in `vault`.
    static func seedSignedIn(_ root: URL, vault: MemoryVault, drive: Bool, workspaceID: String? = nil) throws -> URL {
        let account = CloudAccount(id: UUID().uuidString.lowercased(), issuer: fixtureIssuer.absoluteString,
                                   userID: fixtureUserID, email: fixtureEmail)
        try CloudAccountStore(root: root).signIn(account, tokens: OAuthTokens(
            accessToken: "fixture", refreshToken: "fixture-refresh", expiresAt: Date().addingTimeInterval(3600)), vault: vault)
        if drive {
            try ProfileStore(root: root).save(DriveProfile(name: "ParaAir-Cloud", backend: .paraairCloud, blockSize: 4_194_304,
                                                           displayName: "ParaAir Cloud", cloudIssuer: fixtureIssuer.absoluteString,
                                                           cloudAccountID: account.id, cloudDriveID: fixtureDrives[0].id,
                                                           cloudWorkspaceID: workspaceID))
        }
        return root
    }

    /// Sign-out ejects the account's drives first and waits while one is in use; it then signs the account out in every
    /// folder sharing its sign-in and tells the app, which takes idle signed-out folders off the Drives list.
    @MainActor
    static func checkSignOutDrives() throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("sign-out: " + message) } }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-signout-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral, cloudPolicy: .init(allowsLoopbackHTTP: false))
        let first = try seedSignedIn(base.appendingPathComponent("first", isDirectory: true), vault: vault, drive: true)
        let account = try XCTUnwrapAccount(first)
        // A second folder holding one more drive of the same sign-in (CloudAccountStore.share), as the paraair CLI makes.
        let second = base.appendingPathComponent("second", isDirectory: true)
        try CloudAccountStore(root: second).share(account, vault: vault)
        try ProfileStore(root: second).save(DriveProfile(name: "ParaOS-B", backend: .paraairCloud, blockSize: 4_194_304, displayName: "ParaOS-B",
                                                         cloudIssuer: fixtureIssuer.absoluteString, cloudAccountID: account.id,
                                                         cloudDriveID: fixtureDrives[1].id))
        let model = CloudAccountModel(stateRoot: first, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                                      summaryLoader: { _ in (fixtureMe(stored: 0), fixtureWorkspaceID) }, uploader: { _, _ in UploadActivity() },
                                      driveLister: { _, _ in (fixtureDrives, fixtureMe(stored: 0)) },
                                      membersService: MembersBox(fixtureMembers()).service, deletionService: DeletionBox(nil).service)
        // A third copy in a Cloud Drives folder the app hasn't learned (connect --new-state-folder).
        let unlearned = base.appendingPathComponent("unlearned", isDirectory: true)
        try CloudAccountStore(root: unlearned).share(account, vault: vault)
        model.knownStateRoots = { [first, second] }
        model.extraStateRoots = { [unlearned] }
        var ejected: [String] = [], told: [String] = []
        model.ejectAccountDrives = { id in ejected.append(id); return ["ParaOS"] }
        model.signOutFinished = { id, signedOut in told.append("\(id):\(signedOut)") }
        settle { model.signedInAccount != nil }
        model.signOut(uploadFirst: false)
        settle { !model.isBusy && model.message != nil }
        expect(ejected == [account.id], "the account's drives are ejected before signing out")
        expect(model.signedInAccount?.id == account.id && model.phase == .signedIn(account), "a drive in use keeps the account signed in")
        expect(model.message == "“ParaOS” is in use, so you’re still signed in. Close the files open on it, then sign out again.",
               "a drive in use is named: \(model.message ?? "nil")")
        expect((try? CloudAccountStore(root: first).load(account.id).state) == .signedIn, "nothing is signed out while a drive is in use")
        expect(told == ["\(account.id):false"], "the app hears the account is still signed in, so mounts may start again")
        expect(CloudAccountModel.busyMessage(["ParaOS", "ParaOS-B"])
               == "“ParaOS” and “ParaOS-B” are in use, so you’re still signed in. Close the files open on them, then sign out again.", "two busy drives")

        model.ejectAccountDrives = { id in ejected.append(id); return [] }
        model.signOut(uploadFirst: false)
        settle { model.phase == .signedOut }
        expect(model.phase == .signedOut, "with its drives ejected the account signs out")
        expect((try? CloudAccountStore(root: first).load(account.id).state) == .signedOut, "the selected folder says signed out")
        expect((try? CloudAccountStore(root: second).load(account.id).state) == .signedOut, "the other folder sharing the sign-in says signed out too")
        expect((try? CloudAccountStore(root: unlearned).load(account.id).state) == .signedOut, "so does a Cloud Drives folder the app hasn't learned")
        expect(told == ["\(account.id):false", "\(account.id):true"], "the app is told, to tidy the Drives list")
        expect(model.message == nil, "a clean sign-out says nothing more")
        expect(CloudAccountModel.copiesMessage([second]).hasPrefix("You’re signed out, but 1 other folder of this account still says signed in."),
               "a copy that couldn't be updated is reported")

        // Which folders may leave the list: signed out, unmounted, nothing to upload, only ParaAir Cloud drives.
        let none: (String, [URL]) -> Int? = { _, _ in 0 }
        expect(SignedOutFolders.idle(second, accountID: account.id, mountedRoots: [], pending: none), "an idle signed-out folder leaves the list")
        expect(SignedOutFolders.idle(second, accountID: nil, mountedRoots: [], pending: none), "any signed-out account's idle folder, after switching")
        expect(!SignedOutFolders.idle(second, accountID: "another-account", mountedRoots: [], pending: none), "another account's sign-out leaves it")
        expect(!SignedOutFolders.idle(second, accountID: account.id, mountedRoots: [], pending: { _, _ in 2 }), "files waiting to upload keep it listed")
        expect(!SignedOutFolders.idle(second, accountID: account.id, mountedRoots: [], pending: { _, _ in nil }), "an unreadable count keeps it listed")
        let secondPath = second.standardizedFileURL.resolvingSymlinksInPath().path
        expect(!SignedOutFolders.idle(second, accountID: account.id, mountedRoots: [secondPath], pending: none), "a drive mounted from it keeps it listed")
        // A saved mount point that another account's drive now uses says nothing about this folder.
        var stale = try ProfileStore(root: second).list()[0]
        stale.mountPoint = "/Volumes/ParaOS-B"
        try ProfileStore(root: second).save(stale, overwrite: true)
        expect(SignedOutFolders.idle(second, accountID: account.id, mountedRoots: ["/somewhere/else"], pending: none),
               "a drive mounted from another folder at its old mount point doesn't keep it listed")
        let signedIn = try seedSignedIn(base.appendingPathComponent("still-signed-in", isDirectory: true), vault: vault, drive: true)
        expect(!SignedOutFolders.idle(signedIn, accountID: nil, mountedRoots: [], pending: none), "a signed-in folder stays listed")

        // Which mounts are a folder's drives (sign-out's eject, Remove from List): the folder the mount came from decides.
        expect(SignedOutFolders.stateRoot(fromMountSource: URL(fileURLWithPath: second.path).absoluteString) == secondPath, "a file URL source")
        expect(SignedOutFolders.stateRoot(fromMountSource: second.path) == secondPath, "a plain path source")
        expect(SignedOutFolders.stateRoot(fromMountSource: "streamdrive") == nil, "a source naming no folder")
        let table: [(path: String, stateRoot: String?)] = [
            ("/Volumes/ParaOS-B", secondPath),
            ("/Volumes/Elsewhere", "/Users/other/Cloud Drives/x"),
            ("/Volumes/Unknown", nil),
            ("/Volumes/Other Unknown", nil),
        ]
        expect(SignedOutFolders.mounts(of: second, savedMountPoints: ["/Volumes/Unknown"], in: table) == ["/Volumes/ParaOS-B", "/Volumes/Unknown"],
               "its own mount, and one naming no folder at its saved mount point")
        let reused: [(path: String, stateRoot: String?)] = [("/Volumes/ParaOS-B", "/Users/other/Cloud Drives/x")]
        expect(SignedOutFolders.mounts(of: second, savedMountPoints: ["/Volumes/ParaOS-B"], in: reused).isEmpty,
               "another account's drive at its old mount point isn't its drive")
        return failures
    }

    /// The one account seedSignedIn saved in `root`.
    static func XCTUnwrapAccount(_ root: URL) throws -> CloudAccount {
        guard let account = CloudAccountStore(root: root).list().accounts.first else { throw DriveError(ENOENT, "no seeded account") }
        return account
    }

    /// Runs the main run loop until `done` or five seconds.
    @MainActor
    static func settle(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    // MARK: Team members

    /// A team's members as `viewer` sees them: Maya (the fixture account) has that role; Jonas is the other owner or an
    /// admin; Priya hasn't signed in yet; Tomas only reads.
    static func fixtureMembers(seats: Int = 5, viewer: ParaAirCloudMemberRole = .owner) -> ParaAirCloudMemberList {
        let members = [
            ParaAirCloudWorkspaceMember(userId: fixtureUserID, email: fixtureEmail, role: viewer.rawValue,
                                        addedAt: "2026-10-01T09:00:00Z", status: "active"),
            ParaAirCloudWorkspaceMember(userId: "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YE", email: "jonas@example.com",
                                        role: viewer == .owner ? "admin" : "owner", addedAt: "2026-10-01T09:05:00Z", status: "active"),
            ParaAirCloudWorkspaceMember(userId: "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YF", email: "priya@example.com", role: "member",
                                        addedAt: "2026-11-20T14:00:00Z", status: "invited"),
            ParaAirCloudWorkspaceMember(userId: "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YG", email: "tomas@example.com", role: "viewer",
                                        addedAt: "2026-11-02T10:30:00Z", status: "active"),
        ]
        return ParaAirCloudMemberList(workspace: .init(id: fixtureWorkspaceID, name: "Studio", kind: "team", plan: "team", seats: seats,
                                                       seatsUsed: members.count), members: members)
    }

    /// Storage Settings' Members section for owners, admins and everyone else, and the model's rules: adds and removals
    /// are sent once, an uncertain answer reloads the list and says to check it, a full billed Team asks before it buys a
    /// seat. The fixture service records every call; nothing reaches a network.
    @MainActor
    static func renderMembers(output: URL) throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("members: " + message) } }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-members-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral,
                                                  cloudPolicy: .init(allowsLoopbackHTTP: false))
        let size = CGSize(width: 760, height: 760)
        let timeout = DriveError(ETIMEDOUT, "ParaAir Cloud did not respond in time. The address may have been added: check members list",
                                 disposition: .ambiguous)
        func loaded(_ members: CloudMembersModel) -> Bool { if case .loaded = members.list { return true } else { return false } }
        func model(_ name: String, _ me: ParaAirCloudMe, _ box: MembersBox) throws -> CloudAccountModel {
            let root = try seedSignedIn(base.appendingPathComponent(name, isDirectory: true), vault: vault, drive: true,
                                        workspaceID: fixtureWorkspaceID)
            let cloud = CloudAccountModel(stateRoot: root, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                                          summaryLoader: { _ in (me, fixtureWorkspaceID) }, uploader: { _, _ in UploadActivity() },
                                          driveLister: { _, _ in (fixtureDrives, me) }, membersService: box.service,
                                          deletionService: DeletionBox(nil).service)
            cloud.reloadSummary()
            settle { cloud.summaryState == .loaded }
            if let workspace = cloud.workspace, let account = cloud.signedInAccount {
                cloud.members.show(workspace: workspace, account: account)
            } else {
                failures.append("members: \(name) resolves the drive's team workspace")
            }
            settle { !cloud.members.refreshing }
            return cloud
        }
        func snap(_ cloud: CloudAccountModel, _ name: String, _ appearances: [NSAppearance.Name] = [.aqua]) throws {
            for appearance in appearances {
                try render(SettingsView(stateRoot: cloud.stateRoot, pageRequest: .constant(.members), vault: MemoryVault(), cloudAccount: cloud), size: size,
                           appearance: appearance, to: output.appendingPathComponent("storage-members-\(name)-\(suffix(appearance)).png"))
            }
        }
        func done(_ members: CloudMembersModel) { settle { members.work == nil && !members.refreshing } }
        let team = fixtureMe(stored: 1_240_000_000_000, kind: "team", seats: 5)

        // Seats, as the list reports them.
        expect(CloudSeatPresentation.make(seats: 5, used: 4, billedTeam: false)
               == .init(line: "4 of 5 seats used", fraction: 0.8, full: false, invitationBuysSeat: false, notice: nil), "a free seat")
        let fullFree = CloudSeatPresentation.make(seats: 4, used: 4, billedTeam: false)
        expect(fullFree.full && !fullFree.invitationBuysSeat && fullFree.notice != nil, "a full workspace without billing refuses")
        expect(CloudSeatPresentation.make(seats: 4, used: 4, billedTeam: true).invitationBuysSeat, "a full billed Team buys a seat")
        expect(CloudSeatPresentation.make(seats: 1, used: 1, billedTeam: false).line == "1 of 1 seat used", "one seat reads singular")
        expect(CloudSeatPresentation.isBilledTeam(billingPastDue) && !CloudSeatPresentation.isBilledTeam(billingActive)
               && !CloudSeatPresentation.isBilledTeam(nil), "only a live Team subscription grows by a seat")
        expect(CloudMemberText.validEmail(" a@b.example ") == "a@b.example" && CloudMemberText.validEmail("a b@c") == nil
               && CloudMemberText.validEmail("@b") == nil && CloudMemberText.validEmail("a@") == nil
               && CloudMemberText.validEmail("a@b@c") == nil, "addresses are checked before sending")

        // An owner: every role but their own can change; only owners make owners.
        let ownerBox = MembersBox(fixtureMembers())
        let owner = try model("owner", team, ownerBox)
        let ownerRules = owner.members.rules
        let rows = owner.members.members?.members ?? []
        expect(rows.count == 4 && ownerBox.count(.list) == 1, "an owner's list loads once")
        expect(ownerRules.canManage && ownerRules.inviteRoles.contains(.owner), "owners may invite owners")
        expect(rows.first.map(ownerRules.roleChoices(for:))?.isEmpty == true && rows.first.map(ownerRules.canRemove) == false,
               "your own row can't be changed or removed here")
        expect(ownerRules.roleChoices(for: rows[1]) == [.owner, .admin, .member, .viewer] && ownerRules.canRemove(rows[1]),
               "an owner changes and removes an admin")
        expect(CloudMemberText.sorted(rows).map(\.role) == ["owner", "admin", "member", "viewer"], "owners first, viewers last")
        expect(CloudMemberText.detail(rows[2], you: false) == "Hasn’t signed in yet" && CloudMemberText.detail(rows[0], you: true) == "You",
               "rows say who you are and who hasn't signed in")
        try snap(owner, "owner", [.aqua, .darkAqua])

        // Invite: sent once, with the role and the email choice; the list reloads.
        owner.members.email = "lena@example.com"; owner.members.inviteRole = .viewer; owner.members.notify = true
        expect(owner.members.canInvite, "a valid address with a free seat can be invited")
        owner.members.invite()
        done(owner.members)
        expect(ownerBox.count(.add("lena@example.com", .viewer, true)) == 1 && ownerBox.count(.list) == 2, "an invitation is sent once, then the list reloads")
        expect(owner.members.outcome == .init(text: "Added lena@example.com as viewer. ParaAir Cloud emailed them an invitation.", problem: false)
               && owner.members.email.isEmpty, "a sent invitation says whether ParaAir Cloud emailed them")
        expect(owner.members.seats?.full == true && !owner.members.canInvite, "the fifth member fills the last free seat")
        try snap(owner, "full")

        // Role change and removal of someone else.
        let admin = rows[1]
        owner.members.change(admin, to: .member)
        done(owner.members)
        expect(ownerBox.count(.role(admin.userId, .member)) == 1, "a role change names the member by user id")
        expect(owner.members.outcome?.text == "jonas@example.com is now a member.", "a role change says what changed")
        owner.members.requestRemoval(admin)
        expect(owner.members.pendingRemoval == admin && ownerBox.count(.remove(admin.userId)) == 0, "Remove… asks first")
        owner.members.confirmRemoval()
        done(owner.members)
        expect(ownerBox.count(.remove(admin.userId)) == 1 && owner.members.members?.members.contains(admin) == false, "a confirmed removal is sent once")

        // Uncertain answers: sent once, reloaded, and the message says to check the list.
        let uncertainBox = MembersBox(fixtureMembers())
        uncertainBox.addFailure = timeout; uncertainBox.removeFailure = timeout
        let uncertain = try model("uncertain", team, uncertainBox)
        uncertain.members.email = "sam@example.com"
        uncertain.members.invite()
        done(uncertain.members)
        expect(uncertainBox.count(.add("sam@example.com", .member, true)) == 1, "an invitation whose answer was lost is not sent again")
        expect(uncertainBox.count(.list) == 2 && uncertain.members.outcome == .init(text: CloudMembersModel.uncertainAdd, problem: true),
               "a lost answer reloads the list and says to check it")
        expect(uncertain.members.email == "sam@example.com", "the address stays for a second try after checking")
        try snap(uncertain, "uncertain")
        let viewer = uncertain.members.members!.members[3]
        uncertain.members.requestRemoval(viewer); uncertain.members.confirmRemoval()
        done(uncertain.members)
        expect(uncertainBox.count(.remove(viewer.userId)) == 1 && uncertain.members.outcome?.text == CloudMembersModel.uncertainRemove,
               "a removal whose answer was lost is not sent again and says to check the list")
        // A refusal the service answered before changing anything keeps its own words.
        uncertainBox.addFailure = DriveError(EBUSY, "The workspace has no free seat. An owner can add seats to its plan",
                                             disposition: .attemptNotDispatched)
        uncertain.members.invite()
        done(uncertain.members)
        expect(uncertain.members.outcome?.text == "The workspace has no free seat. An owner can add seats to its plan.", "a refusal says why")

        // An admin: owners can't be changed or removed, and no owner can be made.
        let adminBox = MembersBox(fixtureMembers(viewer: .admin))
        let asAdmin = try model("admin", fixtureMe(stored: 1_240_000_000_000, kind: "team", role: "admin", seats: 5), adminBox)
        let adminRules = asAdmin.members.rules
        let adminRows = asAdmin.members.members?.members ?? []
        expect(adminRows.count == 4 && adminRules.roleChoices(for: adminRows[1]).isEmpty && !adminRules.canRemove(adminRows[1]),
               "admins can't change or remove an owner")
        expect(!adminRules.inviteRoles.contains(.owner) && adminRules.roleChoices(for: adminRows[3]) == [.admin, .member, .viewer],
               "admins can't make owners")
        try snap(asAdmin, "admin")

        // A member or viewer: nothing is asked of the service.
        let memberBox = MembersBox(fixtureMembers(viewer: .member))
        let asMember = try model("member", fixtureMe(stored: 1_240_000_000_000, kind: "team", role: "member", seats: 5), memberBox)
        expect(!asMember.members.rules.canManage && memberBox.count(.list) == 0 && asMember.members.list == .idle,
               "members and viewers don't list members")
        try snap(asMember, "member")

        // A full billed Team: inviting asks before it buys a seat.
        let billedBox = MembersBox(fixtureMembers(seats: 4))
        let billed = try model("billed", fixtureMe(stored: 1_240_000_000_000, billing: billingPastDue, kind: "team", seats: 4), billedBox)
        expect(billed.members.seats?.invitationBuysSeat == true, "a full billed Team says an invitation adds a paid seat")
        billed.members.email = "lena@example.com"
        billed.members.invite()
        expect(billed.members.seatPurchaseRequested && billedBox.count(.add("lena@example.com", .member, true)) == 0,
               "a paid seat is confirmed before anything is sent")
        try snap(billed, "billed-full")
        billed.members.invite(seatConfirmed: true)
        done(billed.members)
        expect(billedBox.count(.add("lena@example.com", .member, true)) == 1, "a confirmed seat sends the invitation once")

        // A full workspace without billing refuses before sending.
        let fullBox = MembersBox(fixtureMembers(seats: 4))
        let full = try model("full-free", team, fullBox)
        full.members.email = "lena@example.com"
        full.members.invite()
        expect(!full.members.canInvite && fullBox.count(.add("lena@example.com", .member, true)) == 0, "no seat, no invitation")

        // A list that can't load says so, with Retry; signing out forgets it.
        let failingBox = MembersBox(fixtureMembers())
        failingBox.listFailure = DriveError(ENETDOWN, "This Mac is offline", disposition: .attemptNotDispatched)
        let failing = try model("failing", team, failingBox)
        settle { if case .failed = failing.members.list { return true } else { return false } }
        expect(failing.members.list == .failed("This Mac is offline."), "a list that can't load says why")
        try snap(failing, "failed")
        // Seats decide whether an invitation buys one, so none starts on seat counts from before the last change.
        let raceBox = MembersBox(fixtureMembers())
        raceBox.listDelay = 0.4
        let race = try model("race", team, raceBox)
        race.members.email = "lena@example.com"
        race.members.invite()
        settle { race.members.work == nil }
        race.members.email = "sam@example.com"
        expect(race.members.refreshing && !race.members.canInvite, "no invitation while the list reloads after one")
        race.members.invite()
        done(race.members)
        expect(raceBox.count(.add("sam@example.com", .member, true)) == 0, "the invitation typed during the reload wasn't sent")
        expect(race.members.seats?.full == true && !race.members.canInvite, "the reloaded list shows the last seat taken")
        // A slow Refresh reads the list before a role change; the change's own reload answers first. The older answer
        // arrives last and must not put the old role back.
        let readsBefore = raceBox.count(.list)
        race.members.reload()
        settle { raceBox.count(.list) > readsBefore }
        raceBox.listDelay = 0
        let jonas = race.members.members!.members[1]
        race.members.change(jonas, to: .viewer)
        settle { race.members.work == nil }
        settle { raceBox.count(.list) >= 5 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        done(race.members)
        expect(race.members.members?.members.first { $0.userId == jonas.userId }?.role == "viewer",
               "an older list read that returns late doesn't undo a change")

        // A refresh that fails after a change keeps the list and the change's message.
        failingBox.listFailure = nil
        failing.members.reload()
        done(failing.members)
        failing.members.email = "lena@example.com"
        failingBox.listFailure = DriveError(ENETDOWN, "This Mac is offline", disposition: .attemptNotDispatched)
        failing.members.invite()
        done(failing.members)
        expect(failing.members.members != nil && failing.members.outcome?.problem == false
               && failing.members.refreshError == "The list couldn’t be refreshed: This Mac is offline.",
               "a failed refresh after an invitation keeps both the list and the result")
        failing.members.email = "sam@example.com"
        expect(!failing.members.canInvite, "after a failed refresh, Refresh comes before the next invitation")
        owner.members.hide()
        expect(owner.members.list == .idle && owner.members.workspace == nil, "signing out forgets the list")
        return failures
    }

    // MARK: Agent logins

    static let fixtureAgentToken = "pcs_cred_01J9ZX5Q4WJ3M8K2V7N6R1T0ZA.Qm9vS2VlcGVyLWZpeHR1cmUtdG9rZW4tbm90LXJlYWwx"

    /// A workspace's agent logins: one writing to Finance, one that only adds to the Inbox, one with no folder yet and
    /// one revoked.
    static func fixtureAgentCredentials() -> [ParaAirCloudServiceCredential] {
        [ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YA", name: "Finance collector", createdAt: "2026-12-01T09:00:00.000Z",
                                       createdBy: fixtureEmail, lastUsedAt: "2026-12-15T18:20:00.000Z", revokedAt: nil),
         ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YB", name: "Inbox sorter", createdAt: "2026-12-10T11:00:00.000Z",
                                       createdBy: fixtureEmail, lastUsedAt: nil, revokedAt: nil),
         ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YC", name: "Research bot", createdAt: "2026-11-20T15:00:00.000Z",
                                       createdBy: "jonas@example.com", lastUsedAt: nil, revokedAt: nil),
         ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YD", name: "Old importer", createdAt: "2026-10-02T08:00:00.000Z",
                                       createdBy: fixtureEmail, lastUsedAt: "2026-11-30T07:00:00.000Z", revokedAt: "2026-12-05T10:00:00.000Z")]
    }

    static func fixtureAgentRules() -> [ParaAirCloudAccessRule] {
        [ParaAirCloudAccessRule(credential: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YA", name: "Finance collector", path: "/Admin/Finance",
                                access: "write", updatedAt: "2026-12-01T09:01:00.000Z"),
         ParaAirCloudAccessRule(credential: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YB", name: "Inbox sorter", path: "/Inbox",
                                access: "create", updatedAt: "2026-12-10T11:01:00.000Z"),
         ParaAirCloudAccessRule(role: "members", path: "/", access: "write", updatedAt: "2026-10-01T09:00:00.000Z")]
    }

    /// Settings' Agent Logins page and its sheet for owners, admins and everyone else, and the model's rules: a new
    /// login is sent once and its token shown once, never printed and forgotten when the sheet closes; an uncertain
    /// answer reloads the list and says to check it; revoking asks first. The fixture service records every call;
    /// nothing reaches a network.
    @MainActor
    static func renderAgentLogins(output: URL) throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("agent logins: " + message) } }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-agents-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral,
                                                  cloudPolicy: .init(allowsLoopbackHTTP: false))
        let size = CGSize(width: 760, height: 760)
        let timeout = DriveError(ETIMEDOUT, "ParaAir Cloud did not respond in time", disposition: .ambiguous)
        final class Copies { var values: [String] = [] }
        let copies = Copies()
        func model(_ name: String, _ me: ParaAirCloudMe, _ box: AgentLoginsBox, drive: Bool = true) throws -> CloudAccountModel {
            let root = try seedSignedIn(base.appendingPathComponent(name, isDirectory: true), vault: vault, drive: drive,
                                        workspaceID: drive ? fixtureWorkspaceID : nil)
            let cloud = CloudAccountModel(stateRoot: root, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                                          summaryLoader: { _ in (me, fixtureWorkspaceID) }, uploader: { _, _ in UploadActivity() },
                                          driveLister: { _, _ in (fixtureDrives, me) }, membersService: MembersBox(fixtureMembers()).service,
                                          deletionService: DeletionBox(nil).service, agentLoginsService: box.service)
            cloud.reloadSummary()
            settle { cloud.summaryState == .loaded }
            if let workspace = cloud.workspace, let account = cloud.signedInAccount {
                cloud.agentLogins.show(workspace: workspace, account: account, driveID: cloud.cloudDriveID)
            } else {
                failures.append("agent logins: \(name) resolves the drive's workspace")
            }
            settle { !cloud.agentLogins.refreshing }
            return cloud
        }
        // The page as Settings shows it, and the sheet on its own (an offscreen capture has no sheet window).
        func snap(_ cloud: CloudAccountModel, _ name: String, _ appearances: [NSAppearance.Name] = [.aqua]) throws {
            for appearance in appearances {
                try render(SettingsView(stateRoot: cloud.stateRoot, pageRequest: .constant(.agents), vault: MemoryVault(), cloudAccount: cloud),
                           size: size, appearance: appearance, to: output.appendingPathComponent("settings-agents-\(name)-\(suffix(appearance)).png"))
            }
        }
        func sheet(_ cloud: CloudAccountModel, _ name: String, _ appearances: [NSAppearance.Name] = [.aqua]) throws {
            for appearance in appearances {
                try render(CloudAgentLoginSheet(model: cloud.agentLogins), size: nil, appearance: appearance,
                           to: output.appendingPathComponent("settings-agents-sheet-\(name)-\(suffix(appearance)).png"))
            }
        }
        func done(_ logins: CloudAgentLoginsModel) { settle { logins.work == nil && !logins.refreshing } }
        func browsed(_ logins: CloudAgentLoginsModel) { settle { if case .loaded = logins.folders { return true } else { return false } } }
        let personal = fixtureMe(stored: 212_000_000_000)

        // Who sees the page: owners and admins of any workspace.
        func workspace(_ role: String, _ kind: String = "personal") -> ParaAirCloudMe.Workspace {
            fixtureMe(stored: 1, kind: kind, role: role).workspaces[0]
        }
        expect(CloudAgentLoginsModel.canManage(workspace("owner")) && CloudAgentLoginsModel.canManage(workspace("admin", "team"))
               && !CloudAgentLoginsModel.canManage(workspace("member", "team")) && !CloudAgentLoginsModel.canManage(workspace("viewer", "team"))
               && !CloudAgentLoginsModel.canManage(nil), "owners and admins manage agent logins, members and viewers don't")
        expect(SettingsPage.agents.title == "Agent Logins", "the page's name")

        // An owner's list: active logins newest first with their folders, revoked ones apart.
        let ownerBox = AgentLoginsBox()
        let owner = try model("owner", personal, ownerBox)
        let logins = owner.agentLogins
        logins.copy = { copies.values.append($0) }
        expect(ownerBox.count(.credentials) == 1 && ownerBox.count(.rules) == 1, "the list and the drive's rules load once")
        expect(logins.logins?.map(\.credential.name) == ["Inbox sorter", "Finance collector", "Research bot", "Old importer"],
               "active logins newest first, then revoked")
        expect(logins.logins.map { $0.map(CloudAgentLoginText.folders) } == [["Add files · /Inbox"], ["Full write · /Admin/Finance"], [], []],
               "each login lists its own folders and nothing else")
        expect(CloudAgentLoginText.detail(fixtureAgentCredentials()[1]).hasSuffix("Never used")
               && CloudAgentLoginText.detail(fixtureAgentCredentials()[3]).hasPrefix("Revoked "), "rows say when made, used and revoked")
        expect(logins.activeCount == 3 && logins.canStartNew, "a new login can be made")
        try snap(owner, "owner", [.aqua, .darkAqua])

        // New login: name, folder, access; the folder browser lists folders only.
        logins.startNew()
        expect(logins.sheet == .new && logins.step == .form && !logins.canSubmit, "the sheet opens on an empty form")
        logins.name = "pcs_cred_01J9ZX5Q4WJ3M8K2V7N6R1T0ZA.x"
        expect(!logins.canSubmit, "a pasted token isn't taken as a name")
        logins.name = "Receipts agent"
        expect(logins.canSubmit, "a name, the whole drive and Read are enough")
        try sheet(owner, "new", [.aqua, .darkAqua])
        logins.chooseFolder()
        browsed(logins)
        expect(logins.folders == .loaded(["/Admin", "/Inbox", "/Reports"]), "the drive's top folders")
        try sheet(owner, "folder-top")
        logins.browse("/Admin")
        browsed(logins)
        expect(logins.folders == .loaded(["/Admin/Finance", "/Admin/Legal"]), "a folder's folders")
        try sheet(owner, "folder-admin")
        logins.browse("/Admin/Finance")
        browsed(logins)
        logins.useFolder()
        logins.level = .create
        expect(logins.step == .form && logins.folder == "/Admin/Finance", "the chosen folder fills the form")
        try sheet(owner, "new-filled")

        // Create: sent once, then the folder is given; the token shows once.
        logins.submit()
        done(logins)
        let made = ownerBox.madeIDs.last
        expect(ownerBox.count(.create("Receipts agent")) == 1, "a new login is sent once")
        expect(made.map { ownerBox.count(.grant($0, "/Admin/Finance", .create)) == 1 } == true, "its folder is given to the new credential id")
        expect(logins.step == .token && logins.reveal?.token == fixtureAgentToken && logins.reveal?.access.problem == false,
               "the token shows once the login has its folder")
        if let reveal = logins.reveal {
            expect(!String(describing: reveal).contains(reveal.token) && !String(reflecting: reveal).contains(reveal.token)
                   && !String(describing: Mirror(reflecting: reveal).children.map(\.value)).contains(reveal.token),
                   "printing or dumping the reveal leaves the token out")
        }
        expect(ownerBox.count(.credentials) == 2, "the list reloads after a new login")
        try sheet(owner, "token", [.aqua, .darkAqua])
        logins.copyToken()
        expect(copies.values == [fixtureAgentToken] && logins.reveal?.copied == true, "Copy puts the token on the pasteboard and says so")
        try sheet(owner, "token-copied")
        logins.closeSheet()
        expect(logins.reveal == nil && logins.sheet == nil && logins.name.isEmpty, "closing the sheet forgets the token")
        expect(logins.outcome == .init(text: "Made Receipts agent. It can read and add files in /Admin/Finance.", problem: false), "the page says what was made")
        expect(logins.logins?.first?.credential.name == "Receipts agent" && logins.logins?.first?.folders == [.init(path: "/Admin/Finance", access: .create)],
               "the new login heads the list with its folder")
        try snap(owner, "made")

        // Another folder for a login that has none.
        let research = fixtureAgentCredentials()[2]
        logins.startGrant(research)
        expect(logins.sheet == .grant(research) && logins.canSubmit, "Give Folder Access opens the form without a name")
        logins.chooseFolder(); browsed(logins); logins.browse("/Reports"); browsed(logins); logins.useFolder()
        logins.level = .read
        try sheet(owner, "grant")
        logins.submit()
        done(logins)
        expect(ownerBox.count(.grant(research.id, "/Reports", .read)) == 1 && logins.sheet == nil
               && logins.outcome?.text == "Research bot can read /Reports.", "a folder is given and the sheet closes")

        // Revoke asks first and is sent once.
        let inbox = fixtureAgentCredentials()[1]
        logins.requestRevoke(inbox)
        expect(logins.pendingRevoke == inbox && ownerBox.count(.revoke(inbox.id)) == 0, "Revoke… asks first")
        logins.confirmRevoke()
        done(logins)
        expect(ownerBox.count(.revoke(inbox.id)) == 1 && logins.logins?.first { $0.id == inbox.id }?.isActive == false,
               "a confirmed revocation is sent once and the login moves to Revoked")
        expect(logins.outcome?.text == "Revoked Inbox sorter. Its token no longer works, and its folder access is gone.", "revoking says what it did")
        try snap(owner, "revoked")

        // The folder couldn't be given: the login exists, so its token still shows, with the problem.
        let grantBox = AgentLoginsBox()
        grantBox.grantFailure = DriveError(EACCES, "ParaAir Cloud refused the request", disposition: .attemptNotDispatched)
        let grantFails = try model("grant-fails", personal, grantBox)
        grantFails.agentLogins.startNew(); grantFails.agentLogins.name = "Night agent"
        grantFails.agentLogins.submit()
        done(grantFails.agentLogins)
        expect(grantFails.agentLogins.reveal?.token == fixtureAgentToken && grantFails.agentLogins.reveal?.access.problem == true,
               "a login whose folder wasn't given still shows its token")
        try sheet(grantFails, "token-no-folder")

        // An uncertain answer: not sent again, the list reloads, the sheet says to check it.
        let uncertainBox = AgentLoginsBox()
        uncertainBox.createFailure = timeout
        let uncertain = try model("uncertain", personal, uncertainBox)
        uncertain.agentLogins.startNew(); uncertain.agentLogins.name = "Night agent"
        uncertain.agentLogins.submit()
        done(uncertain.agentLogins)
        expect(uncertainBox.count(.create("Night agent")) == 1 && uncertainBox.count(.credentials) == 2, "a lost answer isn't resent; the list reloads")
        expect(uncertain.agentLogins.sheetError == CloudAgentLoginsModel.uncertainCreate && uncertain.agentLogins.reveal == nil
               && uncertain.agentLogins.step == .form, "the sheet says the login may have been made")
        try sheet(uncertain, "uncertain")
        // The service's limit, in the page's words.
        uncertainBox.createFailure = DriveError(EBUSY, "This workspace already has 20 active service credentials. Revoke one first",
                                                disposition: .attemptNotDispatched)
        uncertain.agentLogins.submit()
        done(uncertain.agentLogins)
        expect(uncertain.agentLogins.sheetError == CloudAgentLoginsModel.limitReached, "the limit says to revoke one")

        // Twenty active logins: no new one.
        let fullBox = AgentLoginsBox(credentials: (0..<20).map { index in
            ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T" + String(format: "%03d", index), name: "Agent \(index + 1)",
                                          createdAt: "2026-12-01T09:00:00.000Z", createdBy: fixtureEmail, lastUsedAt: nil, revokedAt: nil)
        })
        let full = try model("full", personal, fullBox)
        expect(full.agentLogins.atLimit && !full.agentLogins.canStartNew, "twenty active logins are the most")
        full.agentLogins.startNew()
        expect(full.agentLogins.sheet == nil, "no sheet at the limit")

        // No logins yet; and a Mac without a ParaAir Cloud drive can list but not give folders.
        let empty = try model("empty", personal, AgentLoginsBox(credentials: [], rules: []))
        expect(empty.agentLogins.logins == [] && empty.agentLogins.canStartNew, "an empty list offers the first login")
        try snap(empty, "empty", [.aqua, .darkAqua])
        let noDriveBox = AgentLoginsBox()
        let noDrive = try model("no-drive", personal, noDriveBox, drive: false)
        expect(noDrive.cloudDriveID == nil && noDrive.agentLogins.logins?.count == 4 && noDriveBox.count(.rules) == 0
               && !noDrive.agentLogins.canStartNew, "without a drive the list shows and nothing new is made")
        try snap(noDrive, "no-drive")

        // An admin of a team manages them; a member is asked nothing.
        let admin = try model("admin", fixtureMe(stored: 1_240_000_000_000, kind: "team", role: "admin", seats: 5), AgentLoginsBox())
        expect(admin.agentLogins.canManage && admin.agentLogins.logins?.count == 4, "a team's admin manages its agent logins")
        let memberBox = AgentLoginsBox()
        let member = try model("member", fixtureMe(stored: 1_240_000_000_000, kind: "team", role: "member", seats: 5), memberBox)
        expect(!member.agentLogins.canManage && memberBox.count(.credentials) == 0 && member.agentLogins.list == .idle,
               "members and viewers don't list agent logins")

        // A list that can't load says so, with Retry.
        let failingBox = AgentLoginsBox()
        failingBox.listFailure = DriveError(ENETDOWN, "This Mac is offline", disposition: .attemptNotDispatched)
        let failing = try model("failing", personal, failingBox)
        expect(failing.agentLogins.list == .failed("This Mac is offline."), "a list that can't load says why")
        try snap(failing, "failed")

        // Signing out while a token is on screen forgets it.
        let late = try model("sign-out", personal, AgentLoginsBox())
        late.agentLogins.startNew(); late.agentLogins.name = "Night agent"; late.agentLogins.submit()
        done(late.agentLogins)
        expect(late.agentLogins.reveal != nil, "the token is on screen")
        late.agentLogins.hide()
        expect(late.agentLogins.reveal == nil && late.agentLogins.sheet == nil && late.agentLogins.list == .idle, "signing out forgets the token and list")
        return failures
    }

    // MARK: Account deletion

    static let deletionUTC = TimeZone(identifier: "UTC")!
    static func fixtureDeletion(scheduled: Bool = false, by: String = "user", blockers: [ParaAirCloudAccountDeletion.Blocker] = [])
        -> ParaAirCloudAccountDeletion {
        ParaAirCloudAccountDeletion(
            deletion: scheduled ? .init(state: "scheduled", requestedAt: day("2026-11-25").addingTimeInterval(8 * 3600),
                                        deleteAfter: day("2026-12-02").addingTimeInterval(8 * 3600), requestedBy: by) : nil,
            graceDays: 7,
            workspaces: [.init(id: fixtureWorkspaceID, name: "Personal", kind: "personal", role: "owner", action: "delete"),
                         .init(id: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD", name: "Studio", kind: "team", role: "admin", action: "leave")],
            blockers: blockers)
    }

    /// Closing the account from Storage Settings: offered only by a service that has it, the sheet's workspaces,
    /// blockers and typed confirmation, the scheduled deletion's banner and home notice, and cancelling. The fixture
    /// service records every call; nothing reaches a network.
    @MainActor
    static func renderAccountDeletion(output: URL) throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("account deletion: " + message) } }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-deletion-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral,
                                                  cloudPolicy: .init(allowsLoopbackHTTP: false))
        let standard = fixtureMe(stored: 212_000_000_000, billing: billingBeta)
        func model(_ name: String, _ box: DeletionBox, summary: Result<ParaAirCloudMe, Error>? = nil) throws -> CloudAccountModel {
            let me = summary ?? .success(standard)
            let root = try seedSignedIn(base.appendingPathComponent(name, isDirectory: true), vault: vault, drive: true,
                                        workspaceID: fixtureWorkspaceID)
            let cloud = CloudAccountModel(stateRoot: root, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                                          summaryLoader: { _ in (try me.get(), fixtureWorkspaceID) }, uploader: { _, _ in UploadActivity() },
                                          driveLister: { _, _ in (fixtureDrives, try me.get()) },
                                          membersService: MembersBox(fixtureMembers()).service, deletionService: box.service)
            cloud.reloadSummary()
            settle { cloud.summaryState == .loaded || cloud.summaryState == .failed }
            settle { cloud.deletion.state != .idle && cloud.deletion.state != .loading }
            return cloud
        }
        func busyDone(_ deletion: CloudAccountDeletionModel) { settle { !deletion.busy }; settle { deletion.state != .loading } }
        func storage(_ cloud: CloudAccountModel, _ name: String, _ appearances: [NSAppearance.Name] = [.aqua]) throws {
            for appearance in appearances {
                try render(SettingsView(stateRoot: cloud.stateRoot, pageRequest: .constant(.account), vault: MemoryVault(), cloudAccount: cloud),
                           size: CGSize(width: 760, height: 560), appearance: appearance,
                           to: output.appendingPathComponent("storage-deletion-\(name)-\(suffix(appearance)).png"))
            }
        }

        // Words.
        let scheduled = fixtureDeletion(scheduled: true).deletion!
        expect(CloudAccountDeletionText.banner(scheduled, timeZone: deletionUTC).hasPrefix("Your ParaAir Cloud account will be deleted on December 2, 2026 at 8:00"),
               "the banner names the day and time")
        expect(CloudAccountDeletionText.banner(fixtureDeletion(scheduled: true, by: "operator").deletion!, timeZone: deletionUTC)
               .hasPrefix("At your request, Parafield support scheduled"), "a deletion support scheduled says so")
        expect(CloudAccountDeletionText.grace(7).hasPrefix("The account is deleted 7 days after you confirm")
               && CloudAccountDeletionText.grace(1).hasPrefix("The account is deleted 1 day after"), "the grace period in days")
        expect(CloudAccountDeletionText.confirms(" MAYA@example.com ", email: fixtureEmail)
               && !CloudAccountDeletionText.confirms("maya@example.co", email: fixtureEmail), "the typed address must match, in any case")
        let blocked = fixtureDeletion(blockers: [.init(workspaceId: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD", reason: "sole_owner"),
                                                 .init(workspaceId: fixtureWorkspaceID, reason: "subscription_active"),
                                                 .init(workspaceId: fixtureWorkspaceID, reason: "payment_pending")])
        expect(CloudAccountDeletionText.blocker(blocked.blockers[0], in: blocked).hasPrefix("You’re the only owner of Studio")
               && CloudAccountDeletionText.blocker(blocked.blockers[1], in: blocked).hasPrefix("Personal has a plan that renews")
               && CloudAccountDeletionText.blocker(blocked.blockers[2], in: blocked).hasPrefix("A payment for Personal’s plan is still going through"),
               "each blocker names its workspace and what to do")

        // A service without account deletion offers nothing.
        let olderBox = DeletionBox(nil)
        let older = try model("older", olderBox)
        expect(older.deletion.state == .unsupported && !older.deletion.canRequest, "an older service offers no deletion")

        // Offered: the sheet lists what happens and waits for the typed address.
        let box = DeletionBox(fixtureDeletion())
        let cloud = try model("offered", box)
        expect(cloud.deletion.canRequest && box.count(.status) == 1, "a service with deletion offers Delete Account…")
        try storage(cloud, "offered")
        cloud.deletion.presentSheet()
        busyDone(cloud.deletion)
        expect(cloud.deletion.sheetPresented && !cloud.deletion.canConfirm, "the sheet opens with nothing typed")
        cloud.deletion.confirmEmail = "maya@example.co"
        cloud.deletion.request()
        expect(box.count(.request("maya@example.co")) == 0, "a wrong address sends nothing")
        cloud.deletion.confirmEmail = "Maya@Example.com"
        expect(cloud.deletion.canConfirm, "the account's address in any case confirms")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(CloudAccountDeletionSheet(model: cloud.deletion), size: nil, appearance: appearance,
                       to: output.appendingPathComponent("deletion-sheet-\(suffix(appearance)).png"))
        }
        cloud.deletion.request()
        busyDone(cloud.deletion)
        expect(box.count(.request("Maya@Example.com")) == 1 && cloud.deletion.scheduled != nil && !cloud.deletion.sheetPresented,
               "Delete Account sends the typed address once, closes the sheet and shows the date")
        expect(cloud.usage.accountDeletion?.hasPrefix("Your ParaAir Cloud account will be deleted on December 2, 2026") == true,
               "the home window gets the deletion notice")
        try storage(cloud, "scheduled", [.aqua, .darkAqua])
        var home = Dictionary(uniqueKeysWithValues: homeScenarios)["9-cloud-ready"]!
        home.cloudUsage?.accountDeletion = CloudAccountDeletionText.homeNotice(scheduled.deleteAfter, timeZone: deletionUTC)
        let notices = HomePresentation.make(home).notices
        expect(notices.contains { $0.id == "account-deletion" && $0.tone == .attention }, "the home window shows the scheduled deletion")
        try render(DriveHomeContent(input: home, details: details(for: home), actions: HomeActions()),
                   size: CGSize(width: 440, height: 580), appearance: .aqua,
                   to: output.appendingPathComponent("home-33-account-deletion-light.png"))

        // What hasn't uploaded is counted in every drive of the account this Mac knows, not only the selected folder's
        // (review 2026-11-26): none here and 3 in another state folder still warns.
        let counted = try model("counted", DeletionBox(fixtureDeletion()))
        let accountID = counted.signedInAccount?.id ?? ""
        func cloudDrive(_ name: String, account: String) -> DriveProfile {
            DriveProfile(name: name, backend: .paraairCloud, blockSize: 4_194_304, displayName: name, cloudIssuer: fixtureIssuer.absoluteString,
                         cloudAccountID: account, cloudDriveID: fixtureDrives[0].id, cloudWorkspaceID: fixtureWorkspaceID)
        }
        let elsewhere = base.appendingPathComponent("counted-elsewhere", isDirectory: true)
        let foreign = base.appendingPathComponent("counted-foreign", isDirectory: true)
        let unreadable = base.appendingPathComponent("counted-unreadable", isDirectory: true)
        try ProfileStore(root: elsewhere).save(cloudDrive("Team-Footage", account: accountID))
        try ProfileStore(root: foreign).save(cloudDrive("Other-Account", account: UUID().uuidString.lowercased()))
        try ProfileStore(root: unreadable).save(cloudDrive("Unreadable", account: accountID))
        let files: [String: Int] = [counted.stateRoot.path: 0, elsewhere.standardizedFileURL.path: 3, foreign.standardizedFileURL.path: 5]
        let fixtureCount: (DriveProfile, URL) throws -> Int = { _, root in
            guard let count = files[root.standardizedFileURL.path] else { throw DriveError(EIO, "journal unreadable") }
            return count
        }
        expect(CloudAccountUploads.pending(accountID: accountID, roots: [counted.stateRoot], count: fixtureCount) == 0,
               "nothing waiting in the account's only drive")
        expect(CloudAccountUploads.pending(accountID: accountID, roots: [counted.stateRoot, elsewhere, foreign, elsewhere], count: fixtureCount) == 3,
               "the account's drive in another folder counts, once; another account's doesn't")
        expect(CloudAccountUploads.pending(accountID: accountID, roots: [counted.stateRoot, elsewhere, unreadable], count: fixtureCount) == nil,
               "a drive of the account that can't be read makes the count unknown")
        counted.knownStateRoots = { [elsewhere, foreign] }
        counted.accountUploadCounter = { CloudAccountUploads.pending(accountID: $0, roots: $1, count: fixtureCount) }
        counted.presentDeletion()
        settle { counted.accountPendingUploads != nil }
        expect(counted.deletion.sheetPresented && counted.accountPendingUploads == 3
               && CloudAccountDeletionText.waitingUploads(counted.accountPendingUploads)?.hasPrefix("3 files on this Mac haven’t uploaded yet.") == true,
               "0 waiting here and 3 in another folder of the account: the sheet warns about 3")
        try render(CloudAccountDeletionSheet(model: counted.deletion, pendingUploads: counted.accountPendingUploads), size: nil, appearance: .aqua,
                   to: output.appendingPathComponent("deletion-sheet-other-drive-light.png"))
        counted.deletion.closeSheet()
        counted.knownStateRoots = { [elsewhere, unreadable] }
        counted.presentDeletion()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(counted.accountPendingUploads == nil && CloudAccountDeletionText.waitingUploads(counted.accountPendingUploads)?
               .hasPrefix("Files on this Mac that haven’t uploaded yet") == true, "an unreadable drive of the account: the general warning")
        counted.deletion.closeSheet()

        // Cancel: once, and the banner goes.
        cloud.deletion.cancel()
        busyDone(cloud.deletion)
        expect(box.count(.cancel) == 1 && cloud.deletion.scheduled == nil && cloud.deletion.canRequest && cloud.usage.accountDeletion == nil,
               "Cancel Deletion cancels once and the account is offered again")

        // Blocked: what to change, and no confirmation.
        let blockedBox = DeletionBox(blocked)
        let blockedCloud = try model("blocked", blockedBox)
        blockedCloud.deletion.presentSheet()
        busyDone(blockedCloud.deletion)
        blockedCloud.deletion.confirmEmail = fixtureEmail
        expect(!blockedCloud.deletion.canConfirm, "a blocked deletion can't be confirmed")
        try render(CloudAccountDeletionSheet(model: blockedCloud.deletion), size: nil, appearance: .aqua,
                   to: output.appendingPathComponent("deletion-sheet-blocked-light.png"))

        // Refused by the service after the sheet opened: the reason shows and the status is read again.
        let refusedBox = DeletionBox(fixtureDeletion())
        refusedBox.requestFailure = DriveError(EBUSY, "Your account can’t be deleted yet. Something needs to change first",
                                               disposition: .attemptNotDispatched)
        let refused = try model("refused", refusedBox)
        refused.deletion.presentSheet()
        busyDone(refused.deletion)
        let reads = refusedBox.count(.status)
        refused.deletion.confirmEmail = fixtureEmail
        refused.deletion.request()
        busyDone(refused.deletion)
        settle { refusedBox.count(.status) > reads }
        expect(refused.deletion.message == "Your account can’t be deleted yet. Something needs to change first."
               && refused.deletion.sheetPresented && refusedBox.count(.status) > reads, "a refusal says why and reads the status again")

        // A status read sent before a request returns after it: the request's answer stays.
        let raceBox = DeletionBox(fixtureDeletion())
        let race = try model("race", raceBox)
        let raceReads = raceBox.count(.status)
        raceBox.statusDelay = 0.5
        race.deletion.refresh()
        settle { raceBox.count(.status) > raceReads }
        raceBox.statusDelay = 0
        race.deletion.confirmEmail = fixtureEmail
        race.deletion.request()
        busyDone(race.deletion)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        expect(raceBox.count(.request(fixtureEmail)) == 1 && race.deletion.scheduled != nil,
               "an older status read that returns late doesn't hide the scheduled deletion")

        // A cancel that fails says so beside the banner, where Cancel Deletion is.
        let lateBox = DeletionBox(fixtureDeletion(scheduled: true))
        lateBox.cancelFailure = DriveError(EBUSY, "Your account is already being deleted, so it’s too late to cancel",
                                           disposition: .attemptNotDispatched)
        let late = try model("too-late", lateBox)
        late.deletion.cancel()
        busyDone(late.deletion)
        expect(late.deletion.scheduled != nil && !late.deletion.sheetPresented
               && late.deletion.message == "Your account is already being deleted, so it’s too late to cancel.",
               "a failed cancel keeps the banner and says why")
        try storage(late, "cancel-failed")

        // The deletion shows and can be cancelled whatever the plan summary does: failed, or an account with no storage.
        let failedSummary = try model("summary-failed", DeletionBox(fixtureDeletion(scheduled: true)),
                                      summary: .failure(DriveError(ENETDOWN, "offline", disposition: .attemptNotDispatched)))
        expect(failedSummary.summaryState == .failed && failedSummary.deletion.scheduled != nil,
               "the deletion status loads even when the plan summary doesn't")
        try storage(failedSummary, "summary-failed")
        let unpaid = try model("unpaid", DeletionBox(fixtureDeletion(scheduled: true)),
                               summary: .success(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingUnpaid, unpaid: true)))
        expect(unpaid.deletion.scheduled != nil, "an account with no storage yet shows its scheduled deletion")
        try storage(unpaid, "unpaid-scheduled")

        // Signing out forgets it.
        cloud.deletion.hide()
        expect(cloud.deletion.state == .idle && cloud.deletion.account == nil, "signing out forgets the deletion status")
        return failures
    }

    // MARK: ParaAir Cloud billing

    /// Storage Settings in every billing state, the plan sheet's steps, and the model's offer, checkout and portal
    /// flow against fixture starters. Nothing reaches a network or a browser: `openURL` only records.
    @MainActor
    static func renderBilling(output: URL) throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-billing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vault = MemoryVault()
        let dependencies = EngineOpenDependencies(cloudVault: vault, cloudConfiguration: .ephemeral,
                                                  cloudPolicy: .init(allowsLoopbackHTTP: false))
        let stripeCheckout = URL(string: "https://checkout.stripe.com/c/pay/cs_test_a1B2c3D4#fidkdWxOYHwnPyd1blpxYHZxWjA0")!
        let stripeCheckout2 = URL(string: "https://checkout.stripe.com/c/pay/cs_test_e5F6g7H8#fidkdWxOYHwnPyd1blpxYHZxWjA0")!
        let paddleCheckout = URL(string: fixtureIssuer.absoluteString + "/billing/pay?_ptxn=txn_01j9zx5q4wj3m8k2v7n6r1t0yc")!
        let stripePortal = URL(string: "https://billing.stripe.com/p/session/test_YWNjdF8xTTJKVGtMa2RJd0h1N2l4")!
        let refusedText = "ParaAir Cloud returned a payment page this app won’t open."

        func model(_ name: String, _ summary: SummaryBox, recorder: BillingRecorder, checkout: [URL] = [stripeCheckout],
                   portal: URL = stripePortal, delay: TimeInterval = 0, workspaceID: String? = fixtureWorkspaceID,
                   offer: OfferBox = OfferBox(), profileWorkspaceID: String? = nil,
                   members: MembersBox = MembersBox(fixtureMembers())) throws -> CloudAccountModel {
            let root = try seedSignedIn(base.appendingPathComponent(name, isDirectory: true), vault: vault, drive: true,
                                        workspaceID: profileWorkspaceID)
            let cloud = CloudAccountModel(
                stateRoot: root, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                summaryLoader: { request in (summary.me, request.workspaceID ?? workspaceID) },
                uploader: { _, _ in UploadActivity() },
                driveLister: { _, _ in (fixtureDrives, summary.me) },
                checkoutStarter: { _, _, request in
                    let count = recorder.record(request)
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    return checkout[min(count - 1, checkout.count - 1)]
                },
                portalStarter: { _, _, _ in portal },
                offerLoader: { _, _, selection in try offer.offer(selection) },
                membersService: members.service, deletionService: DeletionBox(nil).service,
                openURL: { recorder.open($0); return true })
            cloud.billingWatchDelays = [0.2, 0.2, 0.2, 0.2]
            cloud.reloadSummary()
            settle { cloud.summaryState == .loaded }
            expect(cloud.summaryState == .loaded, "\(name): the fixture summary loads")
            return cloud
        }
        /// Opens the sheet's review for `request` and agrees to the service's terms, as the plan sheet does.
        func agree(_ cloud: CloudAccountModel, _ request: ParaAirCloudCheckoutRequest) {
            cloud.loadQuote(request.selection)
            settle { if case .loading = cloud.quote { return false } else { return true } }
            guard case .loaded(let quote) = cloud.quote else { failures.append("the terms load for \(request.plan)"); return }
            var agreed = request
            agreed.consent = ParaAirCloudCheckoutConsent(disclosureVersion: quote.offer.disclosureVersion, autoRenew: true, terms: true)
            cloud.startCheckout(agreed)
            settle { cloud.checkout != .working }
        }
        func offerLoaded(_ cloud: CloudAccountModel) -> Bool { if case .loaded = cloud.offer { return true } else { return false } }

        // Storage Settings, ParaAir Cloud section, one image per billing state.
        let storage: [(String, ParaAirCloudMe)] = [
            ("beta", fixtureMe(stored: 212_000_000_000, billing: billingBeta)),
            ("active", fixtureMe(stored: 212_000_000_000, billing: billingActive)),
            ("cancelled", fixtureMe(stored: 212_000_000_000, billing: billingCancelled)),
            ("past-due", fixtureMe(stored: 1_240_000_000_000, billing: billingPastDue, kind: "team", seats: 3)),
            ("past-due-member", fixtureMe(stored: 1_240_000_000_000, billing: billingMemberPastDue, kind: "team", role: "member", seats: 3)),
            ("read-only", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly, status: "read_only")),
            ("pending-deletion", fixtureMe(stored: 640_000_000_000, billing: billingPendingDeletion, status: "read_only")),
            ("deleting", fixtureMe(stored: 640_000_000_000, billing: billingDeleting, status: "read_only")),
            ("deleted", fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingDeleted, status: "read_only")),
            ("unpaid", fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingUnpaid, unpaid: true)),
            ("trial", fixtureMe(stored: 18_000_000_000, billing: billingTrial)),
            ("trial-cancelled", fixtureMe(stored: 18_000_000_000, billing: billingTrialCancelled)),
            // One per `readOnlyReason` (audit PAY-4, AB-3, AB-4, AB-5), plus one this app doesn't know.
            ("read-only-first-charge-declined", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.firstChargeDeclined), status: "read_only")),
            ("read-only-payment-failed", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.paymentFailed), status: "read_only")),
            ("read-only-cancelled", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.cancelled), status: "read_only")),
            ("read-only-dispute", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.dispute), status: "read_only")),
            ("read-only-account-deletion", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.accountDeletion), status: "suspended")),
            ("read-only-unknown-reason", fixtureMe(stored: 640_000_000_000, billing: billingReadOnly(.init(rawValue: "under_review")), status: "read_only")),
            ("active-dispute", fixtureMe(stored: 212_000_000_000, billing: billingDispute, status: "read_only")),
            ("active-dispute-member", fixtureMe(stored: 212_000_000_000, billing: {
                var member = billingDispute; member.portalAvailable = false; return member }(), kind: "team", role: "member", seats: 3, status: "read_only")),
            ("past-due-cancelled", fixtureMe(stored: 212_000_000_000, billing: billingPastDueCancelled)),
            ("plans-unavailable", fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingNothingToBuy, unpaid: true)),
        ]
        for (name, me) in storage {
            let cloud = try model("storage-\(name)", SummaryBox(me), recorder: BillingRecorder())
            for appearance in name == "active" || name == "past-due" ? [NSAppearance.Name.aqua, .darkAqua] : [.aqua] {
                try render(SettingsView(stateRoot: cloud.stateRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: cloud),
                           size: CGSize(width: 760, height: 560), appearance: appearance,
                           to: output.appendingPathComponent("storage-billing-\(name)-\(suffix(appearance)).png"))
            }
        }

        // Contact Support… for an open dispute writes to Parafield support (audit PAY-4).
        let supportRecorder = BillingRecorder()
        let disputed = try model("dispute-support", SummaryBox(fixtureMe(stored: 1, billing: billingDispute, status: "read_only")), recorder: supportRecorder)
        expect(disputed.billing.controls.first?.action == .contactSupport, "an open dispute offers Contact Support… first")
        disputed.perform(.contactSupport)
        expect(supportRecorder.opened == [CloudAccountModel.billingSupportEmail]
               && CloudAccountModel.billingSupportEmail.absoluteString.hasPrefix("mailto:support@parafield.ai?subject="),
               "Contact Support… opens an email to Parafield support")

        // Choosing a plan: Personal and Team are both on sale; Personal is bought with Paddle (the issuer payment page).
        let summary = SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingBeta, extra: [fixtureTeam(billing: billingBeta)]))
        let recorder = BillingRecorder()
        let paddle = OfferBox(provider: .paddle)
        let buyer = try model("checkout", summary, recorder: recorder, checkout: [paddleCheckout], offer: paddle)
        expect(buyer.billing.controls == [CloudBillingPresentation.choosePlan], "the beta plan offers Choose a Plan…")
        buyer.perform(.choosePlan)
        expect(buyer.planSheetPresented && buyer.checkout == .idle, "Choose a Plan… opens the plan sheet")
        settle { offerLoaded(buyer) }
        expect(offerLoaded(buyer) && paddle.requests == [nil], "the sheet asks the service what it sells")
        try render(CloudPlanSheet(model: buyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-choose-monthly-light.png"))
        try render(CloudPlanSheet(model: buyer, plan: .team, interval: .year, seats: 3), size: nil, appearance: .darkAqua,
                   to: output.appendingPathComponent("plan-choose-team-yearly-dark.png"))
        let personal = ParaAirCloudCheckoutRequest(workspaceID: fixtureWorkspaceID, plan: .personal, interval: .month)
        buyer.loadQuote(personal.selection)
        settle { if case .loaded = buyer.quote { return true } else { return false } }
        try render(CloudPlanSheet(model: buyer, step: .review), size: nil, appearance: .aqua,
                   to: output.appendingPathComponent("plan-review-personal-light.png"))
        let teamYear = ParaAirCloudOfferRequest(plan: .team, interval: .year, seats: 3, workspaceID: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD")
        buyer.loadQuote(teamYear)
        settle { if case .loaded = buyer.quote { return true } else { return false } }
        try render(CloudPlanSheet(model: buyer, step: .review, plan: .team, interval: .year, seats: 3, agreed: true),
                   size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-review-team-agreed-light.png"))
        // Only the selection whose terms are on screen can start, with that text's version and both boxes ticked.
        buyer.startCheckout(personal)
        var unticked = personal
        unticked.consent = ParaAirCloudCheckoutConsent(disclosureVersion: paddle.version, autoRenew: true, terms: false)
        buyer.startCheckout(unticked)
        expect(recorder.requests.isEmpty && buyer.checkout == .idle, "no checkout without the shown terms and both boxes")
        agree(buyer, personal)
        expect(buyer.checkout == .opened(paddleCheckout) && recorder.opened == [paddleCheckout],
               "the issuer payment page opens once in the browser")
        expect(recorder.requests.map(\.consent) == [ParaAirCloudCheckoutConsent(disclosureVersion: paddle.version, autoRenew: true, terms: true)]
               && recorder.requests.map(\.selection) == [personal.selection],
               "checkout sends the chosen plan with the version of the terms shown and both boxes")
        try render(CloudPlanSheet(model: buyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-waiting-light.png"))
        buyer.reopenCheckout()
        expect(recorder.opened == [paddleCheckout, paddleCheckout], "Open Payment Page Again reopens the same page")
        // The processor's webhook made the plan active; the next summary shows it.
        summary.me = fixtureMe(stored: 212_000_000_000, billing: billingActive, extra: [fixtureTeam(billing: billingBeta)])
        settle { buyer.reloadSummary(); return buyer.workspace?.billing?.status == .active }
        expect(buyer.billing.controls == [CloudBillingPresentation.managePlan], "an active plan offers Manage Plan…")
        expect(buyer.pendingCheckout == nil, "a paid page is no longer pending")
        try render(CloudPlanSheet(model: buyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-paid-light.png"))
        buyer.closePlans()
        expect(!buyer.planSheetPresented && buyer.checkout == .idle, "Done closes the sheet")

        // Stripe Managed Payments doesn't sell Team (review 2026-11-26): from a personal drive the sheet says Team isn't
        // available yet; from the team's own drive nothing offers the Personal-only sheet.
        let personalOpen = ParaAirCloudBilling(provider: .stripe, status: .none, checkoutAvailable: true)
        let teamClosed = ParaAirCloudBilling(provider: .stripe, status: .none)
        let managedOffer = OfferBox(provider: .stripe, managed: true, sellsTeam: false)
        let fromPersonal = try model("team-not-sold", SummaryBox(fixtureMe(stored: 1, billing: personalOpen, extra: [fixtureTeam(billing: teamClosed)])),
                                     recorder: BillingRecorder(), offer: managedOffer)
        fromPersonal.perform(.choosePlan)
        settle { offerLoaded(fromPersonal) }
        expect(fromPersonal.planChoice.team.reason == "Team isn’t available yet." && fromPersonal.planChoice.personal.available,
               "the sheet sells Personal and says Team isn't available yet")
        try render(CloudPlanSheet(model: fromPersonal), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-team-not-sold-light.png"))
        fromPersonal.closePlans()
        let personalExtra = ParaAirCloudMe.Workspace(id: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YE", name: "Personal", kind: "personal", role: "owner",
                                                     status: "active", plan: fixtureUnpaidPlan, usage: fixtureUsage(stored: 0), billing: personalOpen)
        let fromTeam = try model("team-drive-not-sold", SummaryBox(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: teamClosed, kind: "team",
                                                                              unpaid: true, extra: [personalExtra])),
                                 recorder: BillingRecorder(), offer: managedOffer)
        expect(fromTeam.planChoiceAvailable && fromTeam.billing.controls.isEmpty
               && fromTeam.billing.notice?.text == CloudBillingPresentation.teamUnavailable, "a team drive doesn't offer the Personal-only sheet")
        try render(SettingsView(stateRoot: fromTeam.stateRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: fromTeam),
                   size: CGSize(width: 760, height: 560), appearance: .aqua, to: output.appendingPathComponent("storage-billing-team-not-sold-light.png"))

        // Team seats follow the members list when it arrives after the terms loaded: the sheet asks for the terms again
        // for those seats (the box unticks), and leaves seats the person set alone (review 2026-11-26).
        let teamOpen = ParaAirCloudBilling(provider: .paddle, status: .none, checkoutAvailable: true)
        func lateMembers(_ name: String, seats: Int?) throws -> (CloudAccountModel, OfferBox, NSWindow) {
            let offerBox = OfferBox(provider: .paddle)
            let cloud = try model(name, SummaryBox(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: teamOpen, kind: "team", unpaid: true)),
                                  recorder: BillingRecorder(), offer: offerBox)
            cloud.perform(.choosePlan)
            settle { offerLoaded(cloud) }
            cloud.loadQuote(ParaAirCloudOfferRequest(plan: .team, interval: .month, seats: seats ?? 1, workspaceID: fixtureWorkspaceID))
            settle { if case .loaded = cloud.quote { return true } else { return false } }
            let window = host(CloudPlanSheet(model: cloud, step: .review, plan: .team, seats: seats, agreed: true))
            if let workspace = cloud.workspace, let account = cloud.signedInAccount { cloud.members.show(workspace: workspace, account: account) }
            settle { cloud.members.members != nil }
            return (cloud, offerBox, window)
        }
        func quotedSeats(_ cloud: CloudAccountModel) -> Int? { if case .loaded(let quote) = cloud.quote { return quote.selection.seats } else { return nil } }
        let (late, lateOffer, lateWindow) = try lateMembers("team-seats-late", seats: nil)
        settle { quotedSeats(late) == 4 }
        expect(late.members.members?.workspace.seatsUsed == 4 && lateOffer.requests.last??.seats == 4 && quotedSeats(late) == 4,
               "the members list arriving after the terms moves Team to the 4 seats its members use, with new terms")
        lateWindow.close()
        let (chosen, chosenOffer, chosenWindow) = try lateMembers("team-seats-chosen", seats: 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        expect(chosen.members.members != nil && !chosenOffer.requests.contains { $0?.seats == 4 } && quotedSeats(chosen) == 2,
               "seats the person set stay as they are")
        chosenWindow.close()

        // A new account's free trial with Stripe Managed Payments (operator decisions 2026-10-27): the sheet says so and names
        // Link as the seller, the quote is asked for the workspace, and checkout sends the trial the quote showed.
        let trialSummary = SummaryBox(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingUnpaid, unpaid: true))
        let trialRecorder = BillingRecorder()
        let trialOffer = OfferBox(provider: .stripe, managed: true, trialDays: 7)
        let trialBuyer = try model("trial", trialSummary, recorder: trialRecorder, offer: trialOffer)
        expect(trialBuyer.billing.controls == [.init(action: .choosePlan, title: CloudBillingPresentation.startTrial, prominent: true)],
               "a workspace with no storage offers Start Free Trial…")
        trialBuyer.perform(.choosePlan)
        settle { offerLoaded(trialBuyer) }
        try render(CloudPlanSheet(model: trialBuyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-choose-trial-light.png"))
        let trialPersonal = ParaAirCloudCheckoutRequest(workspaceID: fixtureWorkspaceID, plan: .personal, interval: .month, trialDays: 7)
        trialBuyer.loadQuote(trialPersonal.selection)
        settle { if case .loaded = trialBuyer.quote { return true } else { return false } }
        if case .loaded(let quote) = trialBuyer.quote {
            expect(quote.offer.quote?.trialDays == 7 && quote.terms.bullets.first == "Today you pay nothing. Your free trial ends on October 19, 2026 at 00:00 UTC.",
                   "the quote includes the trial")
        } else {
            failures.append("the trial terms load")
        }
        expect(trialOffer.requests.last??.workspaceID == fixtureWorkspaceID, "the quote is asked for the workspace being bought for")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(CloudPlanSheet(model: trialBuyer, step: .review, agreed: appearance == .darkAqua), size: nil, appearance: appearance,
                       to: output.appendingPathComponent("plan-review-trial-\(suffix(appearance)).png"))
        }
        // The full Appendix A text stays one click away.
        try render(CloudPlanSheet(model: trialBuyer, step: .review, fullTerms: true), size: nil, appearance: .aqua,
                   to: output.appendingPathComponent("plan-review-trial-full-terms-light.png"))
        // A checkout without the trial the terms showed never starts.
        var withoutTrial = trialPersonal
        withoutTrial.trialDays = 0
        withoutTrial.consent = ParaAirCloudCheckoutConsent(disclosureVersion: trialOffer.version, autoRenew: true, terms: true)
        trialBuyer.startCheckout(withoutTrial)
        expect(trialRecorder.requests.isEmpty, "a checkout must carry the trial the terms showed")
        agree(trialBuyer, trialPersonal)
        expect(trialRecorder.requests.map(\.trialDays) == [7] && trialBuyer.pendingCheckout?.trialDays == 7, "checkout sends the trial")
        try render(CloudPlanSheet(model: trialBuyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-waiting-trial-light.png"))
        trialSummary.me = fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingTrial)
        settle { trialBuyer.reloadSummary(); return trialBuyer.workspace?.billing?.inTrial == true }
        try render(CloudPlanSheet(model: trialBuyer), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-paid-trial-light.png"))
        trialBuyer.closePlans()

        // Only Personal on sale: Team explains why it can't be chosen.
        let paidTeam = ParaAirCloudBilling(provider: .stripe, status: .active, plan: .team, interval: .year, seats: 3,
                                           currentPeriodEnd: day("2027-03-01"), portalAvailable: true)
        let single = try model("single", SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingBeta,
                                                              extra: [fixtureTeam(billing: paidTeam)])), recorder: BillingRecorder())
        single.perform(.choosePlan)
        settle { offerLoaded(single) }
        try render(CloudPlanSheet(model: single, interval: .year), size: nil, appearance: .aqua,
                   to: output.appendingPathComponent("plan-choose-team-unavailable-light.png"))

        // A reply naming a host outside the policy is refused here as well as in the API, and never opened.
        let refusedRecorder = BillingRecorder()
        let refused = try model("refused", SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingBeta)), recorder: refusedRecorder,
                                checkout: [URL(string: "https://checkout.stripe.com.example.net/c/pay/cs_test_1")!])
        refused.perform(.choosePlan)
        agree(refused, ParaAirCloudCheckoutRequest(workspaceID: fixtureWorkspaceID, plan: .personal, interval: .year))
        expect(refused.checkout == .failed(refusedText) && refusedRecorder.opened.isEmpty && refused.pendingCheckout == nil,
               "a foreign checkout host is refused and never opened")
        try render(CloudPlanSheet(model: refused, step: .review, interval: .year, agreed: true), size: nil,
                   appearance: .aqua, to: output.appendingPathComponent("plan-review-refused-light.png"))

        // Closing the sheet while the checkout is being created drops it: no page opens later.
        let slowRecorder = BillingRecorder()
        let slow = try model("slow", SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingBeta)), recorder: slowRecorder, delay: 0.5)
        slow.perform(.choosePlan)
        slow.loadQuote(personal.selection)
        settle { if case .loaded = slow.quote { return true } else { return false } }
        var slowRequest = personal
        slowRequest.consent = ParaAirCloudCheckoutConsent(disclosureVersion: OfferBox().version, autoRenew: true, terms: true)
        slow.startCheckout(slowRequest)
        expect(slow.checkout == .working, "a checkout shows progress while it is created")
        slow.closePlans()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        expect(slowRecorder.requests.count == 1 && slowRecorder.opened.isEmpty && slow.checkout == .idle && slow.pendingCheckout == nil,
               "closing the sheet drops a checkout still being created")
        slow.startCheckout(slowRequest)
        expect(slow.checkout == .idle && slowRecorder.requests.count == 1, "checkout starts only from the open sheet")

        // The portal: Update Payment… opens Stripe's portal; a checkout host in a portal reply is refused.
        let portalRecorder = BillingRecorder()
        let owner = try model("portal", SummaryBox(fixtureMe(stored: 1_240_000_000_000, billing: billingPastDue, kind: "team", seats: 3)),
                              recorder: portalRecorder)
        expect(owner.billing.controls.map(\.action) == [.updatePayment], "past due offers Update Payment…")
        owner.perform(.updatePayment)
        settle { !portalRecorder.opened.isEmpty || owner.message != nil }
        settle { !owner.billingBusy }
        expect(portalRecorder.opened == [stripePortal] && owner.message == nil, "Update Payment… opens the processor portal")
        let wrongRecorder = BillingRecorder()
        let wrong = try model("portal-refused", SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingActive)),
                              recorder: wrongRecorder, portal: stripeCheckout)
        wrong.perform(.managePlan)
        settle { wrong.message != nil }
        expect(wrong.message == refusedText && wrongRecorder.opened.isEmpty, "a checkout host in a portal reply is refused")
        try render(SettingsView(stateRoot: wrong.stateRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: wrong),
                   size: CGSize(width: 760, height: 560), appearance: .aqua,
                   to: output.appendingPathComponent("storage-billing-portal-refused-light.png"))

        // A service from before billing: Manage Plan… opens its plan page; nothing to choose.
        let legacyRecorder = BillingRecorder()
        let manage = URL(string: "https://account.parafield.ai/plan")!
        let legacy = try model("legacy", SummaryBox(fixtureMe(stored: 212_000_000_000, manageUrl: manage)), recorder: legacyRecorder)
        expect(legacy.billing.controls == [CloudBillingPresentation.managePlan], "an older service keeps its Manage Plan link")
        legacy.perform(.managePlan)
        legacy.perform(.choosePlan)
        expect(legacyRecorder.opened == [manage] && !legacy.planSheetPresented, "an older service opens its plan page and offers no checkout")

        // Review 2026-10-13 (app). A payment page that is open and unpaid is never followed by a second checkout:
        // Done, the home window's Choose a Plan… and a reopened sheet all keep showing it. Start Over is the way out,
        // and the next checkout makes the earlier page unpayable on the service.
        let onceRecorder = BillingRecorder()
        let once = try model("once", SummaryBox(fixtureMe(stored: 212_000_000_000, billing: billingBeta)), recorder: onceRecorder,
                             checkout: [stripeCheckout, stripeCheckout2])
        once.perform(.choosePlan)
        agree(once, personal)
        expect(once.checkout == .opened(stripeCheckout), "the first checkout opens")
        once.perform(.choosePlan)
        expect(once.checkout == .opened(stripeCheckout), "Choose a Plan… while the sheet shows the payment page keeps it")
        once.closePlans()
        expect(once.billing.controls.map(\.title) == ["Finish Payment…"], "an open payment page is offered again, not a new plan choice")
        expect(once.billing.notice?.text == "A payment page is open for this workspace. Your plan shows here once the payment goes through.",
               "Storage Settings says a payment page is open")
        try render(SettingsView(stateRoot: once.stateRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: once),
                   size: CGSize(width: 760, height: 560), appearance: .aqua,
                   to: output.appendingPathComponent("storage-billing-payment-open-light.png"))
        once.perform(.choosePlan)
        expect(once.planSheetPresented && once.checkout == .opened(stripeCheckout), "the reopened sheet shows the open payment page")
        once.loadQuote(personal.selection)
        settle { if case .loading = once.quote { return false } else { return true } }
        var again = personal
        again.consent = ParaAirCloudCheckoutConsent(disclosureVersion: OfferBox().version, autoRenew: true, terms: true)
        once.startCheckout(again)
        settle { once.checkout != .working }
        expect(onceRecorder.requests.count == 1 && onceRecorder.opened == [stripeCheckout], "no second checkout while one is open")
        // A folder switch replaces the model; the open page is still known.
        let replaced = CloudAccountModel(stateRoot: once.stateRoot, dependencies: dependencies, baseURL: { _ in fixtureIssuer },
                                         summaryLoader: { _ in (fixtureMe(stored: 1, billing: billingBeta), fixtureWorkspaceID) },
                                         membersService: MembersBox(fixtureMembers()).service, deletionService: DeletionBox(nil).service,
                                         openURL: { _ in true })
        expect(replaced.pendingCheckout?.url == stripeCheckout, "a replaced model still knows the open payment page")
        once.startOver()
        expect(once.pendingCheckout == nil && once.checkout == .idle && once.planSheetPresented, "Start Over returns to the plan choice")
        settle { offerLoaded(once) }
        agree(once, personal)
        expect(onceRecorder.requests.count == 2 && once.checkout == .opened(stripeCheckout2), "after Start Over a new checkout opens")

        // The drive's workspace decides the plan. Unresolved, nothing billing-related is shown, never another workspace's.
        let teamReadOnly = ParaAirCloudBilling(provider: .stripe, status: .readOnly, plan: .team, interval: .month, seats: 3,
                                               currentPeriodEnd: day("2026-10-05"), readOnlyAt: day("2026-10-05"), deletionAt: day("2026-11-04"),
                                               checkoutAvailable: true, portalAvailable: true)
        let teamID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"
        let twoWorkspaces = fixtureMe(stored: 1, billing: billingActive, extra: [fixtureTeam(billing: teamReadOnly)])
        let unresolvedRecorder = BillingRecorder()
        let unresolved = try model("unresolved", SummaryBox(twoWorkspaces), recorder: unresolvedRecorder, workspaceID: nil)
        expect(unresolved.workspace == nil, "an unresolved drive workspace names no workspace")
        expect(unresolved.billing == CloudBillingPresentation() && unresolved.usage.billing == CloudBillingPresentation(),
               "an unresolved drive workspace shows no plan, notice or billing action")
        expect(unresolved.presentationState == .failed
               && CloudUsagePresentation.make(unresolved.workspace, state: unresolved.presentationState).planLine == "Plan and usage are unavailable right now.",
               "an unresolved drive workspace reads as unavailable, with Retry")
        unresolved.perform(.managePlan)
        settle { !unresolved.billingBusy }
        expect(unresolvedRecorder.opened.isEmpty, "Manage Plan… opens nothing for an unresolved workspace")
        try render(SettingsView(stateRoot: unresolved.stateRoot, pageRequest: .constant(.plan), vault: MemoryVault(), cloudAccount: unresolved),
                   size: CGSize(width: 760, height: 560), appearance: .aqua,
                   to: output.appendingPathComponent("storage-billing-unresolved-light.png"))
        // A profile that saved its workspace needs no lookup, even after the drive is gone.
        let saved = try model("saved-workspace", SummaryBox(twoWorkspaces), recorder: BillingRecorder(), workspaceID: nil, profileWorkspaceID: teamID)
        expect(saved.workspace?.id == teamID && saved.billing.notice?.tone == .problem, "the saved workspace's read-only plan is shown")

        // Waiting for the payment: an intermediate change (the processor's customer appears first) does not end the
        // wait, and coming back to ParaAir refreshes until the plan is live.
        let waitSummary = SummaryBox(fixtureMe(stored: 1, billing: billingBeta))
        let waiter = try model("waiter", waitSummary, recorder: BillingRecorder())
        waiter.perform(.choosePlan)
        agree(waiter, personal)
        var incomplete = billingBeta
        incomplete.portalAvailable = true
        waitSummary.me = fixtureMe(stored: 1, billing: incomplete)
        settle { waiter.workspace?.billing == incomplete }
        expect(waiter.workspace?.billing == incomplete, "the watch saw the intermediate change")
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        expect(waiter.paymentWaitTimedOut && waiter.pendingCheckout != nil && waiter.checkout == .opened(stripeCheckout),
               "the wait runs out to a neutral state, still on the open page")
        try render(CloudPlanSheet(model: waiter), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-waiting-timed-out-light.png"))
        waitSummary.me = fixtureMe(stored: 1, billing: billingActive)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        settle { waiter.workspace?.billing?.status == .active }
        expect(waiter.workspace?.billing?.status == .active && waiter.checkout == .opened(stripeCheckout),
               "after an intermediate change, returning to ParaAir still shows the paid plan")
        expect(!waiter.paymentWaitTimedOut && waiter.pendingCheckout == nil, "a live plan ends the wait")

        // A new plan bought over one cancelled at once outside the app (still live, checkout offered): the open page stays
        // pending, with Finish Payment…, while the old plan runs out and goes read-only, and settles only once the new
        // plan holds (payments review 2026-11-26).
        let overSummary = SummaryBox(fixtureMe(stored: 1, billing: billingCancelledElsewhere))
        let over = try model("over-cancelled", overSummary, recorder: BillingRecorder())
        over.perform(.choosePlan)
        agree(over, personal)
        expect(over.pendingCheckout != nil, "a page opens over a plan cancelled elsewhere")
        over.reloadSummary()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        expect(over.pendingCheckout != nil && over.checkout == .opened(stripeCheckout), "the old, still live plan doesn't settle the new page")
        expect(CloudBillingPresentation.make(over.workspace, state: .loaded, planChoiceAvailable: true, pendingCheckout: true).controls.first?.title
               == "Finish Payment…", "the open page is offered again, not a new choice")
        var lapsed = billingReadOnly
        lapsed.provider = .stripe
        overSummary.me = fixtureMe(stored: 1, billing: lapsed, status: "read_only")
        over.reloadSummary()
        settle { over.workspace?.billing?.status == .readOnly }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(over.pendingCheckout != nil, "the old plan going read-only keeps the unpaid page while checkout is offered")
        overSummary.me = fixtureMe(stored: 1, billing: billingActive)
        over.reloadSummary()
        settle { over.workspace?.billing?.status == .active }
        settle { over.pendingCheckout == nil }
        expect(over.pendingCheckout == nil, "the new plan settles the page")

        // The merchant and the terms come from the offer, not from the workspace's earlier processor: an ended Stripe
        // plan bought again through Paddle says Paddle charges.
        let switched = try model("switched", SummaryBox(fixtureMe(stored: 1, billing: billingReadOnlyStripe, status: "read_only")),
                                 recorder: BillingRecorder(), offer: OfferBox(provider: .paddle))
        switched.perform(.choosePlan)
        settle { offerLoaded(switched) }
        switched.loadQuote(personal.selection)
        settle { if case .loaded = switched.quote { return true } else { return false } }
        if case .loaded(let quote) = switched.quote {
            expect(CloudPlanSheet.seller(OfferBox(provider: .stripe).fixture(nil)) == "Sold by Parafield Inc.", "a name ending in a period gets no second one")
            expect(CloudPlanSheet.seller(quote.offer) == "Sold by Paddle, our reseller."
                   && quote.terms.bullets.contains { $0.hasPrefix("Then Paddle, our reseller, charges") }, "the offer names the merchant who charges")
        } else { failures.append("the switched processor's terms load") }

        // Prices come from the service: a changed price shows without an app update, and no offer means no checkout.
        let raised = try model("raised", SummaryBox(fixtureMe(stored: 1, billing: billingBeta)), recorder: BillingRecorder(),
                               offer: OfferBox(prices: ["personal_month": 1_200]))
        raised.perform(.choosePlan)
        settle { offerLoaded(raised) }
        if case .loaded(let offer) = raised.offer {
            expect(CloudPlanOffer.make(.personal, interval: .month, seats: 1, offer: offer)?.price == "$12 per month", "the card shows the service's price")
        } else { failures.append("the raised offer loads") }
        let closedRecorder = BillingRecorder()
        let closed = try model("offer-failed", SummaryBox(fixtureMe(stored: 1, billing: billingBeta)), recorder: closedRecorder,
                               offer: OfferBox(failure: DriveError(EIO, "Paid plans can’t be bought right now. Try again later")))
        closed.perform(.choosePlan)
        settle { if case .failed = closed.offer { return true } else { return false } }
        expect(closed.offer == .failed("Paid plans can’t be bought right now. Try again later.") && !closed.planChoice.personal.available,
               "without the service's offer nothing can be chosen")
        try render(CloudPlanSheet(model: closed), size: nil, appearance: .aqua, to: output.appendingPathComponent("plan-offer-failed-light.png"))
        closed.loadQuote(personal.selection)
        settle { if case .failed = closed.quote { return true } else { return false } }
        var blind = personal
        blind.consent = ParaAirCloudCheckoutConsent(disclosureVersion: OfferBox().version, autoRenew: true, terms: true)
        closed.startCheckout(blind)
        expect(closedRecorder.requests.isEmpty && closed.checkout == .idle, "no checkout without the service's terms")

        // Seats: the default is not the workspace's entitlement, and the plan cards count seats, not members.
        expect(CloudPlanChoice.defaultSeats(fixtureTeam(billing: billingBeta, seats: 5)) == 1, "Team seats do not start at the entitlement")
        expect(CloudPlanOffer.make(.team, interval: .month, seats: 3, offer: OfferBox().fixture(nil))?.sizeCaption.contains("seats") == true,
               "the Team card counts seats")
        return failures
    }

    static func checkBilling() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        func make(_ billing: ParaAirCloudBilling?, kind: String = "personal", role: String = "owner", seats: Int = 1, manageUrl: URL? = nil,
                  state: CloudSummaryState = .loaded, choice: Bool = false) -> CloudBillingPresentation {
            CloudBillingPresentation.make(fixtureMe(stored: 1, billing: billing, kind: kind, role: role, seats: seats,
                                                    manageUrl: manageUrl).workspaces.first, state: state, planChoiceAvailable: choice)
        }
        typealias Row = CloudBillingPresentation.Row
        let empty = CloudBillingPresentation()

        expect(make(ParaAirCloudBilling(provider: .none, status: .none)) == empty, "billing off shows nothing")
        expect(make(nil) == empty, "a service without billing shows nothing")
        expect(make(nil, manageUrl: URL(string: "https://account.parafield.ai/plan")!).controls == [CloudBillingPresentation.managePlan],
               "a service without billing keeps its plan link")
        expect(make(billingPastDue, state: .failed) == empty, "a failed summary shows no billing")
        expect(make(billingActive, state: .loading).date == Row(label: "Renews", value: "October 12, 2027 at 00:00 UTC"),
               "billing stays visible while a refresh runs")

        let beta = make(billingBeta, choice: true)
        expect(beta.summary == nil && beta.date == nil && beta.notice == nil && beta.controls == [CloudBillingPresentation.choosePlan],
               "the beta plan offers Choose a Plan… without a notice")
        expect(make(billingBeta).controls.isEmpty, "no plan to choose without checkout")

        let active = make(billingActive)
        expect(active.summary == "Personal, billed yearly", "active summary names the plan and period")
        expect(active.date == Row(label: "Renews", value: "October 12, 2027 at 00:00 UTC"), "active shows the renewal date in UTC")
        expect(active.notice == nil && active.controls == [CloudBillingPresentation.managePlan], "active offers Manage Plan… only")
        var team = billingActive
        team.plan = .team; team.interval = .month; team.seats = 3; team.extraStorageTb = 2
        expect(make(team, kind: "team", seats: 3).summary == "Team, 3 seats, billed monthly, 2 TB added storage", "team summary counts seats")
        // A team's plan size is its pooled storage: the plan says whose it is, so 25 TB doesn't read as one person's.
        let teamUsage = CloudUsagePresentation.make(fixtureMe(stored: 1_240_000_000_000, kind: "team", seats: 25).workspaces.first, state: .loaded)
        expect(teamUsage.planSize == "25 TB" && teamUsage.scopeLine == "Shared by the Studio team (25 seats)",
               "a team's plan names the team and its seats")
        expect(CloudUsagePresentation.make(fixtureMe(stored: 1, kind: "team", seats: 1).workspaces.first, state: .loaded).scopeLine
               == "Shared by the Studio team (1 seat)", "one seat is singular")
        expect(CloudUsagePresentation.make(fixtureMe(stored: 1).workspaces.first, state: .loaded).scopeLine == nil,
               "a personal plan names no team")
        team.seats = 1
        expect(make(team, kind: "team").summary == "Team, 1 seat, billed monthly, 2 TB added storage", "one seat is singular")

        let cancelled = make(billingCancelled)
        expect(cancelled.date == Row(label: "Ends", value: "November 12, 2026 at 00:00 UTC"), "a cancelled plan shows its end")
        expect(cancelled.notice == HomePresentation.Notice(id: "billing", text: "Your plan is cancelled and ends on November 12, 2026 at 00:00 UTC. Files then stay "
                                         + "read-only until December 12, 2026 at 00:00 UTC and are deleted after that. To keep it, resume the plan in Manage Plan.",
                                         tone: .attention), "a cancelled plan says what happens and how to keep it")

        let pastDue = make(billingPastDue, kind: "team", seats: 3)
        expect(pastDue.date == Row(label: "Grace period ends", value: "October 26, 2026 at 00:00 UTC"), "past due shows the grace end")
        expect(pastDue.notice == HomePresentation.Notice(id: "billing", text: "Your last payment didn’t go through. Everything keeps working until October 26, 2026 at 00:00 UTC. "
                                       + "Update your payment method by then to keep your plan.", tone: .attention), "past due notice")
        expect(pastDue.controls == [.init(action: .updatePayment, title: "Update Payment…", prominent: true)],
               "past due offers Update Payment… prominently")
        let ended = make(billingPastDueEnded)
        expect(ended.date == Row(label: "Grace period ends", value: "October 26, 2026 at 00:00 UTC")
               && ended.notice == HomePresentation.Notice(id: "billing", text: "Your last payment didn’t go through, so your subscription has ended. "
                                       + "Everything keeps working until October 26, 2026 at 00:00 UTC. Choose a plan by then to keep full access.", tone: .attention)
               && ended.controls == [.init(action: .choosePlan, title: "Choose a Plan…", prominent: true)],
               "past due after the processor ended the plan offers a new plan, not a new card")
        let member = make(billingMemberPastDue, kind: "team", role: "member", seats: 3)
        expect(member.controls.isEmpty && member.notice?.text
               == "This workspace’s last payment didn’t go through. Everything keeps working until October 26, 2026 at 00:00 UTC. "
               + "Ask the workspace owner to update the payment method.", "a member is told to ask the owner")

        let readOnly = make(billingReadOnly)
        expect(readOnly.summaryLabel == "Previous plan" && active.summaryLabel == "Billing", "an ended plan is not shown as billed")
        expect(readOnly.date == Row(label: "Read-only until", value: "November 4, 2026 at 00:00 UTC"), "read-only shows until when")
        expect(readOnly.notice == HomePresentation.Notice(id: "billing", text: "Your plan ended, so this workspace is read-only until November 4, 2026 at 00:00 UTC. "
                                        + "Choose a plan by then, or the files are deleted.", tone: .problem),
               "read-only says why, until when and what to do")
        expect(readOnly.controls == [.init(action: .choosePlan, title: "Choose a Plan…", prominent: true), CloudBillingPresentation.managePlan],
               "read-only offers a plan first")
        expect(make(billingReadOnly, role: "member").notice?.text == "This workspace’s plan ended, so it’s read-only until November 4, 2026 at 00:00 UTC. "
               + "Ask the workspace owner to choose a plan by then, or the files are deleted.", "a member is told to ask the owner")

        let pending = make(billingPendingDeletion)
        expect(pending.date == Row(label: "Deletion scheduled", value: "October 10, 2026 at 00:00 UTC"), "pending deletion shows the date")
        expect(pending.notice == HomePresentation.Notice(id: "billing", text: "The read-only period ended on October 10, 2026 at 00:00 UTC, so this workspace’s "
                                       + "files can be deleted at any time. Choose a plan now to keep them.", tone: .problem),
               "pending deletion explains the date")
        expect(pending.controls == [.init(action: .choosePlan, title: "Choose a Plan…", prominent: true)], "pending deletion offers a plan")
        expect(make(billingDeleting).controls.isEmpty && make(billingDeleting).notice?.tone == .problem, "deleting offers nothing")
        expect(make(billingDeleted).controls == [CloudBillingPresentation.choosePlan], "a deleted workspace can choose a plan again")

        // Free trials (operator decisions 2026-10-27).
        let unpaid = { (role: String, choice: Bool) in
            CloudBillingPresentation.make(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingUnpaid, role: role, unpaid: true).workspaces.first,
                                          state: .loaded, planChoiceAvailable: choice)
        }
        expect(unpaid("owner", true).notice == .init(id: "billing", text: "Start your 7-day free trial to store files in ParaAir Cloud. "
                                                       + "Nothing is charged before it ends.", tone: .attention)
               && unpaid("owner", true).controls == [.init(action: .choosePlan, title: "Start Free Trial…", prominent: true)],
               "a workspace with no storage leads with the free trial")
        expect(unpaid("member", false).controls.isEmpty
               && unpaid("member", false).notice?.text == "This workspace has no storage yet. Ask the workspace owner to choose a plan.",
               "a member is sent to the owner")
        let unpaidUsage = CloudUsagePresentation.make(fixtureMe(stored: 0, billing: billingUnpaid, unpaid: true).workspaces.first, state: .loaded)
        expect(unpaidUsage.unpaid && unpaidUsage.planLine == "No storage yet" && unpaidUsage.usedLine == nil, "no storage shows no figures")
        expect(make(ParaAirCloudBilling(provider: .stripe, status: .none, checkoutAvailable: true, trialDays: 7), choice: true).controls
               == [.init(action: .choosePlan, title: "Start Free Trial…")], "a beta workspace's first plan starts with the trial too")
        let inTrial = make(billingTrial)
        expect(inTrial.date == .init(label: "Free trial ends", value: "October 19, 2026 at 00:00 UTC") && inTrial.summary == "Personal, billed monthly after the trial"
               && inTrial.notice == nil && inTrial.controls == [CloudBillingPresentation.managePlan], "a trial shows when it ends")
        expect(make(billingTrialCancelled).notice?.text == "Your free trial is cancelled and ends on October 19, 2026 at 00:00 UTC, and you won’t be charged. "
               + "Files then stay read-only until November 18, 2026 at 00:00 UTC and are deleted after that. To keep the plan, resume it in Manage Plan.",
               "a cancelled trial says nothing is charged")

        // Cancelled at once outside the app (payments review 2026-11-26): nothing to resume, so a new plan is offered.
        let elsewhere = make(billingCancelledElsewhere)
        expect(elsewhere.date == .init(label: "Ends", value: "December 3, 2026 at 16:00 UTC"), "a plan cancelled elsewhere shows its end with the hour")
        expect(elsewhere.notice?.text == "Your plan was cancelled and ends on December 3, 2026 at 16:00 UTC and can’t be resumed. Files then stay read-only "
               + "until January 2, 2027 at 16:00 UTC and are deleted after that. To keep full access, choose a plan.",
               "a plan cancelled elsewhere says it can't be resumed")
        expect(elsewhere.controls == [.init(action: .choosePlan, title: "Choose a Plan…", prominent: true), CloudBillingPresentation.managePlan],
               "a plan cancelled elsewhere offers a new plan first")
        expect(make(billingCancelled).controls == [CloudBillingPresentation.managePlan], "a plan cancelled in the portal still resumes there")
        expect(!CloudBillingPresentation.holdsPlan(billingCancelledElsewhere) && !CloudBillingPresentation.holdsPlan(billingPastDueEnded)
               && CloudBillingPresentation.holdsPlan(billingActive) && CloudBillingPresentation.holdsPlan(billingPastDue)
               && !CloudBillingPresentation.holdsPlan(billingReadOnly) && !CloudBillingPresentation.holdsPlan(nil),
               "a plan bought over one that is over at the processor isn't settled by the old one")
        expect(CloudAccountModel.pendingLifetime == 3600, "an open payment page is remembered as long as a trial checkout stays open")
        expect(make(billingTrialCancelled).summary == "Personal, billed monthly", "a cancelled trial is never billed after it")

        // The home window carries the billing notice for ParaAir Cloud only; the menu bar panel shows it first.
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)
        let startTrial = HomePresentation.make(scenarios["41-cloud-start-trial"]!)
        expect(startTrial.status.title == "Start your free trial" && startTrial.primary == .init(action: .choosePlan, title: "Start Free Trial…")
               && startTrial.status.detail.contains("Start your 7-day free trial to give it storage, and ParaAir puts it in Finder.")
               && !startTrial.notices.contains { $0.id == "billing" },
               "a new drive with no storage offers the trial before it goes into Finder without duplicating the billing notice: \(startTrial.status.title)")
        var checkingPlan = scenarios["41-cloud-start-trial"]!
        checkingPlan.cloudUsage = CloudUsage(workspace: nil, state: .loading)
        expect(HomePresentation.make(checkingPlan).status.title == "Checking plan and usage…", "an unmounted cloud drive waits for /v1/me")
        var listedTrial = scenarios["41-cloud-start-trial"]!
        listedTrial.otherDrives = [fixtureParaOS]
        let listedTrialHome = HomePresentation.make(listedTrial)
        let selectedTrialRow = listedTrialHome.drives.first { $0.id == HomePresentation.selectedDriveID }
        expect(selectedTrialRow?.action == .choosePlan && selectedTrialRow?.actionTitle == "Start Free Trial…"
               && selectedTrialRow?.stateTitle == CloudUsagePresentation.noStorage,
               "in a multi-drive list, an unmounted unpaid drive offers Start Free Trial… instead of Connect")
        var memberDrive = scenarios["41-cloud-start-trial"]!
        memberDrive.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 0, retained: 0, transfer: 0, billing: ParaAirCloudBilling(provider: .stripe, status: .none),
                                                                 kind: "team", role: "member", unpaid: true).workspaces.first, state: .loaded)
        expect(HomePresentation.make(memberDrive).status.title != "Start your free trial", "a member who can't buy isn't offered the trial")
        let noStorage = HomePresentation.make(scenarios["22-cloud-no-storage"]!)
        expect(noStorage.status.title == "Connected, no storage yet" && noStorage.primary == .init(action: .choosePlan, title: "Start Free Trial…"),
               "a drive with no storage yet leads with the free trial")
        expect(!noStorage.notices.contains { $0.id == "billing" }, "the no-storage status replaces the billing notice on the home window")
        var memberNoStorage = scenarios["22-cloud-no-storage"]!
        memberNoStorage.cloudUsage = CloudUsage(workspace: fixtureMe(stored: 0, billing: ParaAirCloudBilling(provider: .stripe, status: .none),
                                                                     role: "member", unpaid: true).workspaces.first, state: .loaded)
        let memberHome = HomePresentation.make(memberNoStorage)
        expect(memberHome.status.detail == "Ask the workspace owner to choose a ParaAir Cloud plan to add files to this drive."
               && memberHome.primary.action == .openInFinder, "a member with no storage is sent to the owner")
        let home = HomePresentation.make(scenarios["14-cloud-past-due"]!)
        expect(home.notices.first == pastDue.notice && home.status.tone == .good, "past due keeps the drive connected and adds the notice")
        var ownBucket = scenarios["14-cloud-past-due"]!
        ownBucket.storageKind = .ownBucket
        expect(!HomePresentation.make(ownBucket).notices.contains { $0.id == "billing" }, "your own bucket never shows ParaAir billing")
        let fenced = HomePresentation.make(scenarios["15-cloud-read-only"]!)
        expect(fenced.status == .init(title: "Connected, read-only", detail: "You can open, download, move and delete files. New and changed files don’t upload.",
                                      tone: .attention) && fenced.primary.action == .openInFinder,
               "a read-only workspace says so in the drive status")
        var fencedOwnBucket = scenarios["15-cloud-read-only"]!
        fencedOwnBucket.storageKind = .ownBucket
        expect(HomePresentation.make(fencedOwnBucket).status.title == "Connected", "read-only status is ParaAir Cloud only")
        expect(HomePresentation.make(scenarios["16-cloud-pending-deletion"]!).notices.first?.tone == .problem, "pending deletion is a problem")
        expect(HomePresentation.make(scenarios["13-cloud-plan-active"]!).notices.isEmpty, "an active plan adds no notice")

        // What the plan sheet can sell.
        let teamID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"
        let offer = OfferBox().fixture(nil)
        let both = CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta, extra: [fixtureTeam(billing: billingBeta)]),
                                        preferredWorkspaceID: fixtureWorkspaceID, offer: offer)
        expect(both.personal.workspaces.map(\.id) == [fixtureWorkspaceID] && both.team.workspaces.map(\.id) == [teamID],
               "each plan is sold for its own kind of workspace")
        let personalOnly = CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta), preferredWorkspaceID: nil, offer: offer)
        expect(personalOnly.team.reason == "For team workspaces. This account has none yet.", "no team workspace")
        var teamActive = billingActive
        teamActive.plan = .team
        expect(CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta, extra: [fixtureTeam(billing: teamActive)]),
                                    preferredWorkspaceID: nil, offer: offer).team.reason == "Your team already has a plan.", "a paid team")
        expect(CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta,
                                              extra: [fixtureTeam(billing: ParaAirCloudBilling(provider: .paddle, status: .none), role: "admin")]),
                                    preferredWorkspaceID: nil, offer: offer).team.reason == "Only the workspace owner can choose this plan.", "not the owner")
        let notLoaded = CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta), preferredWorkspaceID: nil, offer: nil)
        expect(!notLoaded.personal.available && !notLoaded.team.available, "nothing is on sale before the offer arrives")
        var personalOnlyOffer = offer
        personalOnlyOffer.prices.removeAll { $0.plan == .team }
        expect(!CloudPlanChoice.make(fixtureMe(stored: 1, billing: billingBeta, extra: [fixtureTeam(billing: billingBeta)]),
                                     preferredWorkspaceID: nil, offer: personalOnlyOffer).team.available, "a plan without a price is not on sale")

        // Plan cards: the plan size leads, the price supports it. Every figure comes from the offer.
        expect(CloudPlanOffer.make(.personal, interval: .month, seats: 1, offer: offer)
               == .init(name: "Personal", size: "1 TB", sizeCaption: "of storage for you", price: "$10 per month", detail: "Or $100 a year"),
               "Personal monthly card")
        expect(CloudPlanOffer.make(.personal, interval: .year, seats: 1, offer: offer)?.price == "$100 per year"
               && CloudPlanOffer.make(.personal, interval: .year, seats: 1, offer: offer)?.detail == "Saves $20 a year", "Personal yearly card")
        expect(CloudPlanOffer.make(.team, interval: .month, seats: 3, offer: offer)
               == .init(name: "Team", size: "3 TB", sizeCaption: "3 seats, shared by the team", price: "$48 per month", detail: "$16 per seat"),
               "Team monthly card")
        expect(CloudPlanOffer.make(.team, interval: .year, seats: 3, offer: offer)?.price == "$480 per year"
               && CloudPlanOffer.make(.team, interval: .year, seats: 3, offer: offer)?.detail == "$160 per seat, saves $96 a year", "Team yearly card")
        expect(CloudPlanOffer.make(.team, interval: .month, seats: 1, offer: offer)?.sizeCaption == "1 seat, shared by the team", "one seat is singular")
        expect(CloudPlanOffer.perSeat(interval: .month, offer: offer)
               == .init(name: "Team", size: "1 TB", sizeCaption: "per seat, shared by the team", price: "$16 per seat per month",
                        detail: "Or $160 per seat a year"), "Team that can't be chosen shows per-seat terms")
        expect(CloudPlanOffer.perSeat(interval: .year, offer: offer)?.price == "$160 per seat per year"
               && CloudPlanOffer.perSeat(interval: .year, offer: offer)?.detail == "Saves $32 per seat a year", "per-seat yearly terms")
        expect(CloudPlanOffer.make(.personal, interval: .year, seats: 1, offer: personalOnlyOffer) != nil
               && CloudPlanOffer.make(.team, interval: .year, seats: 3, offer: personalOnlyOffer) == nil, "no card price without an offer price")

        // An open payment page: Finish Payment… instead of a new plan choice, with the state's own notice kept.
        let open = CloudBillingPresentation.make(fixtureMe(stored: 1, billing: billingBeta).workspaces.first, state: .loaded,
                                                 planChoiceAvailable: true, pendingCheckout: true)
        expect(open.controls == [CloudBillingPresentation.finishPayment] && open.notice?.tone == .neutral, "an open payment page is offered again")
        let openReadOnly = CloudBillingPresentation.make(fixtureMe(stored: 1, billing: billingReadOnly).workspaces.first, state: .loaded,
                                                         planChoiceAvailable: true, pendingCheckout: true)
        expect(openReadOnly.controls == [.init(action: .choosePlan, title: "Finish Payment…", prominent: true), CloudBillingPresentation.managePlan]
               && openReadOnly.notice == readOnly.notice, "read-only keeps its notice while a payment page is open")
        // A paid status without a plan the service knows still offers the portal and its dates.
        var unknownPlan = billingActive
        unknownPlan.plan = nil; unknownPlan.interval = nil
        let unknown = make(unknownPlan)
        expect(unknown.summary == nil && unknown.date == Row(label: "Renews", value: "October 12, 2027 at 00:00 UTC") && unknown.controls == [CloudBillingPresentation.managePlan],
               "an unknown paid plan keeps its date and Manage Plan…")
        var crowded = billingPastDue
        crowded.seats = 1001
        expect(make(crowded, kind: "team", seats: 1001).summary == "Team, 1001 seats, billed monthly", "more than 1000 seats still show")

        // Audit 2026-12-15: why a workspace is read-only (`readOnlyReason`), and the one action that helps.
        func readOnlyMe(_ reason: ParaAirCloudBilling.ReadOnlyReason?, role: String = "owner", billing: ParaAirCloudBilling? = nil) -> CloudBillingPresentation {
            CloudBillingPresentation.make(fixtureMe(stored: 1, billing: billing ?? billingReadOnly(reason), role: role, status: "read_only").workspaces.first,
                                          state: .loaded, planChoiceAvailable: false)
        }
        let choose = CloudBillingPresentation.Control(action: .choosePlan, title: "Choose a Plan…", prominent: true)
        let support = CloudBillingPresentation.Control(action: .contactSupport, title: "Contact Support…", prominent: true)
        let declined = readOnlyMe(.firstChargeDeclined)
        expect(declined.notice == .init(id: "billing", text: "Your first payment didn’t go through, so this workspace is read-only until November 4, 2026 at 00:00 UTC. "
                                         + "Choose a plan again by then, or the files are deleted. A new plan is charged right away, with no free trial.", tone: .problem)
               && declined.controls == [choose, CloudBillingPresentation.managePlan], "a declined first charge says so and offers a plan again, charged at once (AB-5)")
        let failed = readOnlyMe(.paymentFailed)
        expect(failed.notice?.text == "Your last payment didn’t go through and the grace period ended, so this workspace is read-only until November 4, 2026 "
               + "at 00:00 UTC. Choose a plan by then, or the files are deleted." && failed.controls == [choose, CloudBillingPresentation.managePlan],
               "a failed renewal past its grace says so; a new plan, not a new card, brings it back")
        let ownerCancelled = readOnlyMe(.cancelled)
        expect(ownerCancelled.notice?.text == "Your plan was cancelled, so this workspace is read-only until November 4, 2026 at 00:00 UTC. "
               + "Choose a plan by then, or the files are deleted." && ownerCancelled.controls == [choose, CloudBillingPresentation.managePlan], "a cancelled plan says it was cancelled")
        let disputed = readOnlyMe(.dispute)
        expect(disputed.notice?.text == "A payment for this workspace is disputed, so it’s read-only while the dispute is reviewed. Contact support to resolve it; "
               + "a new plan won’t lift it. Files are kept while it’s reviewed."
               && disputed.controls == [support, CloudBillingPresentation.managePlan] && disputed.notice?.tone == .problem,
               "a dispute sends the owner to support and sells no plan that wouldn't lift it (PAY-4)")
        // The service holds the purge while a dispute is open (purge_hold "review"), so no deletion date applies.
        expect(disputed.date == nil && !(disputed.notice?.text.contains("deleted") ?? true)
               && readOnlyMe(.dispute, role: "member").date == nil && !(readOnlyMe(.dispute, role: "member").notice?.text.contains("deleted") ?? true),
               "a disputed workspace shows no deletion deadline that doesn't apply")
        let deleting = readOnlyMe(.accountDeletion)
        expect(deleting.notice?.text == "This workspace was closed because your ParaAir Cloud account was deleted." && deleting.controls.isEmpty
               && deleting.date == nil,
               "a workspace closed by account deletion says so and offers nothing that can't help")
        let closed = CloudBillingPresentation.make(fixtureMe(stored: 1, billing: ParaAirCloudBilling(provider: .stripe, status: .none, readOnlyReason: .accountDeletion),
                                                             kind: "team", role: "member", status: "suspended").workspaces.first,
                                                   state: .loaded, planChoiceAvailable: false)
        expect(closed.notice?.text == "This workspace was closed because its owner’s ParaAir Cloud account was deleted." && closed.controls.isEmpty,
               "a member sees why the owner's deletion closed the workspace, whatever its status")
        expect(readOnlyMe(.init(rawValue: "under_review")).notice == readOnlyMe(nil).notice && readOnlyMe(nil).notice?.text.hasPrefix("Your plan ended") == true,
               "an unknown reason reads like no reason: the generic read-only wording")
        expect(readOnlyMe(.firstChargeDeclined, role: "member").notice?.text == "This workspace’s first payment didn’t go through, so it’s read-only until "
               + "November 4, 2026 at 00:00 UTC. Ask the workspace owner to choose a plan by then, or the files are deleted.", "a member is sent to the owner")
        expect(!readOnlyMe(.dispute, role: "member").controls.contains { $0.action == .contactSupport || $0.action == .choosePlan },
               "a member isn't sent to support or sold a plan for the owner's disputed payment")
        // A dispute while billing still reads active: the notice says why, instead of only "Renews" (PAY-4).
        let activeDispute = readOnlyMe(.dispute, billing: billingDispute)
        expect(activeDispute.notice == .init(id: "billing", text: CloudBillingPresentation.disputeText(owner: true), tone: .problem)
               && activeDispute.controls == [support, CloudBillingPresentation.managePlan] && activeDispute.planNote == nil,
               "an open dispute on an active plan is explained, with Contact Support… first")
        var activeNoReason = billingActive
        activeNoReason.provider = .stripe
        let readOnlyActive = readOnlyMe(nil, billing: activeNoReason)
        expect(readOnlyActive.notice?.tone == .problem && readOnlyActive.controls.first == support,
               "a read-only workspace whose plan reads active is never silent, even from a service without the reason")
        expect(make(billingDispute).notice == nil, "the reason alone doesn't make a writable workspace read-only")
        // Past due with a cancellation scheduled: never "update your payment method to keep your plan" (AB-3).
        let pastDueCancelled = make(billingPastDueCancelled)
        expect(pastDueCancelled.notice?.text == "Your plan is cancelled, so there’s no need to update your payment method. "
               + "Everything keeps working until October 26, 2026 at 00:00 UTC. After that this workspace is read-only."
               + " To keep it, resume the plan in Manage Plan."
               && pastDueCancelled.controls == [CloudBillingPresentation.managePlan],
               "past due with a cancellation offers no payment update, but Manage Plan… still resumes it")
        var pastDueCancelledNoPortal = billingPastDueCancelled
        pastDueCancelledNoPortal.portalAvailable = false
        expect(make(pastDueCancelledNoPortal).controls.isEmpty && make(pastDueCancelledNoPortal).notice?.text.contains("Manage Plan") == false,
               "without the portal, no Manage Plan… and no line pointing at it")
        expect(make(billingPastDueCancelled, role: "member").notice?.text.contains("Manage Plan") == false,
               "a member isn't told to resume the owner's plan")
        var pastDueCancelledEnded = billingPastDueCancelled
        pastDueCancelledEnded.checkoutAvailable = true
        expect(make(pastDueCancelledEnded).notice?.text == "Your plan is cancelled. Everything keeps working until October 26, 2026 at 00:00 UTC. "
               + "To keep full access after that, choose a plan." && make(pastDueCancelledEnded).controls == [choose],
               "after the processor ends a cancelled plan, the app says it was cancelled and offers a new one")
        // The owner of an unpaid workspace when nothing can be bought: never "ask the workspace owner" (AB-4).
        let nothingToBuy = CloudBillingPresentation.make(fixtureMe(stored: 0, retained: 0, transfer: 0, billing: billingNothingToBuy, unpaid: true)
                                                            .workspaces.first, state: .loaded, planChoiceAvailable: false)
        expect(nothingToBuy.notice?.text == "Plans can’t be bought right now, so this workspace has no storage yet. Try again later."
               && nothingToBuy.noStorageDetail == nothingToBuy.notice?.text && nothingToBuy.controls.isEmpty,
               "an owner with nothing to buy is told plans can't be bought right now")
        let nothingHome = HomePresentation.make(Dictionary(uniqueKeysWithValues: homeScenarios)["43-cloud-plans-unavailable"]!)
        expect(nothingHome.status.detail == nothingToBuy.notice?.text && !nothingHome.status.detail.contains("Ask the workspace owner"),
               "the home window doesn't send the owner to themselves: \(nothingHome.status.detail)")
        // Manage Plan is described honestly: it can't switch plans (PAY-6, AB-6).
        expect(active.planNote == "Manage Plan updates your payment method, cancels or resumes the plan, and shows invoices. "
               + "To switch to another plan or billing period, cancel this plan in Manage Plan, then choose a new one when it ends."
               && inTrial.planNote == active.planNote && cancelled.planNote == nil && pastDue.planNote == nil,
               "a paid plan says what Manage Plan does and how to switch")
        expect(make(billingActive, role: "member").planNote == nil, "the plan note is for the owner who can open Manage Plan")
        // Clicking Deny in the browser is a cancelled sign-in, not an invite problem (OAUTH-3).
        expect(CloudAccountModel.message(OAuthError.authorizationDenied) == "Sign-in was cancelled in the browser. Sign in again when you’re ready.",
               "Deny reads as a cancelled sign-in")

        // Copy: no em dashes anywhere in billing text.
        var copy: [String] = []
        for presentation in [beta, active, cancelled, pastDue, member, readOnly, pending, make(billingDeleting), make(billingDeleted),
                             declined, failed, ownerCancelled, disputed, deleting, closed, activeDispute, readOnlyActive, pastDueCancelled, nothingToBuy,
                             readOnlyMe(.dispute, role: "member"), readOnlyMe(.accountDeletion, role: "member"), readOnlyMe(nil, role: "member", billing: activeNoReason)] {
            copy += [presentation.planNote, presentation.noStorageDetail].compactMap { $0 }
            copy += [presentation.summary, presentation.date?.label, presentation.date?.value, presentation.notice?.text].compactMap { $0 }
            copy += presentation.controls.map(\.title)
        }
        for plan in ParaAirCloudBilling.Plan.allCases {
            for interval in ParaAirCloudBilling.Interval.allCases {
                for card in [CloudPlanOffer.make(plan, interval: interval, seats: 3, offer: offer), .perSeat(interval: interval, offer: offer),
                             .unpriced(plan, interval: interval)].compactMap({ $0 }) {
                    copy += [card.name, card.size, card.sizeCaption, card.price, card.detail]
                }
                for seller in [ParaAirCloudBilling.Provider.stripe, .paddle] {
                    let quoted = OfferBox(provider: seller).fixture(ParaAirCloudOfferRequest(plan: plan, interval: interval,
                                                                                            seats: plan == .team ? 3 : 1, extraStorageTb: 1))
                    guard let terms = quoted.quote.flatMap(ParaAirCloudCheckoutTerms.init) else { failures.append("fixture terms parse"); continue }
                    copy += [terms.heading, terms.priceLine, terms.renewalConsent, terms.documentsConsent, CloudPlanSheet.seller(quoted)] + terms.bullets
                        + terms.summary
                }
            }
        }
        copy += [both.team.reason, personalOnly.team.reason, open.notice?.text].compactMap { $0 } + open.controls.map(\.title)
        expect(!copy.joined(separator: "\n").contains("\u{2014}"), "billing copy avoids em dashes")
        return failures
    }

    static func details(for input: HomeInputs) -> HomeDetails {
        HomeDetails(driveIcon: nil, storageSummary: input.storageSummary, mountPath: input.mountPath,
                    stateFolder: "/Users/example/Library/Application Support/StreamDrive")
    }

    // MARK: Logic checks

    static func checkPresentation() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)
        let elsewhere = HomePresentation.make(scenarios["17-owned-elsewhere"]!)
        expect(elsewhere.status.title == "Read-only on this Mac" && elsewhere.status.tone == .attention
               && elsewhere.status.detail.contains("Studio Mac") && elsewhere.primary.action == .openInFinder,
               "a drive another Mac took over reads as read-only and names that Mac")
        expect(elsewhere.notices.contains { $0.id == "upload-elsewhere" && $0.text.contains("2 changes") && $0.text.contains("Studio Mac") },
               "changes made before the takeover are explained, not counted as waiting")
        expect(!elsewhere.notices.contains { $0.id == "upload-waiting" }, "refused changes aren't 'waiting to upload'")
        let failing = HomePresentation.make(scenarios["18-index-backup-failing"]!)
        expect(failing.notices.contains { $0.id == "index-backup" && $0.text.contains("out of date") && $0.text.contains("no connection to your storage")
                                          && !$0.text.contains("JuiceFS") }, "a failing index backup is shown in plain words")
        expect(IndexBackupLine.make(IndexBackupStatus(lastBackupNanoseconds: 1, lastError: "JuiceFS backupMeta failed: Read-only file system",
                                                      lastErrno: EROFS), now: Date()).problem == nil,
               "a drive another Mac owns gets no backup notice; its status explains")
        expect(IndexBackupLine.make(IndexBackupStatus(lastError: "JuiceFS backupMeta failed: Bad address", lastErrno: EFAULT), now: Date())
                .problem?.contains("(bad address)") == true, "unknown errors drop the native operation name")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recent = IndexBackupLine.make(IndexBackupStatus(lastBackupNanoseconds: Int64((now.timeIntervalSince1970 - 720) * 1e9)), now: now)
        expect(recent.value == "Backed up 12 minutes ago" && recent.problem == nil, "index backup line: \(recent.value)")
        let never = IndexBackupLine.make(IndexBackupStatus(lastError: "offline"), now: now)
        expect(never.value == "Not backed up yet" && never.problem?.contains("can’t be opened on another Mac") == true,
               "a drive never backed up says so")
        let stored = JuiceFSBackend.StoredDrive(volume: "streamdrive-smoke-3fa9", latestBackup: "meta/dump-2033-05-18-033320.json.gz",
                                                owner: .init(id: "a", name: "Studio Mac", at: now.addingTimeInterval(-7200), drive: "Client Footage"))
        expect(RecoverDrivePrompt.title(stored, now: now) == "Client Footage · Studio Mac, 2 hours ago",
               "drive list title: \(RecoverDrivePrompt.title(stored, now: now))")
        let anonymous = JuiceFSBackend.StoredDrive(volume: "streamdrive-smoke-3fa9", latestBackup: "meta/dump-2033-05-18-033320.json.gz", owner: nil)
        expect(RecoverDrivePrompt.title(anonymous, now: now) == "streamdrive-smoke-3fa9", "a drive without an owner record shows its folder")
        let failingUploads = HomePresentation.make(scenarios["19-uploads-failing"]!)
        let failingNotice = failingUploads.notices.first { $0.id == "upload-failing" }
        expect(failingNotice?.tone == .attention && failingNotice?.text.hasPrefix("Couldn’t upload 3 files: your storage refused access") == true
               && failingNotice?.text.contains("waited 2 hours") == true && failingNotice?.action == nil,
               "failing uploads name the cause and the oldest change's wait: \(failingNotice?.text ?? "none")")
        expect(failingUploads.notices.contains { $0.id == "upload-waiting" && $0.text == "1 file is waiting to upload." },
               "failing files aren't also counted as waiting")
        var failingWithAccessIssue = scenarios["19-uploads-failing"]!
        failingWithAccessIssue.connectionIssue = "Reconnect your saved storage connection in Storage settings."
        let explained = HomePresentation.make(failingWithAccessIssue)
        expect(!explained.notices.contains { $0.id == "upload-failing" }
               && explained.notices.contains { $0.id == "upload-waiting" && $0.text == "4 files are waiting to upload." },
               "refused access the status already explains isn't repeated as a failure")
        let conflicted = HomePresentation.make(scenarios["20-conflicts"]!)
        expect(conflicted.notices.contains { $0.id == "upload-conflicts" && $0.action == .reviewChanges && $0.actionTitle == "Review…" },
               "conflicts offer the review sheet")
        let refusedByPlan = HomePresentation.make(scenarios["21-cloud-read-only-changes"]!)
        expect(refusedByPlan.notices.contains { $0.id == "upload-elsewhere" && $0.text.contains("plan is read-only") && !$0.text.contains("took over")
                                                && $0.action == .reviewChanges },
               "changes a read-only plan refuses name the plan, not another Mac")
        failures += checkUploadActivity()
        failures += checkDriveList(scenarios)
        let first = HomePresentation.make(scenarios["1-first-run"]!)
        expect(first.primary.action == .addStorage, "first run offers Add Storage")
        expect(first.steps.map(\.state) == [.done, .current, .upcoming, .upcoming], "with the switch on, storage is the current step")
        var unchecked = scenarios["1-first-run"]!; unchecked.extensionState = .unchecked
        let pending = HomePresentation.make(unchecked)
        expect(pending.primary.action == .openSystemSettings && pending.primary.enabled && pending.status.tone == .working
               && pending.steps.first?.state == .current,
               "before the first check answers, the switch is pending and no storage action is offered")
        let ready = HomePresentation.make(scenarios["2-storage-ready"]!)
        expect(ready.primary.action == .createDrive, "saved storage without a drive offers Create Drive")
        expect(ready.steps.map(\.state) == [.done, .done, .current, .upcoming], "ready storage marks the drive step current")
        let turnOn = HomePresentation.make(scenarios["3-turn-on"]!)
        expect(turnOn.primary.action == .openSystemSettings && turnOn.offersCheckAgain, "disabled extension opens System Settings")
        expect(turnOn.steps.isEmpty, "a Mac with a drive has no setup checklist; the status leads with the switch")
        let turnOnFirst = HomePresentation.make(scenarios["24-turn-on-first"]!)
        expect(turnOnFirst.primary.action == .openSystemSettings && turnOnFirst.offersCheckAgain,
               "a new Mac turns ParaAir on before anything else")
        expect(turnOnFirst.steps.map(\.state) == [.current, .upcoming, .upcoming, .upcoming], "setup starts with the switch")
        expect(turnOnFirst.steps.first?.detail.contains("By Category → File System Extensions") == true
               && turnOnFirst.status.detail.contains("ParaAir file system")
               && turnOnFirst.status.detail.contains("ParaAir Extensions (FSKit Modules) doesn’t stay on"),
               "the switch step names the list and switch that work and warns about the sheet that doesn't")
        expect(turnOnFirst.showsSwitchPicture, "the switch step shows the picture of the right switch")
        let couldntConnect = HomePresentation.make(scenarios["36-couldnt-connect"]!)
        expect(couldntConnect.status.title == "Couldn’t connect ParaAir Cloud" && couldntConnect.primary.action == .openSystemSettings
               && couldntConnect.offersTryAgain && couldntConnect.showsSwitchPicture
               && couldntConnect.status.detail.contains("By Category → File System Extensions")
               && couldntConnect.status.detail.contains("off and on again"),
               "a failed mount with the switch reading on walks through the switch again, with the picture and Try Again")
        var failedThenMounted = scenarios["36-couldnt-connect"]!; failedThenMounted.mounted = true
        expect(HomePresentation.make(failedThenMounted).status.title == "Connected", "a mounted drive never shows the failed step")
        var failedAmongSeveral = scenarios["30-drives-other-failed"]!; failedAmongSeveral.mounted = false; failedAmongSeveral.mountFailed = true
        let several = HomePresentation.make(failedAmongSeveral)
        expect(several.notices.first?.id == "selected-mount-failed" && several.notices.first?.action == .openSystemSettings
               && several.notices.first?.text.contains("off and on again") == true && !several.drives.isEmpty,
               "with several drives, a failed mount of the selected one gets a notice with the switch step, and the list stays")
        let approval = HomePresentation.make(scenarios["37-allow-login-items"]!)
        expect(approval.status.title == HomePresentation.volumesApprovalTitle && approval.primary.action == .openLoginItems
               && !approval.showsSwitchPicture && !approval.offersTryAgain
               && approval.status.detail.contains("Login Items & Extensions") && approval.status.detail.contains("/Volumes"),
               "on macOS 26 the drive asks once for the /Volumes helper in Login Items, with a button that opens it")
        var approvalSwitchOff = scenarios["37-allow-login-items"]!; approvalSwitchOff.extensionState = .disabled
        expect(HomePresentation.make(approvalSwitchOff).status.title == HomePresentation.make(scenarios["24-turn-on-first"]!).status.title,
               "the file system switch comes before the Login Items step")
        var approvalFailed = scenarios["37-allow-login-items"]!; approvalFailed.mountFailed = true
        expect(HomePresentation.make(approvalFailed).status.title == HomePresentation.volumesApprovalTitle,
               "a failed mount while the helper waits still shows the Login Items step")
        var approvalSeveral = scenarios["30-drives-other-failed"]!; approvalSeveral.mounted = false; approvalSeveral.needsVolumesApproval = true
        approvalSeveral.mountFailed = true
        let approvalList = HomePresentation.make(approvalSeveral)
        expect(approvalList.notices.first?.id == "selected-needs-volumes-approval" && approvalList.notices.first?.action == .openLoginItems
               && !approvalList.notices.contains { $0.id == "selected-mount-failed" },
               "with several drives, macOS 26 gets the Login Items notice, not the switch notice")
        var failedSwitchOff = scenarios["36-couldnt-connect"]!; failedSwitchOff.extensionState = .disabled
        expect(HomePresentation.make(failedSwitchOff).status.title == HomePresentation.make(scenarios["24-turn-on-first"]!).status.title
               || HomePresentation.make(failedSwitchOff).primary.action == .openSystemSettings && !HomePresentation.make(failedSwitchOff).offersTryAgain,
               "when the switch reads off after all, the regular first step wins")
        var notListed = scenarios["24-turn-on-first"]!; notListed.extensionState = .notDiscovered
        expect(!HomePresentation.make(notListed).showsSwitchPicture, "no picture when macOS hasn't listed ParaAir")
        expect(!HomePresentation.make(scenarios["5-connected"]!).showsSwitchPicture, "no picture once connected")
        var storageWithSwitchOff = scenarios["2-storage-ready"]!; storageWithSwitchOff.extensionState = .disabled
        expect(HomePresentation.make(storageWithSwitchOff).primary.action == .openSystemSettings,
               "saved storage still waits for the switch first")
        var firstCheck = scenarios["1-first-run"]!; firstCheck.extensionState = .unchecked; firstCheck.checkingExtension = true
        let checkingFirst = HomePresentation.make(firstCheck)
        expect(checkingFirst.primary.busy && checkingFirst.primary.action == .openSystemSettings,
               "the first extension check shows as checking, not as storage setup")
        var recheck = scenarios["24-turn-on-first"]!; recheck.checkingExtension = true
        expect(HomePresentation.make(recheck).status.title == turnOnFirst.status.title,
               "re-checking a switch that's off doesn't flicker to a checking state")
        let stillOff = HomePresentation.make(scenarios["25-still-off"]!)
        expect(stillOff.status.title == "That switch didn’t save" && stillOff.status.detail.contains("By Category")
               && stillOff.status.detail.contains("ParaAir Extensions") && stillOff.showsSwitchPicture
               && stillOff.status.detail.contains("Quit and reopen ParaAir"), "coming back with the switch off explains the usual cause")
        expect(stillOff.notices.contains { $0.id == "other-copies" && $0.action == .showOtherCopies && $0.actionTitle == "Show in Finder"
                                           && ($0.text.contains("~/Downloads") || $0.text.contains("/Users/maya/Downloads")) },
               "another copy of ParaAir is named with a way to find it")
        var turnedOff = scenarios["3-turn-on"]!; turnedOff.extensionTurnedOff = true
        let offAgain = HomePresentation.make(turnedOff)
        expect(offAgain.status.title == "ParaAir’s switch is off again" && offAgain.status.detail.contains("connects by itself")
               && offAgain.showsSwitchPicture && offAgain.primary.action == .openSystemSettings,
               "a switch macOS turned off after an update says so and offers the one-click step")
        turnedOff.extensionStillOff = true
        expect(HomePresentation.make(turnedOff).status.title == "That switch didn’t save", "a failed attempt still explains the sheet")
        let afterUpdate = HomePresentation.make(scenarios["44-off-after-update"]!)
        expect(afterUpdate.status.title == HomePresentation.offAfterUpdateTitle
               && afterUpdate.status.detail.contains("macOS turns \(ExtensionSetupGuidance.switchName) off when ParaAir updates")
               && afterUpdate.status.detail.contains("One click") && afterUpdate.status.detail.contains("File System Extensions list")
               && afterUpdate.showsSwitchPicture && afterUpdate.primary.action == .openSystemSettings && afterUpdate.offersCheckAgain,
               "right after an update, the switch step says macOS turned it off and that one click turns it back on")
        var afterUpdateNotOn = scenarios["3-turn-on"]!; afterUpdateNotOn.extensionOffAfterUpdate = true
        expect(HomePresentation.make(afterUpdateNotOn).status.title == HomePresentation.make(scenarios["3-turn-on"]!).status.title,
               "a switch that was never on isn't blamed on the update")
        var afterUpdateStillOff = scenarios["44-off-after-update"]!; afterUpdateStillOff.extensionStillOff = true
        expect(HomePresentation.make(afterUpdateStillOff).status.title == "That switch didn’t save",
               "after a try that didn't save, the sheet is explained instead")
        var afterUpdateSeveral = scenarios["31-drives-switch-off"]!
        afterUpdateSeveral.extensionTurnedOff = true; afterUpdateSeveral.extensionOffAfterUpdate = true
        expect(HomePresentation.make(afterUpdateSeveral).status.title == HomePresentation.offAfterUpdateTitle,
               "with several drives too")
        let otherApproval = HomePresentation.make(scenarios["45-drives-other-needs-login-items"]!)
        expect(otherApproval.notices.first?.id == "other-needs-volumes-approval" && otherApproval.notices.first?.action == .openLoginItems
               && otherApproval.notices.first?.text.hasPrefix("ParaOS: ") == true,
               "another folder's drive waiting for the /Volumes helper gets the Login Items step, named, with its button")
        var otherApprovalSwitchOff = scenarios["45-drives-other-needs-login-items"]!; otherApprovalSwitchOff.extensionState = .disabled
        expect(!HomePresentation.make(otherApprovalSwitchOff).notices.contains { $0.id == "other-needs-volumes-approval" },
               "the file system switch still comes first")
        var bothApproval = approvalSeveral; bothApproval.volumesApprovalOther = "ParaOS"
        expect(HomePresentation.make(bothApproval).notices.filter { $0.action == .openLoginItems }.count == 1,
               "one Login Items notice when the selected drive waits too")
        let copyChecked = [HomePresentation.offAfterUpdateTitle, HomePresentation.offAfterUpdateDetail]
        expect(!copyChecked.joined().contains("\u{2014}"), "update copy avoids em dashes")
        var mountedWithCopy = scenarios["5-connected"]!; mountedWithCopy.otherCopies = ["/a/ParaAir.app", "/b/ParaAir.app"]
        expect(HomePresentation.make(mountedWithCopy).notices.contains { $0.id == "other-copies" && $0.text.hasPrefix("2 other copies") },
               "several other copies are counted")
        let checking = HomePresentation.make(scenarios["4-checking"]!)
        expect(!checking.primary.enabled && checking.primary.busy, "checking storage disables the action")
        let connected = HomePresentation.make(scenarios["5-connected"]!)
        expect(connected.primary.action == .openInFinder && connected.steps.isEmpty, "healthy mount shows Open in Finder, no checklist")
        expect(connected.status.tone == .good, "healthy mount is good")
        let mountedIssue = HomePresentation.make(scenarios["6-connected-sign-in"]!)
        expect(mountedIssue.primary.action == .signInAgain && mountedIssue.offersOpenInFinder,
               "mounted drive with expired access asks to sign in and keeps Open in Finder")
        expect(mountedIssue.status.tone == .attention, "mounted drive with expired access is not shown as healthy")
        let issue = HomePresentation.make(scenarios["7-sign-in-needed"]!)
        expect(issue.primary.action == .signInAgain && issue.status.tone == .problem, "unmounted drive with expired access")
        expect(issue.steps.isEmpty && issue.status.title == "Storage access needed",
               "one drive that needs sign-in leads with it, without the setup checklist")
        let connecting = HomePresentation.make(scenarios["8-connecting"]!)
        expect(connecting.primary.busy && connecting.notices.contains { $0.id == "mount" }, "connecting shows progress and message")
        var renewal = scenarios["5-connected"]!
        renewal.renewalError = "Network unavailable"
        expect(HomePresentation.make(renewal).notices.contains { $0.id == "renewal" }, "renewal error shown when no connection issue")
        renewal.connectionIssue = "Sign in"
        expect(!HomePresentation.make(renewal).notices.contains { $0.id == "renewal" }, "renewal error folded into connection issue")
        for (name, input) in homeScenarios {
            let presentation = HomePresentation.make(input)
            let text = ([presentation.status.title, presentation.status.detail, presentation.primary.title]
                        + presentation.steps.flatMap { [$0.title, $0.detail] } + presentation.notices.map(\.text)
                        + presentation.drives.flatMap { [$0.name, $0.storage, $0.stateTitle, $0.actionTitle ?? ""] }).joined(separator: "\n")
            expect(!text.contains("\u{2014}"), "\(name): copy avoids em dashes")
            expect(!text.lowercased().contains("juicefs") && !text.lowercased().contains("metadata"), "\(name): copy avoids engine jargon")
        }
        return failures
    }

    /// Several drives (issue #35): every known drive is listed with its one action, the status sums them up, a drive that
    /// can't connect never hides one that works, and every problem names its drive.
    static func checkDriveList(_ scenarios: [String: HomeInputs]) -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("drive list: " + message) } }

        let owner = HomePresentation.make(scenarios["26-drives-one-needs-sign-in"]!)
        expect(owner.status.title == "2 drives connected · R2 Test needs sign-in" && owner.status.tone == .attention,
               "one drive needing sign-in beside two working ones: \(owner.status.title)")
        expect(owner.drives.map(\.name) == ["ParaOS", "ParaOS-B", "R2 Test"], "working drives come first: \(owner.drives.map(\.name))")
        expect(owner.drives.map(\.stateTitle) == ["Connected", "Connected", "Needs sign-in"]
               && owner.drives.map(\.actionTitle) == ["Open in Finder", "Open in Finder", "Sign In Again…"],
               "each drive shows its state and the one action it needs")
        let r2 = owner.drives.first { $0.name == "R2 Test" }
        expect(r2?.id == HomePresentation.selectedDriveID && r2?.action == .signInAgain && r2?.switchesFolder == false,
               "the selected drive signs in where it is")
        expect(owner.drives.first?.storage == "ParaAir Cloud · " + fixtureEmail, "rows show the storage")
        expect(!owner.showsPrimary && owner.steps.isEmpty, "the rows carry the actions; no primary button, no checklist")
        expect(owner.notices.contains { $0.id == "drive-selected" && $0.text == "R2 Test: Cloudflare sign-in expired. Sign in again in Storage Settings." },
               "the problem notice names its drive")
        expect(!owner.status.title.contains("Storage access") && !owner.status.detail.contains("sign-in"),
               "one drive's problem isn't the window's status")
        expect(HomePresentation.make(scenarios["7-sign-in-needed"]!).status.title == "Storage access needed",
               "a Mac whose only drive needs sign-in still leads with it")

        // Remove from List…: only another folder's drive that isn't mounted or connecting; never the selected one.
        expect(owner.drives.allSatisfy { !$0.removable }, "connected drives and the selected drive can't be removed")
        let failedRows = HomePresentation.make(scenarios["30-drives-other-failed"]!).drives
        expect(failedRows.filter(\.removable).map(\.name) == ["ParaOS-B", "Archive"], "Off drives of other folders can be removed")
        expect(HomePresentation.make(scenarios["28-drives-all-blocked"]!).drives.first { $0.name == "ParaOS" }?.removable == true,
               "another folder's drive that needs sign-in can be removed")
        expect(HomePresentation.make(scenarios["29-drives-connecting"]!).drives.allSatisfy { !$0.removable },
               "a connecting drive can't be removed")

        let together = HomePresentation.make(scenarios["27-drives-connected"]!)
        expect(together.status.title == "2 drives connected" && together.status.tone == .good
               && together.status.detail == "Files download in pieces as apps read them.", "all connected: \(together.status.title)")
        expect(together.drives.first?.id == HomePresentation.selectedDriveID, "among working drives the selected folder's leads")
        expect(together.notices.contains { $0.id == "upload-waiting" && $0.text == "Client Footage: 2 files are waiting to upload." },
               "the selected drive's notices name it beside other drives")
        var pending = scenarios["27-drives-connected"]!
        pending.mountMessage = "macOS is still opening the drive. ParaAir will finish setup when it replies."
        pending.mountMessageDrive = "ParaOS"
        expect(HomePresentation.make(pending).notices.contains { $0.id == "mount" && $0.text.hasPrefix("ParaOS: macOS is still opening") },
               "a mount message names the drive that is mounting")
        var renewal = scenarios["27-drives-connected"]!
        renewal.renewalError = "ParaAir Cloud couldn’t be reached to renew sign-in. ParaAir keeps trying."
        renewal.indexBackup = scenarios["18-index-backup-failing"]!.indexBackup
        let renewalNotices = HomePresentation.make(renewal).notices
        expect(renewalNotices.contains { $0.id == "renewal" && $0.text.hasPrefix("Client Footage: ParaAir Cloud couldn’t be reached") }
               && renewalNotices.contains { $0.id == "index-backup" && $0.text.hasPrefix("Client Footage: ParaAir couldn’t back up") },
               "renewal and index backup notices name their drive")

        let blocked = HomePresentation.make(scenarios["28-drives-all-blocked"]!)
        expect(blocked.status.title == "Storage access needed" && blocked.status.tone == .problem,
               "every drive blocked: \(blocked.status.title)")
        expect(blocked.notices.filter { $0.id.hasPrefix("drive-") }.map(\.text)
                == ["Client Footage: Cloudflare sign-in expired. Sign in again in Storage Settings.",
                    "ParaOS: Your ParaAir Cloud sign-in ended. Sign in again in Storage Settings."],
               "each blocked drive has its own named notice")
        expect(blocked.drives.first { $0.name == "ParaOS" }?.switchesFolder == true,
               "signing in to another folder's drive selects that folder first")

        let connecting = HomePresentation.make(scenarios["29-drives-connecting"]!)
        expect(connecting.status.title == "1 drive connected · ParaOS is connecting" && connecting.status.tone == .working,
               "a drive still connecting: \(connecting.status.title)")
        expect(connecting.drives.last?.action == nil && connecting.drives.last?.stateTitle == "Connecting…", "a connecting drive waits")

        let failed = HomePresentation.make(scenarios["30-drives-other-failed"]!)
        expect(failed.status.title == "1 drive connected · ParaOS-B didn’t connect" && failed.status.tone == .attention,
               "a drive that didn't open: \(failed.status.title)")
        expect(failed.drives.map(\.name) == ["ParaAir Cloud", "ParaOS-B", "Archive"]
               && failed.drives.last?.tone == .neutral && failed.drives.last?.action == .connectDrive
               && failed.drives[1].tone == .attention, "an Off drive offers Connect; only the failed one asks for attention")
        expect(failed.notices.contains { $0.text == "ParaOS-B: " + KnownDrive.didNotConnect } && !failed.notices.contains { $0.text.hasPrefix("Archive") },
               "a drive that is simply off gets no notice")

        let switchOff = HomePresentation.make(scenarios["31-drives-switch-off"]!)
        expect(switchOff.primary.action == .openSystemSettings && switchOff.showsPrimary && switchOff.offersCheckAgain
               && switchOff.showsSwitchPicture && switchOff.drives.count == 3 && switchOff.steps.isEmpty,
               "the switch still leads when it stops every drive, and the drives stay listed")

        // Review fixes on #36.
        let readOnly = HomePresentation.make(scenarios["32-drives-cloud-read-only"]!)
        expect(readOnly.drives.first?.stateTitle == "Connected"
               && readOnly.notices.contains { $0.id == "read-only" && $0.text == "ParaAir Cloud: " + HomePresentation.readOnlyNotice },
               "a read-only workspace without billing keeps its warning beside other drives")
        var billedReadOnly = scenarios["15-cloud-read-only"]!
        billedReadOnly.otherDrives = [fixtureParaOS]
        let billed = HomePresentation.make(billedReadOnly).notices
        expect(billed.contains { $0.id == "billing" && $0.text.hasPrefix("ParaAir Cloud: ") } && !billed.contains { $0.id == "read-only" },
               "billing that already explains read-only isn't repeated")
        var noStorageListed = scenarios["22-cloud-no-storage"]!
        noStorageListed.otherDrives = [fixtureParaOS]
        expect(HomePresentation.make(noStorageListed).notices.contains { $0.id == "billing" && $0.text.hasPrefix("ParaAir Cloud: ") },
               "a workspace with no storage yet keeps its billing notice beside other drives")
        var mountingElsewhere = HomeInputs()
        mountingElsewhere.credentialCheckFinished = true; mountingElsewhere.extensionState = .enabled
        var paraOSConnecting = fixtureParaOS
        paraOSConnecting.state = .connecting; paraOSConnecting.mounted = false
        mountingElsewhere.otherDrives = [paraOSConnecting]
        mountingElsewhere.mountMessage = "macOS is still opening the drive. ParaAir will finish setup when it replies."
        mountingElsewhere.mountMessageDrive = "ParaOS"
        expect(HomePresentation.make(mountingElsewhere).notices.contains { $0.id == "mount" && $0.text.hasPrefix("ParaOS: macOS is still opening") },
               "another drive's mount message keeps its name with no drive selected")
        mountingElsewhere.mountMessage = "Couldn’t open System Settings."
        mountingElsewhere.mountMessageDrive = nil
        expect(HomePresentation.make(mountingElsewhere).notices.contains { $0.id == "mount" && $0.text == "Couldn’t open System Settings." },
               "a message about no single drive isn't given a drive's name")
        var selectedWaits = scenarios["27-drives-connected"]!
        selectedWaits.mounted = false; selectedWaits.uploadActivity = nil
        selectedWaits.otherDrives = [paraOSConnecting, fixtureArchiveOff]
        expect(HomePresentation.make(selectedWaits).drives.allSatisfy(\.enabled), "nothing waits while no mount runs")
        selectedWaits.otherMountRunning = true
        let waits = HomePresentation.make(selectedWaits).drives
        expect(waits.first { $0.id == HomePresentation.selectedDriveID }.map { $0.action == .connectDrive && !$0.enabled } == true
               && waits.first { $0.name == "Archive" }?.enabled == true,
               "while another drive mounts, the selected drive's Connect waits; another folder's Connect still queues")
        var switchWaits = scenarios["28-drives-all-blocked"]!
        expect(HomePresentation.make(switchWaits).drives.first { $0.name == "ParaOS" }?.enabled == true, "switching folders is open when idle")
        switchWaits.otherMountRunning = true
        expect(HomePresentation.make(switchWaits).drives.first { $0.name == "ParaOS" }?.enabled == false, "switching folders waits for a mount")
        switchWaits.otherMountRunning = false; switchWaits.creatingDrive = true
        expect(HomePresentation.make(switchWaits).drives.first { $0.name == "ParaOS" }?.enabled == false,
               "switching folders waits for a drive being created")

        var many = scenarios["26-drives-one-needs-sign-in"]!
        many.otherDrives.append(scenarios["28-drives-all-blocked"]!.otherDrives[0])
        expect(HomePresentation.make(many).status.title == "2 drives connected · 2 drives need sign-in", "several problems are counted")
        var elsewhere = HomeInputs()
        elsewhere.credentialCheckFinished = true; elsewhere.extensionState = .enabled
        elsewhere.readyConnectionName = "Cloudflare R2"
        elsewhere.otherDrives = [fixtureParaOS]
        let onlyOther = HomePresentation.make(elsewhere)
        expect(onlyOther.status.title == "1 drive connected" && onlyOther.steps.isEmpty && onlyOther.drives.map(\.name) == ["ParaOS"],
               "a drive in another folder means the Mac is set up, even when the selected folder has none")
        expect(onlyOther.notices.contains { $0.id == "ready-connection" && $0.action == .createDrive },
               "saved storage without a drive still offers Create Drive")

        for (name, input) in scenarios {
            let presentation = HomePresentation.make(input)
            expect(presentation.steps.isEmpty == (input.hasDrive || !input.otherDrives.isEmpty),
                   "\(name): the setup checklist shows exactly while the Mac has no drive")
            expect(presentation.drives.isEmpty == input.otherDrives.isEmpty, "\(name): drives are listed only beside other drives")
            guard !presentation.drives.isEmpty else { continue }
            let names = presentation.drives.map(\.name)
            for notice in presentation.notices where (notice.tone == .attention || notice.tone == .problem)
                // About the Mac, not one drive: ParaAir's other copies, its switch, a folder's own sentence.
                && !["error", "other-copies", "folder", HomePresentation.extensionOffID].contains(notice.id) {
                expect(names.contains { notice.text.hasPrefix($0 + ": ") }, "\(name): \(notice.id) names its drive: \(notice.text)")
            }
        }
        return failures
    }

    static func checkCloudPresentation() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)

        let first = HomePresentation.make(scenarios["1-first-run"]!)
        expect(first.status.detail == "Sign in to ParaAir Cloud or connect your own storage bucket. ParaAir sets up the drive, its cache and Finder.",
               "first run offers ParaAir Cloud or your own bucket")
        expect(first.primary.title == "Set Up Storage…", "first run button is Set Up Storage…")
        expect(first.steps.first { $0.title == "Add your storage" }?.detail == "ParaAir Cloud, Cloudflare R2 or another S3-compatible bucket.",
               "the storage step names ParaAir Cloud")

        let ready = HomePresentation.make(scenarios["9-cloud-ready"]!)
        expect(ready.primary.action == .openInFinder && ready.status.tone == .good, "a mounted cloud drive is connected")
        expect(ready.notices.contains { $0.id == "upload-waiting" && $0.text == "2 files are waiting to upload." }, "waiting uploads are counted")
        let blocked = HomePresentation.make(scenarios["10-cloud-quota-blocked"]!)
        expect(blocked.notices.first { $0.id == "upload-quota" }?.text
               == "Your ParaAir Cloud storage is full. 3 files will upload when space is available. Delete files to make room.",
               "quota-blocked uploads explain why and what helps (audit AB-6)")
        expect(blocked.notices.first { $0.id == "upload-quota" }?.tone == .attention, "quota notice asks for attention")

        var mixed = scenarios["9-cloud-ready"]!
        mixed.uploadActivity = UploadActivity(waiting: 1, blockedQuota: 0, blockedAuth: 4, conflicts: 1, failedOther: 2)
        let mixedNotices = HomePresentation.make(mixed).notices.map(\.text)
        expect(mixedNotices.contains("Sign in to ParaAir Cloud to upload 4 files."), "sign-in notice counts files")
        expect(mixedNotices.contains("1 file changed on another device. Your copy is kept on this Mac."), "conflict notice is singular")
        expect(mixedNotices.contains("3 files are waiting to upload."), "other failures count as waiting")
        let otherFolder = HomePresentation.make(scenarios["12-other-folder"]!)
        expect(otherFolder.status.tone == .good && otherFolder.notices.map(\.id) == ["folder"]
               && otherFolder.notices.first?.tone == .attention,
               "a drive from another state folder that didn't connect is shown beside the selected drive")
        let signedOut = HomePresentation.make(scenarios["11-cloud-signed-out"]!)
        expect(signedOut.primary.action == .signInAgain && signedOut.status.tone == .problem, "a signed-out cloud drive asks to sign in")
        expect(signedOut.notices.map(\.text) == ["2 files are waiting to upload."],
               "a signed-out drive counts its uploads without repeating the sign-in request")
        var ownBucket = mixed
        ownBucket.storageKind = .ownBucket
        expect(!HomePresentation.make(ownBucket).notices.contains { $0.text.contains("ParaAir Cloud") },
               "your own bucket never gets ParaAir Cloud wording")
        expect(HomePresentation.make(ownBucket).notices.contains { $0.text == "7 files are waiting to upload." },
               "your own bucket counts quota and sign-in failures as waiting")
        expect(UploadNotices.notUploaded(1) == "1 file on this Mac hasn’t uploaded yet.", "sign-out notice is singular")
        expect(UploadNotices.notUploaded(5) == "5 files on this Mac haven’t uploaded yet.", "sign-out notice is plural")

        let loaded = CloudUsagePresentation.make(fixtureMe(stored: 212_000_000_000).workspaces.first, state: .loaded)
        expect(loaded.planLine == "1 TB plan" && loaded.planSize == "1 TB", "plan size is the primary figure")
        expect(loaded.usedLine == "212 GB used" && loaded.usedSize == "212 GB", "used is the supporting line")
        expect(abs((loaded.fraction ?? 0) - 0.212) < 0.0001, "used fraction is stored over the plan size")
        expect(loaded.retainedLine == "Kept for recovery: 3.1 GB (deleted files stay 30 days)", "retention line")
        expect(loaded.transferLine == "Transfer this month: 48.3 GB of 3 TB", "transfer line")
        expect(loaded.notice == nil, "no throttled notice by default")
        let none = CloudUsagePresentation.make(fixtureMe(stored: 0, retained: 0).workspaces.first, state: .loaded)
        expect(none.retainedLine == "Kept for recovery: none (deleted files stay 30 days)", "nothing kept reads as none")
        let throttled = CloudUsagePresentation.make(fixtureMe(stored: 1, throttled: true).workspaces.first, state: .loaded)
        expect(throttled.notice == "This month’s transfer allowance is used up, so downloads are slower until November 1.",
               "throttled notice names the period end in UTC")
        let refreshing = CloudUsagePresentation.make(fixtureMe(stored: 212_000_000_000).workspaces.first, state: .loading)
        expect(refreshing.usedLine == "212 GB used", "values stay visible while a refresh runs")

        for (label, presentation) in [("nil failed", CloudUsagePresentation.make(nil, state: .failed)),
                                      ("values failed", CloudUsagePresentation.make(fixtureMe(stored: 5).workspaces.first, state: .failed)),
                                      ("nil loaded", CloudUsagePresentation.make(nil, state: .loaded))] {
            let text = [presentation.planLine, presentation.usedLine, presentation.retainedLine, presentation.transferLine,
                        presentation.notice, presentation.planSize, presentation.usedSize].compactMap { $0 }.joined(separator: "\n")
            expect(!text.contains("0 B") && !text.contains("0 bytes") && !text.contains("Zero"), "\(label): failed usage shows no zeros")
            expect(presentation.planLine == "Plan and usage are unavailable right now." && presentation.fraction == nil,
                   "\(label): failed usage says it is unavailable")
        }
        expect(CloudUsagePresentation.make(nil, state: .loading).planLine == "Checking plan and usage…", "loading says checking")

        let copy = [loaded, none, throttled].flatMap { [$0.planLine, $0.usedLine, $0.retainedLine, $0.transferLine, $0.notice] }
            .compactMap { $0 } + [CloudAccountModel.signInCancelled, UploadNotices.quota(2), UploadNotices.signIn(2),
                                  UploadNotices.conflicts(2), UploadNotices.waiting(2), UploadNotices.notUploaded(2)]
        expect(!copy.joined().contains("\u{2014}"), "cloud copy avoids em dashes")
        return failures
    }

    static func checkNaming() -> [String] {
        let cases: [(String, String)] = [
            ("ParaAir", "ParaAir"), ("Client Footage", "Client-Footage"), ("  Spaced   out ", "Spaced-out"),
            ("Café Reel 2026", "Caf-Reel-2026"), ("—", "ParaAir"), ("-lead.and.trail_", "lead.and.trail"),
            (String(repeating: "a", count: 80), String(repeating: "a", count: 64)),
        ]
        var failures: [String] = []
        for (input, expected) in cases {
            let name = DriveNaming.profileName(for: input)
            if name != expected { failures.append("profileName(\(input)) = \(name), expected \(expected)") }
            do { try DriveProfile.validateName(name) } catch { failures.append("profileName(\(input)) = \(name) is not a valid profile name") }
        }
        return failures
    }

    // MARK: Open at login

    /// The toggle beside "Connect when ParaAir opens", from a fixture status.
    /// Nothing here reaches ServiceManagement, System Settings or the app's preferences.
    @MainActor
    static func renderLoginItem(output: URL) throws {
        let input = Dictionary(uniqueKeysWithValues: homeScenarios)["5-connected"]!
        let states: [(String, LoginItemStatus)] = [("enabled", .enabled), ("disabled", .notRegistered), ("approval", .requiresApproval)]
        for (name, status) in states {
            let model = LoginItemModel(service: FixtureLoginItemService(status), rememberChoice: {})
            for appearance in name == "approval" ? [NSAppearance.Name.aqua, .darkAqua] : [.aqua] {
                try renderSettings(.general, input, loginItem: model, appearance: appearance,
                                   to: output.appendingPathComponent("settings-login-\(name)-\(suffix(appearance)).png"))
            }
        }
        let refused = FixtureLoginItemService(.notRegistered)
        refused.failsChanges = true
        let failed = LoginItemModel(service: refused, rememberChoice: {})
        failed.setEnabled(true)
        try renderSettings(.general, input, loginItem: failed, appearance: .aqua, to: output.appendingPathComponent("settings-login-failed-light.png"))
        // A gentle update reminder in the home window and the menu bar panel.
        var ready = input; ready.updateTitle = "ParaAir 0.1.0 alpha 3"
        var install = HomeActions(); install.checkForUpdates = {}
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(DriveHomeContent(input: ready, details: details(for: ready), actions: install),
                       size: CGSize(width: 440, height: 580), appearance: appearance,
                       to: output.appendingPathComponent("home-update-ready-\(suffix(appearance)).png"))
        }
        try render(MenuBarPanel(input: ready, details: details(for: ready), actions: install),
                   size: nil, appearance: .aqua, to: output.appendingPathComponent("menu-update-ready-light.png"))
        // Every page of Settings that shows the app's own values; the ParaAir Cloud and storage pages render with their models.
        var indexed = input; indexed.indexBackup = IndexBackupLine(value: "Backed up 12 minutes ago", problem: nil)
        for page in [SettingsPage.general, .drive, .advanced, .help] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                try renderSettings(page, indexed, loginItem: LoginItemModel(service: FixtureLoginItemService(.enabled), rememberChoice: {}),
                                   appearance: appearance, to: output.appendingPathComponent("settings-\(page.rawValue)-\(suffix(appearance)).png"))
            }
        }
        // Settings while the drive needs something: the home window's words and button on top of every page.
        let attention = Dictionary(uniqueKeysWithValues: homeScenarios)
        for (scenario, pages) in [("46-off-after-update-mounted", [SettingsPage.general, .advanced, .drive]),
                                  ("48-cloud-payment-pending", [.general]), ("36-couldnt-connect", [.general]),
                                  ("26-drives-one-needs-sign-in", [.general])] {
            for page in pages {
                for appearance in page == .general && scenario.hasPrefix("46-") ? [NSAppearance.Name.aqua, .darkAqua] : [.aqua] {
                    try renderSettings(page, attention[scenario]!, loginItem: LoginItemModel(service: FixtureLoginItemService(.enabled), rememberChoice: {}),
                                       appearance: appearance,
                                       to: output.appendingPathComponent("settings-attention-\(scenario)-\(page.rawValue)-\(suffix(appearance)).png"))
                }
            }
        }
        // The sheets the home window opens: how to fix a drive that didn't connect, and everything that needs attention.
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)
        for (name, scenario) in [("fix", "36-couldnt-connect"), ("details", "6-connected-sign-in"), ("still-off", "25-still-off"),
                                 ("drives-switch-off", "31-drives-switch-off")] {
            let home = scenarios[scenario]!, full = HomePresentation.make(home)
            try render(DetailsSheet(presentation: full, glance: .make(full, home), actions: HomeActions()), size: nil, appearance: .aqua,
                       to: output.appendingPathComponent("sheet-\(name)-light.png"))
        }
        var troubled = scenarios["20-conflicts"]!; troubled.otherCopies = ["/Users/maya/Downloads/ParaAir.app"]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(AttentionSheet(items: HomeGlance.make(.make(troubled), troubled).items, actions: HomeActions()), size: nil,
                       appearance: appearance, to: output.appendingPathComponent("sheet-attention-\(suffix(appearance)).png"))
        }
        // Adding storage: the choice, then each kind's form.
        for provider in [nil] + ConnectionProvider.allCases.map(Optional.some) {
            let model = ConnectionsModel(stateRoot: FileManager.default.temporaryDirectory, vault: MemoryVault())
            if let provider { model.selectProvider(provider) }
            for appearance in provider == nil || provider == .cloudflareR2 ? [NSAppearance.Name.aqua, .darkAqua] : [.aqua] {
                try render(AddStorageSheet(model: model, chosen: provider != nil), size: nil, appearance: appearance,
                           to: output.appendingPathComponent("add-storage-\(provider?.rawValue ?? "choose")-\(suffix(appearance)).png"))
            }
        }
        // "Use Existing Drive…": the picker and the takeover confirmation, as NSAlert lays them out.
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let picker = RecoverDrivePrompt.pickAlert([
            .init(volume: "streamdrive-smoke-3fa9", latestBackup: "meta/dump-2033-05-18-033320.json.gz",
                  owner: .init(id: "a", name: "Studio Mac", at: now.addingTimeInterval(-7200), drive: "Client Footage")),
            .init(volume: "streamdrive-smoke-81c0", latestBackup: "meta/dump-2033-05-11-090000.json.gz", owner: nil)],
            connectionName: "Cloudflare R2 · studio-footage", now: now)
        try renderAlert(picker.alert, to: output.appendingPathComponent("recover-pick-light.png"))
        try renderAlert(RecoverDrivePrompt.takeOverAlert("Studio Mac used this drive 2 hours ago. Quit ParaAir there first, or take the drive over: "
            + "Studio Mac then stops changing it, and changes made there since the last backup stay on that Mac."),
                        to: output.appendingPathComponent("recover-take-over-light.png"))
    }

    @MainActor
    static func renderSettings(_ page: SettingsPage, _ input: HomeInputs, loginItem: LoginItemModel, appearance: NSAppearance.Name, to url: URL) throws {
        var actions = HomeActions(); actions.checkForUpdates = {}
        var shown = details(for: input); shown.version = "0.1.0 alpha 2 (161)"
        let home = SettingsHome(input: input, details: shown, actions: actions, connectAutomatically: .constant(true), loginItem: loginItem,
                                checkUpdatesAutomatically: .constant(true))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try render(SettingsView(stateRoot: root, pageRequest: .constant(page), vault: MemoryVault(), home: home), size: CGSize(width: 760, height: 560),
                   appearance: appearance, to: url)
    }

    /// How upload records become notices: failing only past the policy, Cloud's own notices
    /// kept apart, and conflicts and refusals listed for review.
    static func checkUploadActivity() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        let now = fixtureNow, clock = Int64(now.timeIntervalSince1970 * 1e9)
        func record(_ path: String, _ code: Int32?, failures: Int = 0, state: String = "pending") -> UploadRecord {
            UploadRecord(transactionID: UUID().uuidString, path: path, logicalSize: 10, pendingBytes: 4096, state: state, lastError: nil,
                         lastErrno: code, failures: failures, failingSinceNanoseconds: code == nil ? nil : clock - 60_000_000_000,
                         pendingSinceNanoseconds: clock - 120_000_000_000, modifiedNanoseconds: clock - 30_000_000_000)
        }
        let records = [record("/a", nil), record("/b", EIO, failures: 1), record("/c", EIO, failures: 6), record("/d", EDQUOT, failures: 6),
                       record("/e", EACCES, failures: 6), record("/f", EROFS, failures: 2), record("/g/h", ESTALE, failures: 1, state: "conflict")]
        let cloud = UploadActivity(records, cloud: true, now: now)
        expect(cloud.waiting == 1 && cloud.failedOther == 1 && cloud.failing == 1 && cloud.blockedQuota == 1 && cloud.blockedAuth == 1
               && cloud.blockedElsewhere == 1 && cloud.conflicts == 1 && cloud.total == 7,
               "cloud classification: \(cloud)")
        expect(cloud.failure == UploadFailureSummary(count: 1, errno: EIO, oldestChangeNanoseconds: clock - 120_000_000_000),
               "Cloud's full plan and sign-in keep their own notices")
        expect(cloud.decisions.map(\.path) == ["/f", "/g/h"] && cloud.decisions.first?.kind == .refused(cloud: true)
               && cloud.decisions.last?.kind == .conflict && cloud.decisions.last?.folder == "g" && cloud.decisions.last?.name == "h",
               "decisions: \(cloud.decisions)")
        let own = UploadActivity(records, cloud: false, now: now)
        expect(own.failing == 3 && own.blockedQuota == 0 && own.blockedAuth == 0 && own.failure?.count == 3,
               "your own bucket's full or refused storage counts as failing: \(own)")
        return failures
    }

    /// The review sheet and its prompts.
    @MainActor
    static func renderReview(output: URL) throws {
        let actions = ReviewActions()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try render(ChangesReviewView(decisions: fixtureDecisions, ownerName: "Studio Mac", now: fixtureNow, actions: actions),
                       size: nil, appearance: appearance, to: output.appendingPathComponent("review-changes-\(suffix(appearance)).png"))
        }
        try render(ChangesReviewView(decisions: fixtureDecisions, ownerName: "Studio Mac", busyPath: fixtureDecisions[0].path,
                                     now: fixtureNow, actions: actions),
                   size: nil, appearance: .aqua, to: output.appendingPathComponent("review-changes-busy-light.png"))
        try render(ChangesReviewView(decisions: [], now: fixtureNow, actions: actions),
                   size: nil, appearance: .aqua, to: output.appendingPathComponent("review-changes-done-light.png"))
        try renderAlert(ReviewPrompts.copyNameAlert(fixtureDecisions[0], suggested: "edit-v3 (conflict 2033-05-18).prproj").alert,
                        to: output.appendingPathComponent("review-save-copy-light.png"))
        try renderAlert(ReviewPrompts.discardAlert(fixtureDecisions[0]), to: output.appendingPathComponent("review-discard-light.png"))
        try renderAlert(ReviewPrompts.discardAlert(fixtureDecisions[2]), to: output.appendingPathComponent("review-discard-refused-light.png"))
    }

    /// An alert's own window content, laid out as runModal would show it.
    @MainActor
    static func renderAlert(_ alert: NSAlert, to url: URL) throws {
        alert.window.appearance = NSAppearance(named: .aqua)
        alert.layout()
        guard let view = alert.window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Reconnecting asks for what the connection was made with: a Cloudflare one signs in, keys are typed again.
    @MainActor
    static func checkReconnect() -> [String] {
        var failures: [String] = []
        let model = ConnectionsModel(stateRoot: FileManager.default.temporaryDirectory, vault: MemoryVault())
        model.reconnect(StorageConnection(provider: .cloudflareR2, name: "Studio R2", state: .needsSignIn, bucket: "studio-footage"))
        if model.cloudflareAccess != .browser || model.reconnectTarget == nil { failures.append("reconnect: a Cloudflare sign-in connection signs in again") }
        model.abandon()
        if model.reconnectTarget != nil { failures.append("reconnect: closing the sheet ends the reconnect") }
        model.reconnect(StorageConnection(provider: .backblazeB2, name: "Archive B2", state: .disconnected, bucket: "archive-b2",
                                          endpoint: "https://s3.us-west-004.backblazeb2.com", region: "us-west-004"))
        if model.provider != .backblazeB2 || model.endpoint.isEmpty || model.bucketName != "archive-b2" { failures.append("reconnect: B2 keeps its bucket and endpoint") }
        return failures
    }

    /// The glance layer shortens what is shown, never what is known: every state's and notice's full wording stays one
    /// click away, no action is dropped or changed, and titles and buttons stay short.
    static func checkGlance() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("glance: " + message) } }
        func bare(_ text: String) -> String { text.trimmingCharacters(in: ["."]) }
        for (name, input) in homeScenarios {
            let full = HomePresentation.make(input), glance = HomeGlance.make(full, input)
            let reachable = [glance.title, glance.line, glance.more, glance.note].compactMap { $0 }
                + glance.items.flatMap { [$0.title, $0.more].compactMap { $0 } } + full.drives.compactMap(\.issue)
            for notice in full.notices {
                expect(reachable.contains { $0.contains(bare(HomeGlance.named(notice.text))) || HomeGlance.named(notice.text).hasSuffix(HomeGlance.named($0)) }, "\(name): \(notice.id) is reachable")
                if notice.action != nil { expect(glance.items.contains { $0.id == notice.id && $0.action == notice.action }, "\(name): \(notice.id) keeps its action") }
            }
            // With several drives the rows below say what their summary would.
            if [.attention, .problem].contains(full.status.tone), full.drives.isEmpty || full.showsPrimary {
                expect(reachable.contains { $0.contains(bare(HomeGlance.named(full.status.detail))) }, "\(name): the state's full wording is reachable")
            }
            if full.drives.isEmpty { expect(glance.title.count <= 24, "\(name): “\(glance.title)” is a few words") }
            expect((glance.line ?? "").count <= 52, "\(name): “\(glance.line ?? "")” is one short line")
            for (action, title) in [(full.primary.action, full.primary.title)] + full.notices.compactMap({ notice in notice.action.map { ($0, notice.actionTitle ?? "") } }) {
                expect(HomeGlance.button(action, title).label.split(separator: " ").count <= 2, "\(name): \(title) is one or two words")
            }
        }
        var afterUpdate = Dictionary(uniqueKeysWithValues: homeScenarios)["44-off-after-update"]!
        expect(HomeGlance.make(.make(afterUpdate), afterUpdate).isNextStep && afterUpdate.hasDrive, "an existing drive whose switch went off gets the one-question screen")
        afterUpdate.renewalError = "Couldn’t renew."
        expect(HomeGlance.make(.make(afterUpdate), afterUpdate).items.first { $0.id == "renewal" }?.pageExplains == false, "a page that doesn't repeat a message isn't opened instead of it")
        expect(HomeGlance.split("One. Two.").first == "One." && HomeGlance.split("One. Two.").rest == "Two." && HomeGlance.split("One.").rest == nil, "sentences split")
        return failures
    }

    /// What a view draws, as VoiceOver reads it: every element's label, value, title and hint, laid out offscreen.
    @MainActor
    static func spoken<V: View>(_ view: V, size: CGSize? = nil) -> [String] {
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.airAmbientMotion, false))
        host.frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
        let window = KeyLookingWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        var found: [String] = []
        var seen = Set<ObjectIdentifier>()
        // SwiftUI's elements answer the NSAccessibility methods by message, not through the Swift protocol.
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        func walk(_ element: Any, depth: Int) {
            guard depth < 60, let element = element as? NSObject, seen.insert(ObjectIdentifier(element)).inserted else { return }
            for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityHelp"] {
                if let text = ask(element, name) as? String, !text.isEmpty { found.append(text) }
            }
            for child in ask(element, "accessibilityChildren") as? [Any] ?? [] { walk(child, depth: depth + 1) }
        }
        walk(host, depth: 0)
        window.contentView = nil; window.close()
        return found
    }

    /// What the views draw from the glance: the explanation behind every state that has one, the note, the switch notice
    /// in the home window, the panel and Settings, and the panel's one urgent item with its button.
    @MainActor
    static func checkViews() -> [String] {
        var failures: [String] = []
        let probe = spoken(Text("Probe"))
        guard probe.contains("Probe") else { return ["views: the accessibility tree is unavailable offscreen: \(probe)"] }
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("views: " + message) } }
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)
        func home(_ input: HomeInputs) -> [String] {
            spoken(DriveHomeContent(input: input, details: details(for: input), actions: HomeActions(), skipsWelcome: true),
                   size: CGSize(width: 440, height: 760))
        }
        func panel(_ input: HomeInputs) -> [String] { spoken(MenuBarPanel(input: input, details: details(for: input), actions: HomeActions())) }
        func settings(_ input: HomeInputs, _ page: SettingsPage) -> [String] {
            let home = SettingsHome(input: input, details: details(for: input), actions: HomeActions(), connectAutomatically: .constant(true),
                                    loginItem: nil, checkUpdatesAutomatically: nil)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-ui-views-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            return spoken(SettingsView(stateRoot: root, pageRequest: .constant(page), vault: MemoryVault(), home: home),
                          size: CGSize(width: 760, height: 560))
        }
        func has(_ words: [String], _ text: String) -> Bool { words.contains { $0.contains(text) } }

        // Every state with more to say than its few words offers it: Details, Fix, or the state's own "Show me how".
        for (name, input) in homeScenarios.sorted(by: { $0.0 < $1.0 }) {
            let full = HomePresentation.make(input), glance = HomeGlance.make(full, input)
            // Setup's storage question answers "how it works" with its two choices, each with its own line.
            guard let more = glance.more, !(full.primary.action == .addStorage && !full.steps.isEmpty) else { continue }
            let words = home(input)
            let offered = has(words, glance.moreTitle) || has(words, "Need help?") || has(words, "Details") || has(words, "Fix")
                || words.contains { $0.contains(String(more.prefix(40))) }
            expect(offered, "\(name): the explanation behind “\(glance.title)” is offered (\(glance.moreTitle))")
        }
        // The states the audit found hiding theirs, each by name.
        for name in ["31-drives-switch-off", "6-connected-sign-in", "38-cloud-update-required", "22-cloud-no-storage", "8-connecting"] {
            let input = scenarios[name]!, glance = HomeGlance.make(.make(input), input)
            expect(glance.more != nil, "\(name) has an explanation")
        }
        expect(has(home(scenarios["31-drives-switch-off"]!), "Show me how"), "several drives with the switch off: Show me how beside Open and Check")
        expect(has(home(scenarios["6-connected-sign-in"]!), "Details"), "storage access interrupted while mounted: Details beside Sign In and Open")

        // The drive's note: Finder's sidebar, and a sidebar request made before the drive was mounted.
        expect(has(home(scenarios["5-connected"]!), "Client Footage is in Finder’s Favorites."), "the sidebar note is under the drive's state")
        var notMounted = scenarios["7-sign-in-needed"]!
        notMounted.sidebarMessage = "Mount the drive before adding it to Finder’s sidebar."
        let notMountedGlance = HomeGlance.make(.make(notMounted), notMounted)
        expect(notMountedGlance.note == notMounted.sidebarMessage, "a sidebar message is the glance's note")
        expect(has(home(notMounted), "Mount the drive before adding it"), "the note shows while not mounted too")

        // Still opening: macOS's late reply stays on screen while the drive connects.
        let connecting = scenarios["8-connecting"]!
        let connectingGlance = HomeGlance.make(.make(connecting), connecting)
        expect(connectingGlance.line == "macOS is still opening the drive.", "the mount-pending message is the state's line: \(connectingGlance.line ?? "nil")")
        expect(has(home(connecting), "macOS is still opening the drive"), "the home window shows it while connecting")
        expect(has(panel(connecting), "macOS is still opening the drive"), "the panel shows it while connecting")

        // The switch off with the drive mounted: the home window, the panel and Settings all ask for it.
        for name in ["46-off-after-update-mounted", "47-drives-off-after-update-mounted"] {
            let input = scenarios[name]!
            let full = HomePresentation.make(input), glance = HomeGlance.make(full, input)
            expect(full.asksForSwitch && full.notices.contains { $0.id == HomePresentation.extensionOffID && $0.action == .openSystemSettings },
                   "\(name): the extension-off notice with Open System Settings")
            expect(full.notices.first { $0.id == HomePresentation.extensionOffID }?.text.hasPrefix("macOS turned ParaAir file system off during the update") == true,
                   "\(name): after an update it says so")
            expect(glance.items.first?.title == "Turn ParaAir back on", "\(name): its title")
            expect(has(home(input), "Turn ParaAir back on"), "\(name): the home window shows it")
            let menu = panel(input)
            expect(has(menu, "Turn ParaAir back on") && has(menu, "Open Settings"), "\(name): the panel shows it with its button")
            let banner = HomeGlance.banner(full, glance)
            expect(banner?.action == .openSystemSettings && banner?.title == "Turn ParaAir back on", "\(name): the Settings banner")
            for page in [SettingsPage.general, .advanced] {
                let words = settings(input, page)
                expect(has(words, "Turn ParaAir back on") && has(words, "Open Settings"), "\(name): Settings > \(page.title) shows the banner and its button")
            }
            expect(has(settings(input, .advanced), "Off. Turn it on in System Settings."), "\(name): Advanced says the switch is off")
        }
        var plainOff = scenarios["5-connected"]!; plainOff.extensionState = .disabled
        expect(HomePresentation.make(plainOff).notices.first?.text.hasPrefix("ParaAir file system is switched off") == true,
               "without an update the notice doesn't blame one")
        expect(has(settings(scenarios["5-connected"]!, .advanced), "On"), "Advanced says the switch is on")
        expect(HomeGlance.banner(for: scenarios["5-connected"]!) == nil, "nothing to say, no banner")
        expect(!has(settings(scenarios["5-connected"]!, .general), "Turn ParaAir back on"), "no banner on a connected drive")
        // The app opens its window for the switch only when that window shows it.
        var stillConnecting = scenarios["8-connecting"]!; stillConnecting.extensionState = .disabled; stillConnecting.extensionTurnedOff = true
        expect(!HomePresentation.make(stillConnecting).asksForSwitch, "a drive still connecting shows no switch step yet")
        for name in ["3-turn-on", "31-drives-switch-off", "44-off-after-update", "46-off-after-update-mounted"] {
            expect(HomePresentation.make(scenarios[name]!).asksForSwitch, "\(name) shows the switch")
        }

        // The panel: one urgent item with a button is said and answered there; setup steps keep their warning.
        let conflicts = scenarios["20-conflicts"]!
        expect(has(panel(conflicts), "Review"), "the panel shows the urgent item's button")
        for name in ["44-off-after-update", "37-allow-login-items"] {
            let input = scenarios[name]!
            expect(!HomeGlance.make(.make(input), input).isNewDriveStep, "\(name) warns in the panel")
        }
        for name in ["24-turn-on-first", "41-cloud-start-trial"] {
            let input = scenarios[name]!
            expect(HomeGlance.make(.make(input), input).isNewDriveStep, "\(name) is a new drive's step, without a warning")
        }
        var ambiguous = scenarios["3-turn-on"]!; ambiguous.extensionState = .ambiguous
        expect(!HomeGlance.make(.make(ambiguous), ambiguous).isNewDriveStep, "Two copies found warns")
        // A failed mount's macOS message is read in the panel, not only hovered.
        var failed = scenarios["36-couldnt-connect"]!
        failed.mountMessage = "macOS couldn’t mount the drive (error 22)."
        expect(HomeGlance.make(.make(failed), failed).said == failed.mountMessage && has(panel(failed), "error 22"), "the panel shows macOS's words")
        // "Use the switch pictured here" comes with the picture.
        let stillOff = scenarios["25-still-off"]!
        expect(HomeGlance.make(.make(stillOff), stillOff).pictured, "the still-off line goes with the switch picture")
        let pictureName = "System Settings, File System Extensions: \(ExtensionSetupGuidance.switchName), switched on"
        expect(has(home(stillOff), pictureName), "setup's still-off screen draws the picture")
        var severalStillOff = scenarios["31-drives-switch-off"]!; severalStillOff.extensionStillOff = true
        expect(HomeGlance.make(.make(severalStillOff), severalStillOff).pictured && has(home(severalStillOff), pictureName),
               "with several drives too, the home window draws the picture its line points at")
        expect(has(panel(stillOff), pictureName), "and the panel")

        // Finish Payment, not Choose Plan, while a payment page is open.
        let pending = HomePresentation.make(scenarios["48-cloud-payment-pending"]!)
        expect(pending.primary.title == "Finish Payment…" && HomeGlance.button(pending.primary.action, pending.primary.title).label == "Finish Payment",
               "an open payment reads Finish Payment: \(pending.primary.title)")
        expect(HomeGlance.button(CloudBillingPresentation.finishPayment) == "Finish Payment", "the billing control too")
        let pendingGlance = HomeGlance.make(pending, scenarios["48-cloud-payment-pending"]!)
        expect(pendingGlance.line == "Finish paying to add files." && pending.status.detail == HomePresentation.paymentOpenDetail,
               "an open payment doesn't offer a trial: \(pendingGlance.line ?? "nil")")
        var pendingSetup = scenarios["41-cloud-start-trial"]!; pendingSetup.cloudUsage?.pendingCheckout = true
        let pendingSetupFull = HomePresentation.make(pendingSetup)
        expect(pendingSetupFull.primary.title == "Finish Payment…" && HomeGlance.make(pendingSetupFull, pendingSetup).title == "Finish your payment",
               "setup's trial step with an open payment says Finish your payment")
        // A drive's folder notice leads with its own news.
        var adopted = scenarios["9-cloud-ready"]!
        adopted.folderNotice = "Your ParaAir Cloud drive is saved. ParaAir switches to it when the current drive finishes connecting."
        expect(HomeGlance.make(.make(adopted), adopted).items.first { $0.id == "folder" }?.title == "Your ParaAir Cloud drive is saved",
               "the folder switch isn't called a drive that didn't connect")
        // Older page names are read as today's pages.
        expect(HomeGlance.named("Sign in to ParaAir Cloud in Storage Settings.") == "Sign in to ParaAir Cloud in Settings > Account."
               && HomeGlance.named("Cloudflare sign-in expired. Sign in again in Storage Settings.") == "Cloudflare sign-in expired. Sign in again in Settings > My Storage."
               && HomeGlance.named("Authorization cannot be renewed. Sign in again in Connections.") == "Authorization cannot be renewed. Sign in again in Settings > My Storage.",
               "Storage Settings and Connections become the page that has them")
        let summary = HomePresentation.summary([.init(id: "a", name: "R2 Test", storage: "Cloudflare R2 · x", state: .needsSignIn, stateTitle: "", tone: .attention)])
        expect(summary.detail == "Sign in again in Settings > My Storage to connect R2 Test.", "the summary names the page: \(summary.detail)")

        // Members: no Team plan yet is a plan to choose, not a full one.
        let noPlan = CloudSeatPresentation.make(seats: 0, used: 1, billedTeam: false)
        expect(noPlan.needsTeamPlan && noPlan.line == CloudSeatPresentation.teamPlanLine && noPlan.notice == nil, "no seats: choose a Team plan")
        expect(SettingsView.managesMembers(fixtureTeam(billing: nil)) && !SettingsView.managesMembers(fixtureTeam(billing: nil, role: "member"))
               && !SettingsView.managesMembers(fixtureTeam(billing: nil, role: "viewer")), "Members is listed for owners and admins only")
        // Buttons say their visible word first, with the full name as the hint.
        expect(AirButton("Open System Settings", label: "Open Settings") {}.spokenName == "Open Settings"
               && AirButton("Open in Finder", label: "Open") {}.spokenName == "Open in Finder", "spoken names start with the visible word")
        return failures
    }

    /// Adding storage: the name follows the bucket until someone types one, and choosing a kind always starts fresh.
    @MainActor
    static func checkStorageForm() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("storage form: " + message) } }
        let model = ConnectionsModel(stateRoot: FileManager.default.temporaryDirectory, vault: MemoryVault())
        model.selectProvider(.backblazeB2)
        expect(model.connectionName == "Backblaze B2", "a new form is named for its kind: \(model.connectionName)")
        model.bucketName = "archive-b2"
        expect(model.connectionName == "archive-b2", "the name follows the bucket: \(model.connectionName)")
        model.bucketName = "archive-b2-new"
        expect(model.connectionName == "archive-b2-new", "and keeps following it")
        model.connectionName = "Archive"
        model.bucketName = "other"
        expect(model.connectionName == "Archive", "a typed name stays")
        model.selectProvider(.backblazeB2)
        expect(model.bucketName.isEmpty && model.connectionName == "Backblaze B2", "the same kind again starts fresh")
        model.selectProvider(.cloudflareR2)
        model.bucketName = "studio-footage"
        expect(model.connectionName == "studio-footage", "an R2 token connection is named for its bucket")
        model.reconnect(StorageConnection(provider: .backblazeB2, name: "Archive B2", state: .disconnected, bucket: "archive-b2",
                                          endpoint: "https://s3.us-west-004.backblazeb2.com", region: "us-west-004"))
        expect(model.connectionName == "Archive B2", "reconnecting keeps the saved name")
        return failures
    }

    /// The main button sits beside glass ones in a row, so both take the same height at every control size.
    @MainActor
    static func checkButtonHeights() -> [String] {
        var failures: [String] = []
        for (name, size) in [("small", ControlSize.small), ("regular", .regular), ("large", .large), ("extraLarge", .extraLarge)] {
            func height(_ style: some PrimitiveButtonStyle) -> CGFloat {
                NSHostingView(rootView: Button("Open System Settings") {}.buttonStyle(style).controlSize(size)).fittingSize.height
            }
            let main = height(.airProminent), glass = height(.airGlass)
            if main != glass || main < 16 { failures.append("button height (\(name)): main \(main), glass \(glass)") }
        }
        return failures
    }

    /// ParaAir Cloud refuses this version (ParaAirCloudVersionGate): Update ParaAir… leads wherever a cloud drive or
    /// sign-in is involved, the drive reads as read-only, and a drive on the person's own storage keeps its state.
    static func checkUpdateRequired() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("update required: " + message) } }
        let scenarios = Dictionary(uniqueKeysWithValues: homeScenarios)
        let mounted = HomePresentation.make(scenarios["38-cloud-update-required"]!)
        expect(mounted.status.title == "Update ParaAir" && mounted.status.tone == .problem, "a refused cloud drive leads with Update ParaAir")
        expect(mounted.primary == .init(action: .updateApp, title: "Update ParaAir…") && mounted.showsPrimary, "the one action is Update ParaAir…")
        expect(mounted.status.detail.hasPrefix("ParaAir Cloud no longer accepts this version of ParaAir.")
               && mounted.status.detail.contains("this drive is read-only") && mounted.status.detail.contains("upload after the update"),
               "the mounted drive is read-only and earlier changes upload after the update")
        expect(mounted.offersOpenInFinder, "files on this Mac still open")
        let off = HomePresentation.make(scenarios["40-cloud-update-required-off"]!)
        expect(off.status.detail.hasSuffix("Update to connect ParaAir Cloud.") && !off.offersOpenInFinder, "an unmounted drive connects after the update")
        let listed = HomePresentation.make(scenarios["39-drives-update-required"]!)
        expect(listed.status.title == "Update ParaAir" && listed.showsPrimary && listed.primary.action == .updateApp,
               "with several drives, Update ParaAir… leads too")
        expect(listed.drives.count == 2 && listed.status.detail.contains("your ParaAir Cloud drives are read-only"), "every drive stays listed")
        expect(listed.drives.allSatisfy { $0.stateTitle == "Read-only" && $0.tone == .attention && $0.action == .openInFinder },
               "connected cloud drives read as read-only and still open in Finder")
        var mixed = scenarios["27-drives-connected"]!; mixed.cloudUpdateRequired = true
        let mixedRows = HomePresentation.make(mixed).drives
        expect(mixedRows.first { $0.storage.hasPrefix("Cloudflare R2") }?.stateTitle == "Connected"
               && mixedRows.first { $0.storage.hasPrefix("ParaAir Cloud") }?.stateTitle == "Read-only", "a drive on the person's own storage stays Connected")
        var firstRun = scenarios["1-first-run"]!; firstRun.cloudUpdateRequired = true
        let setup = HomePresentation.make(firstRun)
        expect(setup.status.title == "Update ParaAir" && setup.status.detail.hasSuffix("Update to sign in and set up a drive.") && setup.steps.count == 4,
               "signing in waits for the update; the setup steps stay")
        var ownBucket = scenarios["5-connected"]!; ownBucket.cloudUpdateRequired = true
        let own = HomePresentation.make(ownBucket)
        expect(own.status.title == "Connected" && own.notices.first?.id == "update-required" && own.notices.first?.action == .updateApp
               && own.notices.first?.tone == .problem, "a drive on the person's own storage keeps its state; a notice offers the update")
        expect(HomePresentation.make(scenarios["9-cloud-ready"]!).status.title == "Connected", "no refusal, no update state")
        expect(CloudAccountModel.asksForUpdate(CloudAccountModel.updateForBilling)
               && CloudAccountModel.asksForUpdate(CloudAccountModel.message(DriveError(ENOTSUP, "Update ParaAir to keep using ParaAir Cloud")))
               && !CloudAccountModel.asksForUpdate("ParaAir Cloud is temporarily unavailable."), "the plan sheet offers Update ParaAir… for these messages only")
        return failures
    }

    static func checkUpdateGate() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append("update gate: " + message) } }
        expect(UpdateGate.outcome([]) == .install, "no mounted drive installs at once")
        expect(UpdateGate.outcome([("Client Footage", true), ("Archive", true)]) == .install, "ejected drives install")
        expect(UpdateGate.outcome([("Client Footage", true), ("Archive", false)]) == .blocked(drives: ["Archive"]), "a busy drive blocks")
        expect(UpdateGate.blockedTitle(["Archive"]) == "“Archive” is in use", "one drive names it")
        expect(UpdateGate.blockedTitle(["A", "B"]) == "2 drives are in use", "two drives count them")
        let message = UpdateGate.blockedMessage(["Archive"])
        expect(message.contains("Try Again") && message.contains("waiting to upload stay on this Mac") && !message.contains("—"),
               "the message says what to do and that nothing is lost")
        return failures
    }

    static func checkVersionText() -> [String] {
        var failures: [String] = []
        func expect(_ value: AppVersionText, _ line: String) {
            if value.line != line { failures.append("version text: expected \(line), got \(value.line)") }
        }
        expect(.make(marketing: "0.1.0", build: "148", releaseTag: "v0.1.0-alpha.2"), "0.1.0 alpha 2 (148)")
        expect(.make(marketing: "0.2.0", build: "201", releaseTag: "v0.2.0-rc.1"), "0.2.0 release candidate 1 (201)")
        expect(.make(marketing: "1.0.0", build: "300", releaseTag: "v1.0.0"), "1.0.0 (300)")
        expect(.make(marketing: "0.1.0", build: "148", releaseTag: "v0.1.1-alpha.1"), "0.1.0 (148)")
        expect(.make(marketing: "0.1.0", build: "1", releaseTag: "nightly"), "0.1.0 (1)")
        expect(.make(marketing: nil, build: nil, releaseTag: nil), "Development build")
        return failures
    }

    @MainActor
    static func checkLoginItem() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        var choices = 0
        func model(_ service: FixtureLoginItemService) -> LoginItemModel { LoginItemModel(service: service, rememberChoice: { choices += 1 }) }

        let on = FixtureLoginItemService(.enabled)
        let enabled = model(on)
        expect(enabled.isOn && !enabled.needsApproval, "an enabled login item shows the toggle on")
        enabled.setEnabled(true)
        expect(on.calls.isEmpty && choices == 0, "turning on an enabled login item does nothing")
        enabled.setEnabled(false)
        expect(on.calls == ["unregister"] && enabled.status == .notRegistered && !enabled.isOn && choices == 1,
               "turning it off unregisters and records the choice")

        let off = FixtureLoginItemService(.notRegistered)
        let disabled = model(off)
        expect(!disabled.isOn, "a login item that isn't registered shows the toggle off")
        disabled.setEnabled(true)
        expect(off.calls == ["register"] && disabled.isOn && !disabled.changeFailed && choices == 2,
               "turning it on registers and records the choice")

        let pending = model(FixtureLoginItemService(.requiresApproval))
        expect(!pending.isOn && pending.needsApproval, "a login item awaiting approval is off and points to System Settings")

        let refused = FixtureLoginItemService(.notRegistered)
        refused.failsChanges = true
        let failed = model(refused)
        failed.setEnabled(true)
        expect(failed.changeFailed && !failed.isOn, "a refused change keeps the toggle off and says so")

        // A change made in System Settings shows up on the next refresh.
        let live = FixtureLoginItemService(.enabled)
        let watched = model(live)
        live.status = .requiresApproval
        watched.refresh()
        expect(watched.needsApproval, "refresh reads the current status")

        let copy = [LoginItemToggle.title, LoginItemToggle.approvalNote, LoginItemToggle.failureNote, LoginItemToggle.settingsButton]
        expect(!copy.joined().contains("\u{2014}"), "login item copy avoids em dashes")
        expect(LoginItemToggle.approvalNote == "Allowed in System Settings only." && LoginItemToggle.settingsButton == "Open Login Items…",
               "approval copy matches the spec")
        return failures
    }

    // MARK: Rendering

    /// Keeps `view` live in an offscreen window, so it follows its models; close the window when done.
    @MainActor
    static func host<V: View>(_ view: V) -> NSWindow {
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.airAmbientMotion, false))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = KeyLookingWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        return window
    }

    static func suffix(_ appearance: NSAppearance.Name) -> String { appearance == .darkAqua ? "dark" : "light" }

    @MainActor
    static func render<V: View>(_ view: V, size: CGSize?, appearance: NSAppearance.Name, to url: URL) throws {
        // Ambient motion (the lead plane's entrance, the working shimmer) holds still, so captures show the resting frame.
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.airAmbientMotion, false))
        let frameSize = size ?? host.fittingSize
        host.frame = NSRect(origin: .zero, size: frameSize)
        let window = KeyLookingWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds),
              let context = NSGraphicsContext(bitmapImageRep: rep) else {
            throw DriveError(EIO, "Could not allocate a snapshot bitmap")
        }
        // A real window paints its background behind the hosting view; do the same here.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw DriveError(EIO, "PNG encoding failed") }
        try png.write(to: url)
        window.close()
    }

    static func seedConnections(root: URL, vault: MemoryVault) throws {
        let store = ConnectionStore(root: root)
        let ready = StorageConnection(provider: .cloudflareR2, name: "Studio R2", state: .storageReady,
                                      accountID: "0123456789abcdef0123456789abcdef", bucket: "studio-footage",
                                      endpoint: try CloudflareR2Provider.bucketEndpoint(
                                          accountID: "0123456789abcdef0123456789abcdef", bucketName: "studio-footage").absoluteString,
                                      region: "auto")
        try store.authorize(ready, secrets: ConnectionSecrets(binding: ready.credentialBinding,
            oauth: OAuthTokens(accessToken: "fixture", expiresAt: Date().addingTimeInterval(3600))), vault: vault)
        let other = StorageConnection(provider: .backblazeB2, name: "Archive B2", state: .storageReady,
                                      bucket: "archive-b2", endpoint: "https://s3.us-west-004.backblazeb2.com",
                                      region: "us-west-004")
        try store.authorize(other, secrets: ConnectionSecrets(binding: other.credentialBinding,
            s3: try S3Credentials(accessKey: "fixture-key", secretKey: "fixture-secret")), vault: vault)
        try store.disconnect(other.id, vault: vault)
    }
}

/// Renders controls in their active (key window) appearance without showing a window.
final class KeyLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// What a fixture billing model asked the service for and would have opened in the browser.
final class BillingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var checkouts: [ParaAirCloudCheckoutRequest] = []
    private var urls: [URL] = []
    var requests: [ParaAirCloudCheckoutRequest] { lock.withLock { checkouts } }
    var opened: [URL] { lock.withLock { urls } }
    @discardableResult
    func record(_ request: ParaAirCloudCheckoutRequest) -> Int { lock.withLock { checkouts.append(request); return checkouts.count } }
    func open(_ url: URL) { lock.withLock { urls.append(url) } }
}

/// The offer the fixture service returns (`GET /v1/billing/offer`), with the service's Appendix A text
/// (cloud/src/billing/disclosure.ts, refund Option A) for the snapshot day. `requests` records the selections asked for.
final class OfferBox: @unchecked Sendable {
    let provider: ParaAirCloudBilling.Provider
    let version = "A-draft-2026-11-26"
    /// Stripe Managed Payments (Link sells), and the free trial a quote for a workspace starts with.
    let managed: Bool
    let trialDays: Int
    /// False: no Team price in either period, as the service sells through Stripe Managed Payments.
    let sellsTeam: Bool
    private let prices: [String: Int]
    private let failure: DriveError?
    private let lock = NSLock()
    private var asked: [ParaAirCloudOfferRequest?] = []
    static let catalog: [String: Int] = ["personal_month": 1_000, "personal_year": 10_000, "team_month": 1_600, "team_year": 16_000,
                                         "storage_month": 1_000, "storage_year": 12_000]

    init(provider: ParaAirCloudBilling.Provider = .stripe, prices: [String: Int] = [:], failure: DriveError? = nil, managed: Bool = false,
         trialDays: Int = 0, sellsTeam: Bool = true) {
        self.provider = provider; self.prices = Self.catalog.merging(prices) { $1 }; self.failure = failure
        self.managed = managed; self.trialDays = trialDays; self.sellsTeam = sellsTeam
    }
    var requests: [ParaAirCloudOfferRequest?] { lock.withLock { asked } }

    func offer(_ selection: ParaAirCloudOfferRequest?) throws -> ParaAirCloudBillingOffer {
        lock.withLock { asked.append(selection) }
        if let failure { throw failure }
        return fixture(selection)
    }

    func fixture(_ selection: ParaAirCloudOfferRequest?) -> ParaAirCloudBillingOffer {
        let ids = ["personal_month", "personal_year", "team_month", "team_year", "storage_month", "storage_year"].filter { sellsTeam || !$0.hasPrefix("team") }
        let rows = ids.map { id -> ParaAirCloudBillingOffer.Price in
            let parts = id.split(separator: "_").map(String.init)
            return .init(item: id, kind: parts[0] == "storage" ? .storage : .plan, plan: ParaAirCloudBilling.Plan(rawValue: parts[0]),
                         interval: ParaAirCloudBilling.Interval(rawValue: parts[1])!, unitAmountCents: prices[id]!, perMember: parts[0] == "team")
        }
        var quote: ParaAirCloudBillingOffer.Quote?
        if let selection, sellsTeam || selection.plan != .team {
            let unit = prices["\(selection.plan.rawValue)_\(selection.interval.rawValue)"]!, block = prices["storage_\(selection.interval.rawValue)"]!
            let total = unit * (selection.plan == .team ? selection.seats : 1) + block * selection.extraStorageTb
            // The trial applies to a quote for a workspace (the sheet always names one).
            let trial = selection.workspaceID == nil ? 0 : trialDays
            let text = Self.disclosure(selection, unit: unit, block: block, total: total, seller: seller, trialDays: trial)
            quote = .init(plan: selection.plan, interval: selection.interval, seats: selection.seats, extraStorageTb: selection.extraStorageTb,
                          amountCents: total, currency: "USD", terms: text.terms, consent: text.consent, trialDays: trial > 0 ? trial : nil,
                          firstChargeAt: UISnapshots.day(trial > 0 ? "2026-10-19" : "2026-10-12"), summary: text.summary)
        }
        let merchant: ParaAirCloudBillingOffer.Merchant = seller == "paddle" ? .init(name: "Paddle", reseller: true)
            : seller == "link" ? .init(name: "Link", reseller: true) : .init(name: "Parafield Inc.", reseller: false)
        return ParaAirCloudBillingOffer(provider: provider, merchant: merchant, disclosureVersion: version, currency: "USD", prices: rows, quote: quote)
    }

    private var seller: String { provider == .paddle ? "paddle" : managed ? "link" : "parafield" }

    /// For the snapshot day, October 12, 2026; a 7-day trial ends October 19.
    static func disclosure(_ s: ParaAirCloudOfferRequest, unit unitCents: Int, block: Int, total totalCents: Int,
                           seller: String, trialDays: Int = 0) -> (terms: [String], summary: [String], consent: String) {
        let team = s.plan == .team, yearly = s.interval == .year, storageTb = s.extraStorageTb
        let unit = ParaAirCloudBillingCatalog.formatUSD(cents: unitCents), total = ParaAirCloudBillingCatalog.formatUSD(cents: totalCents)
        // The trial's end is a deadline, given with its UTC time as disclosure.ts does (the snapshot clock is midnight UTC).
        let trial = trialDays > 0, firstDay = trial ? "October 19, 2026 at 00:00 UTC" : "October 12, 2026"
        let when = yearly ? "every year on \(trial ? "October 19" : "October 12")" : "on the \(trial ? "19th" : "12th") of every month"
        let period = yearly ? "year" : "month"
        let charger = seller == "paddle" ? "Paddle, our reseller, charges" : seller == "link" ? "Link, our reseller, charges" : "we charge"
        let account = UISnapshots.fixtureIssuer.absoluteString + "/billing/account"
        var terms = ["ParaAir Cloud \(team ? "Team" : "Personal"), billed \(yearly ? "yearly" : "monthly")",
                     "\(unit) \(team ? "per member " : "")per \(period) plus tax\(trial ? " after a \(trialDays)-day free trial" : ""). "
                        + "Renews automatically every \(period) until you cancel."]
        var bullets: [String] = []
        if team { bullets.append("You are buying \(s.seats) member seats\(storageTb > 0 ? " and added storage" : ""): \(total) per \(period) plus tax.") }
        bullets.append(trial ? "Today you pay nothing. Your free trial ends on \(firstDay)." : "Today you pay \(total) plus any tax, which is shown before you pay.")
        if storageTb > 0 {
            bullets.append("This includes \(storageTb) TB of added storage at \(ParaAirCloudBillingCatalog.formatUSD(cents: block)) per TB per \(period) plus tax.")
        }
        let starting = trial ? "on \(firstDay) and " : ""
        bullets.append(team ? "Then \(charger) for the current number of members, at \(unit) per member plus tax\(storageTb > 0 ? ", plus added storage" : ""), \(starting)\(when)."
                            : "Then \(charger) \(total) plus tax \(starting)\(when).")
        if trial {
            bullets.append("Cancel before \(firstDay) and you pay nothing. If that first payment fails, the plan stops at once: "
                + "your files become read-only for 30 days, then are deleted.")
        }
        if team {
            bullets.append("Your \(yearly ? "yearly" : "monthly") charge changes when you add or remove members. Adding a member charges a prorated amount "
                + "\(yearly ? "for the rest of the year " : "")right away. Removing a member lowers the charge from your next \(yearly ? "yearly " : "")renewal; "
                + "the seat stays paid until then.")
            bullets.append("Includes 1 TB of storage per member, shared by the team, and up to 3 TB of full-speed transfer per member each month, shared. "
                + "No overage charges.")
        } else {
            bullets.append(storageTb > 0
                ? "Includes \(1 + storageTb) TB of storage and up to \(3 * (1 + storageTb)) TB of full-speed transfer each month. No overage charges."
                : "Includes 1 TB of storage and up to 3 TB of full-speed transfer each month. No overage charges.")
        }
        if yearly {
            bullets.append(team ? "We will email the owner and billing admins 25 to 30 days before each yearly renewal."
                           : "We will email you 25 to 30 days before each yearly renewal.")
        }
        bullets.append(team
            ? "The owner, or an admin with billing access, can cancel any time online in the ParaAir app (Storage Settings > Manage Plan) or at \(account). "
                + "Cancel before your renewal date to avoid the next charge."
            : "Cancel any time online: in the ParaAir app (Storage Settings > Manage Plan) or at \(account). Cancel before your renewal date "
                + "to avoid the next charge. You keep access until the end of the \(period) you paid for.")
        bullets.append("Full refund if you ask within 14 days of \(trial ? "your" : "this") first payment (once per person)\(yearly ? " or within 14 days of any yearly renewal charge" : "").")
        bullets.append("We will email you at least 14 days before any price change, and you can cancel first.")
        terms += bullets.map { "- " + $0 }
        let after = trial ? " after the \(trialDays)-day free trial" : ""
        let renewal = team
            ? "I agree that this ParaAir Cloud Team plan renews automatically\(after) at \(unit) per member per \(period) plus tax, for the number of members at each renewal, until I cancel."
            : "I agree that my ParaAir Cloud Personal plan renews automatically\(after) at \(total) per \(period) plus tax until I cancel."
        let legal = UISnapshots.fixtureIssuer.absoluteString + "/legal/"
        let documents = "I agree to the [Terms of Service](\(legal)terms) and the [Subscription, Cancellation and Refund Policy](\(legal)subscription-policy)"
            + "\(team ? ", and I am authorized to agree for this team" : "")."
        // The short screen's lines (disclosure.ts, A-draft-2026-11-26).
        let price = team ? "\(unit) per member per \(period) plus tax (\(total) for \(s.seats) member\(s.seats == 1 ? "" : "s")"
            + "\(storageTb > 0 ? " and \(storageTb) TB added storage" : ""))" : "\(total) per \(period) plus tax"
        let place = "in ParaAir (Storage Settings > Manage Plan) or at \(account)"
        let who = team ? "The owner or a billing admin can cancel" : "Cancel"
        var summary = [trial ? "Free for \(trialDays) days, then \(price), renewing automatically every \(period) until you cancel."
                             : "\(price), charged today and renewing automatically every \(period) until you cancel.",
                       trial ? "\(who) online before \(firstDay) to pay nothing: \(place)."
                             : "\(who) online any time: \(place). Access lasts until the end of the \(period) paid for.",
                       "Full refund if you ask within 14 days of \(trial ? "your" : "this") first payment (once per person)\(yearly ? " or of any yearly renewal charge" : "")."]
        if trial { summary.append("If that first payment fails, the plan stops at once: your files become read-only for 30 days, then are deleted.") }
        return (terms, summary, renewal + " " + documents)
    }
}

/// The summary the fixture service returns; replacing it stands in for a processor webhook.
/// The members service of the snapshots: answers from a fixture list, applies changes to it and records every call.
final class MembersBox: @unchecked Sendable {
    enum Call: Equatable { case list, add(String, ParaAirCloudMemberRole, Bool), role(String, ParaAirCloudMemberRole), remove(String) }
    private let lock = NSLock()
    private var value: ParaAirCloudMemberList
    private var log: [Call] = []
    private var failures: (list: DriveError?, add: DriveError?, remove: DriveError?) = (nil, nil, nil)
    private var delay: TimeInterval = 0
    /// How long a list request waits before answering with the list as it was when it arrived.
    var listDelay: TimeInterval { get { lock.withLock { delay } } set { lock.withLock { delay = newValue } } }
    var listFailure: DriveError? { get { lock.withLock { failures.list } } set { lock.withLock { failures.list = newValue } } }
    var addFailure: DriveError? { get { lock.withLock { failures.add } } set { lock.withLock { failures.add = newValue } } }
    var removeFailure: DriveError? { get { lock.withLock { failures.remove } } set { lock.withLock { failures.remove = newValue } } }
    init(_ list: ParaAirCloudMemberList) { value = list }
    func count(_ call: Call) -> Int { lock.withLock { log.filter { $0 == call }.count } }

    var service: CloudMembersService {
        CloudMembersService(
            list: { _, _, _ in
                let (snapshot, wait) = try self.lock.withLock {
                    self.log.append(.list)
                    if let failure = self.failures.list { throw failure }
                    return (self.value, self.delay)
                }
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                return snapshot
            },
            add: { _, _, _, email, role, notify in
                try self.lock.withLock {
                    self.log.append(.add(email, role, notify))
                    if let failure = self.failures.add { throw failure }
                    let member = ParaAirCloudWorkspaceMember(userId: "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YH", email: email, role: role.rawValue,
                                                             addedAt: "2026-11-25T08:00:00Z", status: "invited")
                    self.value.members.append(member)
                    self.value.workspace.seatsUsed = self.value.members.count
                    self.value.workspace.seats = max(self.value.workspace.seats, self.value.members.count)
                    return ParaAirCloudMemberAdded(member: member, added: true, notified: notify)
                }
            },
            setRole: { _, _, _, userID, role in
                try self.lock.withLock {
                    self.log.append(.role(userID, role))
                    guard let index = self.value.members.firstIndex(where: { $0.userId == userID }) else {
                        throw DriveError(ENOENT, "That person isn’t a member of the workspace", disposition: .attemptNotDispatched)
                    }
                    self.value.members[index].role = role.rawValue
                    return self.value.members[index]
                }
            },
            remove: { _, _, _, userID in
                try self.lock.withLock {
                    self.log.append(.remove(userID))
                    if let failure = self.failures.remove { throw failure }
                    self.value.members.removeAll { $0.userId == userID }
                    self.value.workspace.seatsUsed = self.value.members.count
                }
            })
    }
}

/// The agent logins service of the snapshots: answers from fixture credentials, rules and folders, applies creates,
/// grants and revocations to them, and records every call.
final class AgentLoginsBox: @unchecked Sendable {
    enum Call: Equatable {
        case credentials, rules, create(String), grant(String, String, ParaAirCloudAccessLevel), revoke(String), folders(String)
    }
    private let lock = NSLock()
    private var credentialList: [ParaAirCloudServiceCredential]
    private var ruleList: [ParaAirCloudAccessRule]
    private var log: [Call] = []
    private var failures: (list: DriveError?, create: DriveError?, grant: DriveError?) = (nil, nil, nil)
    private var made: [String] = []
    var listFailure: DriveError? { get { lock.withLock { failures.list } } set { lock.withLock { failures.list = newValue } } }
    var createFailure: DriveError? { get { lock.withLock { failures.create } } set { lock.withLock { failures.create = newValue } } }
    var grantFailure: DriveError? { get { lock.withLock { failures.grant } } set { lock.withLock { failures.grant = newValue } } }
    /// Ids of the credentials made, oldest first.
    var madeIDs: [String] { lock.withLock { made } }
    static let tree = ["/": ["/Admin", "/Inbox", "/Reports"], "/Admin": ["/Admin/Finance", "/Admin/Legal"]]

    init(credentials: [ParaAirCloudServiceCredential] = UISnapshots.fixtureAgentCredentials(),
         rules: [ParaAirCloudAccessRule] = UISnapshots.fixtureAgentRules()) {
        credentialList = credentials; ruleList = rules
    }
    func count(_ call: Call) -> Int { lock.withLock { log.filter { $0 == call }.count } }

    var service: CloudAgentLoginsService {
        CloudAgentLoginsService(
            credentials: { _, _, _ in
                try self.lock.withLock {
                    self.log.append(.credentials)
                    if let failure = self.failures.list { throw failure }
                    return self.credentialList
                }
            },
            rules: { _, _, _ in self.lock.withLock { self.log.append(.rules); return self.ruleList } },
            create: { _, _, _, name in
                try self.lock.withLock {
                    self.log.append(.create(name))
                    if let failure = self.failures.create { throw failure }
                    let credential = ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0ZA", name: name,
                                                                   createdAt: "2026-12-16T09:00:00.000Z", createdBy: UISnapshots.fixtureEmail,
                                                                   lastUsedAt: nil, revokedAt: nil)
                    self.credentialList.append(credential); self.made.append(credential.id)
                    return ParaAirCloudCreatedCredential(credential: credential, token: UISnapshots.fixtureAgentToken)
                }
            },
            grant: { _, _, _, credential, path, level in
                try self.lock.withLock {
                    self.log.append(.grant(credential, path, level))
                    if let failure = self.failures.grant { throw failure }
                    let rule = ParaAirCloudAccessRule(credential: credential, name: "agent", path: path, access: level.rawValue,
                                                      updatedAt: "2026-12-16T09:00:01.000Z")
                    self.ruleList.removeAll { $0.credential == credential && $0.path == path }
                    self.ruleList.append(rule)
                    return rule
                }
            },
            revoke: { _, _, _, id in
                self.lock.withLock {
                    self.log.append(.revoke(id))
                    if let index = self.credentialList.firstIndex(where: { $0.id == id }), self.credentialList[index].revokedAt == nil {
                        self.credentialList[index].revokedAt = "2026-12-16T10:00:00.000Z"
                    }
                    self.ruleList.removeAll { $0.credential == id }
                }
            },
            folders: { _, _, _, path in self.lock.withLock { self.log.append(.folders(path)); return Self.tree[path] ?? [] } })
    }
}

/// The account deletion service of the snapshots: answers from a fixture status (nil: a service without deletion),
/// applies requests and cancels to it and records every call.
final class DeletionBox: @unchecked Sendable {
    enum Call: Equatable { case status, request(String), cancel }
    private let lock = NSLock()
    private var value: ParaAirCloudAccountDeletion?
    private var log: [Call] = []
    private var failure: DriveError?
    private var cancelError: DriveError?
    private var delay: TimeInterval = 0
    var requestFailure: DriveError? { get { lock.withLock { failure } } set { lock.withLock { failure = newValue } } }
    var cancelFailure: DriveError? { get { lock.withLock { cancelError } } set { lock.withLock { cancelError = newValue } } }
    /// How long a status read waits before answering with the status as it was when it arrived.
    var statusDelay: TimeInterval { get { lock.withLock { delay } } set { lock.withLock { delay = newValue } } }
    init(_ status: ParaAirCloudAccountDeletion?) { value = status }
    func count(_ call: Call) -> Int { lock.withLock { log.filter { $0 == call }.count } }

    var service: CloudAccountDeletionService {
        CloudAccountDeletionService(
            status: { _, _ in
                let (snapshot, wait) = self.lock.withLock { () -> (ParaAirCloudAccountDeletion?, TimeInterval) in
                    self.log.append(.status); return (self.value, self.delay)
                }
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                return snapshot
            },
            request: { _, _, email in
                try self.lock.withLock {
                    self.log.append(.request(email))
                    if let failure = self.failure { throw failure }
                    guard var status = self.value else { throw DriveError(ENOENT, "This ParaAir Cloud service can’t delete accounts yet") }
                    status.deletion = UISnapshots.fixtureDeletion(scheduled: true).deletion
                    self.value = status
                    return status
                }
            },
            cancel: { _, _ in
                try self.lock.withLock {
                    self.log.append(.cancel)
                    if let failure = self.cancelError { throw failure }
                    self.value?.deletion = nil
                    return self.value ?? UISnapshots.fixtureDeletion()
                }
            })
    }
}

final class SummaryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ParaAirCloudMe
    init(_ me: ParaAirCloudMe) { value = me }
    var me: ParaAirCloudMe {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A login item status for the snapshots. Records calls; never reaches ServiceManagement.
@MainActor
final class FixtureLoginItemService: LoginItemService {
    var status: LoginItemStatus
    var failsChanges = false
    private(set) var calls: [String] = []
    init(_ status: LoginItemStatus) { self.status = status }
    func register() throws {
        calls.append("register")
        if failsChanges { throw DriveError(EPERM, "fixture refused") }
        status = .enabled
    }
    func unregister() throws {
        calls.append("unregister")
        if failsChanges { throw DriveError(EPERM, "fixture refused") }
        status = .notRegistered
    }
    func openSystemSettings() { calls.append("open-settings") }
}

/// In-memory vault so the harness never touches Keychain.
final class MemoryVault: ConnectionVault, @unchecked Sendable {
    private var items: [String: ConnectionSecrets] = [:]
    private let lock = NSLock()
    func load(id: String) throws -> ConnectionSecrets {
        try lock.withLock {
            guard let value = items[id] else { throw DriveError(ENOENT, "No secrets") }
            return value
        }
    }
    func save(_ secrets: ConnectionSecrets, id: String) throws { lock.withLock { items[id] = secrets } }
    func remove(id: String) throws { _ = lock.withLock { items.removeValue(forKey: id) } }
}

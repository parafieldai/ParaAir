import SwiftUI
import AppKit
import StreamDriveCore

/// The ParaAir Cloud account on this Mac: signing in, choosing the drive to show, and the account itself. Settings' Account
/// page, and setup's sign-in step. The plan and its usage have their own page (CloudPlanPage).
struct CloudAccountSection: View {
    @ObservedObject var model: CloudAccountModel
    /// The window this section is in, so closing it ends only a sign-in started here.
    var window: CloudAccountModel.SignInWindow = .settings
    var onDriveReady: (URL) -> Void = { _ in }
    @State private var finderName = CloudDriveSetup.defaultFinderName

    var body: some View {
        VStack(alignment: .leading, spacing: Air.Space.section) {
            switch model.phase {
            case .notConfigured: Text("ParaAir Cloud isn’t available in this build.").foregroundStyle(Air.quiet)
            case .signedOut: signedOut(error: nil)
            case .failed(let error): signedOut(error: error)
            case .signingIn: signingIn
            case .choosingDrive(let drives): choosing(drives)
            case .signedIn(let account): signedIn(account)
            }
        }
        .sheet(isPresented: Binding(get: { model.deletion.sheetPresented }, set: { if !$0 { model.deletion.closeSheet() } })) {
            CloudAccountDeletionSheet(model: model.deletion, pendingUploads: model.accountPendingUploads)
        }
    }

    // MARK: Signed out

    @ViewBuilder private func signedOut(error: String?) -> some View {
        VStack(spacing: Air.Space.xl) {
            VStack(spacing: Air.Space.sm) {
                Text("Storage that’s ready to use").font(.headline)
                Text("No buckets or keys to set up. From Parafield Inc.")
                    .foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            Button("Sign In") { model.signIn(from: window, onReady: onDriveReady) }
                .controlSize(.extraLarge)
                .buttonStyle(.airProminent)
                .disabled(model.isBusy || model.baseURL == nil)
            if let error { ErrorLine(text: error) }
            if let message = model.message { ErrorLine(text: message) }
            Toggle("Open my browser automatically", isOn: $model.openDefaultBrowserAutomatically)
                .toggleStyle(.checkbox).fixedSize().foregroundStyle(Air.quiet)
            LegalLinksRow(pages: LegalLinks.signIn)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.lg)
    }

    @ViewBuilder private var signingIn: some View {
        VStack(spacing: Air.Space.xl) {
            ProgressView()
            Text(model.openDefaultBrowserAutomatically ? "Finish signing in to ParaAir Cloud in your browser."
                 : "Open the sign-in link below in the browser you want to use.")
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let url = model.authorizationURL {
                VStack(alignment: .leading, spacing: Air.Space.sm) {
                    HStack {
                        BrowserSignInLinkField(value: url.absoluteString)
                        Button("Copy Link", action: model.copyAuthorizationLink)
                    }
                    Text("Paste this link into the browser profile you want to sign in with.").font(.callout).foregroundStyle(Air.quiet)
                }
            }
            Button("Cancel", action: model.cancelSignIn)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.lg)
    }

    // MARK: Drive choice

    @ViewBuilder private func choosing(_ drives: [ParaAirCloudDrive]) -> some View {
        if let email = model.choosingAccountEmail {
            Text("Signed in as \(email)").foregroundStyle(Air.quiet).textSelection(.enabled)
        }
        AirFieldRow(title: "Name in Finder", note: drives.isEmpty ? nil : "A new drive uses this name too.") {
            TextField("Name in Finder", text: $finderName, prompt: Text(CloudDriveSetup.defaultFinderName))
        }
        if !drives.isEmpty {
            AirSection {
                ForEach(drives) { drive in
                    LabeledContent {
                        Button("Use") { model.useDrive(drive, finderName: finderName, onReady: onDriveReady) }
                            .disabled(model.isBusy)
                            .accessibilityLabel("Use \(drive.name)")
                    } label: {
                        Text(drive.name)
                        Text(drive.writable ? "Created " + drive.createdAt.formatted(date: .long, time: .omitted) : "Read only")
                    }
                }
            } header: {
                Text("Your drives")
            }
        }
        if let message = model.message { ErrorLine(text: message) }
        HStack(spacing: 10) {
            if model.isBusy { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
            Button("Cancel", action: model.cancelDriveChoice).disabled(model.isBusy)
            if drives.isEmpty {
                Button("Create Drive") { create() }.buttonStyle(.airProminent).disabled(model.isBusy)
            } else {
                Button("New Drive") { create() }.disabled(model.isBusy)
            }
        }
        .controlSize(.large)
    }

    private func create() {
        model.createDrive(name: finderName, finderName: finderName, onReady: onDriveReady)
    }

    // MARK: Signed in

    @ViewBuilder private func signedIn(_ account: CloudAccount) -> some View {
        // First, so a scheduled deletion can be cancelled whatever else shows.
        CloudAccountDeletionBanner(model: model.deletion)
        AirSection {
            LabeledContent {
                Button("Sign Out", action: model.requestSignOut)
                    .disabled(model.isBusy)
                    .confirmationDialog("Sign out of ParaAir Cloud?", isPresented: $model.signOutRequested,
                                        titleVisibility: .visible) {
                        if pendingCount > 0 {
                            Button("Upload First") { model.signOut(uploadFirst: true) }
                            Button("Sign Out Anyway", role: .destructive) { model.signOut(uploadFirst: false) }
                        } else {
                            Button("Sign Out", role: .destructive) { model.signOut(uploadFirst: false) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(CloudSignOutText.message(model.pendingUploads))
                    }
            } label: {
                Text(account.email).textSelection(.enabled)
                Text("Signed in")
            }
            if !model.hasDrive {
                LabeledContent {
                    Button("Create Drive", action: model.chooseDrive).buttonStyle(.airProminent).disabled(model.isBusy)
                } label: {
                    Text("No drive on this Mac")
                    Text("Create one, or choose a drive you already have.")
                }
            }
        }
        if model.deletion.canRequest {
            AirSection {
                LabeledContent {
                    Button("Delete", role: .destructive, action: model.presentDeletion)
                        .disabled(model.isBusy || model.deletion.busy)
                        .accessibilityLabel("Delete Account")
                } label: {
                    Text("Delete account")
                    Text("You’ll see what happens to your files first.")
                }
            }
        }
        if model.isBusy || model.billingBusy { ProgressView().controlSize(.small) }
        if let message = model.message { ErrorLine(text: message) }
    }

    private var pendingCount: Int { model.pendingUploads?.total ?? 0 }
}

/// Settings' Plan page: what is used, what is paid for, and the one thing the plan needs, first. Every figure comes from
/// `/v1/me`; a failed summary says so and offers Retry instead of zeros. Choosing a plan opens CloudPlanSheet.
struct CloudPlanPage: View {
    @ObservedObject var model: CloudAccountModel

    var body: some View {
        let usage = CloudUsagePresentation.make(model.workspace, state: model.presentationState)
        let billing = model.billing
        // The notice's own fix sits with it; what is left over is below the figures.
        let fixes = billing.notice == nil ? [] : billing.controls.filter { $0.prominent || $0.action == .choosePlan }
        if usage.unpaid {
            unpaid(usage, billing)
        } else {
            page(usage, billing, fixes: fixes)
        }
    }

    /// No storage until a free trial or plan starts: an invitation, not a warning.
    private func unpaid(_ usage: CloudUsagePresentation, _ billing: CloudBillingPresentation) -> some View {
        let (first, rest) = HomeGlance.split(billing.notice?.text ?? usage.planLine)
        return VStack(spacing: Air.Space.xl) {
            VStack(spacing: Air.Space.sm) {
                Text(first).font(.headline)
                if let rest { Text(rest).foregroundStyle(Air.quiet) }
            }
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                CloudBillingButtons(controls: billing.controls, allowsProminence: true, disabled: model.isBusy || model.billingBusy, leads: true, perform: model.perform)
                if model.billingBusy { ProgressView().controlSize(.small) }
            }
            .controlSize(.extraLarge)
            if let message = model.message { ErrorLine(text: message) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.xxl)
    }

    private func page(_ usage: CloudUsagePresentation, _ billing: CloudBillingPresentation, fixes: [CloudBillingPresentation.Control]) -> some View {
        VStack(alignment: .leading, spacing: Air.Space.section) {
            if let notice = billing.notice {
                let (first, rest) = HomeGlance.split(notice.text)
                AirNotice(tone: notice.tone, title: first, text: rest) {
                    CloudBillingButtons(controls: fixes, disabled: model.isBusy || model.billingBusy, perform: model.perform)
                }
            }
            if let notice = usage.notice { AirNotice(tone: .attention, title: notice) { EmptyView() } }
            if let used = usage.usedSize, let size = usage.planSize {
                VStack(alignment: .leading, spacing: Air.Space.lg) {
                    HStack(alignment: .firstTextBaseline, spacing: Air.Space.sm) {
                        Text(used).font(.airFigure)
                        Text("of \(size) used").font(.title3).foregroundStyle(Air.quiet)
                    }
                    if let fraction = usage.fraction {
                        AirMeter(fraction: fraction, tone: fraction >= 1 ? Air.attention : Air.accent)
                    }
                    if let scope = usage.scopeLine { Text(scope).foregroundStyle(Air.quiet) }
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 10) {
                    if model.presentationState != .failed { ProgressView().controlSize(.small) }
                    Text(usage.planLine).foregroundStyle(Air.quiet)
                    if model.presentationState == .failed { Button("Retry") { model.reloadSummary() } }
                }
            }
            if usage.usedSize != nil {
                AirSection {
                    CloudBillingRows(billing: billing)
                    if let retained = usage.retainedLine { PlanFact(text: retained) }
                    if let transfer = usage.transferLine { PlanFact(text: transfer) }
                } footer: {
                    if let note = billing.planNote { Text(note) }
                }
            }
            let rest = billing.controls.filter { !fixes.contains($0) }
            if !rest.isEmpty {
                AirFlow(spacing: 10) {
                    CloudBillingButtons(controls: rest, allowsProminence: model.hasDrive, disabled: model.isBusy || model.billingBusy, perform: model.perform)
                    if model.billingBusy { ProgressView().controlSize(.small) }
                }
                .controlSize(.large)
            }
            if let message = model.message { ErrorLine(text: message) }
        }
    }
}

/// "Kept for recovery: 3.1 GB (deleted files stay 30 days)" as a row: the name, then its value.
private struct PlanFact: View {
    let text: String

    var body: some View {
        if let colon = text.range(of: ": ") {
            LabeledContent(String(text[..<colon.lowerBound]), value: String(text[colon.upperBound...]))
        } else {
            Text(text)
        }
    }
}

/// Local builds only: the address of a ParaAir Cloud service on this Mac.
struct CloudDeveloperAddress: View {
    @ObservedObject var model: CloudAccountModel

    var body: some View {
        AirSection {
            AirFieldRow(title: "Service address", note: "This build may use a local ParaAir Cloud service. The address is saved in this state folder only.") {
                TextField("Service address", text: $model.developerAddress, prompt: Text("http://127.0.0.1:8787"))
            }
            Button("Save", action: model.saveDeveloperAddress).disabled(model.isBusy)
        } header: {
            Text("Developer")
        }
    }
}

/// The Sign Out confirmation's words. Signing out keeps the drive and its waiting files on this Mac; signing in again
/// with the same account reuses its record, and the drive resumes their uploads then. That holds only for files that are
/// waiting, need the sign-in or are being retried: a conflict waits for a decision, and a full plan, another Mac or a
/// role still refuses the rest, so those are said to need review (review 2026-11-26).
enum CloudSignOutText {
    /// Files whose uploads resume by themselves once this account is signed in again.
    static func resumable(_ activity: UploadActivity) -> Int {
        activity.waiting + activity.blockedAuth + activity.failedOther + activity.failing
    }

    static func message(_ activity: UploadActivity?) -> String {
        let pending = activity?.total ?? 0
        guard let activity, pending > 0 else {
            return "This Mac stops reaching ParaAir Cloud until you sign in again. Files already on this Mac stay here."
        }
        let resumable = resumable(activity), held = pending - resumable
        let lead = UploadNotices.notUploaded(pending) + " If you sign out anyway, \(pending == 1 ? "it stays" : "they stay") on this Mac"
        let again = " after you sign in again with this account"
        if held == 0 { return lead + " and \(pending == 1 ? "resumes" : "resume") uploading" + again + "." }
        if resumable == 0 {
            return lead + ". " + (pending == 1 ? "It’s blocked or conflicts with another change, so it still needs"
                                               : "They’re blocked or conflict with other changes, so they still need") + " your review" + again + "."
        }
        return lead + ". \(resumable) of them \(resumable == 1 ? "resumes" : "resume") uploading" + again + "; "
            + (held == 1 ? "the other one is blocked or conflicts with another change and still needs your review."
                         : "the other \(held) are blocked or conflict with other changes and still need your review.")
    }
}

struct ErrorLine: View {
    let text: String

    var body: some View {
        Label {
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Air.problem)
        }
        .font(.callout)
    }
}

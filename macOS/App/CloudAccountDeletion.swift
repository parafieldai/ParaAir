import SwiftUI
import Darwin
import os
import StreamDriveCore

/// The account deletion calls (cloud item P4): status, request with the typed address, and cancel. Tests and snapshots
/// pass fixtures.
struct CloudAccountDeletionService: Sendable {
    /// Nil when the service doesn't offer account deletion.
    var status: @Sendable (URL, CloudAccount) throws -> ParaAirCloudAccountDeletion?
    /// root, account, the typed address
    var request: @Sendable (URL, CloudAccount, String) throws -> ParaAirCloudAccountDeletion
    var cancel: @Sendable (URL, CloudAccount) throws -> ParaAirCloudAccountDeletion

    static func live(_ dependencies: EngineOpenDependencies) -> CloudAccountDeletionService {
        @Sendable func api(_ root: URL, _ account: CloudAccount) throws -> ParaAirCloudAPI {
            try CloudAccountModel.api(root: root, accountID: account.id, dependencies: dependencies)
        }
        return CloudAccountDeletionService(
            status: { root, account in try api(root, account).accountDeletion() },
            request: { root, account, email in try api(root, account).requestAccountDeletion(confirmEmail: email) },
            cancel: { root, account in try api(root, account).cancelAccountDeletion() })
    }
}

/// The words for a deletion: what happens to each workspace, what must change first, and the date. Pure, so the
/// snapshot harness checks it.
enum CloudAccountDeletionText {
    /// The date and time in this Mac's time zone: the service deletes at `deleteAfter`, not at midnight.
    static func when(_ date: Date, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).day().year().hour().minute()
        style.timeZone = timeZone
        return date.formatted(style)
    }

    static func banner(_ request: ParaAirCloudAccountDeletion.Request, timeZone: TimeZone = .current) -> String {
        let who = request.requestedBy == "operator" ? "At your request, Parafield support scheduled your ParaAir Cloud account for deletion"
            : "Your ParaAir Cloud account will be deleted"
        return "\(who) on \(when(request.deleteAfter, timeZone: timeZone)). Until then everything keeps working; files added meanwhile are deleted too."
    }

    /// The home window's notice: the date, and where to cancel.
    static func homeNotice(_ date: Date, timeZone: TimeZone = .current) -> String {
        "Your ParaAir Cloud account will be deleted on \(when(date, timeZone: timeZone)). To keep it, choose Cancel Deletion in Storage Settings."
    }

    static func grace(_ days: Int) -> String {
        days == 0 ? "The account is deleted within about 15 minutes of confirming."
            : "The account is deleted \(days) day\(days == 1 ? "" : "s") after you confirm. Until then everything keeps working, and you can cancel here."
    }

    static func workspace(_ workspace: ParaAirCloudAccountDeletion.Workspace) -> String {
        switch workspace.action {
        case "delete": return "Deleted, with every file and version in it"
        case "leave": return "You leave it. Its files stay with the others in it"
        default: return "Changed when the account closes"
        }
    }

    static func blocker(_ blocker: ParaAirCloudAccountDeletion.Blocker, in status: ParaAirCloudAccountDeletion) -> String {
        let name = status.workspaces.first { $0.id == blocker.workspaceId }?.name ?? "A workspace"
        switch blocker.reason {
        case "sole_owner":
            return "You’re the only owner of \(name), which has other members. Make one of them an owner in Members, or remove them, first."
        case "subscription_active":
            return "\(name) has a plan that renews. Cancel it with Manage Plan… first; the account can be deleted once the plan no longer renews."
        case "payment_pending":
            return "A payment for \(name)’s plan is still going through. Try again once it finishes."
        default:
            return "\(name) needs a change before the account can be deleted."
        }
    }

    /// Files this Mac hasn't uploaded yet to the account's drives can't upload once the account is gone: say how many,
    /// and how to keep them. Nil when none are waiting; without a count (still counting, or a drive couldn't be read),
    /// the general warning.
    static func waitingUploads(_ count: Int?) -> String? {
        let keep = "wait for them to upload, or copy them out of the drive in Finder, before you confirm."
        guard let count else { return "Files on this Mac that haven’t uploaded yet can’t upload once the account is deleted: " + keep }
        guard count > 0 else { return nil }
        return UploadNotices.notUploaded(count) + " \(count == 1 ? "It" : "They") can’t upload once the account is deleted: " + keep
    }

    static func confirms(_ typed: String, email: String) -> Bool {
        typed.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(email) == .orderedSame
    }
}

/// Files not uploaded yet in every drive of one ParaAir Cloud account that this Mac knows, for the deletion warning: the
/// app follows only the selected drive's uploads, and an account can have drives in other state folders (review
/// 2026-11-26).
enum CloudAccountUploads {
    /// The sum over the ParaAir Cloud drives saved with `accountID` in `roots`; nil when a folder or one of those drives
    /// couldn't be read, so the sheet shows its general warning instead of a count that leaves files out.
    static func pending(accountID: String, roots: [URL],
                                    profiles: (URL) throws -> [DriveProfile] = { try ProfileStore(root: $0).list() },
                                    count: (DriveProfile, URL) throws -> Int = live) -> Int? {
        var seen = Set<String>(), total = 0
        for root in roots.map(\.standardizedFileURL) where seen.insert(root.path).inserted {
            guard let list = try? profiles(root) else { return nil }
            for profile in list where profile.backend == .paraairCloud && profile.cloudAccountID == accountID {
                guard let files = try? count(profile, root) else { return nil }
                total += files
            }
        }
        return total
    }

    /// Everything a drive's journal holds that hasn't uploaded, as the activity monitor counts it.
    static func live(_ profile: DriveProfile, _ root: URL) throws -> Int {
        UploadActivity(try Engine.open(profile: profile, stateRoot: root).uploads(), cloud: true).total
    }
}

/// After a sign-out: whether a state folder other than the selected one can leave the Drives list (MenuModel
/// forgetSignedOutFolders).
enum SignedOutFolders {
    /// The state folder a ParaAir mount's source names: a file URL or an absolute path, or a macOS 15 stand-in
    /// `/dev/diskN` device resolved through `hdiutil info -plist`; nil otherwise.
    static func stateRoot(fromMountSource source: String,
                          resolveBlockDevice: (String) -> String? = { StandInDiskConfig.stateRoot(forDevice: $0) }) -> String? {
        if let url = URL(string: source), url.isFileURL { return url.standardizedFileURL.resolvingSymlinksInPath().path }
        if source.hasPrefix("/dev/") || source.hasPrefix("disk") { return resolveBlockDevice(source) }
        if source.hasPrefix("/") { return URL(fileURLWithPath: source).standardizedFileURL.resolvingSymlinksInPath().path }
        return nil
    }

    /// The mount points of drives mounted from `root`, given ParaAir's mounts with the state folder each came from
    /// (ParaAirVolumes.mountedByStateRoot). A mount naming another folder never counts, even at one of this folder's
    /// saved mount points (another account's drive may now use it); a mount whose source names no folder counts only
    /// at one of `savedMountPoints`.
    static func mounts(of root: URL, savedMountPoints: Set<String>, in mounts: [(path: String, stateRoot: String?)]) -> [String] {
        let wanted = root.standardizedFileURL.resolvingSymlinksInPath().path
        return mounts.filter { $0.stateRoot.map { $0 == wanted } ?? savedMountPoints.contains($0.path) }.map(\.path)
    }

    /// Every drive in the folder is a ParaAir Cloud drive whose account is signed out here (and is `accountID`'s, when
    /// given), nothing is mounted from the folder (`mountedRoots`: the state folders of mounted drives, resolved), and
    /// none has files waiting to upload; a count that can't be read counts as waiting. A folder holding any other kind
    /// of drive never qualifies.
    static func idle(_ root: URL, accountID: String?, mountedRoots: Set<String>,
                     pending: (String, [URL]) -> Int? = { CloudAccountUploads.pending(accountID: $0, roots: $1) }) -> Bool {
        guard let drives = try? ProfileStore(root: root).list(), !drives.isEmpty,
              drives.allSatisfy({ $0.backend == .paraairCloud && $0.cloudAccountID != nil }),
              !mountedRoots.contains(root.standardizedFileURL.resolvingSymlinksInPath().path) else { return false }
        let ids = Set(drives.compactMap(\.cloudAccountID)), store = CloudAccountStore(root: root)
        if let accountID, !ids.contains(accountID) { return false }
        guard ids.allSatisfy({ (try? store.load($0))?.state == .signedOut }) else { return false }
        return ids.allSatisfy { pending($0, [root]) == 0 }
    }
}

/// Closing the signed-in ParaAir Cloud account from Storage Settings: the service schedules it after a grace period,
/// which Storage Settings and the home window show with its date, and which can be cancelled until it ends. A service
/// that predates account deletion offers nothing here.
@MainActor
final class CloudAccountDeletionModel: ObservableObject {
    enum State: Equatable { case idle, loading, unsupported, loaded(ParaAirCloudAccountDeletion), failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var busy = false
    /// The last request's or cancel's failure.
    @Published private(set) var message: String?
    @Published private(set) var sheetPresented = false
    @Published var confirmEmail = ""
    @Published private(set) var account: CloudAccount?

    let stateRoot: URL
    private let service: CloudAccountDeletionService
    private var generation = UUID()
    private var loadedAt: Date?
    private var loading = false
    /// The status read in flight: a request or cancel replaces it, so a read sent before the change can't put back the
    /// state from before it.
    private var statusRequest = UUID()
    private let log = Logger(subsystem: "dev.streamdrive.app", category: "cloud")

    init(stateRoot: URL, service: CloudAccountDeletionService) {
        self.stateRoot = stateRoot.standardizedFileURL
        self.service = service
    }

    var status: ParaAirCloudAccountDeletion? {
        if case .loaded(let value) = state { return value }
        return nil
    }
    /// The deletion waiting for its grace period to end.
    var scheduled: ParaAirCloudAccountDeletion.Request? { status?.deletion.flatMap { $0.isScheduled ? $0 : nil } }
    /// The service offers deletion and none is scheduled.
    var canRequest: Bool { status != nil && scheduled == nil && status?.deletion == nil }
    var canConfirm: Bool {
        guard let status, let account, !busy, status.blockers.isEmpty, status.deletion == nil else { return false }
        return CloudAccountDeletionText.confirms(confirmEmail, email: account.email)
    }

    /// Follows `account`: another account starts over; the same one reloads when its status is older than `maxAge`.
    func show(account: CloudAccount, maxAge: TimeInterval = 300) {
        if self.account?.id != account.id { reset(); self.account = account }
        else if self.account != account { self.account = account }
        refresh(maxAge: maxAge)
    }

    func hide() {
        guard account != nil || state != .idle else { return }
        account = nil
        reset()
    }

    private func reset() {
        generation = UUID(); statusRequest = UUID(); loadedAt = nil; loading = false
        if state != .idle { state = .idle }
        if busy { busy = false }
        if message != nil { message = nil }
        if sheetPresented { sheetPresented = false }
        if !confirmEmail.isEmpty { confirmEmail = "" }
    }

    /// Reads the status unless one is younger than `maxAge`. Not while a request or cancel runs: its answer is newer.
    func refresh(maxAge: TimeInterval = 0) {
        guard let account, !loading, !busy else { return }
        if maxAge > 0, let loadedAt, Date().timeIntervalSince(loadedAt) < maxAge { return }
        let id = UUID(), root = stateRoot, service = service
        statusRequest = id
        loading = true
        if status == nil, state != .unsupported { state = .loading }
        Task {
            defer { if statusRequest == id { loading = false } }
            do {
                let value = try await ParaAirCloudBlocking.run { try service.status(root, account) }
                guard statusRequest == id else { return }
                loadedAt = Date()
                state = value.map { .loaded($0) } ?? .unsupported
            } catch {
                guard statusRequest == id else { return }
                log.error("cloud account deletion status failed errno=\((error as? DriveError)?.code ?? -1)")
                // A status already on screen stays; only a first load shows the failure.
                if status == nil { state = .failed(CloudAccountModel.message(error)) }
            }
        }
    }

    func presentSheet() {
        guard account != nil, canRequest else { return }
        message = nil; confirmEmail = ""
        sheetPresented = true
        refresh()
    }

    func closeSheet() {
        guard !busy else { return }
        sheetPresented = false; confirmEmail = ""
    }

    /// Schedules the deletion with the typed address. The service rechecks the address and what blocks it.
    func request() {
        guard canConfirm, let account else { return }
        let id = generation, root = stateRoot, service = service
        let typed = confirmEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        startChange()
        log.notice("cloud account deletion requested")
        Task {
            defer { if generation == id { busy = false } }
            do {
                let value = try await ParaAirCloudBlocking.run { try service.request(root, account, typed) }
                guard generation == id else { return }
                state = .loaded(value); loadedAt = Date()
                sheetPresented = false; confirmEmail = ""
            } catch {
                guard generation == id else { return }
                log.error("cloud account deletion request failed errno=\((error as? DriveError)?.code ?? -1)")
                message = CloudAccountModel.message(error)
                // A refusal (409) means something changed: show what blocks it now.
                busy = false; loadedAt = nil
                refresh()
            }
        }
    }

    func cancel() {
        guard let account, scheduled != nil, !busy else { return }
        let id = generation, root = stateRoot, service = service
        startChange()
        log.notice("cloud account deletion cancelled")
        Task {
            defer { if generation == id { busy = false } }
            do {
                let value = try await ParaAirCloudBlocking.run { try service.cancel(root, account) }
                guard generation == id else { return }
                state = .loaded(value); loadedAt = Date()
            } catch {
                guard generation == id else { return }
                log.error("cloud account deletion cancel failed errno=\((error as? DriveError)?.code ?? -1)")
                message = CloudAccountModel.message(error)
            }
        }
    }

    /// A request or cancel starts: reads already sent are dropped, and none starts until it ends.
    private func startChange() {
        statusRequest = UUID(); loading = false
        busy = true; message = nil
    }
}

/// The scheduled deletion in Storage Settings: the date and Cancel Deletion.
struct CloudAccountDeletionBanner: View {
    @ObservedObject var model: CloudAccountDeletionModel

    var body: some View {
        if let scheduled = model.scheduled {
            banner(scheduled)
            // Cancel Deletion's failure ("too late to cancel"); the sheet shows a request's.
            if let message = model.message, !model.sheetPresented { ErrorLine(text: message) }
        }
    }

    private func banner(_ scheduled: ParaAirCloudAccountDeletion.Request) -> some View {
        Group {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label {
                    Text(CloudAccountDeletionText.banner(scheduled))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Air.attention)
                }
                Spacer(minLength: 0)
                Button("Cancel Deletion", action: model.cancel).disabled(model.busy)
            }
            .font(.callout)
        }
    }
}

/// What closing the account does, what must change first, and the typed confirmation.
struct CloudAccountDeletionSheet: View {
    @ObservedObject var model: CloudAccountDeletionModel
    /// Files waiting to upload to the account's drives on this Mac, when known.
    var pendingUploads: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Delete your ParaAir Cloud account?")
                .airDisplay(Air.Size.title).foregroundStyle(Air.ink)
                .fixedSize(horizontal: false, vertical: true)
            switch model.state {
            case .idle, .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Checking what closing the account changes…").foregroundStyle(Air.quiet)
                }
            case .unsupported:
                Text("This ParaAir Cloud service can’t delete accounts yet.").foregroundStyle(Air.quiet)
            case .failed(let message):
                ErrorLine(text: message)
                Button("Try Again") { model.refresh() }
            case .loaded(let status):
                details(status)
            }
            if let message = model.message { ErrorLine(text: message) }
            LegalLinksRow(pages: [LegalLinks.cloudTerms, LegalLinks.privacy])
            HStack(spacing: 10) {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: model.closeSheet)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy)
                Button("Delete Account", role: .destructive, action: model.request)
                    .buttonStyle(.airProminent)
                    .disabled(!model.canConfirm)
            }
        }
        .padding(28)
        .frame(width: 520)
        .airSurface()
    }

    @ViewBuilder private func details(_ status: ParaAirCloudAccountDeletion) -> some View {
        if !status.workspaces.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(status.workspaces) { workspace in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workspace.name).fontWeight(.medium)
                        Text(CloudAccountDeletionText.workspace(workspace)).font(.callout).foregroundStyle(Air.quiet)
                    }
                }
            }
        }
        Text("Deleting the account ends its plans at once. Unused paid time is not refunded. Your email address, sign-ins and invitations are deleted too. Billing records stay, as the Privacy Policy says.")
            .font(.callout).foregroundStyle(Air.quiet)
            .fixedSize(horizontal: false, vertical: true)
        if let waiting = CloudAccountDeletionText.waitingUploads(pendingUploads) {
            Label {
                Text(waiting).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Air.attention)
            }
            .font(.callout)
        }
        if status.blockers.isEmpty {
            Text(CloudAccountDeletionText.grace(status.graceDays))
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Type \(model.account?.email ?? "your email address") to confirm.").font(.callout)
                TextField("Email address", text: $model.confirmEmail, prompt: Text(verbatim: model.account?.email ?? ""))
                    .labelsHidden()
                    .textContentType(.emailAddress)
                    .onSubmit(model.request)
                    .disabled(model.busy)
                    .airField()
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(status.blockers.enumerated()), id: \.offset) { _, blocker in
                    Label {
                        Text(CloudAccountDeletionText.blocker(blocker, in: status)).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Air.attention)
                    }
                    .font(.callout)
                }
            }
        }
    }
}

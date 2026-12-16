import SwiftUI
import AppKit
import Darwin
import os
import StreamDriveCore

/// The calls behind Settings' Agent Logins page, the same routes and client code as `paraair credentials` and
/// `paraair access` (ParaAirCloudAPI.credentials/createCredential/revokeCredential, accessRules/setAccess, listPage).
/// Tests and snapshots pass fixtures.
struct CloudAgentLoginsService: Sendable {
    /// root, account, workspace
    var credentials: @Sendable (URL, CloudAccount, String) throws -> [ParaAirCloudServiceCredential]
    /// root, account, drive
    var rules: @Sendable (URL, CloudAccount, String) throws -> [ParaAirCloudAccessRule]
    /// root, account, workspace, name
    var create: @Sendable (URL, CloudAccount, String, String) throws -> ParaAirCloudCreatedCredential
    /// root, account, drive, credential id, folder, level
    var grant: @Sendable (URL, CloudAccount, String, String, String, ParaAirCloudAccessLevel) throws -> ParaAirCloudAccessRule
    /// root, account, workspace, credential id
    var revoke: @Sendable (URL, CloudAccount, String, String) throws -> Void
    /// root, account, drive, folder: the folders in it
    var folders: @Sendable (URL, CloudAccount, String, String) throws -> [String]

    /// A folder with more entries than this offers the folders among the first ones only.
    static let listingLimit = 5000

    static func live(_ dependencies: EngineOpenDependencies) -> CloudAgentLoginsService {
        @Sendable func api(_ root: URL, _ account: CloudAccount) throws -> ParaAirCloudAPI {
            try CloudAccountModel.api(root: root, accountID: account.id, dependencies: dependencies)
        }
        return CloudAgentLoginsService(
            credentials: { root, account, workspace in try api(root, account).credentials(workspaceID: workspace) },
            rules: { root, account, drive in try api(root, account).accessRules(driveID: drive) },
            create: { root, account, workspace, name in try api(root, account).createCredential(workspaceID: workspace, name: name) },
            grant: { root, account, drive, credential, folder, level in
                try api(root, account).setAccess(driveID: drive, principal: .credential(credential), path: folder, access: level)
            },
            revoke: { root, account, workspace, credential in
                try api(root, account).revokeCredential(workspaceID: workspace, credentialID: credential)
            },
            folders: { root, account, drive, folder in
                let api = try api(root, account)
                var entries: [FileEntry] = [], cursor: String?
                repeat {
                    let page = try api.listPage(driveID: drive, path: folder, cursor: cursor, limit: 1000)
                    entries += page.entries; cursor = page.nextCursor
                } while cursor != nil && entries.count < listingLimit
                return ParaAirCloudAgentLogins.subfolders(entries)
            })
    }
}

enum CloudAgentLoginText {
    static func level(_ level: ParaAirCloudAccessLevel) -> String {
        switch level {
        case .read: "Read"
        case .create: "Add files"
        case .write: "Full write"
        case .none: "No access"
        }
    }

    /// What a level lets the agent do, under the picker.
    static func levelDetail(_ level: ParaAirCloudAccessLevel) -> String {
        switch level {
        case .read: "Lists and downloads files. Changes nothing."
        case .create: "Reads, and adds files and folders. Changes only files it added, and moves or deletes nothing."
        case .write: "Reads, adds, changes and deletes files."
        case .none: "Sees nothing in this folder."
        }
    }

    static func folder(_ path: String) -> String { path == "/" ? "The whole drive" : path }

    /// What a grant lets the agent do, as a sentence about `who`: "It can read and add files in /Inbox."
    static func grant(_ who: String, _ level: ParaAirCloudAccessLevel, _ path: String) -> String {
        let place = path == "/" ? "the whole drive" : path
        switch level {
        case .read: return "\(who) can read \(place)."
        case .create: return "\(who) can read and add files in \(place)."
        case .write: return "\(who) can read and change everything in \(place)."
        case .none: return "\(who) can’t see \(place)."
        }
    }

    static func day(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).year()) }

    /// "Created 1 Dec 2026 · Last used 15 Dec 2026"; a revoked login says when first.
    static func detail(_ credential: ParaAirCloudServiceCredential) -> String {
        let created = ParaAirCloudAgentLogins.date(credential.createdAt).map { "Created " + day($0) }
        if let revoked = ParaAirCloudAgentLogins.date(credential.revokedAt) {
            return ["Revoked " + day(revoked), created].compactMap { $0 }.joined(separator: " · ")
        }
        let used = ParaAirCloudAgentLogins.date(credential.lastUsedAt).map { "Last used " + day($0) } ?? "Never used"
        return [created, used].compactMap { $0 }.joined(separator: " · ")
    }

    /// "Read · /admin/finance", one line per folder.
    static func folders(_ login: ParaAirCloudAgentLogins.Login) -> [String] {
        login.folders.map { level($0.access) + " · " + folder($0.path) }
    }
    static let noFolders = "No folders yet, so it sees nothing."
}

/// A workspace's agent logins (service credentials) for its owners and admins: each one an agent's own token that sees
/// only the folders given to it. A new login is sent once, as by `paraair credentials create`: the service keeps no
/// record that would let a retry return the same token, so an answer that may have come after it was made reloads the
/// list and says to check it. The token is shown once, in the sheet, and forgotten when the sheet closes: it is never
/// logged, saved or put in an error.
@MainActor
final class CloudAgentLoginsModel: ObservableObject {
    enum ListState: Equatable { case idle, loading, loaded([ParaAirCloudAgentLogins.Login]), failed(String) }
    enum Work: Equatable { case creating, granting(String), revoking(String) }
    struct Outcome: Equatable {
        var text: String
        var problem: Bool
    }
    /// What the sheet is for: a new login, or another folder for one that exists.
    enum Sheet: Equatable, Identifiable {
        case new
        case grant(ParaAirCloudServiceCredential)
        var id: String {
            switch self {
            case .new: "new"
            case .grant(let credential): "grant-" + credential.id
            }
        }
    }
    /// The sheet's screen: the form, the folder browser, or the token.
    enum Step: Equatable { case form, folder, token }
    enum FolderState: Equatable { case idle, loading, loaded([String]), failed(String) }
    /// A login just made and its token, for the sheet's last screen. Printing or dumping it leaves the token out.
    struct Reveal: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let name: String
        let token: String
        /// The folder access it got, or why it didn't.
        let access: Outcome
        var copied = false

        var description: String { "Reveal(\(name), token: <redacted>)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: ["name": name, "token": "<redacted>", "access": access, "copied": copied]) }
    }

    nonisolated static let uncertainCreate = "ParaAir Cloud didn’t confirm the new login, so it may have been made without showing its token. "
        + "Check the list and revoke any login you didn’t get a token for."
    nonisolated static let uncertainRevoke = "ParaAir Cloud didn’t confirm the revocation. Refresh the list to see whether it went through."
    nonisolated static let limitReached = "This workspace has \(ParaAirCloudAgentLogins.activeLimit) agent logins, the most it can have. Revoke one first."
    nonisolated static let noDrive = "Connect this Mac to a ParaAir Cloud drive to give agent logins folders."

    @Published private(set) var list: ListState = .idle
    @Published private(set) var work: Work?
    @Published private(set) var outcome: Outcome?
    @Published private(set) var refreshing = false
    @Published private(set) var refreshError: String?
    @Published var sheet: Sheet?
    @Published private(set) var step: Step = .form
    @Published var name = ""
    @Published var level: ParaAirCloudAccessLevel = .read
    /// The folder the grant names.
    @Published private(set) var folder = "/"
    /// The folder the browser shows.
    @Published private(set) var browsing = "/"
    @Published private(set) var folders: FolderState = .idle
    @Published private(set) var reveal: Reveal?
    /// Why the sheet's last request failed; the sheet stays open to try again.
    @Published private(set) var sheetError: String?
    /// Waiting for "Revoke" in the confirmation.
    @Published var pendingRevoke: ParaAirCloudServiceCredential?
    @Published private(set) var workspace: ParaAirCloudMe.Workspace?
    @Published private(set) var account: CloudAccount?
    /// The drive whose folders are shown and given; nil when this Mac has no ParaAir Cloud drive of the workspace.
    @Published private(set) var driveID: String?

    let stateRoot: URL
    private let service: CloudAgentLoginsService
    /// Puts a token on the pasteboard; the snapshots pass their own, so a run never touches the real one.
    var copy: @MainActor (String) -> Void
    private var generation = UUID()
    private var listRequest = UUID()
    private var browseRequest = UUID()
    private let log = Logger(subsystem: "dev.streamdrive.app", category: "cloud")

    init(stateRoot: URL, service: CloudAgentLoginsService, copy: (@MainActor (String) -> Void)? = nil) {
        self.stateRoot = stateRoot.standardizedFileURL
        self.service = service
        self.copy = copy ?? Self.copyToPasteboard
    }

    /// Owners and admins of a workspace manage its agent logins; the service answers anyone else 403.
    nonisolated static func canManage(_ workspace: ParaAirCloudMe.Workspace?) -> Bool {
        workspace?.role == ParaAirCloudMemberRole.owner.rawValue || workspace?.role == ParaAirCloudMemberRole.admin.rawValue
    }

    var canManage: Bool { Self.canManage(workspace) }
    var logins: [ParaAirCloudAgentLogins.Login]? {
        if case .loaded(let logins) = list { return logins }
        return nil
    }
    var activeCount: Int { logins.map(ParaAirCloudAgentLogins.activeCount) ?? 0 }
    var atLimit: Bool { activeCount >= ParaAirCloudAgentLogins.activeLimit }
    /// Only from a list on screen: the limit is checked against it.
    var canStartNew: Bool { work == nil && canManage && driveID != nil && logins != nil && !atLimit }
    var canSubmit: Bool {
        guard work == nil, driveID != nil, ParaAirCloudAgentLogins.grantLevels.contains(level), let sheet else { return false }
        return sheet != .new || ParaAirCloudAgentLogins.validName(name) != nil
    }

    // MARK: List

    /// Shows `workspace`'s logins to `account`, with folders on `driveID`. The same workspace, account and drive keep
    /// the list; anything else starts over. Members and viewers can't list logins, so nothing is asked then.
    func show(workspace: ParaAirCloudMe.Workspace, account: CloudAccount, driveID: String?) {
        let same = self.workspace?.id == workspace.id && self.account?.id == account.id && self.driveID == driveID
        if self.workspace != workspace { self.workspace = workspace }
        if self.account != account { self.account = account }
        if self.driveID != driveID { self.driveID = driveID }
        guard canManage else {
            if !same { reset() }
            return
        }
        if same, list != .idle { return }
        if !same { reset() }
        reload()
    }

    /// Signed out: forget everything, the token on screen included, and drop replies still on their way.
    func hide() {
        guard workspace != nil || account != nil || list != .idle || reveal != nil else { return }
        workspace = nil; account = nil; driveID = nil
        reset()
    }

    private func reset() {
        generation = UUID(); listRequest = UUID(); browseRequest = UUID()
        if list != .idle { list = .idle }
        if refreshing { refreshing = false }
        if refreshError != nil { refreshError = nil }
        if work != nil { work = nil }
        if outcome != nil { outcome = nil }
        pendingRevoke = nil
        clearSheet()
    }

    func reload() {
        guard let workspace, let account, canManage else { return }
        let request = UUID(), root = stateRoot, service = service, workspaceID = workspace.id, driveID = driveID
        listRequest = request
        if logins == nil { list = .loading }
        refreshing = true
        Task {
            defer { if listRequest == request { refreshing = false } }
            do {
                let value = try await ParaAirCloudBlocking.run {
                    let credentials = try service.credentials(root, account, workspaceID)
                    let rules = try driveID.map { try service.rules(root, account, $0) } ?? []
                    return ParaAirCloudAgentLogins.logins(credentials: credentials, rules: rules)
                }
                guard listRequest == request else { return }
                list = .loaded(value)
                refreshError = nil
            } catch {
                guard listRequest == request else { return }
                log.error("cloud agent logins list failed errno=\((error as? DriveError)?.code ?? -1)")
                if logins == nil { list = .failed(Self.text(error)) }
                else { refreshError = "The list couldn’t be refreshed: " + Self.text(error) }
            }
        }
    }

    // MARK: Sheet

    func startNew() {
        guard canStartNew else { return }
        clearSheet()
        sheet = .new
    }

    /// Another folder for a login that exists.
    func startGrant(_ credential: ParaAirCloudServiceCredential) {
        guard work == nil, canManage, driveID != nil, credential.revokedAt == nil else { return }
        clearSheet()
        sheet = .grant(credential)
    }

    func chooseFolder() {
        guard work == nil, sheet != nil else { return }
        sheetError = nil
        step = .folder
        browse(folder)
    }

    func browse(_ path: String) {
        guard let account, let driveID, step == .folder else { return }
        let request = UUID(), root = stateRoot, service = service
        browseRequest = request
        browsing = path
        folders = .loading
        Task {
            do {
                let value = try await ParaAirCloudBlocking.run { try service.folders(root, account, driveID, path) }
                guard browseRequest == request else { return }
                folders = .loaded(value)
            } catch {
                guard browseRequest == request else { return }
                folders = .failed(Self.text(error))
            }
        }
    }

    func useFolder() {
        guard step == .folder else { return }
        folder = browsing
        backToForm()
    }

    func backToForm() {
        browseRequest = UUID()
        folders = .idle
        step = .form
    }

    func submit() {
        guard canSubmit, let sheet, step == .form else { return }
        switch sheet {
        case .new: create()
        case .grant(let credential): grant(credential)
        }
    }

    /// Makes the login, sent once, then gives it the folder. The token is shown even when the folder couldn't be given:
    /// the login exists, and its folder can be given again from the list.
    private func create() {
        guard let workspace, let account, let driveID, let name = ParaAirCloudAgentLogins.validName(name) else { return }
        let id = generation, root = stateRoot, service = service, workspaceID = workspace.id, folder = folder, level = level
        work = .creating; sheetError = nil; outcome = nil
        log.notice("cloud agent login create access=\(level.rawValue, privacy: .public) top=\(folder == "/")")
        Task {
            defer { if generation == id { work = nil } }
            let created: ParaAirCloudCreatedCredential
            do {
                created = try await ParaAirCloudBlocking.run { try service.create(root, account, workspaceID, name) }
            } catch {
                guard generation == id else { return }
                sheetError = Self.text(error, uncertain: Self.uncertainCreate)
                reload()
                return
            }
            let access: Outcome
            do {
                _ = try await ParaAirCloudBlocking.run { try service.grant(root, account, driveID, created.credential.id, folder, level) }
                access = .init(text: CloudAgentLoginText.grant("It", level, folder), problem: false)
            } catch {
                log.error("cloud agent login grant failed errno=\((error as? DriveError)?.code ?? -1)")
                access = .init(text: "The login was made, but its folder access wasn’t saved: \(Self.text(error)) "
                               + "Use Give Folder Access in the list to try again.", problem: true)
            }
            guard generation == id else { return }
            reveal = Reveal(name: created.credential.name, token: created.token, access: access)
            step = .token
            reload()
        }
    }

    private func grant(_ credential: ParaAirCloudServiceCredential) {
        guard let account, let driveID else { return }
        let id = generation, root = stateRoot, service = service, folder = folder, level = level
        work = .granting(credential.id); sheetError = nil; outcome = nil
        log.notice("cloud agent login grant access=\(level.rawValue, privacy: .public) top=\(folder == "/")")
        Task {
            defer { if generation == id { work = nil } }
            do {
                _ = try await ParaAirCloudBlocking.run { try service.grant(root, account, driveID, credential.id, folder, level) }
                guard generation == id else { return }
                outcome = .init(text: CloudAgentLoginText.grant(credential.name, level, folder), problem: false)
                clearSheet()
            } catch {
                guard generation == id else { return }
                sheetError = Self.text(error)
            }
            reload()
        }
    }

    func copyToken() {
        guard var reveal else { return }
        copy(reveal.token)
        reveal.copied = true
        self.reveal = reveal
    }

    /// Closes the sheet and forgets the token. Not while a request runs: its answer may hold the only copy of a token.
    func closeSheet() {
        guard work == nil || sheet == nil else { return }
        if let reveal { outcome = .init(text: "Made \(reveal.name). " + reveal.access.text, problem: reveal.access.problem) }
        clearSheet()
    }

    private func clearSheet() {
        browseRequest = UUID()
        if sheet != nil { sheet = nil }
        step = .form; name = ""; level = .read; folder = "/"; browsing = "/"; folders = .idle
        reveal = nil; sheetError = nil
    }

    // MARK: Revoke

    func requestRevoke(_ credential: ParaAirCloudServiceCredential) {
        guard work == nil, canManage, credential.revokedAt == nil else { return }
        pendingRevoke = credential
    }

    func confirmRevoke() {
        guard let credential = pendingRevoke else { return }
        pendingRevoke = nil
        guard work == nil, let workspace, let account, canManage else { return }
        let id = generation, root = stateRoot, service = service, workspaceID = workspace.id
        work = .revoking(credential.id); outcome = nil
        log.notice("cloud agent login revoke")
        Task {
            defer { if generation == id { work = nil } }
            do {
                try await ParaAirCloudBlocking.run { try service.revoke(root, account, workspaceID, credential.id) }
                guard generation == id else { return }
                outcome = .init(text: "Revoked \(credential.name). Its token no longer works, and its folder access is gone.", problem: false)
            } catch {
                guard generation == id else { return }
                outcome = .init(text: Self.text(error, uncertain: Self.uncertainRevoke), problem: true)
            }
            reload()
        }
    }

    // MARK: Texts

    /// The page's words for an error: the limit in agent-login terms, an answer that may have come after the change
    /// as `uncertain`, anything else as the rest of the app says it. Never anything from the reply itself.
    nonisolated static func text(_ error: Error, uncertain: String? = nil) -> String {
        if let error = error as? DriveError {
            if let uncertain, error.disposition == .ambiguous { return uncertain }
            if error.code == EBUSY { return limitReached }
        }
        return CloudAccountModel.message(error)
    }

    /// On the general pasteboard, marked concealed and transient so clipboard managers that honour the markers
    /// (nspasteboard.org) neither show nor keep it.
    static func copyToPasteboard(_ token: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(token, forType: .string)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }
}

// MARK: - Page

/// Settings' Agent Logins page: a workspace's agent logins, each with the folders it may use. Owners and admins make,
/// give folders to and revoke them; the page isn't listed for anyone else (SettingsView.pages), and says who manages
/// them if reached anyway.
struct CloudAgentLoginsSection: View {
    @ObservedObject var model: CloudAgentLoginsModel
    let workspace: ParaAirCloudMe.Workspace
    let account: CloudAccount
    let driveID: String?

    var body: some View {
        Group {
            if CloudAgentLoginsModel.canManage(workspace) {
                content
            } else {
                AirSection {
                    Text("Only owners and admins of \(workspace.name) can see and change its agent logins.")
                        .foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { model.show(workspace: workspace, account: account, driveID: driveID) }
        .onChange(of: workspace) { _, value in model.show(workspace: value, account: account, driveID: driveID) }
        .onChange(of: account) { _, value in model.show(workspace: workspace, account: value, driveID: driveID) }
        .onChange(of: driveID) { _, value in model.show(workspace: workspace, account: account, driveID: value) }
        .sheet(item: Binding(get: { model.sheet }, set: { if $0 == nil { model.closeSheet() } })) { _ in
            CloudAgentLoginSheet(model: model)
        }
        .confirmationDialog(model.pendingRevoke.map { "Revoke \($0.name)?" } ?? "Revoke?",
                            isPresented: Binding(get: { model.pendingRevoke != nil }, set: { if !$0 { model.pendingRevoke = nil } }),
                            titleVisibility: .visible) {
            Button("Revoke", role: .destructive, action: model.confirmRevoke)
            Button("Cancel", role: .cancel) { model.pendingRevoke = nil }
        } message: {
            Text("Its token stops working at once and its folder access is removed. Changes it already made stay.")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.list {
        case .idle, .loading:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading agent logins…").foregroundStyle(Air.quiet)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: Air.Space.md) {
                ErrorLine(text: message)
                Button("Retry", action: model.reload)
            }
        case .loaded(let logins) where logins.isEmpty:
            empty
        case .loaded(let logins):
            list(logins)
        }
    }

    private var empty: some View {
        VStack(spacing: Air.Space.xl) {
            VStack(spacing: Air.Space.sm) {
                Text("Give an agent its own login").font(.headline)
                Text("It signs in with its own token and sees only the folders you choose. Its changes show its name, and you can revoke it at any time.")
                    .foregroundStyle(Air.quiet).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            Button("New Agent Login", action: model.startNew).buttonStyle(.airProminent).controlSize(.extraLarge)
                .disabled(!model.canStartNew)
            if model.driveID == nil { Text(CloudAgentLoginsModel.noDrive).font(.callout).foregroundStyle(Air.quiet) }
            outcomeLines
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.xxl)
    }

    @ViewBuilder private func list(_ logins: [ParaAirCloudAgentLogins.Login]) -> some View {
        let active = logins.filter(\.isActive), revoked = logins.filter { !$0.isActive }
        VStack(alignment: .leading, spacing: Air.Space.section) {
            AirSection {
                if active.isEmpty {
                    Text("No active agent logins.").foregroundStyle(Air.quiet)
                }
                ForEach(active) { login in
                    AgentLoginRow(login: login, work: model.work, canGrant: model.driveID != nil,
                                  grant: { model.startGrant(login.credential) }, revoke: { model.requestRevoke(login.credential) })
                }
            } header: {
                HStack {
                    Text(workspace.name)
                    Spacer()
                    if model.refreshing { ProgressView().controlSize(.small) }
                    Button("Refresh", action: model.reload).disabled(model.work != nil || model.refreshing)
                        .buttonStyle(.airText).controlSize(.small)
                }
            } footer: {
                Text("Each agent signs in with its own token and sees only the folders you give it. Its changes show its name.")
            }
            VStack(alignment: .leading, spacing: Air.Space.md) {
                HStack(spacing: Air.Space.md) {
                    Button("New Agent Login", systemImage: "plus", action: model.startNew).controlSize(.large)
                        .disabled(!model.canStartNew)
                    if model.work == .creating { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                    Text("\(model.activeCount) of \(ParaAirCloudAgentLogins.activeLimit)").monospacedDigit().foregroundStyle(Air.quiet)
                        .help("Active agent logins in \(workspace.name)")
                }
                if model.atLimit { NoticeRow(notice: .init(id: "agent-limit", text: CloudAgentLoginsModel.limitReached, tone: .attention)) }
                if model.driveID == nil { Text(CloudAgentLoginsModel.noDrive).font(.callout).foregroundStyle(Air.quiet) }
                outcomeLines
            }
            if !revoked.isEmpty {
                AirSection {
                    ForEach(revoked) { login in
                        AgentLoginRow(login: login, work: model.work, canGrant: false, grant: {}, revoke: {})
                    }
                } header: {
                    Text("Revoked")
                }
            }
        }
    }

    @ViewBuilder private var outcomeLines: some View {
        if let outcome = model.outcome {
            if outcome.problem { ErrorLine(text: outcome.text) }
            else { NoticeRow(notice: .init(id: "agent-logins-outcome", text: outcome.text, tone: .good)) }
        }
        if let refreshError = model.refreshError { ErrorLine(text: refreshError) }
    }
}

private struct AgentLoginRow: View {
    let login: ParaAirCloudAgentLogins.Login
    let work: CloudAgentLoginsModel.Work?
    let canGrant: Bool
    let grant: () -> Void
    let revoke: () -> Void

    var body: some View {
        let credential = login.credential
        let busy = work == .granting(credential.id) || work == .revoking(credential.id)
        HStack(alignment: .top, spacing: 0) {
            AirRowSymbol(name: login.isActive ? "key" : "key.slash").padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(credential.name).fontWeight(.medium).foregroundStyle(login.isActive ? Air.ink : Air.quiet)
                Text(CloudAgentLoginText.detail(credential)).font(.callout).foregroundStyle(Air.quiet)
                // Folders are a drive's; without one on this Mac the page says so once, under the list.
                if login.isActive, canGrant {
                    let folders = CloudAgentLoginText.folders(login)
                    if folders.isEmpty {
                        Text(CloudAgentLoginText.noFolders).font(.callout).foregroundStyle(Air.attention)
                    }
                    ForEach(folders, id: \.self) { Text($0).font(.callout).foregroundStyle(Air.quiet).textSelection(.enabled) }
                }
            }
            .help(credential.createdBy.map { "Made by \($0)" } ?? "")
            .accessibilityElement(children: .combine)
            Spacer(minLength: Air.Space.sm)
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Text(login.isActive ? "Active" : "Revoked").foregroundStyle(Air.quiet)
                if login.isActive {
                    Menu {
                        Button("Give Folder Access…", systemImage: "folder.badge.plus", action: grant).disabled(work != nil || !canGrant)
                        Button("Revoke…", systemImage: "minus.circle", role: .destructive, action: revoke).disabled(work != nil)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.button).buttonStyle(.airText).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("More for \(credential.name)")
                }
            }
        }
    }
}

// MARK: - Sheet

/// New agent login: one screen to name it and pick its folder and access, one to browse for the folder, one to show
/// the token once. Giving an existing login another folder uses the first two.
struct CloudAgentLoginSheet: View {
    @ObservedObject var model: CloudAgentLoginsModel

    var body: some View {
        Group {
            switch model.step {
            case .form: form
            case .folder: browser
            case .token: token
            }
        }
        // A request on its way may hold the only copy of a token; the token screen ends with Done.
        .interactiveDismissDisabled(model.work != nil || model.step == .token)
    }

    private var title: String {
        switch model.sheet {
        case .grant(let credential)?: "Give \(credential.name) a folder"
        default: "New agent login"
        }
    }

    private var form: some View {
        AirSheet(title: title, width: 480) {
            VStack(alignment: .leading, spacing: 18) {
                if model.sheet == .new {
                    AirFieldRow(title: "Name", note: "Shown beside every change it makes.") {
                        TextField("Name", text: $model.name, prompt: Text(verbatim: "Finance collector"))
                            .onSubmit(model.submit)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Folder").font(.callout).foregroundStyle(Air.quiet)
                    HStack(spacing: 10) {
                        Image(systemName: "folder").foregroundStyle(Air.quiet).accessibilityHidden(true)
                        Text(CloudAgentLoginText.folder(model.folder)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer(minLength: Air.Space.sm)
                        AirButton("Choose a folder on the drive", label: "Choose…", action: model.chooseFolder)
                    }
                    .padding(.horizontal, Air.Space.md).padding(.vertical, Air.Space.sm)
                    .background(Air.card, in: .rect(cornerRadius: Air.Radius.field, style: .continuous))
                    Text("It sees this folder and everything in it, and nothing else.").font(.callout).foregroundStyle(Air.quiet)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Access").font(.callout).foregroundStyle(Air.quiet)
                    AirSegmented("Access", selection: $model.level,
                                 options: ParaAirCloudAgentLogins.grantLevels.map { ($0, CloudAgentLoginText.level($0)) })
                    Text(CloudAgentLoginText.levelDetail(model.level)).font(.callout).foregroundStyle(Air.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.sheetError { ErrorLine(text: error) }
            }
            .disabled(model.work != nil)
        } actions: {
            if model.work != nil { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel, action: model.closeSheet).keyboardShortcut(.cancelAction).disabled(model.work != nil)
            Button(model.sheet == .new ? "Create Login" : "Give Access", action: model.submit)
                .buttonStyle(.airProminent).keyboardShortcut(.defaultAction).disabled(!model.canSubmit)
        }
    }

    private var browser: some View {
        AirSheet(title: "Choose a folder", width: 480) {
            VStack(alignment: .leading, spacing: Air.Space.md) {
                HStack(spacing: 10) {
                    Button { if let up = ParaAirCloudAgentLogins.parent(of: model.browsing) { model.browse(up) } } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(model.browsing == "/")
                    .accessibilityLabel("Enclosing folder")
                    Text(CloudAgentLoginText.folder(model.browsing)).fontWeight(.medium).lineLimit(1).truncationMode(.head)
                }
                Group {
                    switch model.folders {
                    case .idle, .loading:
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Loading folders…").foregroundStyle(Air.quiet)
                        }
                        .frame(maxWidth: .infinity, minHeight: 120)
                    case .failed(let message):
                        VStack(alignment: .leading, spacing: Air.Space.sm) {
                            ErrorLine(text: message)
                            Button("Retry") { model.browse(model.browsing) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
                    case .loaded(let folders) where folders.isEmpty:
                        Text("No folders in here.").foregroundStyle(Air.quiet).frame(maxWidth: .infinity, minHeight: 120)
                    case .loaded(let folders):
                        ScrollView {
                            AirRows(symbols: true) {
                                ForEach(folders, id: \.self) { path in
                                    Button { model.browse(path) } label: {
                                        HStack(spacing: 0) {
                                            AirRowSymbol(name: "folder")
                                            Text(ParaAirCloudAgentLogins.name(of: path)).lineLimit(1)
                                            Spacer(minLength: Air.Space.sm)
                                            AirChevron(open: false)
                                        }
                                        .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Open \(ParaAirCloudAgentLogins.name(of: path))")
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                        .scrollBounceBehavior(.basedOnSize)
                    }
                }
            }
        } actions: {
            Button("Back", action: model.backToForm).keyboardShortcut(.cancelAction)
            Button(model.browsing == "/" ? "Use Whole Drive" : "Use “\(ParaAirCloudAgentLogins.name(of: model.browsing))”",
                   action: model.useFolder)
                .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var token: some View {
        if let reveal = model.reveal {
            AirSheet(title: "\(reveal.name) is ready", width: 480) {
                VStack(alignment: .leading, spacing: 18) {
                    AirNotice(tone: .attention, title: "Copy this token now. It can’t be shown again.",
                              text: "Put it where the agent keeps its secrets. ParaAir doesn’t keep a copy; if it’s lost, revoke this login and make a new one.") {
                        EmptyView()
                    }
                    VStack(alignment: .leading, spacing: Air.Space.sm) {
                        Text(reveal.token)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Air.Space.md)
                            .background(Air.card, in: .rect(cornerRadius: Air.Radius.field, style: .continuous))
                            .accessibilityLabel("Token")
                        Button(reveal.copied ? "Copied" : "Copy Token", systemImage: reveal.copied ? "checkmark" : "doc.on.doc",
                               action: model.copyToken)
                    }
                    if reveal.access.problem { ErrorLine(text: reveal.access.text) }
                    else { NoticeRow(notice: .init(id: "agent-access", text: reveal.access.text, tone: .good)) }
                }
            } actions: {
                Button("Done", action: model.closeSheet).buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
            }
        }
    }
}

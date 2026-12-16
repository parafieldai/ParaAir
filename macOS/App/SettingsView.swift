import SwiftUI
import AppKit
import StreamDriveCore

/// Settings' pages, one topic each, in the sidebar's order.
enum SettingsPage: String, CaseIterable, Identifiable {
    case general, drive, account, plan, members, agents, storage, advanced, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .drive: "Drive"
        case .account: "Account"
        case .plan: "Plan"
        case .members: "Members"
        case .agents: "Agent Logins"
        case .storage: "My Storage"
        case .advanced: "Advanced"
        case .help: "Help"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .drive: "externaldrive"
        case .account: "person.crop.circle"
        case .plan: "chart.pie"
        case .members: "person.2"
        case .agents: "key"
        case .storage: "shippingbox"
        case .advanced: "slider.horizontal.3"
        case .help: "questionmark.circle"
        }
    }
}

/// What the General, Drive, Advanced and Help pages show and do: the same values and actions as the home window.
struct SettingsHome {
    var input: HomeInputs
    var details: HomeDetails
    var actions: HomeActions
    var connectAutomatically: Binding<Bool>
    var loginItem: LoginItemModel?
    /// Sparkle's automatic check setting; nil where the updater isn't available.
    var checkUpdatesAutomatically: Binding<Bool>?
    /// The drive's name and icon editor, shown as a sheet of this window; nil falls back to `actions.editAppearance`.
    var appearanceEditor: (() -> AnyView)? = nil
}

/// Settings: a sidebar of topics and one page at a time, so nobody meets every setting at once. Anything else in ParaAir
/// that leads here opens the page it is about.
@MainActor
struct SettingsView: View {
    @StateObject private var storage: ConnectionsModel
    @StateObject private var cloud: CloudAccountModel
    @Binding private var reconnectRequest: String?
    @Binding private var pageRequest: SettingsPage?
    /// Setup chose storage of one's own: its steps open at once.
    @Binding private var addStorageRequest: Bool
    @State private var page: SettingsPage
    @State private var addingStorage = false
    /// What connecting said once it was saved ("Bucket access verified and connection saved…").
    @State private var storageResult: String?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.airAmbientMotion) private var live
    private let home: SettingsHome?
    private let onCloudDriveReady: (URL) -> Void

    /// `cloudAccount` is the app's model for this state folder, so a drive choice survives
    /// closing the window; without one the view makes its own.
    init(stateRoot: URL, reconnectRequest: Binding<String?> = .constant(nil), pageRequest: Binding<SettingsPage?> = .constant(nil),
         addStorageRequest: Binding<Bool> = .constant(false), vault: any ConnectionVault = KeychainConnectionVault(),
         cloudAccount: CloudAccountModel? = nil, home: SettingsHome? = nil,
         onSaved: @escaping (StorageConnection) -> Void = { _ in },
         onCloudDriveReady: @escaping (URL) -> Void = { _ in }) {
        _storage = StateObject(wrappedValue: ConnectionsModel(stateRoot: stateRoot, vault: vault, onSaved: onSaved))
        let cloud = cloudAccount ?? CloudAccountModel(stateRoot: stateRoot)
        _cloud = StateObject(wrappedValue: cloud)
        _reconnectRequest = reconnectRequest
        _pageRequest = pageRequest
        _addStorageRequest = addStorageRequest
        _page = State(initialValue: pageRequest.wrappedValue ?? (cloud.planSheetPresented ? .plan : home == nil ? .account : .general))
        self.home = home
        self.onCloudDriveReady = onCloudDriveReady
    }

    var body: some View {
        Group {
            if live {
                NavigationSplitView {
                    sidebar.navigationSplitViewColumnWidth(200).toolbar(removing: .sidebarToggle)
                } detail: {
                    detail
                }
            } else {
                // An offscreen capture can't draw the split view's glass sidebar.
                HStack(spacing: 0) { sidebar.frame(width: 200); Divider(); detail }
            }
        }
        .tint(Air.accent)
        .frame(minWidth: 680, minHeight: 480)
        .onAppear {
            storage.reload()
            cloud.reload(); cloud.reloadSummary(maxAge: 60)
            applyPageRequest(); applyReconnectRequest()
        }
        .onChange(of: pageRequest) { applyPageRequest() }
        .onChange(of: addStorageRequest) { applyPageRequest() }
        .onChange(of: cloud.planSheetPresented) { _, shown in if shown { page = .plan } }
        .onChange(of: reconnectRequest) { applyReconnectRequest() }
        .onChange(of: storage.isBusy) { applyReconnectRequest() }
        // Only a sign-in this window started ends with it: one running in setup's window isn't this window's to end.
        .onDisappear { storage.cancel(); cloud.cancelSignIn(startedIn: .settings) }
        // The members list also decides how many seats a team's plan starts with, so it loads whichever page is shown.
        .onChange(of: cloud.workspace, initial: true) { loadMembers() }
        .onChange(of: cloud.signedInAccount) { loadMembers() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in if !storage.isBusy { storage.reload() } }
        // One browser preference for both sign-ins in this window.
        .onChange(of: storage.openDefaultBrowserAutomatically) { _, value in cloud.openDefaultBrowserAutomatically = value }
        .onChange(of: cloud.openDefaultBrowserAutomatically) { _, value in storage.openDefaultBrowserAutomatically = value }
        // ParaAir Cloud plans. Every dismissal goes through closePlans, so a checkout still being created never opens.
        .sheet(isPresented: Binding(get: { cloud.planSheetPresented }, set: { if !$0 { cloud.closePlans() } })) {
            CloudPlanSheet(model: cloud)
        }
        .sheet(isPresented: $addingStorage, onDismiss: storage.abandon) { AddStorageSheet(model: storage) { storageResult = $0 } }
    }

    // MARK: - Sidebar

    /// The pages that apply: a drive's page once there is one, the plan once signed in, members for a team.
    /// Members is a page for a team's owners and admins, Agent Logins for any workspace's; everyone else has nothing to
    /// do there.
    static func managesMembers(_ workspace: ParaAirCloudMe.Workspace?) -> Bool {
        guard let workspace, workspace.kind == "team" else { return false }
        return CloudMemberRules(viewerRole: ParaAirCloudMemberRole(rawValue: workspace.role), viewerUserID: "", ownerCount: 0).canManage
    }

    private var pages: [[SettingsPage]] {
        let signedIn = cloud.signedInAccount != nil
        return [home == nil ? [] : [.general] + (home?.input.hasDrive == true ? [.drive] : []),
                [.account] + (signedIn ? [.plan] : []) + (signedIn && Self.managesMembers(cloud.workspace) ? [.members] : [])
                    + (signedIn && CloudAgentLoginsModel.canManage(cloud.workspace) ? [.agents] : []),
                [.storage],
                home == nil ? [] : [.advanced, .help]]
    }

    private var sidebar: some View {
        List(selection: Binding(get: { Optional(page) }, set: { if let value = $0 { page = value } })) {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, group in
                if index == 1 {
                    Section("ParaAir Cloud") { rows(group) }.collapsible(false)
                } else if !group.isEmpty {
                    Section { rows(group) }.collapsible(false)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func rows(_ group: [SettingsPage]) -> some View {
        ForEach(group) { Label($0.title, systemImage: $0.symbol).padding(.vertical, 3).tag($0) }
    }

    /// The page on screen: a page that stopped applying (signed out, no drive) gives way to one that does.
    private var shown: SettingsPage { pages.joined().contains(page) ? page : [.plan, .members, .agents].contains(page) ? .account : pages.joined().first ?? .account }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Air.Space.section) {
                // In the window the page's name is in the title bar, as System Settings has it.
                if !live { Text(shown.title).airDisplay(Air.Size.title) }
                // What the home window says needs attention, on every page: the Settings window is sometimes the only one open.
                if let home, let banner = HomeGlance.banner(for: home.input) {
                    SettingsBanner(banner: banner, actions: home.actions) { page = $0 }
                }
                content
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, 36)
            .padding(.top, Air.Space.sm)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(shown)
        // The page only: the sidebar is the system's own, down to its section headers.
        .airSurface()
        .navigationTitle(shown.title)
        .toolbar { UnifiedToolbar() }
    }

    @ViewBuilder private var content: some View {
        switch shown {
        case .general: if let home { GeneralPage(home: home) }
        case .drive: if let home { DrivePage(home: home) }
        case .account:
            CloudAccountSection(model: cloud, window: .settings) { root in
                let needsPlan = cloud.storageStep.offersCheckout
                onCloudDriveReady(root)
                if !needsPlan, !cloud.planSheetPresented { openWindow(id: "connections") }
            }
        case .plan: CloudPlanPage(model: cloud)
        case .members:
            // A team drive's people, for its owners and admins.
            if let account = cloud.signedInAccount, let workspace = cloud.workspace {
                CloudMembersSection(model: cloud.members, workspace: workspace, account: account) { page = .plan }
            }
        case .agents:
            // Logins for agents, each limited to the folders it is given, for the workspace's owners and admins.
            if let account = cloud.signedInAccount, let workspace = cloud.workspace {
                CloudAgentLoginsSection(model: cloud.agentLogins, workspace: workspace, account: account, driveID: cloud.cloudDriveID)
            }
        case .storage: StoragePage(model: storage, result: $storageResult) { storageResult = nil; addingStorage = true }
        case .advanced: if let home { AdvancedPage(home: home, cloud: cloud) }
        case .help: if let home { HelpPage(home: home) }
        }
    }

    private func loadMembers() {
        guard let account = cloud.signedInAccount, let workspace = cloud.workspace, workspace.kind == "team" else { return }
        cloud.members.show(workspace: workspace, account: account)
    }

    // MARK: - Requests from the rest of the app

    private func applyPageRequest() {
        if let request = pageRequest { page = request; pageRequest = nil }
        if addStorageRequest { addStorageRequest = false; page = .storage; addingStorage = !storage.isBusy }
    }

    /// Opens the saved connection the home window asked to renew, instead of a blank form.
    private func applyReconnectRequest() {
        // Wait while another sign-in or verification runs; .onChange(of: isBusy) retries.
        guard let id = reconnectRequest, !storage.isBusy else { return }
        reconnectRequest = nil
        page = .storage
        storage.reload()
        if let connection = storage.savedConnections.first(where: { $0.id == id }) { storage.reconnect(connection); addingStorage = true }
    }
}

/// Nothing to see: a toolbar with an item is what makes the title bar tall enough for the window's buttons to sit in the
/// sidebar.
private struct UnifiedToolbar: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
        }
    }
}

// MARK: - Pages

private struct GeneralPage: View {
    let home: SettingsHome
    @AppStorage(AppAppearance.defaultsKey) private var appearance = AppAppearance.system.rawValue

    var body: some View {
        AirSection {
            if let loginItem = home.loginItem { LoginItemToggle(model: loginItem) }
            Toggle(isOn: home.connectAutomatically) {
                Text(home.input.otherDrives.isEmpty ? "Connect when ParaAir opens" : "Connect drives when ParaAir opens")
            }
        } header: {
            Text("Startup")
        }
        AirSection {
            LabeledContent("Look") {
                AirSegmented("Look", selection: Binding(get: { AppAppearance(rawValue: appearance) ?? .system },
                                                        set: { appearance = $0.rawValue; AppAppearance.apply($0) }),
                             options: [(.system, "Auto"), (.light, "Light"), (.dark, "Dark")])
            }
        } header: {
            Text("Appearance")
        }
        AirSection {
            LabeledContent {
                if let check = home.actions.checkForUpdates { AirButton("Check for Updates", label: "Check", action: check) }
            } label: {
                Text("ParaAir \(home.details.version)").textSelection(.enabled)
            }
            if let automatically = home.checkUpdatesAutomatically { Toggle("Check for updates automatically", isOn: automatically) }
        } header: {
            Text("Updates")
        }
    }
}

private struct DrivePage: View {
    let home: SettingsHome
    @State private var customizing = false

    var body: some View {
        let input = home.input, details = home.details, actions = home.actions
        AirSection {
            LabeledContent {
                // In this window, over this page: the home window may be closed or behind.
                AirButton("Change the drive’s name and icon", label: "Customize") {
                    if home.appearanceEditor != nil { customizing = true } else { actions.editAppearance() }
                }
                .disabled(!details.canEditAppearance)
            } label: {
                Text(input.driveName ?? "Drive")
                Text(details.storageSummary ?? "Saved storage connection")
            }
        }
        AirSection {
            LabeledContent {
                if input.mounted { AirButton("Open in Finder", label: "Open") { actions.perform(.openInFinder) } }
            } label: {
                Text("Location")
                Text(input.mounted ? details.mountPath ?? "Mounted" : "Not connected")
            }
            if input.mounted || input.sidebarMessage != nil {
                LabeledContent {
                    if input.mounted { AirButton("Add to Finder’s sidebar", label: "Add", action: actions.addToSidebar) }
                } label: {
                    Text("Finder sidebar")
                    if let note = input.sidebarMessage { Text(note) }
                }
            }
        } header: {
            Text("In Finder")
        }
        .sheet(isPresented: $customizing) { home.appearanceEditor?() }
        if let backup = input.indexBackup {
            AirSection {
                LabeledContent {
                    EmptyView()
                } label: {
                    Text(backup.value).textSelection(.enabled)
                    if let problem = backup.problem { Text(problem) }
                }
            } header: {
                Text("Index backup")
            }
        }
    }
}

private struct AdvancedPage: View {
    let home: SettingsHome
    @ObservedObject var cloud: CloudAccountModel

    var body: some View {
        let actions = home.actions
        AirSection {
            LabeledContent {
                AirButton("Choose the state folder", label: "Choose", action: actions.chooseStateFolder).disabled(!home.details.canChangeStateFolder)
            } label: {
                Text("State folder")
                Text(home.details.stateFolder).textSelection(.enabled)
            }
            LabeledContent {
                let on = home.input.extensionState == .enabled
                AirButton(on ? "File System Extension Settings" : "Turn on \(ExtensionSetupGuidance.switchName) in System Settings",
                          label: on ? "Open" : "Turn On", action: actions.openExtensionSettings)
            } label: {
                Text("File system extension")
                Text(Self.extensionLine(home.input))
            }
            LabeledContent {
                AirButton("Refresh Status", label: "Refresh", action: actions.refresh)
            } label: {
                Text("Status")
                Text("Check every drive and permission again.")
            }
            ForEach(actions.credentialTargets) { target in
                LabeledContent {
                    AirButton("Metadata credential for \(target.id)", label: "Change", action: target.action)
                } label: {
                    Text("Metadata credential")
                    Text(target.id)
                }
            }
        }
        if cloud.policy.allowsLoopbackHTTP { CloudDeveloperAddress(model: cloud) }
    }

    /// The switch as FSKit last reported it, and what to do when it isn't on.
    static func extensionLine(_ input: HomeInputs) -> String {
        switch input.extensionState {
        case .enabled: return "On"
        case .disabled: return "Off. Turn it on in System Settings."
        case .unchecked: return input.checkingExtension ? "Checking…" : "Not checked yet"
        case .notDiscovered: return "Not listed by macOS yet. Quit and reopen ParaAir."
        case .ambiguous: return "More than one ParaAir is installed. Keep the one in Applications."
        case .failed: return "macOS didn’t answer. Refresh to check again."
        }
    }
}

private struct HelpPage: View {
    let home: SettingsHome

    var body: some View {
        AirSection {
            LabeledContent {
                AirButton("Email ParaAir support", label: "Email", action: home.actions.support.getHelp)
            } label: {
                Text("Get help")
                Text("Write to ParaAir support.")
            }
            DiagnosticsRow(actions: home.actions.support)
            LabeledContent("About ParaAir") { AirButton("About ParaAir", label: "Show", action: home.actions.support.showAbout) }
        }
        LegalLinksRow(pages: LegalLinks.about)
    }
}

// MARK: - My Storage

/// Storage a person connected themselves, each with the one thing it is for; adding one is a task of its own.
private struct StoragePage: View {
    @ObservedObject var model: ConnectionsModel
    @Binding var result: String?
    let edit: () -> Void
    @State private var pendingDisconnect: StorageConnection?
    /// The model's status line answers something done on this page; before that there is nothing to say.
    @State private var acted = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if model.savedConnections.isEmpty { empty } else { list }
        }
        .onAppear { if !model.isBusy { model.reload() } }
        .confirmationDialog(pendingDisconnect.map { "Disconnect \($0.name)?" } ?? "Disconnect?",
                            isPresented: Binding(get: { pendingDisconnect != nil },
                                                 set: { if !$0 { pendingDisconnect = nil } }),
                            presenting: pendingDisconnect) { connection in
            Button("Disconnect", role: .destructive) { acted = true; result = nil; model.disconnect(connection); pendingDisconnect = nil }
            Button("Cancel", role: .cancel) { pendingDisconnect = nil }
        } message: { _ in
            Text("ParaAir on this Mac will stop reaching this storage until you sign in again. Files waiting to upload and the local cache stay on this Mac.")
        }
    }

    private var empty: some View {
        VStack(spacing: Air.Space.xl) {
            VStack(spacing: Air.Space.sm) {
                Text("Use storage you already have").font(.headline)
                Text("Cloudflare R2, Backblaze B2, Amazon S3 or a NAS.").foregroundStyle(Air.quiet)
            }
            Button("Add Storage", action: edit).buttonStyle(.airProminent).controlSize(.extraLarge)
            if let error = model.error { ErrorLine(text: error) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.xxl)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: Air.Space.xl) {
            AirSection {
                ForEach(model.savedConnections) { connection in
                    SavedConnectionRow(connection: connection, busy: model.isBusy,
                                       use: { acted = true; result = nil; model.use(connection) },
                                       reconnect: { acted = false; model.reconnect(connection); edit() },
                                       disconnect: { pendingDisconnect = connection })
                }
            }
            if let result {
                Text(result).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            } else if acted, model.error == nil {
                HStack(spacing: Air.Space.md) {
                    Text(model.status).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if model.showDriveHomeAction { Button("Open ParaAir") { openWindow(id: "connections") } }
                }
            }
            if let error = model.error { ErrorLine(text: error) }
            HStack(spacing: Air.Space.md) {
                Button("Add Storage", systemImage: "plus") { acted = false; edit() }.controlSize(.large)
                Spacer(minLength: 0)
                // A connection renewed or added elsewhere (the paraair command line, another window) shows without reopening.
                AirButton("Refresh the list of saved storage", label: "Refresh", symbol: "arrow.clockwise") { model.reload() }
                    .buttonStyle(.airText).disabled(model.isBusy)
            }
        }
    }
}

private struct SavedConnectionRow: View {
    let connection: StorageConnection
    let busy: Bool
    let use: () -> Void
    let reconnect: () -> Void
    let disconnect: () -> Void

    var body: some View {
        HStack(spacing: Air.Space.md) {
            Image(systemName: connection.provider.symbol).font(.title3).foregroundStyle(Air.quiet).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(connection.name).fontWeight(.medium)
                Text(Self.subtitle(connection)).foregroundStyle(Air.quiet)
            }
            .help([connection.providerTitle, ConnectionsModel.stateTitle(connection.state), connection.bucket].compactMap { $0 }.joined(separator: " · "))
            .accessibilityElement(children: .combine)
            Spacer(minLength: Air.Space.sm)
            // Signed out: reconnecting is the one thing to do.
            if connection.state == .storageReady {
                Button("Use", action: use).disabled(busy).help("Use for the drive").accessibilityLabel("Use for Drive, \(connection.name)")
            } else {
                Button("Reconnect", action: reconnect).disabled(busy).accessibilityLabel("Reconnect \(connection.name)")
            }
            Menu {
                Button("Reconnect…", systemImage: "arrow.clockwise", action: reconnect).disabled(busy)
                Button("Disconnect…", systemImage: "minus.circle", role: .destructive, action: disconnect)
                    .disabled(busy || connection.state == .disconnected)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button).buttonStyle(.airText).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More for \(connection.name)")
        }
    }
}

extension SavedConnectionRow {
    /// "Cloudflare R2 · studio-footage"; a connection that needs something says so first ("Sign-in required · …").
    static func subtitle(_ connection: StorageConnection) -> String {
        let place = [connection.providerTitle, connection.bucket].compactMap { $0 }.joined(separator: " · ")
        return connection.state == .storageReady ? place : "\(ConnectionsModel.stateTitle(connection.state)) · \(place)"
    }
}

extension ConnectionProvider {
    var symbol: String {
        switch self {
        case .cloudflareR2: "cloud"
        case .awsS3: "shippingbox"
        case .backblazeB2: "archivebox"
        case .customS3: "server.rack"
        }
    }
}

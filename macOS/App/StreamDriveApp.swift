import SwiftUI
import AppKit
import Combine
import FSKit
import os
import Network
import StreamDriveCore
import CFinderSidebar

@main
struct StreamDriveApp: App {
    @StateObject private var model = MenuModel()
    @NSApplicationDelegateAdaptor(AppTermination.self) private var termination
    @Environment(\.openWindow) private var openWindow
    init() {
        // Before MenuModel exists: a copy opened from the disk image moves to Applications and relaunches.
        let location = AppInstaller.prepareAtLaunch()
        // The person's Light or Dark choice (More > Appearance); Match System leaves the system's.
        AppAppearance.apply(AppAppearance.stored())
        LoginItemModel.applyLaunchDefault(location: location, service: SystemLoginItemService())
    }
    var body: some Scene {
        Window("ParaAir", id: "connections") {
            // One surface under the toolbar too: the valley starts at the window's top edge.
            DriveHomeView(model: model)
                .containerBackground(Air.paper, for: .window)
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }.defaultSize(width: 440, height: 580)
        .commands {
            CommandGroup(replacing: .appInfo) {
                // ParaAir's own About window: the release stage beside the version ("0.1.0 alpha 2"), the build, the legal pages.
                AboutMenuButton()
            }
            CommandGroup(after: .appInfo) {
                if model.updater.isAvailable { CheckForUpdatesButton(updater: model.updater) }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.settingsPage = .general; openWindow(id: "storage-settings") }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit ParaAir") { model.quit() }.keyboardShortcut("q")
            }
        }
        // Opened by other parts of the app as "storage-settings", its name before it held every setting.
        Window("Settings", id: "storage-settings") {
            SettingsView(stateRoot: model.stateRoot, reconnectRequest: $model.pendingReconnectID, pageRequest: $model.settingsPage, addStorageRequest: $model.addsStorage,
                         cloudAccount: model.cloudAccount, home: model.settingsHome(openWindow: openWindow),
                         onSaved: { model.offerDrive($0) },
                         onCloudDriveReady: { model.adoptStateRoot($0) })
                .id(model.stateRoot)
        }.defaultSize(width: 760, height: 560)
        Window("About ParaAir", id: "about") {
            AboutView().containerBackground(Air.paper, for: .window)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .restorationBehavior(.disabled)
        .defaultPosition(.center)
        MenuBarExtra {
            MenuBarPanel(input: model.homeInputs(), details: model.homeDetails(), actions: model.homeActions(openWindow: openWindow))
                // Opening the panel is coming to ParaAir: it reads what may have changed in System Settings, joined with
                // the activation that usually comes with it (MenuModel.handleActivation).
                .onAppear { model.reload(); model.handleActivation(trigger: "panel") }
        } label: {
            Image(nsImage: BrandMenuIcon.image).renderingMode(.template)
                .accessibilityLabel("ParaAir")
                // The menu bar label lives as long as the app, so it can open a window an external request asked for.
                .onChange(of: model.windowRequest) { _, id in
                    guard let id else { return }
                    openWindow(id: id); NSApp.activate(ignoringOtherApps: true)
                    model.windowRequest = nil
                }
        }.menuBarExtraStyle(.window)
    }
}

/// Unified-log categories for auto-mount diagnosis (spec 7, E1). Capture with
/// `log show --last 30m --info --predicate 'subsystem BEGINSWITH "dev.streamdrive"'`.
/// Folder paths and record ids are hashed; outcomes and gates are public.
enum AppLog {
    static let lifecycle = Logger(subsystem: "dev.streamdrive.app", category: "lifecycle")
    static let renewal = Logger(subsystem: "dev.streamdrive.app", category: "renewal")
    static let setup = Logger(subsystem: "dev.streamdrive.app", category: "setup")
    static let mount = Logger(subsystem: "dev.streamdrive.app", category: "mount")
}

@MainActor
final class MenuModel: ObservableObject {
    @Published var profiles: [DriveProfile] = []
    @Published var error: String?
    @Published var stateRoot: URL {
        // A failed mount belongs to the drive it was for; another folder's drive starts clean.
        didSet { if stateRoot != oldValue { mountFailed = false } }
    }
    private var mounted: Set<String> = []
    private var renewalTask: Task<Void, Never>?
    /// One long-lived pair of renewal actors per known state folder.
    private var renewals: [String: (connections: ConnectionRenewal, cloud: CloudAccountRenewal)] = [:]
    @Published var creatingDrive = false
    @Published var renewalError: String?
    @Published private(set) var credentialCheckFinished = false
    @Published private var connectionErrors: [String: String] = [:]
    @Published private var connectionOutcomes: [String: RenewalOutcome] = [:]
    @Published private var cloudOutcomes: [String: RenewalOutcome] = [:]
    /// The selected folder's ParaAir Cloud account, shared with Settings.
    @Published private(set) var cloudAccount: CloudAccountModel
    let activity = DriveActivityMonitor(isMounted: { profile in
        profile.mountPoint.map { ParaAirVolumes.mountedPaths().contains($0) } ?? false
    })
    /// Other devices' changes reach Finder and FSEvents watchers through refresh markers.
    let changeFeed = ChangeFeedMonitor()
    let loginItem = LoginItemModel(service: SystemLoginItemService())
    @Published private(set) var uploadActivity: UploadActivity?
    @Published private(set) var driveNotices: DriveNotices?
    private var observations = Set<AnyCancellable>()
    private var cloudObservation: AnyCancellable?
    /// When permissions are checked again: by events (FSKit's enabled list changing, ParaAir coming to the front, the
    /// Mac waking), with a timed safety check only while something waits on one (PermissionCheckSchedule).
    private var permissionSchedule = PermissionCheckSchedule()
    /// The safety check (or a quick retry after an unsettled answer) while something waits; nil while nothing does.
    private var permissionTimer: Task<Void, Never>?
    /// Watches FSKit's enabled list while something waits on the switch; nil otherwise.
    private var settingsWatcher: DirectoryChangeWatcher?
    /// The extension check running now, which every other caller joins, and a trigger asking for one more pass after it
    /// because System Settings may have changed after it read FSKit.
    private var extensionCheck: Task<Void, Never>?
    private var extensionRecheck: String?
    /// macOS 15: pluginkit's listing, reused while only the switch can have changed (MacOS15DiscoveryCache).
    private var discoveryCache = MacOS15DiscoveryCache()
    /// This launch runs a build this Mac hadn't registered before: ParaAir was just updated (or installed). Read before
    /// the first extension check records the new build.
    private let launchedNewBuild: Bool = {
        guard let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty else { return false }
        return UserDefaults.standard.string(forKey: MenuModel.registeredBuildKey) != build
    }()
    /// Folders whose drive another app (the paraair CLI) asked to mount, until the mount starts or waits on a permission.
    private var externalMountRequests: Set<String> = []
    /// Modules with this extension's bundle identifier in the last FSKit listing; -1 when it failed.
    private var matchingModuleCount = 0
    private static let extensionBundleID = ParaAirBundle.filesystemIdentifier()
    /// The CFBundleVersion whose extension this Mac last registered (ExtensionReregistration).
    private static let registeredBuildKey = "extensionRegisteredBuild"
    private var triedExtensionRegistration = false
    private var extensionRegistration: Task<Bool, Never>?
    private static let knownRootsKey = "knownStateRoots"
    private static let loginMountsKey = "loginMountStateRoots"
    private static let cloudTransientNotice = "ParaAir Cloud couldn’t be reached to renew sign-in. ParaAir keeps trying."
    private static let mountPendingNotice = "macOS is still opening the drive. ParaAir will finish setup when it replies; another mount is paused to avoid duplicates."
    /// One folder's last renewal results, as its automatic mount reads them.
    private struct FolderRenewal {
        var errors: [String: String] = [:]
        var outcomes: [String: RenewalOutcome] = [:]
        var cloud: [String: RenewalOutcome] = [:]
        var storageStep: ParaAirCloudStorageStep = .ready
    }
    /// Folders besides the selected one whose drive mounts at login (spec D5).
    private var loginMounts = LoginMountFolders()
    /// Kept folders whose login mount hasn't started yet; queued once per launch. Published, like the renewals below,
    /// because the home window's drive list reads them.
    @Published private var pendingLoginMounts: [URL] = [] { didSet { if pendingLoginMounts != oldValue { updatePermissionWatch() } } }
    private var loginMountsQueued = false
    /// The last results of every other known folder, renewed in its own task.
    @Published private var otherRenewals: [String: FolderRenewal] = [:]
    private var otherRenewalTask: Task<Void, Never>?
    /// Other folders' storage steps (/v1/me), asked only for a drive waiting to mount: fresh for 10 minutes, and after
    /// a failure asked again 30 s, 1, 2… up to 30 minutes later.
    private var storageSteps = BackgroundCheckCache<ParaAirCloudStorageStep>(freshFor: 600)
    /// The earliest connection credential expiry per folder, from its last renewal pass.
    private var connectionExpiries: [String: Date] = [:]
    /// The renewal loop's sleep, cancelled to wake it early (`wakeRenewal`).
    private var renewalSleep: Task<Void, Never>?
    /// Set by `wakeRenewal`: the next turn of the loop renews (and plans its next sleep) whether or not anything is due.
    private var renewalRequested = false
    private var renewalPath: NWPathMonitor?
    /// Drives of other folders that didn't connect at login, by folder path.
    @Published private var otherDriveIssues: [String: String] = [:]
    /// A cloud drive's folder that became ready during a mount or drive creation.
    private var pendingAdoption: URL?
    @Published private(set) var adoptionNotice: String?
    @Published var mounting = false { didSet { if !mounting { mountingFolder = nil } } }
    /// The state folder whose drive is mounting.
    @Published private(set) var mountingFolder: String?
    /// The selected folder's ParaAir Cloud summary, watched for a workspace that gains storage (cloudStorageChanged).
    private var cloudStorageObservation: AnyCancellable?
    /// Set when a sign-in or drive choice makes a drive ready (adoptStateRoot): the next loaded summary decides whether
    /// setup offers the free trial.
    private var offerStorageStepAfterSetup = false
    /// Accounts being signed out: their drives don't mount until the sign-out ends (MenuModel.ejectDrives(ofAccount:)).
    private var signingOutAccounts: Set<String> = []
    /// Changes whenever a sign-in restores folders, so a Drives-list cleanup started before it doesn't remove them.
    private var folderCleanupGeneration = UUID()
    /// The first drive of each known folder besides the selected one, read in `reload()`.
    private(set) var otherFolderDrives: [(root: URL, profile: DriveProfile)] = []
    @Published var mountMessage: String? { didSet { if mountMessage == nil { mountMessageFolder = nil } } }
    /// The state folder of the drive `mountMessage` is about, recorded when it is written (`showMountMessage`); nil
    /// when it is about no single drive.
    @Published private(set) var mountMessageFolder: String?
    /// The selected drive's last mount didn't connect it. The home window then walks through the switch in System
    /// Settings again (HomeInputs.mountFailed) instead of leaving a one-line warning: the usual cause is a switch that
    /// reads on but isn't in effect yet. Cleared when a mount starts or the drive shows up mounted.
    @Published private(set) var mountFailed = false
    /// macOS 26: ParaAir's /Volumes helper (VolumesHelper). Read at launch; the FSKit setup step or the first mount
    /// registers it. Read again on activation, wake and the safety check while it waits for approval.
    @Published private(set) var volumesHelperState = VolumesHelper.state {
        didSet { if volumesHelperState != oldValue { updatePermissionWatch() } }
    }
    @Published var sidebarMessage: String?
    /// Presentation requests shared by the home window, menu bar panel and Settings.
    @Published var appearanceOpen = false
    /// The sheet listing conflicts and refused changes, and the file whose decision is running.
    @Published var reviewOpen = false
    @Published var resolvingPath: String?
    @Published var pendingReconnectID: String?
    /// The Settings page a button asked for; the window takes it and clears it.
    @Published var settingsPage: SettingsPage?
    /// Setup chose storage of one's own: Settings opens with its steps.
    @Published var addsStorage = false
    /// A window an external request wants shown (handleExternalURL); the menu bar label opens it.
    @Published var windowRequest: String?
    /// A verified saved connection that has no drive yet (read from public connection records only).
    @Published private(set) var readyConnection: StorageConnection?
    @Published private(set) var extensionState: FinderExtensionState = .unchecked
    @Published private(set) var checkingExtension = false
    /// The person came back from System Settings, or chose Check Again, and the extension is still off.
    @Published private(set) var extensionStillOff = false
    /// On before on this Mac (UserDefaults "extensionWasEnabled"), off now: macOS switched it off, typically on replacement.
    @Published private(set) var extensionTurnedOff = false
    /// The switch macOS turned off was found right after an update (launchedNewBuild): macOS turns it off when ParaAir
    /// updates, and the home window says so.
    @Published private(set) var extensionOffAfterUpdate = false
    /// The home window opened once in this process for a switch macOS turned off.
    private var shownTurnedOff = false
    /// Other copies of ParaAir that LaunchServices knows about and that still exist.
    @Published private(set) var otherAppCopies: [String] = []
    /// ParaAir Cloud refuses this version of ParaAir (ParaAirCloudVersionGate, as this app's own calls heard it):
    /// the home window and menu bar lead with Update ParaAir….
    @Published private(set) var cloudUpdateRequired = ParaAirCloudVersionGate.shared.refusal() == .service
    /// Set when ParaAir opens System Settings for the switch; cleared once the extension is on.
    private var extensionSettingsOpenedAt: Date?
    /// Stale LaunchServices records this process already removed (each is tried once).
    private var forgottenCopies: Set<String> = []
    private static let expectedExtensionPath = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Extensions/StreamDriveFS.appex").resolvingSymlinksInPath().path
    private lazy var finderSetup = FinderSetupCoordinator(
        bundleIdentifier: Self.extensionBundleID,
        expectedPath: Self.expectedExtensionPath
    ) { [weak self] in
        self?.matchingModuleCount = -1
        let modules: [FinderExtensionModule]
        if #available(macOS 26.0, *) {
            modules = try await FSClient.shared.installedExtensions.map {
                FinderExtensionModule(bundleIdentifier: $0.bundleIdentifier,
                                      path: $0.url.resolvingSymlinksInPath().path, isEnabled: $0.isEnabled)
            }
        } else if let cached = self?.discoveryCache.reuse(
            enabled: MacOS15ExtensionDiscovery.isEnabledInSettings(bundleIdentifier: Self.extensionBundleID),
            expectedPath: Self.expectedExtensionPath) {
            // macOS 15: where the extension sits changes only on install, update or registration; the switch is one
            // small file. pluginkit runs again only after those (discoveryCache.invalidate).
            modules = cached
        } else {
            modules = try await Task.detached {
                try MacOS15ExtensionDiscovery.modules(bundleIdentifier: Self.extensionBundleID, timeout: 5)
            }.value
            self?.discoveryCache.store(modules.filter { $0.bundleIdentifier == Self.extensionBundleID })
        }
        self?.matchingModuleCount = modules.filter { $0.bundleIdentifier == Self.extensionBundleID }.count
        return modules
    }
    @Published var mountOnLaunch: Bool = UserDefaults.standard.object(forKey: "mountOnLaunch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(mountOnLaunch, forKey: "mountOnLaunch") }
    }
    private var sidebarAttempts = Set<String>()
    private var nativeMount: NativeMountOperation?

    init() {
        let args = ProcessInfo.processInfo.arguments
        let root: URL
        if let index = args.firstIndex(of: "--state-dir"), index + 1 < args.count {
            root = URL(fileURLWithPath: args[index + 1], isDirectory: true).standardizedFileURL
        } else if let value = ProcessInfo.processInfo.environment["STREAMDRIVE_HOME"] {
            root = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        } else if let value = UserDefaults.standard.string(forKey: "selectedStateRoot") {
            root = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        } else {
            root = ProfileStore.defaultRoot()
        }
        stateRoot = root
        cloudAccount = CloudAccountModel(stateRoot: root)
        UserDefaults.standard.set(root.path, forKey: "selectedStateRoot")
        rememberStateRoot(root)
        loginMounts = LoginMountFolders(kept: UserDefaults.standard.stringArray(forKey: Self.loginMountsKey) ?? [])
        activity.$activity.sink { [weak self] value in
            self?.uploadActivity = value
            self?.cloudAccount.pendingUploads = value
        }.store(in: &observations)
        activity.$notices.sink { [weak self] value in self?.driveNotices = value }.store(in: &observations)
        observeCloudAccount()
        observeVolumes()
        observeActivation()
        reload()
        logLifecycle("launch")
        observeRenewalTriggers()
        startRenewal()
        updater.$pendingUpdateTitle.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observations)
        NotificationCenter.default.publisher(for: ParaAirCloudVersionGate.didChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cloudUpdateRequired = ParaAirCloudVersionGate.shared.refusal() == .service }
            .store(in: &observations)
        AppTermination.model = self
        let early = AppTermination.pendingURLs
        AppTermination.pendingURLs = []
        if !early.isEmpty { DispatchQueue.main.async { [weak self] in early.forEach { self?.handleExternalURL($0) } } }
    }

    /// paraair:// requests from other apps (the paraair CLI, another app's setup). Neither reads a secret: sign-in opens
    /// ParaAir's own ParaAir Cloud sign-in, whose code the person types in the browser; mount mounts a drive already
    /// saved in a folder ParaAir knows, as the Connect button does. A folder it doesn't know yet (a drive the paraair CLI
    /// attached with connect --new-state-folder) is learned only when CloudDriveSetup.adoptableProfile accepts it: a
    /// folder of this user directly in "Cloud Drives", with one ParaAir Cloud drive of an account already signed in
    /// here. A link on a web page can't make such a folder, so it can't add one.
    ///   paraair://cloud/sign-in
    ///   paraair://drive/mount?profile=NAME&folder=STATE_FOLDER
    func handleExternalURL(_ url: URL) {
        guard url.scheme?.lowercased() == "paraair", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        switch (components.host?.lowercased(), components.path) {
        case ("cloud", "/sign-in"):
            AppLog.setup.notice("external request: sign-in")
            settingsPage = .account
            windowRequest = "storage-settings"
            cloudAccount.signIn(onReady: { [weak self] root in self?.adoptStateRoot(root) })
        case ("drive", "/mount"):
            let items = components.queryItems ?? []
            guard let name = items.first(where: { $0.name == "profile" })?.value,
                  let folder = items.first(where: { $0.name == "folder" })?.value else { return }
            let root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
            if !knownStateRoots().contains(root) {
                do {
                    guard try CloudDriveSetup.adoptableProfile(root, knownRoots: knownStateRoots()).name == name else {
                        AppLog.setup.notice("external request: mount ignored, another drive in that folder"); return
                    }
                } catch {
                    AppLog.setup.notice("external request: mount ignored, unknown folder errno=\((error as? DriveError)?.code ?? -1)")
                    return
                }
                // Learned like a folder kept for login: it is renewed, mounts now and at every login, and the selected
                // folder stays as it is.
                rememberStateRoot(root)
                loginMounts.keep(root.path, selected: stateRoot.path)
                saveLoginMounts()
                AppLog.setup.notice("external request: learned a drive folder")
                reload()
            }
            guard let profile = try? ProfileStore(root: root).load(name) else {
                AppLog.setup.notice("external request: mount ignored, unknown drive")
                return
            }
            AppLog.setup.notice("external request: mount selected=\(root == self.stateRoot)")
            // A mount that then waits on a permission opens the home window with the step, since nobody is looking at
            // ParaAir (mount(_:root:readiness:)).
            externalMountRequests.insert(root.path)
            if root == stateRoot {
                continueSetup(profile)
            } else if (try? ProfileStore(root: root).list())?.first == profile {
                connectOther(profile, root: root)
            }
        default:
            AppLog.setup.notice("external request ignored")
        }
    }

    /// Sparkle updates; it ejects every drive before an update replaces the app (UpdateGate).
    lazy var updater = AppUpdater { [weak self] done in
        guard let self else { return done(.install) }
        self.ejectAllDrives(done)
    }

    /// Update ParaAir…: Sparkle's check, or the download page where the updater doesn't run (development builds).
    func updateApp() {
        if updater.isAvailable { updater.checkForUpdates() } else { NSWorkspace.shared.open(LegalLinks.site) }
    }

    /// Every way ParaAir quits passes here: Quit ParaAir, logging out, another app asking it to
    /// quit. A downloaded update installs as ParaAir quits, so its drives are ejected first and the
    /// update never replaces the app under a mounted drive's extension. A busy drive asks.
    func shouldTerminate() -> NSApplication.TerminateReply {
        guard updater.hasPendingInstall else { return .terminateNow }
        reload()
        guard !mounted.isEmpty else { return .terminateNow }
        ejectBeforeTerminating()
        return .terminateLater
    }

    private func ejectBeforeTerminating() {
        ejectAllDrives { outcome in
            switch outcome {
            case .install:
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            case .blocked(let drives):
                let alert = NSAlert()
                alert.messageText = UpdateGate.blockedTitle(drives)
                alert.informativeText = UpdateGate.blockedMessage(drives)
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Keep Running")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn {
                    self.ejectBeforeTerminating()
                } else {
                    NSApplication.shared.reply(toApplicationShouldTerminate: false)
                }
            }
        }
    }

    /// Ejects every mounted ParaAir drive off the main thread, then reports which stayed busy.
    /// Ejecting keeps files waiting to upload on this Mac; they upload once a drive reconnects.
    func ejectAllDrives(_ completion: @escaping (UpdateGate.Outcome) -> Void) {
        reload()
        let paths = mounted.sorted()
        AppLog.mount.notice("eject for update drives=\(paths.count)")
        DispatchQueue.global(qos: .userInitiated).async {
            let results = ParaAirVolumes.eject(paths)
            DispatchQueue.main.async {
                self.reload()
                completion(UpdateGate.outcome(results))
            }
        }
    }

    // MARK: Signing out

    /// Sign-out: stops the account's drives from mounting until the sign-out ends, cancels the selected drive's Finder
    /// setup if it is the account's, waits up to 30 seconds for a mount of one of its drives already under way, then
    /// ejects every drive of the account mounted from a folder ParaAir knows, off the main thread. Returns the names of
    /// drives that stayed mounted because files are open on them, or that were still connecting (nothing is forced
    /// closed). Ejecting keeps files waiting to upload on this Mac.
    func ejectDrives(ofAccount accountID: String) async -> [String] {
        signingOutAccounts.insert(accountID)
        var roots: [URL] = [], saved: [String: Set<String>] = [:], seen = Set<String>()
        // The folders the app knows and the Cloud Drives folders the paraair CLI made, whose drives it may have mounted.
        for root in (knownStateRoots() + CloudDriveSetup.ownedCloudDriveFolders()).map(\.standardizedFileURL)
        where seen.insert(root.path).inserted {
            let drives: [DriveProfile]
            do { drives = try ProfileStore(root: root).list().filter { $0.backend == .paraairCloud && $0.cloudAccountID == accountID } }
            catch {
                // An unreadable profile still leaves the folder's sign-in record: if it is this account's, the folder's
                // mounts are found by the folder they came from (no saved mount point to fall back on).
                guard (try? CloudAccountStore(root: root).load(accountID)) != nil else { continue }
                AppLog.mount.notice("sign-out: a folder's drive couldn't be read; its mounts are found by folder")
                roots.append(root); saved[root.path] = []
                continue
            }
            guard !drives.isEmpty else { continue }
            roots.append(root)
            saved[root.path] = Set(drives.compactMap(\.mountPoint))
            pendingLoginMounts.removeAll { $0.path == root.path }
            if root == stateRoot { finderSetup.cancelContinuation() }
        }
        let deadline = Date().addingTimeInterval(30)
        while mounting, let folder = mountingFolder, roots.contains(where: { $0.path == folder }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if mounting, let folder = mountingFolder, let root = roots.first(where: { $0.path == folder }) {
            AppLog.mount.notice("sign-out waits: a drive is still connecting")
            return [((try? ProfileStore(root: root).list())?.first?.finderName) ?? root.lastPathComponent]
        }
        let mountSnapshot = (try? await ParaAirCloudBlocking.run { ParaAirVolumes.mountedByStateRootOffMainActor() })
            ?? ParaAirVolumes.mountedByStateRoot()
        let paths = roots.flatMap { ParaAirVolumes.mountedPaths(fromStateRoot: $0, savedMountPoints: saved[$0.path] ?? [], in: mountSnapshot) }
        guard !paths.isEmpty else { return [] }
        AppLog.mount.notice("eject for sign-out drives=\(paths.count)")
        let results = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: ParaAirVolumes.eject(paths)) }
        }
        reload()
        return results.filter { !$0.ejected }.map(\.name)
    }

    /// The end of a sign-out that ejected drives: the account's drives may mount again (after signing in again), and
    /// after a sign-out its other folders leave the Drives list once idle.
    func finishSignOut(accountID: String, signedOut: Bool) {
        signingOutAccounts.remove(accountID)
        if signedOut { forgetSignedOutFolders(accountID: accountID) }
    }

    /// After signing in again: other folders whose copies of the account were restored mount again, as they would at
    /// login (sign-out ejected them and took them off the queue), when ParaAir mounts drives when it opens and the
    /// folder is one that mounts at login. Each is renewed first; resumeLoginMounts applies every gate as at login.
    func requeueRestoredDrives(_ roots: [URL]) {
        folderCleanupGeneration = UUID()
        guard mountOnLaunch else { return }
        let kept = Set(loginMounts.kept)
        for root in roots.map(\.standardizedFileURL) where root != stateRoot && isKnown(root) && kept.contains(root.path) && Self.hasDrive(root) {
            if !pendingLoginMounts.contains(where: { $0.path == root.path }) { pendingLoginMounts.append(root) }
            renewNow(root)
        }
        resumeLoginMounts()
    }

    /// Takes other folders off the Drives list once their account is signed out there, their drives are unmounted and
    /// nothing in them waits to upload: Remove from List, done for the person, so a signed-out account's drive doesn't
    /// stay listed as needing sign-in. Never the selected folder, and never a folder holding another kind of drive.
    /// `accountID`: only that account's folders (after its sign-out); nil: any signed-out account's (after switching
    /// to another folder). Their files in storage and their state folders stay; choosing a folder in Settings > Advanced brings it back.
    func forgetSignedOutFolders(accountID: String? = nil) {
        let selected = stateRoot.standardizedFileURL
        let candidates = knownStateRoots().filter { $0 != selected && mountingFolder != $0.path }
        guard !candidates.isEmpty else { return }
        let generation = folderCleanupGeneration
        Task {
            let idleResult = try? await ParaAirCloudBlocking.run { () -> (idle: [URL], blockMap: [String: String]) in
                let map = StandInDiskConfig.attachedDeviceStateRoots(timeout: 3)
                let mountedRoots = Set(ParaAirVolumes.mountedByStateRoot(blockDeviceMap: map).compactMap(\.stateRoot))
                let idle = candidates.filter { SignedOutFolders.idle($0, accountID: accountID, mountedRoots: mountedRoots) }
                return (idle, map)
            }
            guard let idleResult else { return }
            // A sign-in since may have restored some: skip the lot, and check each again now before removing it (its
            // files waiting to upload can't have grown while it was signed out and unmounted).
            guard generation == folderCleanupGeneration else { return }
            let snapshotNow = ParaAirVolumes.mountedByStateRoot(blockDeviceMap: idleResult.blockMap)
            let mountedNow = Set(snapshotNow.compactMap(\.stateRoot))
            for root in idleResult.idle where root != stateRoot.standardizedFileURL && isKnown(root)
                && SignedOutFolders.idle(root, accountID: accountID, mountedRoots: mountedNow, pending: { _, _ in 0 }) {
                AppLog.lifecycle.notice("forgetting a signed-out folder")
                forgetKnownFolder(root, mountSnapshot: snapshotNow)
            }
        }
    }

    // MARK: Known state folders

    /// Folders whose credentials ParaAir renews: every folder this app has used that
    /// still exists, plus the selected one (spec D5).
    func knownStateRoots() -> [URL] {
        let selected = stateRoot.standardizedFileURL
        var roots = [selected]
        for path in UserDefaults.standard.stringArray(forKey: Self.knownRootsKey) ?? [] {
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            var isDirectory: ObjCBool = false
            if url != selected, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
               !roots.contains(url) {
                roots.append(url)
            }
        }
        return roots
    }

    /// Still one of ParaAir's folders (Remove from List takes a folder out at any time).
    private func isKnown(_ root: URL) -> Bool { knownStateRoots().contains(root.standardizedFileURL) }

    private func rememberStateRoot(_ url: URL) {
        let paths = knownStateRoots().map(\.path)
        let path = url.standardizedFileURL.path
        UserDefaults.standard.set(paths.contains(path) ? paths : paths + [path], forKey: Self.knownRootsKey)
    }

    private func saveLoginMounts() { UserDefaults.standard.set(loginMounts.kept, forKey: Self.loginMountsKey) }

    private static func hasDrive(_ root: URL) -> Bool { (try? ProfileStore(root: root).list())?.isEmpty == false }

    private func replaceCloudAccount() {
        cloudAccount = CloudAccountModel(stateRoot: stateRoot)
        cloudAccount.pendingUploads = uploadActivity
        observeCloudAccount()
    }

    private func observeCloudAccount() {
        cloudObservation = cloudAccount.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // @Published sends before the change: read the new state on the next turn of the main loop.
        cloudStorageObservation = cloudAccount.$summary.combineLatest(cloudAccount.$summaryState)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.cloudStorageChanged() }
        cloudAccount.updateApp = { [weak self] in self?.updateApp() }
        cloudAccount.refreshPendingUploads = { [weak self] in await self?.activity.refreshNow() }
        cloudAccount.knownStateRoots = { [weak self] in self?.knownStateRoots() ?? [] }
        cloudAccount.signedInFolder = { [weak self] root in self?.rememberStateRoot(root) }
        cloudAccount.ejectAccountDrives = { [weak self] accountID in await self?.ejectDrives(ofAccount: accountID) ?? [] }
        cloudAccount.signOutFinished = { [weak self] accountID, signedOut in self?.finishSignOut(accountID: accountID, signedOut: signedOut) }
        cloudAccount.copiesRestored = { [weak self] roots in self?.requeueRestoredDrives(roots) }
    }

    private func logLifecycle(_ event: String) {
        let bundledClientID = Bundle.main.object(forInfoDictionaryKey: "StreamDriveCloudflareClientID") != nil
        AppLog.lifecycle.notice("\(event, privacy: .public) folder=\(self.stateRoot.path, privacy: .private(mask: .hash)) profiles=\(self.profiles.count) mountOnLaunch=\(self.mountOnLaunch) bundledClientID=\(bundledClientID) nativeMountEntitlement=\(ParaAirHasNativeMountEntitlement()) knownFolders=\(self.knownStateRoots().count) keptLoginFolders=\(self.loginMounts.kept.count)")
    }

    // MARK: Renewal and automatic mounting

    /// Renews the selected folder, publishes its result, resumes a pending mount, then
    /// renews every other known folder in its own task (logged, and read by their login
    /// mounts). Extension checks run beside the loop, never inside it, and the loop never asks FSKit itself: a mount
    /// that waits on the switch is resumed by events (updatePermissionWatch).
    func startRenewal() {
        renewalTask?.cancel()
        credentialCheckFinished = false
        connectionErrors = [:]; connectionOutcomes = [:]; cloudOutcomes = [:]
        renewalError = nil
        let root = stateRoot
        renewalTask = Task { [weak self] in
            var first = true
            var nextRenewal = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                var renewed = false
                if Date() >= nextRenewal || self.renewalRequested {
                    self.renewalRequested = false
                    renewed = await self.renewSelected(root)
                    guard !Task.isCancelled else { return }
                    nextRenewal = Date().addingTimeInterval(renewed ? await self.nextRenewalDelay() : 1)
                }
                if renewed, self.profiles.first?.backend == .paraairCloud {
                    self.cloudAccount.reloadSummary(maxAge: 300)
                }
                if first, renewed {
                    first = false
                    if self.mountOnLaunch, let profile = self.profiles.first, !self.isMounted(profile) {
                        self.requestContinuation(profile, reason: "launch")
                    } else {
                        AppLog.setup.notice("continuation not requested at launch mountOnLaunch=\(self.mountOnLaunch) hasDrive=\(!self.profiles.isEmpty) mounted=\(self.profiles.first.map(self.isMounted) ?? false)")
                    }
                    self.queueLoginMounts()
                    self.refreshExtensionInBackground(trigger: "launch")
                } else {
                    // No FSKit call here: waiting work resumes from what is already known.
                    self.resumeWaitingWork(trigger: renewed ? "renewal" : "timer")
                }
                guard !Task.isCancelled else { return }
                if renewed {
                    self.renewOtherRootsInBackground(excluding: root)
                }
                let delay = max(1, nextRenewal.timeIntervalSinceNow)
                await self.sleepUntilRenewal(delay)
            }
        }
    }

    /// Until the sweep is next needed (RenewalSweepSchedule): 30 s while something waits on it, else when the earliest
    /// cached token or connection credential of any known folder comes due, at most 5 minutes.
    private func nextRenewalDelay() async -> TimeInterval {
        var expiries = Array(connectionExpiries.values)
        for services in renewals.values { if let expiry = await services.cloud.earliestExpiry() { expiries.append(expiry) } }
        let failedForNow = cloudOutcomes.values.contains(.transientFailure) || connectionOutcomes.values.contains(.transientFailure)
            || otherRenewals.values.contains { $0.cloud.values.contains(.transientFailure) || $0.outcomes.values.contains(.transientFailure) }
        let pending = waitsForMount || pendingAdoption != nil || mounting || creatingDrive || failedForNow
        return RenewalSweepSchedule.delay(now: Date(), earliestExpiry: expiries.min(), pending: pending)
    }

    /// Sleeps `seconds`, or less when `wakeRenewal` is called meanwhile (or was, during this turn of the loop).
    private func sleepUntilRenewal(_ seconds: TimeInterval) async {
        let nanoseconds = UInt64(max(0, renewalRequested ? min(seconds, 1) : seconds) * 1_000_000_000)
        let sleep = Task<Void, Never> { try? await Task.sleep(nanoseconds: nanoseconds) }
        renewalSleep = sleep
        await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
        if renewalSleep == sleep { renewalSleep = nil }
    }

    /// Wakes the renewal loop for a pass now: something started waiting on it (a mount, a folder switch), which brings
    /// back the 30 s cadence, or tokens may need renewing sooner than it planned (the Mac woke, the network came back).
    /// A pass when nothing is due reads only the account and connection records.
    private func wakeRenewal(reason: String) {
        renewalRequested = true
        guard let sleep = renewalSleep else { return }
        AppLog.renewal.notice("renewal woken reason=\(reason, privacy: .public)")
        renewalSleep = nil
        sleep.cancel()
    }

    /// The sweep sleeps until a token is due, which a sleeping Mac or a lost network can make late or futile: renew on
    /// waking and when the network comes back. A mount starting to wait also wakes it (`waitsForMount`).
    private func observeRenewalTriggers() {
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.wakeRenewal(reason: "wake") }.store(in: &observations)
        $pendingLoginMounts.receive(on: RunLoop.main).sink { [weak self] pending in
            if !pending.isEmpty { self?.wakeRenewal(reason: "login-mount") }
        }.store(in: &observations)
        // Read and written only on the monitor's serial queue.
        final class PathState: @unchecked Sendable { var satisfied: Bool? }
        let state = PathState()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let now = path.status == .satisfied
            defer { state.satisfied = now }
            guard now, state.satisfied == false else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.wakeRenewal(reason: "network") } }
        }
        monitor.start(queue: DispatchQueue(label: "dev.streamdrive.app.renewal-path"))
        renewalPath = monitor
    }

    private func renewalServices(for root: URL) -> (connections: ConnectionRenewal, cloud: CloudAccountRenewal) {
        if let existing = renewals[root.path] { return existing }
        let live = EngineOpenDependencies.live
        let services = (ConnectionRenewal(root: root),
                        CloudAccountRenewal(root: root, vault: live.cloudVault, configuration: live.cloudConfiguration,
                                            policy: live.cloudPolicy))
        renewals[root.path] = services
        return services
    }

    /// Publishes the selected folder's outcomes. Returns false when another renewal of
    /// this folder was still running, so nothing new is known yet.
    private func renewSelected(_ root: URL) async -> Bool {
        let services = renewalServices(for: root)
        let started = Date()
        let report = await services.connections.renewDueConnections()
        let cloud = await services.cloud.renewDue()
        guard !Task.isCancelled, root == stateRoot else { return false }
        logRenewal(root: root, report: report, cloud: cloud, started: started, selected: true)
        guard !report.alreadyRunning else { return false }
        connectionExpiries[root.path] = report.earliestExpiry
        connectionErrors = report.errors
        connectionOutcomes = report.outcomes
        cloudOutcomes = cloud
        credentialCheckFinished = true
        renewalError = report.errors.sorted { $0.key < $1.key }.first?.value
            ?? (cloud.values.contains(.transientFailure) ? Self.cloudTransientNotice : nil)
        reload()
        return true
    }

    /// Renews the other known folders without holding up the selected folder's next pass,
    /// which slow or unreachable endpoints there could otherwise delay past its token's
    /// expiry. One such task runs at a time.
    private func renewOtherRootsInBackground(excluding selected: URL) {
        guard otherRenewalTask == nil else { return }
        otherRenewalTask = Task { [weak self] in
            await self?.renewOtherRoots(excluding: selected)
            self?.otherRenewalTask = nil
        }
    }

    private func renewOtherRoots(excluding selected: URL) async {
        for root in knownStateRoots() where root != selected {
            if Task.isCancelled { return }
            // A folder removed from the list while this pass waited on another one is skipped, and so are its results.
            guard isKnown(root) else { continue }
            let services = renewalServices(for: root)
            let started = Date()
            let report = await services.connections.renewDueConnections()
            guard isKnown(root) else { continue }
            let cloud = await services.cloud.renewDue()
            logRenewal(root: root, report: report, cloud: cloud, started: started, selected: false)
            guard !report.alreadyRunning, isKnown(root) else { continue }
            connectionExpiries[root.path] = report.earliestExpiry
            let step = await storageStep(root, force: false)
            guard isKnown(root) else { continue }
            otherRenewals[root.path] = FolderRenewal(errors: report.errors, outcomes: report.outcomes, cloud: cloud, storageStep: step)
            resumeLoginMounts()
        }
        // Read again: the selected folder may have changed while this ran.
        let paths = Set(knownStateRoots().map(\.path))
        renewals = renewals.filter { paths.contains($0.key) }
        otherRenewals = otherRenewals.filter { paths.contains($0.key) }
        connectionExpiries = connectionExpiries.filter { paths.contains($0.key) }
        storageSteps.retain(paths)
    }

    /// Another folder's storage step. Only a drive still waiting to mount reads it, and the answer is kept 10 minutes
    /// (failures back off), instead of /v1/me and a drive lookup for every folder at every sweep. `force`: asked for
    /// now (a mount another app or the Connect button asked for), whatever is cached.
    private func storageStep(_ root: URL, force: Bool) async -> ParaAirCloudStorageStep {
        let key = root.path
        let previous = storageSteps.value(key) ?? otherRenewals[key]?.storageStep ?? .ready
        let waiting = pendingLoginMounts.contains { $0.path == key }
        guard force || (waiting && storageSteps.isDue(key, now: Date())) else { return previous }
        let (step, checked) = await Self.otherFolderStorageStep(root: root)
        storageSteps.record(key, value: step, succeeded: checked, now: Date())
        return step
    }

    /// Renews one other folder now, for a mount another app asked for, instead of waiting for the next pass over them.
    private func renewNow(_ root: URL) {
        Task { [weak self] in
            guard let self else { return }
            guard self.isKnown(root) else { return }
            let services = self.renewalServices(for: root)
            let started = Date()
            let report = await services.connections.renewDueConnections()
            guard self.isKnown(root) else { return }
            let cloud = await services.cloud.renewDue()
            self.logRenewal(root: root, report: report, cloud: cloud, started: started, selected: false)
            guard !report.alreadyRunning, self.isKnown(root) else { return }
            self.connectionExpiries[root.path] = report.earliestExpiry
            let step = await self.storageStep(root, force: true)
            guard self.isKnown(root) else { return }
            self.otherRenewals[root.path] = FolderRenewal(errors: report.errors, outcomes: report.outcomes, cloud: cloud, storageStep: step)
            self.resumeLoginMounts()
        }
    }

    /// Checks whether another folder's ParaAir Cloud drive is still waiting for its free trial or plan before mounting.
    /// Offline or unresolved checks return `.ready` so cached drives keep mounting offline; `checked` is false when
    /// the service couldn't be asked (so the next check backs off).
    nonisolated private static func otherFolderStorageStep(root: URL) async -> (step: ParaAirCloudStorageStep, checked: Bool) {
        (try? await ParaAirCloudBlocking.run { () -> (step: ParaAirCloudStorageStep, checked: Bool) in
            guard let profile = (try? ProfileStore(root: root).list())?.first,
                  profile.backend == .paraairCloud,
                  let accountID = profile.cloudAccountID else { return (.ready, true) }
            guard let (_, api) = try? CloudDriveSetup.api(accountID: accountID, stateRoot: root),
                  let me = try? api.me() else { return (.ready, false) }
            let wsID = profile.cloudWorkspaceID ?? profile.cloudDriveID.flatMap { try? api.drive($0).drive.workspaceId }
            guard let wsID else { return (.ready, false) }
            return (ParaAirCloudStorageStep.of(me, workspaceID: wsID), true)
        }) ?? (.ready, false)
    }

    /// A mount waits on the extension: the selected folder's continuation or a kept folder's login mount.
    private var waitsForMount: Bool { finderSetup.hasPendingContinuation || !pendingLoginMounts.isEmpty }

    /// Queues, once per launch, the drives of the folders kept for login besides the
    /// selected one (spec D5). The selected folder's drive uses the Finder setup continuation.
    private func queueLoginMounts() {
        guard !loginMountsQueued else { return }
        loginMountsQueued = true
        let targets = loginMounts.targets(selected: stateRoot.path) { Self.hasDrive(URL(fileURLWithPath: $0, isDirectory: true)) }
        saveLoginMounts()
        pendingLoginMounts = mountOnLaunch ? targets.dropFirst().map { URL(fileURLWithPath: $0, isDirectory: true) } : []
        AppLog.setup.notice("login mounts queued other=\(self.pendingLoginMounts.count) mountOnLaunch=\(self.mountOnLaunch)")
        resumeLoginMounts()
    }

    /// Mounts the next queued drive of another folder once every gate is open. Its folder
    /// must have been renewed in this session; a blocking storage issue keeps it queued and
    /// is shown in the home window, since that folder has no window of its own.
    private func resumeLoginMounts() {
        for root in pendingLoginMounts where !mounting {
            // A folder chosen since launch mounts through the Finder setup continuation instead.
            guard root != stateRoot, let profile = (try? ProfileStore(root: root).list())?.first else {
                pendingLoginMounts.removeAll { $0 == root }; continue
            }
            let renewal = otherRenewals[root.path]
            let issue = renewal.flatMap { storageIssue(profile, root: root, renewal: $0) }
            let unpaid = profile.backend == .paraairCloud && renewal?.storageStep.offersCheckout == true
            let readiness = AutoMountReadiness(credentialCheckFinished: renewal != nil, storageBlocked: issue != nil || unpaid,
                                               extensionState: extensionState, checkingExtension: checkingExtension,
                                               mounted: isMounted(profile), mounting: mounting)
            AppLog.setup.notice("login mount folder=\(root.path, privacy: .private(mask: .hash)) \(readiness.description, privacy: .public)")
            if unpaid {
                pendingLoginMounts.removeAll { $0 == root }
                setOtherDriveIssue(Self.otherDriveUnpaidNotice(profile, root: root, step: renewal?.storageStep), root: root)
                continue
            }
            setOtherDriveIssue(issue == nil ? nil : Self.otherDriveNotice(profile, root: root), root: root)
            guard readiness.mounted || readiness.canStartMount else { continue }
            // Stays queued until the /Volumes helper is allowed (macOS 26); allowing it resumes this.
            if !readiness.mounted, usesVolumesHelper(profile), volumesHelperState == .needsApproval {
                // Another app asked for this mount (the paraair CLI): show the Login Items step, since nobody may be
                // looking at ParaAir.
                if externalMountRequests.remove(root.path) != nil {
                    AppLog.mount.notice("external mount waits: the /Volumes helper needs approval")
                    windowRequest = "connections"
                }
                continue
            }
            pendingLoginMounts.removeAll { $0 == root }
            if readiness.canStartMount { mount(profile, root: root, readiness: readiness) }
        }
    }

    private func setOtherDriveIssue(_ notice: String?, root: URL) {
        if otherDriveIssues[root.path] != notice { otherDriveIssues[root.path] = notice }
    }

    private static func otherDriveNotice(_ profile: DriveProfile, root: URL) -> String {
        "“\(profile.finderName)” didn’t connect at login. Choose its state folder, \(root.path), in Settings > Advanced to review it."
    }

    private static func otherDriveUnpaidNotice(_ profile: DriveProfile, root: URL, step: ParaAirCloudStorageStep?) -> String {
        if let days = step?.trialDays {
            return "“\(profile.finderName)” has no storage yet. Choose its state folder, \(root.path), in Settings > Advanced to start your \(days)-day free trial."
        }
        return "“\(profile.finderName)” has no storage yet. Choose its state folder, \(root.path), in Settings > Advanced to choose a plan."
    }

    /// The first drive of another folder that didn't connect at login.
    var otherDriveNotice: String? { otherDriveIssues.sorted { $0.key < $1.key }.first?.value }

    /// Mounts another folder's drive the way a kept folder's drive mounts at login: once that folder has been renewed
    /// and every gate is open. A mount request from another app and a drive row's Connect button both come here.
    func connectOther(_ profile: DriveProfile, root: URL) {
        if isMounted(profile) { reveal(profile); return }
        setOtherDriveIssue(nil, root: root)
        if !pendingLoginMounts.contains(where: { $0.path == root.path }) { pendingLoginMounts.append(root) }
        // Not asked while it wasn't waiting to mount (storageStep): ask now, as before it was asked every sweep.
        if otherRenewals[root.path]?.storageStep.offersCheckout == true
            || (profile.backend == .paraairCloud && storageSteps.isDue(root.path, now: Date())) {
            otherRenewals[root.path] = nil
        }
        if otherRenewals[root.path] == nil {
            renewNow(root)
        }
        resumeLoginMounts()
        refreshExtensionInBackground(trigger: "connect-other")
    }

    /// Remove from List: ParaAir forgets another folder's drive. It is no longer listed, renewed, mounted at login or
    /// followed for changes. Its files in storage and its state folder stay, and choosing that folder in Settings > Advanced brings it back.
    /// Never the selected folder, nor a drive that is mounted or mounting.
    func requestForgetKnownFolder(_ url: URL) {
        let initial = ParaAirVolumes.mountedByStateRoot()
        guard initial.contains(where: { $0.stateRoot == nil }) else {
            forgetKnownFolder(url, mountSnapshot: initial)
            return
        }
        Task { @MainActor [weak self] in
            let map = (try? await ParaAirCloudBlocking.run {
                StandInDiskConfig.attachedDeviceStateRoots(timeout: 3)
            }) ?? [:]
            guard let self else { return }
            let freshSnapshot = ParaAirVolumes.mountedByStateRoot(blockDeviceMap: map)
            self.forgetKnownFolder(url, mountSnapshot: freshSnapshot)
        }
    }

    func forgetKnownFolder(_ url: URL, mountSnapshot: [(path: String, stateRoot: String?)]? = nil) {
        let root = url.standardizedFileURL
        guard root != stateRoot, mountingFolder != root.path else { return }
        // The list may be a refresh old: read the folder's drive and the mount table now, before changing anything.
        // A drive mounted from this folder, whatever its mount point; another folder's drive at its old mount point
        // doesn't count.
        let saved = Set(((try? ProfileStore(root: root).list()) ?? []).compactMap(\.mountPoint))
        guard ParaAirVolumes.mountedPaths(fromStateRoot: root, savedMountPoints: saved, in: mountSnapshot).isEmpty else {
            AppLog.lifecycle.notice("forget refused: the drive is mounted")
            reload()
            return
        }
        UserDefaults.standard.set(knownStateRoots().filter { $0 != root }.map(\.path), forKey: Self.knownRootsKey)
        loginMounts.forget(root.path)
        saveLoginMounts()
        // A queued login mount or Connect waits for its renewal; it no longer happens.
        pendingLoginMounts.removeAll { $0.path == root.path }
        // A switch to this folder deferred by another mount: cancelled, and the saved selection stays the current folder.
        if pendingAdoption?.standardizedFileURL == root {
            pendingAdoption = nil; adoptionNotice = nil
            UserDefaults.standard.set(stateRoot.path, forKey: "selectedStateRoot")
        }
        otherRenewals[root.path] = nil
        setOtherDriveIssue(nil, root: root)
        if mountMessageFolder == root.path { mountMessage = nil; mountMessageFolder = nil }
        AppLog.lifecycle.notice("forgot a known folder folder=\(root.path, privacy: .private(mask: .hash))")
        reload()
    }

    func otherFolderDrive(_ folder: String) -> (root: URL, profile: DriveProfile)? {
        otherFolderDrives.first { $0.root.path == folder }
    }

    /// The drives of the other known folders, for the home window's list: mounted ones read from the mount table,
    /// the rest from that folder's last renewal and its login mount.
    func otherKnownDrives() -> [KnownDrive] {
        otherFolderDrives.map { root, profile in
            let issue = otherRenewals[root.path].flatMap { storageIssue(profile, root: root, renewal: $0) }
            let mounted = isMounted(profile)
            let state: KnownDrive.State
            if mounted { state = issue == nil ? .connected : .needsSignIn }
            else if mountingFolder == root.path { state = .connecting }
            else if issue != nil { state = .needsSignIn }
            // Queued for login or by its Connect button, waiting for its renewal or the switch.
            else if pendingLoginMounts.contains(where: { $0.path == root.path }) { state = .connecting }
            else { state = .off }
            let failed = state == .off && otherDriveIssues[root.path] != nil
            return KnownDrive(id: root.path, name: profile.finderName, storage: connectionSummary(profile, root: root),
                              state: state, mounted: mounted, issue: issue ?? (failed ? KnownDrive.didNotConnect : nil))
        }
    }

    /// Continues what waits for no mount or drive creation to be running: a folder switch,
    /// the selected drive's continuation and the login mounts of other folders.
    private func resumeWaitingWork(trigger: String) {
        guard !mounting, !creatingDrive else { return }
        if let root = pendingAdoption { adoptStateRoot(root) }
        resumePendingSetup(trigger: trigger)
        resumeLoginMounts()
    }

    private func logRenewal(root: URL, report: ConnectionRenewalReport, cloud: [String: RenewalOutcome], started: Date, selected: Bool) {
        let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
        // `renewed` counts ParaAir Cloud sign-ins too (it used to count connections only, so it read 0 beside cloud renewals).
        let cloudRenewed = cloud.values.filter { $0 == .renewed }.count
        AppLog.renewal.notice("pass folder=\(root.path, privacy: .private(mask: .hash)) selected=\(selected) durationMs=\(milliseconds) renewed=\(report.renewed.count + cloudRenewed) connectionsRenewed=\(report.renewed.count) cloudRenewed=\(cloudRenewed) errors=\(report.errors.count) alreadyRunning=\(report.alreadyRunning) unreadable=\(report.unreadableRecords) cloudAccounts=\(cloud.count)")
        for (id, outcome) in report.outcomes.sorted(by: { $0.key < $1.key }) {
            AppLog.renewal.notice("record=\(id, privacy: .private(mask: .hash)) kind=connection outcome=\(outcome.rawValue, privacy: .public)")
        }
        for id in report.errors.keys.sorted() where report.outcomes[id] == nil {
            AppLog.renewal.notice("record=\(id, privacy: .private(mask: .hash)) kind=connection outcome=error-without-outcome")
        }
        for (id, outcome) in cloud.sorted(by: { $0.key < $1.key }) {
            AppLog.renewal.notice("record=\(id, privacy: .private(mask: .hash)) kind=cloud outcome=\(outcome.rawValue, privacy: .public)")
        }
    }

    private func requestContinuation(_ profile: DriveProfile, reason: String) {
        finderSetup.requestContinuation(for: setupTarget(profile))
        AppLog.setup.notice("continuation requested reason=\(reason, privacy: .public)")
        updatePermissionWatch()
        wakeRenewal(reason: "continuation")
    }

    /// Switches to a folder whose drive just became ready (a ParaAir Cloud drive choice),
    /// restarts renewal there and continues Finder setup for its drive. The folder it
    /// leaves keeps mounting at login. During a mount or drive creation the switch waits
    /// for it to end; the new folder is renewed from the start.
    func adoptStateRoot(_ url: URL) {
        let root = url.standardizedFileURL
        // A drive just became ready: once its summary loads, setup offers the trial if the workspace has no storage.
        offerStorageStepAfterSetup = true
        // Saved at once, so the folder is renewed now and selected at the next launch even
        // if the switch below has to wait.
        rememberStateRoot(root)
        if root != stateRoot {
            loginMounts.adopt(root.path, leaving: stateRoot.path, previousHasDrive: Self.hasDrive(stateRoot))
            saveLoginMounts()
            UserDefaults.standard.set(root.path, forKey: "selectedStateRoot")
        }
        guard !creatingDrive, !mounting else {
            AppLog.lifecycle.notice("adopt-folder deferred creating=\(self.creatingDrive) mounting=\(self.mounting)")
            pendingAdoption = root
            adoptionNotice = "Your ParaAir Cloud drive is saved. ParaAir switches to it when the current drive finishes connecting."
            wakeRenewal(reason: "adoption")
            return
        }
        pendingAdoption = nil; adoptionNotice = nil
        finderSetup.cancelContinuation()
        if root != stateRoot {
            stateRoot = root
            mountMessage = nil; sidebarMessage = nil
            replaceCloudAccount()
        }
        reload()
        logLifecycle("adopt-folder")
        startRenewal()
        // A fresh model (another folder) has no summary yet; the same model's may already hold /v1/me from sign-in.
        cloudAccount.reloadSummary(maxAge: 60)
        cloudStorageChanged()
        // The folder just left may be a signed-out account's (signed out, then signed in as someone else).
        forgetSignedOutFolders()
        if let profile = profiles.first { continueSetup(profile) }
    }
    func offerDrive(_ connection: StorageConnection) {
        guard !creatingDrive, !mounting else { return }
        reload()
        startRenewal()
        guard profiles.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Create a drive using \(connection.name)?"
        let explanation = "Name the drive as you want it to appear in Finder. ParaAir keeps the drive’s files in a new folder inside the bucket and backs up its file index there too; files already in the bucket won’t appear. Storage and transfers may be charged by your provider. To open a drive you made on another Mac, use an existing drive instead."
        alert.informativeText = explanation
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.stringValue = "ParaAir"; alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Create Drive"); alert.addButton(withTitle: "Use Existing Drive…"); alert.addButton(withTitle: "Later")
        // Keep the dialog open until the name is valid, so the reason is shown where it was typed.
        var finderName = ""
        while true {
            let response = alert.runModal()
            if response == .alertSecondButtonReturn { recoverDrive(connection); return }
            guard response == .alertFirstButtonReturn else { return }
            finderName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                try DriveProfile.validateFinderName(finderName)
                break
            } catch {
                alert.informativeText = error.localizedDescription + "\n\n" + explanation
            }
        }
        // The stored profile name is an identifier limited to letters, digits, dots,
        // underscores and hyphens; the typed name is kept as the Finder name.
        let name = DriveNaming.profileName(for: finderName)
        guard let library = Bundle.main.privateFrameworksURL?.appendingPathComponent("libstreamdrive.dylib") else {
            error = "This app is missing its native storage engine"; return
        }
        let root = stateRoot
        creatingDrive = true
        Task {
            defer { creatingDrive = false; resumeWaitingWork(trigger: "drive-created") }
            do {
                let profile = try await Task.detached {
                    let created = try ConnectedDrive.create(name: name, connectionID: connection.id, stateRoot: root, libraryURL: library)
                    guard finderName != created.name else { return created }
                    let store = ProfileStore(root: root)
                    var named = try store.load(created.name)
                    named.displayName = finderName
                    try store.save(named, overwrite: true)
                    return named
                }.value
                guard root == stateRoot else { return }
                reload()
                await refreshExtensionStatus()
                if canMount(profile) { mount(profile) }
            } catch { if root == stateRoot { self.error = error.localizedDescription } }
        }
    }
    /// Opens a drive already in the connection's bucket from the newest backup of its index:
    /// another Mac's drive, or this Mac's after its ParaAir state was lost.
    func recoverDrive(_ connection: StorageConnection) {
        guard !creatingDrive, !mounting, profiles.isEmpty else { return }
        guard let library = Bundle.main.privateFrameworksURL?.appendingPathComponent("libstreamdrive.dylib") else {
            error = "This app is missing its native storage engine"; return
        }
        let root = stateRoot
        creatingDrive = true
        Task {
            let listed: Result<[JuiceFSBackend.StoredDrive], Error> = await Task.detached {
                Result { try ConnectedDrive.storedDrives(connectionID: connection.id, stateRoot: root, libraryURL: library) }
            }.value
            creatingDrive = false
            guard root == stateRoot, let choice = RecoverDrivePrompt.choose(listed, connection: connection) else { return }
            await recover(choice, connection: connection, library: library, root: root, takeOver: false)
        }
    }
    private func recover(_ choice: RecoverDrivePrompt.Choice, connection: StorageConnection, library: URL, root: URL, takeOver: Bool) async {
        let name = DriveNaming.profileName(for: choice.finderName)
        creatingDrive = true
        do {
            let profile = try await Task.detached {
                let recovered = try ConnectedDrive.recover(name: name, finderName: choice.finderName, volume: choice.volume,
                                                           connectionID: connection.id, stateRoot: root, libraryURL: library,
                                                           takeOver: takeOver).profile
                guard choice.finderName != recovered.name else { return recovered }
                let store = ProfileStore(root: root)
                var named = try store.load(recovered.name)
                named.displayName = choice.finderName
                try store.save(named, overwrite: true)
                return named
            }.value
            creatingDrive = false
            resumeWaitingWork(trigger: "drive-recovered")
            guard root == stateRoot else { return }
            reload()
            await refreshExtensionStatus()
            if canMount(profile) { mount(profile) }
        } catch let failure as DriveError where failure.code == EBUSY && !takeOver {
            creatingDrive = false
            guard root == stateRoot, RecoverDrivePrompt.confirmTakeOver(failure.message) else {
                resumeWaitingWork(trigger: "drive-recovered"); return
            }
            await recover(choice, connection: connection, library: library, root: root, takeOver: true)
        } catch {
            creatingDrive = false
            resumeWaitingWork(trigger: "drive-recovered")
            if root == stateRoot { self.error = error.localizedDescription }
        }
    }
    /// Home-window shortcut after "Later": offer the drive for the saved, verified connection.
    func createDriveFromReadyConnection() {
        reload()
        guard let connection = readyConnection else { return }
        offerDrive(connection)
    }
    func reload() {
        do {
            profiles = try ProfileStore(root: stateRoot).list()
            error = nil
        } catch { self.error = error.localizedDescription; profiles = [] }
        // A waiting switch keeps the sign-in it is for on screen until it happens.
        if pendingAdoption == nil { cloudAccount.reload() }
        activity.watch(stateRoot: stateRoot, profile: profiles.first)
        let others = knownStateRoots().filter { $0 != stateRoot }.map { root in (root, (try? ProfileStore(root: root).list()) ?? []) }
        // Every known folder's ParaAir Cloud drive, not only the selected one: a drive in a folder of its own (connect --new-state-folder) too.
        let watched: [(stateRoot: URL, profile: DriveProfile)] = profiles.map { (stateRoot, $0) }
            + others.flatMap { root, list in list.map { (root, $0) } }
        changeFeed.watch(watched)
        otherFolderDrives = others.compactMap { root, list in list.first.map { (root: root, profile: $0) } }
        readyConnection = profiles.isEmpty
            ? (try? ConnectionStore(root: stateRoot).list())?.first { $0.state == .storageReady } : nil
        mounted = Set(ParaAirVolumes.mountedPaths())
        if let selected = profiles.first, isMounted(selected) { mountFailed = false }
        for profile in profiles where isMounted(profile) {
            let identity = stateRoot.path + "\0" + profile.name
            if sidebarAttempts.insert(identity).inserted { addToSidebar(profile, automatically: true) }
        }
    }
    /// FSKit's own mount (macOS 27 and later, with the entitlement). Before macOS 27 the mount helper attaches the
    /// drive's stand-in disk (StandInDiskConfig). On 27 without it, the helper runs /sbin/mount -F, on a folder in
    /// /Volumes that ParaAir's /Volumes helper makes (VolumesHelper).
    var nativeMountAvailable: Bool {
        if #available(macOS 27.0, *), ParaAirHasNativeMountEntitlement(),
           NativeMountOperation.enabledByConfiguration(Bundle.main.infoDictionary ?? [:]) { return true }
        return false
    }
    /// The drive goes in /Volumes (its mount point is there, or not chosen yet, which means /Volumes/<name>) through
    /// ParaAir's /Volumes helper. On macOS 15.6 to 26 Disk Arbitration mounts directly in /Volumes via the stand-in
    /// disk image with no root helper needed.
    func usesVolumesHelper(_ profile: DriveProfile) -> Bool {
        guard volumesHelperRoute else { return false }
        return profile.mountPoint.map { $0.hasPrefix("/Volumes/") } ?? true
    }
    /// This Mac mounts drives in /Volumes through the helper: macOS 27 without FSKit's own mount.
    private var volumesHelperRoute: Bool {
        !nativeMountAvailable && ProcessInfo.processInfo.isOperatingSystemAtLeast(StandInDiskConfig.macOS27)
    }
    /// The FSKit setup step registers the /Volumes helper too, when the drive will need it and it isn't registered yet,
    /// so a first setup asks for both switches in one trip to Login Items & Extensions instead of a second trip after
    /// the first mount. Registering only lists ParaAir for approval; nothing runs until the person allows it.
    private func registerVolumesHelperForSetup() {
        guard volumesHelperState == .notRegistered, profiles.first.map(usesVolumesHelper) ?? volumesHelperRoute else { return }
        AppLog.mount.notice("volumes helper registered with the extension step")
        volumesHelperState = VolumesHelper.register()
    }
    /// Another folder's drive queued to mount that waits for the /Volumes helper's approval: its Finder name.
    var volumesApprovalOtherDrive: String? {
        guard volumesHelperState == .needsApproval else { return nil }
        return pendingLoginMounts.lazy.compactMap { root in self.otherFolderDrive(root.path)?.profile }
            .first { self.usesVolumesHelper($0) && !self.isMounted($0) }?.finderName
    }
    /// The helper waits for its switch in Login Items & Extensions: the home window shows that step.
    func needsVolumesApproval(_ profile: DriveProfile) -> Bool {
        usesVolumesHelper(profile) && volumesHelperState == .needsApproval
    }
    /// Opens Login Items & Extensions for the helper's switch. The drives waiting on it mount once it is on, read when
    /// ParaAir comes to the front, when the Mac wakes and on the safety check (updatePermissionWatch), however the
    /// person got there: this button, macOS's "Background Items Added" notice, or System Settings with ParaAir closed.
    func openVolumesApproval() {
        VolumesHelper.openApproval()
    }
    /// Reads the helper's state again while it waits for approval; once it is approved, resumes the drives that waited
    /// on it (the selected drive's kept continuation and other folders' queued mounts). True when it is approved.
    @discardableResult
    private func volumesHelperApproved() -> Bool {
        guard volumesHelperState == .needsApproval else { return volumesHelperState == .ready }
        volumesHelperState = VolumesHelper.state
        guard volumesHelperState == .ready else { return false }
        AppLog.mount.notice("volumes helper approved; resuming the waiting drives")
        resumeWaitingWork(trigger: "volumes-approved")
        return true
    }
    /// Reads the mount table again (local, no network). A drive mounted or unmounted outside ParaAir (the paraair CLI,
    /// Finder's eject, another app) isn't in `mounted` until the next reload, so every decision that depends on whether
    /// a drive is mounted reads it fresh first.
    private func refreshMountTable() { mounted = Set(ParaAirVolumes.mountedPaths()) }
    /// Volumes mounted or unmounted by anyone: reload so the window and later requests see the current state.
    private func observeVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.publisher(for: name).receive(on: RunLoop.main).sink { [weak self] _ in self?.reload() }.store(in: &observations)
        }
    }
    func isMounted(_ profile: DriveProfile) -> Bool {
        guard let mount = profile.mountPoint else { return false }
        return mounted.contains(mount)
    }
    func reveal(_ profile: DriveProfile) {
        guard let mount = profile.mountPoint, isMounted(profile) else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: mount, isDirectory: true)) {
            let folder = profiles.contains(profile) ? stateRoot : otherFolderDrives.first { $0.profile == profile }?.root
            showMountMessage("Finder couldn’t open the mounted drive at " + mount + ".", about: folder)
        }
    }
    /// Shows a mount or Finder message and records which drive's folder it is about, so a list of several drives names
    /// that drive (not whichever one is mounting when the window draws).
    /// The selected drive didn't mount: the home window shows the switch step again with what to try, a specific error
    /// from macOS stays as a notice, and the extension's state is read again, so a switch that is really off gets the
    /// regular first step.
    private func selectedMountFailed(message: String?) {
        mountFailed = true
        if let message { showMountMessage(message, about: stateRoot) } else { mountMessage = nil }
        AppLog.mount.notice("selected drive not connected; showing the switch step again")
        Task { await refreshExtensionStatus(trigger: "mount-failed") }
    }
    private func showMountMessage(_ text: String, about folder: URL?) {
        mountMessage = text
        mountMessageFolder = folder?.path
    }
    func mount(_ profile: DriveProfile) { mount(profile, root: stateRoot, readiness: readiness(profile)) }

    /// Mounts the selected folder's drive or, at login, a kept folder's drive. Problems
    /// with a kept folder's drive go to `otherDriveIssues`, not to the selected drive's message.
    private func mount(_ profile: DriveProfile, root: URL, readiness: AutoMountReadiness) {
        refreshMountTable()
        if let account = profile.cloudAccountID, signingOutAccounts.contains(account) {
            AppLog.mount.notice("mount skipped gate=signing-out")
            return
        }
        guard !mounting, !isMounted(profile) else {
            AppLog.mount.notice("mount skipped gate=\(self.mounting ? "mounting" : "mounted", privacy: .public)")
            return
        }
        guard readiness.canStartMount else {
            AppLog.mount.notice("mount skipped \(readiness.description, privacy: .public)")
            return
        }
        let selected = root == stateRoot
        let external = externalMountRequests.remove(root.path) != nil
        if selected { finderSetup.cancelContinuation(); mountFailed = false } else { setOtherDriveIssue(nil, root: root) }
        if #available(macOS 27.0, *), ParaAirHasNativeMountEntitlement(),
           NativeMountOperation.enabledByConfiguration(Bundle.main.infoDictionary ?? [:]) {
            AppLog.mount.notice("mount route=native selected=\(selected)")
            mountNative(profile, root: root)
            return
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ParaAirCLI.app/Contents/MacOS/paraair")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            AppLog.mount.error("mount route=helper missing")
            showMountMessage("This build is missing its mount helper.", about: nil); return
        }
        let inVolumes = usesVolumesHelper(profile)
        if inVolumes {
            // Read live each time: the switch can be turned off in System Settings while ParaAir runs.
            volumesHelperState = VolumesHelper.state
            if volumesHelperState != .ready { volumesHelperState = VolumesHelper.register() }
            switch volumesHelperState {
            case .ready: break
            case .needsApproval:
                // The home window shows the Login Items step. The mount stays pending (the selected drive's
                // continuation, another folder's queued mount) and resumes once the helper is approved
                // (volumesHelperApproved).
                AppLog.mount.notice("mount waits: the /Volumes helper needs approval external=\(external)")
                if selected {
                    finderSetup.requestContinuation(for: setupTarget(profile))
                } else if !pendingLoginMounts.contains(where: { $0.path == root.path }) {
                    // Listed as connecting, with the Login Items step as a notice (homeInputs volumesApprovalOther).
                    pendingLoginMounts.append(root)
                }
                // Another app asked for this mount and nobody may be looking at ParaAir: show the step.
                if external { windowRequest = "connections" }
                updatePermissionWatch()
                return
            case .notRegistered, .unavailable:
                AppLog.mount.error("mount route=helper volumes helper unavailable")
                if selected { selectedMountFailed(message: "This copy of ParaAir can’t put drives in /Volumes on this Mac. Install ParaAir from paraair.parafield.ai, then try again.") }
                else { setOtherDriveIssue(Self.otherDriveNotice(profile, root: root), root: root) }
                return
            }
        }
        AppLog.mount.notice("mount route=helper selected=\(selected) volumes=\(inVolumes)")
        mounting = true
        mountingFolder = root.path
        if selected { mountMessage = nil }
        Task {
            defer { mounting = false; resumeWaitingWork(trigger: "mount-finished") }
            do {
                let status = try await Task.detached {
                    let point = inVolumes ? try VolumesHelper.mountPoint(finderName: profile.finderName) : nil
                    do {
                        let status = try Self.runMountHelper(helper, stateRoot: root, profileName: profile.name, mountPoint: point)
                        if status != 0, let point { VolumesHelper.removeMountPoint(point) }
                        return status
                    } catch {
                        // No empty /Volumes folder outlives a mount that didn't happen.
                        if let point { VolumesHelper.removeMountPoint(point) }
                        throw error
                    }
                }.value
                guard root == stateRoot else {
                    // The helper exits 0 only once the volume is in the mount table.
                    AppLog.mount.notice("helper finished status=\(status) selected=false")
                    if status != 0 { setOtherDriveIssue(Self.otherDriveNotice(profile, root: root), root: root) }
                    // The mount table and that folder's profile changed: read them before the list redraws.
                    reload()
                    return
                }
                reload()
                // Read the saved drive again: on macOS 26 the helper chose its /Volumes folder during this mount.
                let current = profiles.first { $0.name == profile.name } ?? profile
                AppLog.mount.notice("helper finished status=\(status) mounted=\(self.isMounted(current))")
                if status != 0 || !isMounted(current) { selectedMountFailed(message: nil) }
            } catch {
                AppLog.mount.error("helper failed errno=\((error as? DriveError)?.code ?? -1)")
                if root == stateRoot { selectedMountFailed(message: error.localizedDescription) }
                else { setOtherDriveIssue(Self.otherDriveNotice(profile, root: root), root: root) }
            }
        }
    }
    @available(macOS 27.0, *)
    private func mountNative(_ profile: DriveProfile, root: URL) {
        mounting = true
        mountingFolder = root.path
        if root == stateRoot { mountMessage = nil }
        let operation = NativeMountOperation { [weak self] event in
            guard let self else { return }
            switch event {
            case .pending:
                self.showMountMessage(Self.mountPendingNotice, about: root)
            case .finished(let result):
                defer { self.mounting = false; self.nativeMount = nil; self.resumeWaitingWork(trigger: "mount-finished") }
                if root != self.stateRoot, self.mountMessage == Self.mountPendingNotice { self.mountMessage = nil }
                do {
                    let url = try result.get()
                    do {
                        try NativeMountOperation.verifyMountedResource(url, stateRoot: root)
                        AppLog.mount.notice("verify mounted resource ok")
                    } catch {
                        AppLog.mount.error("verify mounted resource failed errno=\((error as? DriveError)?.code ?? -1)")
                        throw error
                    }
                    let store = ProfileStore(root: root)
                    var saved = try store.load(profile.name)
                    guard saved == profile else {
                        throw DriveError(ESTALE, "The drive settings changed during mounting. The mounted volume is at " + url.path)
                    }
                    // Update only the mount location; retain the storage identity,
                    // pins and durable pending writes.
                    saved.mountPoint = url.path
                    try store.save(saved, overwrite: true)
                    // Another folder's drive: read the new mount point and the mount table before the list redraws.
                    guard root == self.stateRoot else { self.reload(); return }
                    self.reload()
                    guard self.isMounted(saved) else {
                        throw DriveError(EIO, "macOS returned a volume that is not present in the mount table")
                    }
                    self.mountMessage = nil
                } catch {
                    if root == self.stateRoot { self.selectedMountFailed(message: error.localizedDescription) }
                    else { self.setOtherDriveIssue(Self.otherDriveNotice(profile, root: root), root: root) }
                }
            }
        }
        nativeMount = operation
        do { try operation.start(stateRoot: root, profileName: profile.name) }
        catch {
            nativeMount = nil; mounting = false
            if root == stateRoot { selectedMountFailed(message: error.localizedDescription) }
            else { setOtherDriveIssue(Self.otherDriveNotice(profile, root: root), root: root) }
            // After this call returns, so a queued mount doesn't start inside the one that failed.
            Task { resumeWaitingWork(trigger: "mount-failed") }
        }
    }
    /// Runs `paraair mount` as the user. `mountPoint`: the /Volumes folder the /Volumes helper made (macOS 26).
    private nonisolated static func runMountHelper(_ helper: URL, stateRoot: URL, profileName: String,
                                                   mountPoint: String? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--state-dir", stateRoot.path, "mount", profileName] + (mountPoint.map { ["--mount-point", $0] } ?? [])
        // The CLI would otherwise ask this app to mount a drive that has no mount point, and the two would loop.
        process.environment = ProcessInfo.processInfo.environment.merging(["PARAAIR_MOUNT_ROUTE": "direct"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 40) == .timedOut {
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            throw DriveError(ETIMEDOUT, Self.mountTimeoutMessage)
        }
        return process.terminationStatus
    }
    func addToSidebar(_ profile: DriveProfile, automatically: Bool) {
        switch FinderSidebar(stateRoot: stateRoot).registerMountedVolume(profile, automatically: automatically) {
        case .added, .alreadyPresent:
            sidebarMessage = "ParaAir is in Finder’s Favorites."
        case .automaticPreviouslyAttempted: break
        case .notMounted: sidebarMessage = "Mount the drive before adding it to Finder’s sidebar."
        case .manualRequired(let message): sidebarMessage = message
        }
    }
    /// Asks FSKit for the extension's state. One check runs at a time: a caller arriving while one runs joins it (one
    /// FSKit call, one log line). `coalesce`: skip when a check finished moments ago (a window opening as ParaAir comes
    /// to the front). A change to FSKit's enabled list during a check asks for one more pass after it, because the
    /// running check may have read FSKit before the change.
    func refreshExtensionStatus(trigger: String = "home-window", coalesce: Bool = false) async {
        if let running = extensionCheck {
            if trigger == Self.settingsChangedTrigger { extensionRecheck = trigger }
            await running.value
            return
        }
        if coalesce, permissionSchedule.recentlyChecked(now: Self.uptime) { return }
        let check = Task { await self.runExtensionCheck(trigger: trigger) }
        extensionCheck = check
        await check.value
        extensionCheck = nil
        if let again = extensionRecheck {
            extensionRecheck = nil
            await refreshExtensionStatus(trigger: again)
        }
    }
    private static let settingsChangedTrigger = "settings-changed"
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Checks asked for by an event rather than by the person or a launch: they skip the LaunchServices query for other
    /// copies, which only changes when an app is installed or moved.
    private static let eventTriggers: Set<String> = [settingsChangedTrigger, "settings-recheck", "safety-check",
                                                      "app-active", "wake", "panel", "window-open"]
    private var checkedOtherCopies = false

    private func runExtensionCheck(trigger: String) async {
        checkingExtension = true
        if !Self.eventTriggers.contains(trigger) || !checkedOtherCopies {
            checkedOtherCopies = true
            refreshOtherCopies()
        }
        // First check of a new build: register the extension again before reading its state (an update can leave
        // macOS without it). Every check waits for a registration already running, so none reads a half-done one.
        var registered = await reregisterExtensionIfNeeded(state: nil)
        extensionState = await finderSetup.refresh()
        if await reregisterExtensionIfNeeded(state: extensionState) {
            registered = true
            extensionState = await finderSetup.refresh()
        }
        // PlugInKit can take a moment to list an extension it just registered: look once more before saying it's missing.
        if registered, extensionState == .notDiscovered {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            extensionState = await finderSetup.refresh()
        }
        checkingExtension = finderSetup.isRefreshing
        if extensionState == .enabled {
            extensionStillOff = false
            extensionSettingsOpenedAt = nil
            extensionTurnedOff = false
            extensionOffAfterUpdate = false
            UserDefaults.standard.set(true, forKey: "extensionWasEnabled")
        } else if extensionState == .disabled, UserDefaults.standard.bool(forKey: "extensionWasEnabled") {
            extensionTurnedOff = true
            // Right after an update macOS turns the switch off (seen on 27.3: FSKit rewrote its enabled list as Sparkle
            // swapped the app, before ParaAir re-registered anything). Say so plainly; no polling waits for it.
            extensionOffAfterUpdate = launchedNewBuild
            // Show the one-click step at once, once per launch: the drives that were connected wait for it. Only when the
            // home window has it to show (setup's switch step, or the notice beside a mounted drive); otherwise the next
            // check tries again, so the window never opens on a screen that doesn't mention the switch.
            if !shownTurnedOff {
                if HomePresentation.make(homeInputs()).asksForSwitch {
                    shownTurnedOff = true
                    AppLog.setup.notice("extension was on before and is off now afterUpdate=\(self.launchedNewBuild); showing the switch step")
                    windowRequest = "connections"
                } else {
                    AppLog.setup.notice("extension was on before and is off now afterUpdate=\(self.launchedNewBuild); no screen shows the switch yet")
                }
            }
        }
        AppLog.setup.notice("extension refresh trigger=\(trigger, privacy: .public) state=\(String(describing: self.extensionState), privacy: .public) matchingModules=\(self.matchingModuleCount)")
        permissionSchedule.recordCheck(now: Self.uptime, settled: PermissionCheckSchedule.isSettled(extensionState))
        resumePendingSetup(trigger: "extension-" + trigger)
        resumeLoginMounts()
        updatePermissionWatch()
    }
    /// Registers this copy and its extension with LaunchServices and PlugInKit again when ExtensionReregistration says
    /// to: at most once per launch, only for the copy in Applications, never while a ParaAir drive is mounted or
    /// mounting. Returns true when it ran now; a caller arriving while one runs waits for it and gets false.
    @discardableResult
    private func reregisterExtensionIfNeeded(state: FinderExtensionState?) async -> Bool {
        if let running = extensionRegistration { _ = await running.value; return false }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        let last = UserDefaults.standard.string(forKey: Self.registeredBuildKey)
        let driveBusy = mounting || nativeMount != nil || !ParaAirVolumes.mountedPaths().isEmpty
        guard let location = AppInstaller.location,
              let reason = ExtensionReregistration.decide(
                  location: location, currentBuild: build, lastRegisteredBuild: last, state: state,
                  alreadyTried: triedExtensionRegistration, driveMounted: driveBusy)
        else { return false }
        triedExtensionRegistration = true
        // Where macOS lists the extension may change now: macOS 15's next check runs pluginkit again.
        discoveryCache.invalidate()
        // Recorded on the attempt, not on success: a Mac where a tool keeps failing must not run it on every launch.
        // A build whose extension is still missing is retried through the not-discovered path, once per launch.
        if let build { UserDefaults.standard.set(build, forKey: Self.registeredBuildKey) }
        let app = Bundle.main.bundleURL
        // The tools return before PlugInKit's listing settles: a short pause, inside the task every waiter joins,
        // so no check reads the state halfway.
        let registration = Task.detached(priority: .userInitiated) { () -> Bool in
            let succeeded = AppInstaller.register(app)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return succeeded
        }
        extensionRegistration = registration
        let succeeded = await registration.value
        extensionRegistration = nil
        AppLog.setup.notice("extension re-registered reason=\(reason.rawValue, privacy: .public) build=\(build ?? "none", privacy: .public) previous=\(last ?? "none", privacy: .public) succeeded=\(succeeded)")
        return true
    }
    /// Starts an extension check beside the renewal loop: a slow or unanswered FSKit
    /// listing must never hold up credential renewal. A check already running is joined
    /// (refreshExtensionStatus), so none is added.
    private func refreshExtensionInBackground(trigger: String) {
        Task { await refreshExtensionStatus(trigger: trigger) }
    }
    /// Asks to mount once every gate is open. While credentials are still being checked
    /// the request waits; a blocking storage issue is shown instead.
    func continueSetup(_ profile: DriveProfile) {
        guard !mounting else { AppLog.setup.notice("continuation not requested: mounting"); return }
        refreshMountTable()
        if isMounted(profile) { AppLog.setup.notice("continuation not requested: mounted, opening it"); reveal(profile); return }
        // The person asked: read a helper that waited for approval now, not at the next activation.
        volumesHelperApproved()
        if credentialCheckFinished, connectionIssue(profile) != nil {
            AppLog.setup.notice("continuation not requested: storage-blocked")
            return
        }
        requestContinuation(profile, reason: "continue-setup")
        if profile.backend == .paraairCloud {
            if cloudAccount.summaryState == .idle {
                cloudAccount.reloadSummary()
            } else if cloudAccount.storageStep.offersCheckout {
                settingsPage = .plan
                windowRequest = "storage-settings"
                cloudAccount.presentPlans()
            }
        }
        Task { await refreshExtensionStatus(trigger: "continue-setup") }
    }
    /// ParaAir came to the front (its window or its menu bar panel), or the Mac woke: the moments a change made in
    /// System Settings shows up. Reads "Open ParaAir at login" and a /Volumes helper that waits for approval, and checks
    /// the switch again while it is off or a mount waits (the person may have turned it on without coming through
    /// ParaAir). Activations closer together than PermissionCheckSchedule.coalesceWindow are one: macOS often sends
    /// two in the same second, and the panel appearing comes with one.
    func handleActivation(trigger: String) {
        guard permissionSchedule.shouldHandleActivation(now: Self.uptime) else { return }
        loginItem.refresh()
        volumesHelperApproved()
        let fromSettings = extensionSettingsOpenedAt != nil && extensionState != .enabled
        guard waitsForMount || extensionState != .enabled else { return }
        Task {
            await refreshExtensionStatus(trigger: trigger)
            // Back from System Settings with the switch still off: say what usually causes it.
            if fromSettings, extensionState == .disabled,
               let opened = extensionSettingsOpenedAt, Date().timeIntervalSince(opened) > 3 { extensionStillOff = true }
        }
    }

    /// Activation and wake, for the whole app: the home window, the menu bar panel and no window at all (approval made
    /// from macOS's own notice, or in System Settings with ParaAir's window closed).
    private func observeActivation() {
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleActivation(trigger: "app-active") }.store(in: &observations)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleActivation(trigger: "wake") }.store(in: &observations)
    }

    /// What waits on a permission now (PermissionWaits): the switch while a mount waits on it or ParaAir opened System
    /// Settings for it, the /Volumes helper while a mount waits on its approval.
    private var permissionWaits: PermissionWaits {
        let switchOff = extensionState != .enabled
        // Opening System Settings for the switch counts as waiting for an hour; a drive that waits, until it mounts.
        let openedSettings = extensionSettingsOpenedAt.map { Date().timeIntervalSince($0) < 3600 } ?? false
        return PermissionWaits(extensionSwitch: switchOff && (waitsForMount || openedSettings),
                               volumesHelper: volumesHelperState == .needsApproval && waitsForMount)
    }

    /// Arms what notices a permission change, and only while something waits on one: a watcher on FSKit's enabled list
    /// (written when the switch changes) and one timed safety check (PermissionCheckSchedule: every 5 minutes, sooner
    /// after an answer that wasn't settled). With nothing waiting, nothing is armed.
    private func updatePermissionWatch() {
        let waits = permissionWaits
        if waits.extensionSwitch {
            if settingsWatcher == nil {
                let folder = MacOS15ExtensionDiscovery.enabledModulesURL().deletingLastPathComponent()
                settingsWatcher = DirectoryChangeWatcher(directory: folder) { [weak self] in
                    Task { @MainActor in self?.enabledListChanged() }
                }
                AppLog.setup.notice("watching the File System Extensions list")
            }
        } else if let watcher = settingsWatcher {
            watcher.cancel(); settingsWatcher = nil
            AppLog.setup.notice("stopped watching the File System Extensions list")
        }
        permissionTimer?.cancel(); permissionTimer = nil
        guard let delay = permissionSchedule.nextTimedCheck(waits, now: Self.uptime) else { return }
        permissionTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.permissionTimer = nil
            self.safetyCheck()
        }
    }

    private func safetyCheck() {
        let waits = permissionWaits
        if waits.volumesHelper { volumesHelperApproved() }
        if waits.extensionSwitch {
            refreshExtensionInBackground(trigger: "safety-check")
        } else {
            permissionSchedule.recordCheck(now: Self.uptime)
            updatePermissionWatch()
        }
    }

    /// FSKit rewrote its enabled list: the switch may have changed. On macOS 26 and later FSKit's own answer can trail
    /// the file by a moment, so a check that still reads off looks once more a few seconds later (once per change).
    private func enabledListChanged() {
        guard permissionWaits.extensionSwitch else { updatePermissionWatch(); return }
        Task {
            await refreshExtensionStatus(trigger: Self.settingsChangedTrigger)
            guard extensionState != .enabled, permissionWaits.extensionSwitch else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await refreshExtensionStatus(trigger: "settings-recheck")
        }
    }
    /// Other registered copies of ParaAir. A record whose copy is gone is removed (it can confuse FSKit); a copy that
    /// still exists is listed, and the person decides what to keep.
    private func refreshOtherCopies() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let registered = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID).map(\.path)
        let copies = OtherAppCopies.sort(registered: registered, current: Bundle.main.bundleURL.path,
                                         exists: { FileManager.default.fileExists(atPath: $0) })
        for path in copies.missing where forgottenCopies.insert(path).inserted {
            AppLog.setup.notice("forgetting a missing ParaAir copy path=\(path, privacy: .private(mask: .hash))")
            let url = URL(fileURLWithPath: path)
            Task.detached(priority: .utility) { AppInstaller.unregister(url) }
        }
        if otherAppCopies != copies.present { otherAppCopies = copies.present }
    }
    /// Check Again: the person says the switch is on. Still off means it didn't save (usually the ⓘ sheet's switch).
    func checkExtensionAgain() async {
        // The person asks: macOS 15 lists the extension with pluginkit again too.
        discoveryCache.invalidate()
        await refreshExtensionStatus(trigger: "check-again")
        if extensionState == .disabled { extensionStillOff = true }
    }
    func showOtherCopies() {
        guard !otherAppCopies.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(otherAppCopies.map { URL(fileURLWithPath: $0) })
    }
    private func setupTarget(_ profile: DriveProfile) -> String {
        stateRoot.standardizedFileURL.path + "\0" + profile.name
    }
    private func resumePendingSetup(trigger: String) {
        guard let profile = profiles.first, finderSetup.hasPendingContinuation else { return }
        // Kept pending while the /Volumes helper waits for approval; approving it resumes this (volumesHelperApproved).
        if !isMounted(profile), needsVolumesApproval(profile) {
            if externalMountRequests.remove(stateRoot.path) != nil {
                AppLog.mount.notice("external mount waits: the /Volumes helper needs approval")
                windowRequest = "connections"
            }
            return
        }
        let readiness = readiness(profile)
        let take = finderSetup.takeContinuation(for: setupTarget(profile), readiness: readiness)
        AppLog.setup.notice("take trigger=\(trigger, privacy: .public) took=\(take) canStartMount=\(readiness.canStartMount) \(readiness.description, privacy: .public)")
        if take { mount(profile) }
    }
    /// The one readiness value both the take decision and `canMount` read.
    func readiness(_ profile: DriveProfile) -> AutoMountReadiness {
        AutoMountReadiness(credentialCheckFinished: credentialCheckFinished, storageBlocked: connectionIssue(profile) != nil || awaitingStorage(profile),
                           extensionState: extensionState, checkingExtension: checkingExtension,
                           mounted: isMounted(profile), mounting: mounting)
    }
    /// A ParaAir Cloud drive whose workspace has no storage yet, while the person can start its free trial or a plan,
    /// waits for that before it mounts (owner 2026-11-29): mounted, it would show 0 bytes in Finder and refuse every file.
    /// At launch it also waits for `/v1/me` to settle so an unpaid workspace isn't mounted before its summary arrives; an
    /// offline or failed summary (`summaryState == .failed`) lets cached drives mount. A member who can't buy still mounts.
    private func awaitingStorage(_ profile: DriveProfile) -> Bool {
        guard profile.backend == .paraairCloud, cloudAccount.signedInAccount != nil else { return false }
        switch cloudAccount.summaryState {
        case .idle, .loading:
            return true
        case .loaded:
            return cloudAccount.storageStep.offersCheckout
        case .failed:
            return false
        }
    }

    /// The selected folder's ParaAir Cloud summary changed: right after setup, a workspace with no storage yet gets the
    /// plan sheet by itself (once), and a drive that waited for storage mounts once it has some (or if `/v1/me` failed).
    private func cloudStorageChanged() {
        switch cloudAccount.summaryState {
        case .idle, .loading:
            return
        case .failed:
            offerStorageStepAfterSetup = false
            resumeWaitingWork(trigger: "cloud-storage-failed")
        case .loaded:
            let step = cloudAccount.storageStep
            if offerStorageStepAfterSetup {
                offerStorageStepAfterSetup = false
                if step.offersCheckout {
                    AppLog.setup.notice("setup offers the free trial: the workspace has no storage yet")
                    settingsPage = .plan
                    windowRequest = "storage-settings"
                    cloudAccount.presentPlans()
                }
            }
            if !step.offersCheckout { resumeWaitingWork(trigger: "cloud-storage") }
        }
    }

    /// Only issues that must stop an automatic mount. Transient and not-yet-due renewal
    /// problems keep working credentials and appear as `renewalError` notices instead.
    func connectionIssue(_ profile: DriveProfile) -> String? {
        storageIssue(profile, root: stateRoot,
                     renewal: FolderRenewal(errors: connectionErrors, outcomes: connectionOutcomes, cloud: cloudOutcomes))
    }
    /// The same check for a drive in any folder, from that folder's last renewal.
    private func storageIssue(_ profile: DriveProfile, root: URL, renewal: FolderRenewal) -> String? {
        if profile.backend == .paraairCloud { return cloudIssue(profile, root: root, outcomes: renewal.cloud) }
        guard let id = profile.connectionID else { return nil }
        if let error = renewal.errors["connections"] { return error }
        // Without a recorded outcome an error is treated as blocking, as before outcomes existed.
        if let error = renewal.errors[id], renewal.outcomes[id]?.blocksAutoMount ?? true { return error }
        guard renewal.outcomes[id]?.blocksAutoMount != true,
              let record = try? ConnectionStore(root: root).load(id), record.state == .storageReady else {
            return "Reconnect your saved storage connection in Settings > My Storage."
        }
        return nil
    }
    private func cloudIssue(_ profile: DriveProfile, root: URL, outcomes: [String: RenewalOutcome]) -> String? {
        guard let id = profile.cloudAccountID, let account = try? CloudAccountStore(root: root).load(id),
              account.state == .signedIn else {
            return "Sign in to ParaAir Cloud in Settings > Account."
        }
        switch outcomes[id] {
        case .authorizationEnded?: return "Your ParaAir Cloud sign-in ended. Sign in again in Settings > Account."
        case let outcome? where outcome.blocksAutoMount:
            return "ParaAir Cloud sign-in couldn’t be renewed. Sign in again in Settings > Account."
        default: return nil
        }
    }
    func canMount(_ profile: DriveProfile) -> Bool { readiness(profile).canStartMount }
    func connectionSummary(_ profile: DriveProfile) -> String { connectionSummary(profile, root: stateRoot) }
    func connectionSummary(_ profile: DriveProfile, root: URL) -> String {
        if profile.backend == .paraairCloud {
            let account = profile.cloudAccountID.flatMap { try? CloudAccountStore(root: root).load($0) }
            return account.map { "ParaAir Cloud · " + $0.email } ?? "ParaAir Cloud"
        }
        guard let id = profile.connectionID, let record = try? ConnectionStore(root: root).load(id) else {
            return "Your saved storage connection"
        }
        // A connection keeps its provider title as its default name; show the bucket instead
        // of repeating the provider.
        let detail = record.name == record.provider.title ? record.bucket : record.name
        return [record.provider.title, detail].compactMap { $0 }.joined(separator: " · ")
    }
    func openExtensionSettings() {
        if let profile = profiles.first, !isMounted(profile) {
            requestContinuation(profile, reason: "extension-settings")
        }
        if extensionState != .enabled {
            // Setup moves on by itself the moment the switch is on: FSKit rewrites its enabled list, which ParaAir
            // watches while it waits (updatePermissionWatch); nothing is polled.
            extensionSettingsOpenedAt = Date()
            updatePermissionWatch()
        }
        registerVolumesHelperForSetup()
        // macOS 27: FSKit's own call. Then (and on macOS 26) the File System Extensions list's own link, which opens it
        // with ParaAir's switch in one click; Login Items & Extensions only if that link doesn't open.
        if #available(macOS 27.0, *) {
            if FSClient.shared.openFileSystemExtensionsSettings() { return }
        }
        for link in ExtensionSetupGuidance.settingsLinks {
            if let url = URL(string: link), NSWorkspace.shared.open(url) { return }
        }
        showMountMessage(Self.settingsFallbackMessage, about: nil)
    }
    /// Where the switch is, in the words the home window and the CLI use (ExtensionSetupGuidance).
    nonisolated static let settingsFallbackMessage = "Couldn’t open System Settings. Open \(ExtensionSetupGuidance.location), "
        + "switch on \(ExtensionSetupGuidance.switchName), then return and choose Check Again."
    nonisolated static let mountTimeoutMessage = "Opening the drive timed out. Check that \(ExtensionSetupGuidance.switchName) "
        + "is switched on in \(ExtensionSetupGuidance.location), then try again."
    func quit() {
        // With an update waiting, quitting ejects the drives (shouldTerminate), so the
        // "drive stays mounted" question doesn't apply.
        if !mounted.isEmpty && !updater.hasPendingInstall {
            let alert = NSAlert()
            alert.messageText = "Quit ParaAir while a drive is mounted?"
            alert.informativeText = "The drive stays mounted, but cloud sign-in renewal stops. Eject the drive in Finder first, or keep ParaAir open for continued access."
            alert.addButton(withTitle: "Keep running")
            alert.addButton(withTitle: "Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        NSApplication.shared.terminate(nil)
    }
    func setCredential(_ profile: DriveProfile) {
        guard let identifier = profile.credentialID else { return }
        let alert = NSAlert()
        alert.messageText = "Metadata credential for " + profile.name
        alert.informativeText = "Enter the complete authenticated metadata URI. It is stored only in this Mac’s Keychain. The filesystem extension may require separate Keychain access authorization."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "Authenticated metadata URI"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save in Keychain")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { field.stringValue = ""; return }
        defer { field.stringValue = "" }
        do {
            try KeychainSecretStore().storeMetadataURL(field.stringValue, identifier: identifier)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    func selectRoot() {
        guard !creatingDrive, !mounting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the ParaAir state folder created by the CLI."
        panel.directoryURL = stateRoot
        if panel.runModal() == .OK, !creatingDrive, !mounting, let selected = panel.url {
            finderSetup.cancelContinuation()
            pendingAdoption = nil; adoptionNotice = nil
            loginMounts.choose(selected.standardizedFileURL.path, leaving: stateRoot.path, previousHasDrive: Self.hasDrive(stateRoot))
            saveLoginMounts()
            select(selected.standardizedFileURL, event: "select-folder")
        }
    }

    /// Makes a known folder the selected one, for a drive row's Sign In Again…: Storage Settings shows the selected
    /// folder's connections. Like a ParaAir Cloud drive becoming ready, the folder it leaves keeps mounting at login
    /// while it has a drive, and a mounted drive stays mounted. Returns false while a mount or drive creation runs.
    func selectKnownFolder(_ url: URL) -> Bool {
        let root = url.standardizedFileURL
        guard root != stateRoot else { return true }
        guard !creatingDrive, !mounting else { return false }
        finderSetup.cancelContinuation()
        pendingAdoption = nil; adoptionNotice = nil
        loginMounts.adopt(root.path, leaving: stateRoot.path, previousHasDrive: Self.hasDrive(stateRoot))
        saveLoginMounts()
        select(root, event: "select-known-folder")
        return true
    }

    private func select(_ root: URL, event: String) {
        stateRoot = root
        setOtherDriveIssue(nil, root: stateRoot)
        UserDefaults.standard.set(stateRoot.path, forKey: "selectedStateRoot")
        mountMessage = nil; sidebarMessage = nil
        rememberStateRoot(stateRoot)
        replaceCloudAccount()
        startRenewal(); reload()
        logLifecycle(event)
    }
}

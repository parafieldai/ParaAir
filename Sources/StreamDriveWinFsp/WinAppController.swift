import Foundation
import StreamDriveCore
import CWinTrayUI

/// Pure presentation snapshot rendered by the Windows tray app (`ParaAir.exe`).
/// Testable independently of Win32 HWND creation on both macOS and Windows.
public struct WinAppSnapshot: Equatable, Sendable {
    public enum Tone: Int32, Equatable, Sendable {
        case idle = 0
        case connected = 1
        case busy = 2
        case warning = 3
    }

    public var title: String
    public var statusText: String
    public var primaryLabel: String
    public var primaryEnabled: Bool
    public var secondaryLabel: String
    public var secondaryEnabled: Bool
    public var accountText: String
    public var trayTooltip: String
    public var mountPoint: String?
    public var tone: Tone
    public var isMounted: Bool
    public var isSignedIn: Bool
    public var winFspInstalled: Bool
    public var autostartEnabled: Bool
    public var driveNames: [String]
    public var selectedDriveIndex: Int
    public var selectedLetterIndex: Int

    public static let driveLetterChoices: [String?] = [nil, "P:", "Q:", "R:", "S:", "Z:"]

    /// Computes the UI snapshot from current controller state.
    /// `billing`: the plan state of the drive's workspace (the connected drive's while connected, else the selected one's).
    /// `uploads`: the connected drive's pending changes by why they wait; nil counts all `pendingUploads` as uploading.
    /// `reconnectToWrite`: the drive is connected read-only, and its workspace now takes changes again.
    public static func make(winFspInstalled: Bool,
                            signedInEmail: String?,
                            drives: [String],
                            selectedDriveIndex: Int,
                            selectedLetterIndex: Int,
                            activeMountPoint: String?,
                            pendingUploads: Int,
                            busyMessage: String?,
                            errorMessage: String?,
                            autostartEnabled: Bool,
                            selectedDriveStorageStep: ParaAirCloudStorageStep = .ready,
                            billing: WinBillingStatus? = nil,
                            uploads: WinUploadSummary? = nil,
                            reconnectToWrite: Bool = false) -> WinAppSnapshot {
        let clampedDrive = drives.isEmpty ? 0 : min(max(selectedDriveIndex, 0), drives.count - 1)
        let clampedLetter = min(max(selectedLetterIndex, 0), driveLetterChoices.count - 1)
        let selectedName = drives.isEmpty ? "ParaAir" : drives[clampedDrive]
        let isSignedIn = signedInEmail != nil
        let isMounted = activeMountPoint != nil
        let accountText = signedInEmail ?? "Apache-2.0 - WinFsp"

        if let busyMessage {
            return WinAppSnapshot(
                title: selectedName,
                statusText: busyMessage,
                primaryLabel: busyMessage,
                primaryEnabled: false,
                secondaryLabel: isMounted ? "Disconnect" : "Connect",
                secondaryEnabled: false,
                accountText: accountText,
                trayTooltip: "ParaAir - \(busyMessage)",
                mountPoint: activeMountPoint,
                tone: .busy,
                isMounted: isMounted,
                isSignedIn: isSignedIn,
                winFspInstalled: winFspInstalled,
                autostartEnabled: autostartEnabled,
                driveNames: drives,
                selectedDriveIndex: clampedDrive,
                selectedLetterIndex: clampedLetter
            )
        }

        if !winFspInstalled {
            return WinAppSnapshot(
                title: "ParaAir",
                statusText: errorMessage ?? "WinFsp 2.2 is required to mount drives",
                primaryLabel: "Install WinFsp 2.2",
                primaryEnabled: true,
                secondaryLabel: "Connect",
                secondaryEnabled: false,
                accountText: accountText,
                trayTooltip: "ParaAir - WinFsp 2.2 required",
                mountPoint: nil,
                tone: .warning,
                isMounted: false,
                isSignedIn: isSignedIn,
                winFspInstalled: false,
                autostartEnabled: autostartEnabled,
                driveNames: drives,
                selectedDriveIndex: clampedDrive,
                selectedLetterIndex: clampedLetter
            )
        }

        if !isSignedIn && drives.isEmpty {
            return WinAppSnapshot(
                title: "ParaAir",
                statusText: errorMessage ?? "Sign in to connect your cloud drive",
                primaryLabel: "Sign in to ParaAir Cloud",
                primaryEnabled: true,
                secondaryLabel: "Connect",
                secondaryEnabled: false,
                accountText: accountText,
                trayTooltip: "ParaAir - Not signed in",
                mountPoint: nil,
                tone: errorMessage != nil ? .warning : .idle,
                isMounted: false,
                isSignedIn: false,
                winFspInstalled: true,
                autostartEnabled: autostartEnabled,
                driveNames: [],
                selectedDriveIndex: 0,
                selectedLetterIndex: clampedLetter
            )
        }

        if let mountPoint = activeMountPoint {
            // Problems first, and only changes still on their way count as uploading: a read-only or full workspace
            // refuses the rest, which then wait here (audit 2026-12-15 AB-1).
            let waiting = uploads ?? WinUploadSummary(uploading: pendingUploads)
            var status = "Connected at \(mountPoint)"
            var tooltip = "ParaAir - \(selectedName) (\(mountPoint))"
            var attention = true
            if let errorMessage {
                status = errorMessage
            } else if let billing, billing.readOnly {
                status = "\(billing.status) (\(mountPoint))"
                tooltip = billing.tooltip
            } else if waiting.readOnly > 0 {
                status = "Read-only: \(WinUploadSummary.changes(waiting.readOnly)) can't upload (\(mountPoint))"
                tooltip = "ParaAir - This workspace is read-only, so \(WinUploadSummary.changes(waiting.readOnly)) made here won't upload. They stay on this PC."
            } else if reconnectToWrite {
                status = "Reconnect to make changes (\(mountPoint))"
                tooltip = "ParaAir - This drive is connected read-only. Disconnect and connect again to make changes."
            } else if waiting.quota > 0 {
                status = "Storage full: \(WinUploadSummary.files(waiting.quota)) waiting (\(mountPoint))"
                tooltip = "ParaAir - Your ParaAir Cloud storage is full. \(WinUploadSummary.files(waiting.quota)) will upload when space is available."
            } else if waiting.signIn > 0 {
                status = "Sign in to upload \(WinUploadSummary.files(waiting.signIn)) (\(mountPoint))"
                tooltip = "ParaAir - Sign in to ParaAir Cloud to upload \(WinUploadSummary.files(waiting.signIn))."
            } else if let billing, billing.problem {
                // The plan needs attention but still takes changes: uploads on their way keep the line, the plan's
                // sentence goes in the tooltip.
                status = waiting.uploading > 0
                    ? "Connected (\(mountPoint)) - Uploading \(WinUploadSummary.files(waiting.uploading))"
                    : "\(billing.status) (\(mountPoint))"
                tooltip = billing.tooltip
            } else if waiting.uploading > 0 {
                status = "Connected (\(mountPoint)) - Uploading \(WinUploadSummary.files(waiting.uploading))"
                attention = false
            } else if waiting.refused > 0 {
                status = "Connected (\(mountPoint)) - \(WinUploadSummary.changes(waiting.refused)) can't upload"
                tooltip = "ParaAir - \(WinUploadSummary.changes(waiting.refused)) won't upload: the files changed elsewhere, or you may not change them. They stay on this PC."
            } else {
                attention = false
            }
            return WinAppSnapshot(
                title: selectedName,
                statusText: status,
                primaryLabel: "Open in File Explorer",
                primaryEnabled: true,
                secondaryLabel: "Disconnect",
                secondaryEnabled: true,
                accountText: accountText,
                trayTooltip: tooltip,
                mountPoint: mountPoint,
                tone: attention ? .warning : .connected,
                isMounted: true,
                isSignedIn: isSignedIn,
                winFspInstalled: true,
                autostartEnabled: autostartEnabled,
                driveNames: drives,
                selectedDriveIndex: clampedDrive,
                selectedLetterIndex: clampedLetter
            )
        }

        let hasDrives = !drives.isEmpty
        if hasDrives {
            switch selectedDriveStorageStep {
            case .startTrial(_, let days):
                return WinAppSnapshot(
                    title: selectedName,
                    statusText: errorMessage ?? "No storage yet - start your \(days)-day free trial",
                    primaryLabel: "Start \(days)-Day Free Trial",
                    primaryEnabled: true,
                    secondaryLabel: "Start Trial",
                    secondaryEnabled: true,
                    accountText: accountText,
                    trayTooltip: "ParaAir - Start your \(days)-day free trial",
                    mountPoint: nil,
                    tone: .warning,
                    isMounted: false,
                    isSignedIn: isSignedIn,
                    winFspInstalled: true,
                    autostartEnabled: autostartEnabled,
                    driveNames: drives,
                    selectedDriveIndex: clampedDrive,
                    selectedLetterIndex: clampedLetter
                )
            case .choosePlan:
                return WinAppSnapshot(
                    title: selectedName,
                    statusText: errorMessage ?? "No storage yet - choose a plan to add files",
                    primaryLabel: "Choose a Plan",
                    primaryEnabled: true,
                    secondaryLabel: "Choose Plan",
                    secondaryEnabled: true,
                    accountText: accountText,
                    trayTooltip: "ParaAir - Choose a plan",
                    mountPoint: nil,
                    tone: .warning,
                    isMounted: false,
                    isSignedIn: isSignedIn,
                    winFspInstalled: true,
                    autostartEnabled: autostartEnabled,
                    driveNames: drives,
                    selectedDriveIndex: clampedDrive,
                    selectedLetterIndex: clampedLetter
                )
            case .askOwner:
                return WinAppSnapshot(
                    title: selectedName,
                    statusText: errorMessage ?? "No storage yet - ask the workspace owner to choose a plan",
                    primaryLabel: "Connect Read-Only",
                    primaryEnabled: true,
                    secondaryLabel: "Connect",
                    secondaryEnabled: true,
                    accountText: accountText,
                    trayTooltip: "ParaAir - No storage yet",
                    mountPoint: nil,
                    tone: .warning,
                    isMounted: false,
                    isSignedIn: isSignedIn,
                    winFspInstalled: true,
                    autostartEnabled: autostartEnabled,
                    driveNames: drives,
                    selectedDriveIndex: clampedDrive,
                    selectedLetterIndex: clampedLetter
                )
            case .planUnavailable(_, let kind):
                let unavailable = kind == "team"
                    ? "No storage yet - Team plans aren't available yet"
                    : "No storage yet - plans aren't available right now"
                return WinAppSnapshot(
                    title: selectedName,
                    statusText: errorMessage ?? unavailable,
                    primaryLabel: "Open Account",
                    primaryEnabled: true,
                    secondaryLabel: "Connect",
                    secondaryEnabled: false,
                    accountText: accountText,
                    trayTooltip: "ParaAir - No storage yet",
                    mountPoint: nil,
                    tone: .warning,
                    isMounted: false,
                    isSignedIn: isSignedIn,
                    winFspInstalled: true,
                    autostartEnabled: autostartEnabled,
                    driveNames: drives,
                    selectedDriveIndex: clampedDrive,
                    selectedLetterIndex: clampedLetter
                )
            case .ready:
                break
            }
        }

        // The plan's state when it needs saying (past due, read-only, cancelled, a trial's end), with its one action on the
        // main button; Connect stays on the second one (a read-only workspace connects read-only).
        if hasDrives, let billing {
            let connectLabel = billing.readOnly ? "Connect Read-Only" : "Connect Drive"
            return WinAppSnapshot(
                title: selectedName,
                statusText: errorMessage ?? billing.status,
                primaryLabel: billing.action?.label ?? connectLabel,
                primaryEnabled: true,
                secondaryLabel: "Connect",
                secondaryEnabled: true,
                accountText: accountText,
                trayTooltip: billing.tooltip,
                mountPoint: nil,
                tone: errorMessage != nil || billing.problem ? .warning : .idle,
                isMounted: false,
                isSignedIn: isSignedIn,
                winFspInstalled: true,
                autostartEnabled: autostartEnabled,
                driveNames: drives,
                selectedDriveIndex: clampedDrive,
                selectedLetterIndex: clampedLetter
            )
        }

        return WinAppSnapshot(
            title: selectedName,
            statusText: errorMessage ?? (hasDrives ? "Ready to connect" : "Create a drive in Account, then Refresh"),
            primaryLabel: hasDrives ? "Connect Drive" : "Open Account",
            primaryEnabled: true,
            secondaryLabel: "Connect",
            secondaryEnabled: hasDrives,
            accountText: accountText,
            trayTooltip: "ParaAir - Ready",
            mountPoint: nil,
            tone: errorMessage != nil ? .warning : .idle,
            isMounted: false,
            isSignedIn: isSignedIn,
            winFspInstalled: true,
            autostartEnabled: autostartEnabled,
            driveNames: drives,
            selectedDriveIndex: clampedDrive,
            selectedLetterIndex: clampedLetter
        )
    }

    public func toCState() -> paraair_tray_state_t {
        var c = paraair_tray_state_t()
        writeCString(title, into: &c.title)
        writeCString(statusText, into: &c.status_text)
        writeCString(primaryLabel, into: &c.primary_label)
        writeCString(secondaryLabel, into: &c.secondary_label)
        writeCString(accountText, into: &c.account_text)
        writeCString(trayTooltip, into: &c.tray_tooltip)
        writeCString(mountPoint ?? "", into: &c.mount_point)
        c.tone = tone.rawValue
        c.primary_enabled = primaryEnabled ? 1 : 0
        c.secondary_enabled = secondaryEnabled ? 1 : 0
        c.is_mounted = isMounted ? 1 : 0
        c.is_signed_in = isSignedIn ? 1 : 0
        c.winfsp_installed = winFspInstalled ? 1 : 0
        c.autostart_enabled = autostartEnabled ? 1 : 0
        let count = min(driveNames.count, Int(PARAAIR_TRAY_MAX_DRIVES))
        c.drive_count = Int32(count)
        c.selected_drive_index = Int32(selectedDriveIndex)
        c.selected_letter_index = Int32(selectedLetterIndex)
        withUnsafeMutableBytes(of: &c.drive_names) { raw in
            let stride = 96
            for i in 0..<count {
                let bytes = Array(driveNames[i].utf8.prefix(stride - 1))
                let offset = i * stride
                for (j, b) in bytes.enumerated() { raw[offset + j] = b }
                raw[offset + bytes.count] = 0
            }
        }
        return c
    }
}

private func writeCString<T>(_ value: String, into tuple: inout T) {
    withUnsafeMutableBytes(of: &tuple) { raw in
        raw.initializeMemory(as: UInt8.self, repeating: 0)
        guard raw.count > 1 else { return }
        let bytes = Array(value.utf8.prefix(raw.count - 1))
        for (i, b) in bytes.enumerated() { raw[i] = b }
    }
}

/// Coordinates the Windows tray app (`ParaAir.exe`) with `StreamDriveCore` and `WinFspHost`.
public final class WinAppController: @unchecked Sendable {
    public struct DriveIdentity: Equatable, Sendable {
        public let cloudAccountID: String?
        public let cloudDriveID: String?
        public let stateRootPath: String
        public let profileName: String
    }

    public struct DriveChoice: Equatable, Sendable {
        public let displayName: String
        public let profileName: String
        public let stateRoot: URL
        public let remoteDriveID: String?
        public let accountID: String?
        public let workspaceID: String?

        public init(displayName: String,
                    profileName: String,
                    stateRoot: URL,
                    remoteDriveID: String?,
                    accountID: String?,
                    workspaceID: String? = nil) {
            self.displayName = displayName
            self.profileName = profileName
            self.stateRoot = stateRoot
            self.remoteDriveID = remoteDriveID
            self.accountID = accountID
            self.workspaceID = workspaceID
        }

        public var identity: DriveIdentity {
            if let remoteDriveID, let accountID {
                return DriveIdentity(cloudAccountID: accountID, cloudDriveID: remoteDriveID, stateRootPath: "", profileName: "")
            }
            return DriveIdentity(
                cloudAccountID: nil,
                cloudDriveID: nil,
                stateRootPath: stateRoot.standardizedFileURL.path,
                profileName: profileName
            )
        }
    }

    public struct Dependencies: @unchecked Sendable {
        public var cloud: EngineOpenDependencies
        public var cloudDrivesParent: URL
        public var isWinFspAvailable: @Sendable () -> Bool
        public var openBrowser: @Sendable (URL) throws -> Void

        public init(cloud: EngineOpenDependencies = .live,
                    cloudDrivesParent: URL = CloudDriveSetup.cloudDrivesFolder(),
                    isWinFspAvailable: @escaping @Sendable () -> Bool = { WinFspHost.isWinFspAvailable },
                    openBrowser: @escaping @Sendable (URL) throws -> Void = { try PlatformBrowser.open($0) }) {
            self.cloud = cloud
            self.cloudDrivesParent = cloudDrivesParent
            self.isWinFspAvailable = isWinFspAvailable
            self.openBrowser = openBrowser
        }

        public static var live: Dependencies { Dependencies() }
    }

    public static let winFspDownloadURL = URL(string: "https://github.com/winfsp/winfsp/releases/tag/v2.2")!
    public static let accountPortalURL = URL(string: "https://cloud.parafield.ai/account")!
    /// How often the tray re-reads the account's plans while it runs, besides Connect and Refresh: a trial that ends, a
    /// failed renewal or a read-only workspace shows within this long.
    public static let summaryRefreshInterval: TimeInterval = 300

    @discardableResult
    public static func cleanupForUninstall() -> Int32 {
        paraair_win_cleanup_uninstall()
    }

    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "dev.streamdrive.winapp.work", qos: .userInitiated)
    /// The five-minute plan read (`refreshAccountSummaryIfDue`): its own queue, so a slow network never holds Connect,
    /// Disconnect, Refresh or Sign out on `workQueue`.
    private let summaryQueue = DispatchQueue(label: "dev.streamdrive.winapp.summary", qos: .utility)
    private let defaultStateRoot: URL
    private let dependencies: Dependencies
    private var uiHandle: OpaquePointer?
    private var isQuitting = false
    private let apiCancellation = ParaAirCloudCancellation()
    private var signInTask: Task<Void, Never>?
    private var signInGeneration = UUID()
    private var winFspInstalled: Bool
    private var signedInAccount: (account: CloudAccount, root: URL)?
    private var cachedRemoteDrives: [String: [ParaAirCloudDrive]] = [:]
    private var cachedSummaries: [String: (issuer: URL, me: ParaAirCloudMe)] = [:]
    private var drives: [DriveChoice] = []
    private var selectedDriveIndex: Int = 0
    private var selectedLetterIndex: Int = 1 // Default to P:
    private var activeHost: WinFspHost?
    private var activeEngine: Engine?
    private var activeMountPoint: String?
    /// The connected drive's account and workspace, and whether it was connected read-only.
    private var activeWorkspace: (accountID: String, workspaceID: String?)?
    private var activeMountReadOnly = false
    private var uploadSummary = WinUploadSummary()
    /// When `GET /v1/me` was last read, so the plan's state is re-read every `summaryRefreshInterval` (AB-1).
    private var lastSummaryRefresh: Date?
    /// A background plan read is on its way.
    private var summaryRefreshInFlight = false
    private var busyMessage: String?
    private var errorMessage: String?
    private var autostartEnabled: Bool
    private var statusTimer: DispatchSourceTimer?

    public init(stateRoot: URL? = nil, dependencies: Dependencies = .live) {
        self.defaultStateRoot = (stateRoot ?? ProfileStore.resolveRoot(explicit: nil)).standardizedFileURL
        self.dependencies = dependencies
        self.winFspInstalled = dependencies.isWinFspAvailable()
        self.autostartEnabled = paraair_win_get_autostart() != 0
        reloadLocalStateLocked()
    }

    public var currentDrives: [DriveChoice] {
        lock.lock(); defer { lock.unlock() }
        return drives
    }

    /// Runs the native Windows tray UI and blocks until Quit.
    public func run() -> Int32 {
        let initial = currentSnapshot().toCState()
        let retained = Unmanaged.passRetained(self)
        defer { retained.release() }
        var stateCopy = initial
        return paraair_tray_run(
            &stateCopy,
            { ctx, ui in
                guard let ctx, let ui else { return }
                let controller = Unmanaged<WinAppController>.fromOpaque(ctx).takeUnretainedValue()
                controller.attach(ui: ui)
            },
            { ctx, actionRaw, arg in
                guard let ctx else { return }
                let controller = Unmanaged<WinAppController>.fromOpaque(ctx).takeUnretainedValue()
                controller.handleAction(actionRaw, arg: arg)
            },
            retained.toOpaque()
        )
    }

    private func attach(ui: OpaquePointer) {
        lock.lock()
        guard !isQuitting else { lock.unlock(); return }
        uiHandle = ui
        lock.unlock()
        pushSnapshot()
        startStatusTimer()
        workQueue.async { [weak self] in self?.refreshState(fetchRemoteDrives: true) }
    }

    private func selectedStorageStepLocked() -> (step: ParaAirCloudStorageStep, issuer: URL?) {
        guard !drives.isEmpty else { return (.ready, nil) }
        let idx = min(max(selectedDriveIndex, 0), drives.count - 1)
        let choice = drives[idx]
        guard let accountID = choice.accountID, let summary = cachedSummaries[accountID] else {
            return (.ready, nil)
        }
        guard let wsID = choice.workspaceID,
              let workspace = summary.me.workspaces.first(where: { $0.id == wsID }) else {
            return (.ready, summary.issuer)
        }
        return (ParaAirCloudStorageStep.of(workspace), summary.issuer)
    }

    /// A workspace in the last `GET /v1/me` of `accountID`. Without a workspace ID (a drive set up before profiles kept
    /// one), the account's only workspace when it has just one.
    private func cachedWorkspaceLocked(accountID: String?, workspaceID: String?) -> ParaAirCloudMe.Workspace? {
        guard let accountID, let me = cachedSummaries[accountID]?.me else { return nil }
        guard let workspaceID else { return me.workspaces.count == 1 ? me.workspaces.first : nil }
        return me.workspaces.first { $0.id == workspaceID }
    }

    /// The workspace the tray talks about: the connected drive's while one is connected, else the selected drive's.
    private func shownWorkspaceLocked() -> ParaAirCloudMe.Workspace? {
        if activeMountPoint != nil {
            return activeWorkspace.flatMap { cachedWorkspaceLocked(accountID: $0.accountID, workspaceID: $0.workspaceID) }
        }
        guard !drives.isEmpty else { return nil }
        let choice = drives[min(max(selectedDriveIndex, 0), drives.count - 1)]
        return cachedWorkspaceLocked(accountID: choice.accountID, workspaceID: choice.workspaceID)
    }

    public func currentSnapshot() -> WinAppSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let step = selectedStorageStepLocked().step
        let workspace = shownWorkspaceLocked()
        // Connected read-only (no storage yet, or a read-only plan) to a workspace that takes changes again.
        let reconnectToWrite = activeMountPoint != nil && activeMountReadOnly && workspace.map {
            !WinBillingStatus.refusesChanges($0) && ParaAirCloudStorageStep.of($0) == .ready
        } == true
        return WinAppSnapshot.make(
            winFspInstalled: winFspInstalled,
            signedInEmail: signedInAccount?.account.email,
            drives: drives.map(\.displayName),
            selectedDriveIndex: selectedDriveIndex,
            selectedLetterIndex: selectedLetterIndex,
            activeMountPoint: activeMountPoint,
            pendingUploads: uploadSummary.total,
            busyMessage: busyMessage,
            errorMessage: errorMessage,
            autostartEnabled: autostartEnabled,
            selectedDriveStorageStep: step,
            billing: WinBillingStatus.make(workspace),
            uploads: uploadSummary,
            reconnectToWrite: reconnectToWrite
        )
    }

    private func pushSnapshot() {
        var cState = currentSnapshot().toCState()
        lock.lock()
        defer { lock.unlock() }
        guard !isQuitting, let ui = uiHandle else { return }
        paraair_tray_update(ui, &cState)
    }

    private func startStatusTimer() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.statusTick(now: Date()) }
        timer.resume()
        lock.lock()
        if isQuitting {
            lock.unlock()
            timer.cancel()
        } else {
            statusTimer = timer
            lock.unlock()
        }
    }

    /// One tick of the status timer: the connected drive's pending changes, and the account's plans when they are due to
    /// be read again.
    private func statusTick(now: Date) {
        pollMountStatus()
        refreshAccountSummaryIfDue(now: now)
    }

    /// Runs one status timer tick at `now` on the calling thread (the tray's timer runs it on its work queue). A plan
    /// read it starts runs in the background; `waitForBackgroundRefreshForTesting` waits for it.
    public func statusTickForTesting(now: Date) {
        statusTick(now: now)
    }

    public func waitForBackgroundRefreshForTesting() {
        summaryQueue.sync {}
    }

    private func pollMountStatus() {
        lock.lock()
        let engine = activeEngine
        let quitting = isQuitting
        lock.unlock()
        guard !quitting, let engine else { return }
        let summary = (try? engine.uploads()).map(WinUploadSummary.init) ?? WinUploadSummary()
        var changed = false
        lock.lock()
        if uploadSummary != summary {
            uploadSummary = summary
            changed = true
        }
        lock.unlock()
        if changed { pushSnapshot() }
    }

    /// Re-reads `GET /v1/me` once `summaryRefreshInterval` has passed since the last read, so the tray shows a plan that
    /// changed while it runs (a failed renewal, a read-only or deleted workspace) without Refresh. Unlike Refresh it
    /// keeps the drive list and any message on screen; a failed read waits for the next interval. The read runs on
    /// `summaryQueue`, not on the caller's `workQueue`; it waits while the tray is busy (connecting, signing in or out),
    /// and its answer is dropped if the account signed out or changed meanwhile.
    private func refreshAccountSummaryIfDue(now: Date) {
        lock.lock()
        guard !isQuitting, !summaryRefreshInFlight, busyMessage == nil, signInTask == nil,
              let current = signedInAccount else { lock.unlock(); return }
        if let last = lastSummaryRefresh, now.timeIntervalSince(last) < Self.summaryRefreshInterval, now >= last {
            lock.unlock(); return
        }
        lastSummaryRefresh = now
        summaryRefreshInFlight = true
        let generation = signInGeneration
        lock.unlock()
        summaryQueue.async { [weak self] in
            guard let self else { return }
            let read: (CloudAccount, URL, ParaAirCloudMe)? = {
                guard let (account, api) = try? CloudDriveSetup.api(accountID: current.account.id, stateRoot: current.root,
                                                                     dependencies: self.dependencies.cloud) else { return nil }
                api.cancellation = self.apiCancellation
                let issuer = (try? ParaAirCloudIssuer.validate(account.issuer)) ?? Self.accountPortalURL
                guard let me = try? api.me() else { return nil }
                return (account, issuer, me)
            }()
            self.lock.lock()
            self.summaryRefreshInFlight = false
            guard let (account, issuer, me) = read, !self.isQuitting, self.signInGeneration == generation,
                  self.signedInAccount?.account.id == account.id else { self.lock.unlock(); return }
            self.cachedSummaries[account.id] = (issuer, me)
            self.lock.unlock()
            self.pushSnapshot()
        }
    }

    // MARK: - Actions

    public func performActionForTesting(_ raw: Int32, arg: Int32 = 0) {
        handleAction(raw, arg: arg)
    }

    private func handleAction(_ raw: Int32, arg: Int32) {
        switch raw {
        case Int32(PARAAIR_ACTION_PRIMARY.rawValue):
            handlePrimary()
        case Int32(PARAAIR_ACTION_TOGGLE_CONNECT.rawValue):
            workQueue.async { [weak self] in self?.toggleConnect() }
        case Int32(PARAAIR_ACTION_OPEN_EXPLORER.rawValue):
            openExplorer()
        case Int32(PARAAIR_ACTION_SIGN_IN.rawValue):
            startSignIn()
        case Int32(PARAAIR_ACTION_SIGN_OUT.rawValue):
            workQueue.async { [weak self] in self?.signOut() }
        case Int32(PARAAIR_ACTION_OPEN_ACCOUNT.rawValue):
            try? dependencies.openBrowser(Self.accountPortalURL)
        case Int32(PARAAIR_ACTION_INSTALL_WINFSP.rawValue):
            try? dependencies.openBrowser(Self.winFspDownloadURL)
        case Int32(PARAAIR_ACTION_REFRESH.rawValue):
            workQueue.async { [weak self] in self?.refreshState(fetchRemoteDrives: true) }
        case Int32(PARAAIR_ACTION_SELECT_DRIVE.rawValue):
            lock.lock()
            if arg >= 0 && Int(arg) < drives.count { selectedDriveIndex = Int(arg) }
            lock.unlock()
            pushSnapshot()
        case Int32(PARAAIR_ACTION_SELECT_LETTER.rawValue):
            lock.lock()
            if arg >= 0 && Int(arg) < WinAppSnapshot.driveLetterChoices.count { selectedLetterIndex = Int(arg) }
            lock.unlock()
            pushSnapshot()
        case Int32(PARAAIR_ACTION_TOGGLE_AUTOSTART.rawValue):
            let want = arg != 0
            let ok = paraair_win_set_autostart(want ? 1 : 0) != 0
            lock.lock()
            autostartEnabled = ok ? want : (paraair_win_get_autostart() != 0)
            lock.unlock()
            pushSnapshot()
        case Int32(PARAAIR_ACTION_ABOUT.rawValue):
            showAbout()
        case Int32(PARAAIR_ACTION_QUIT.rawValue):
            quit()
        default:
            break
        }
    }

    private func handlePrimary() {
        let snap = currentSnapshot()
        if !snap.winFspInstalled {
            try? dependencies.openBrowser(Self.winFspDownloadURL)
            return
        }
        if !snap.isSignedIn && snap.driveNames.isEmpty {
            startSignIn()
            return
        }
        if snap.isMounted {
            openExplorer()
            return
        }
        if snap.driveNames.isEmpty {
            try? dependencies.openBrowser(Self.accountPortalURL)
            return
        }
        let (step, issuer, billing) = { () -> (ParaAirCloudStorageStep, URL?, WinBillingStatus?) in
            lock.lock(); defer { lock.unlock() }
            let (step, issuer) = selectedStorageStepLocked()
            return (step, issuer, WinBillingStatus.make(shownWorkspaceLocked()))
        }()
        // The plan's action that the main button shows (WinAppSnapshot.make): Choose a Plan or Update Payment.
        if case .ready = step, let action = billing?.action {
            switch action {
            case .choosePlan(let wsID):
                try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: issuer ?? Self.accountPortalURL, workspaceID: wsID))
                setError("Finish choosing a plan in the browser, then click Refresh")
            case .updatePayment:
                try? dependencies.openBrowser(issuer.map { $0.appendingPathComponent("account") } ?? Self.accountPortalURL)
                setError("Update your payment method in the browser, then click Refresh")
            }
            return
        }
        switch step {
        case .startTrial(let wsID, _), .choosePlan(let wsID):
            let targetURL = ParaAirCloudStorageStep.planPage(issuer: issuer ?? Self.accountPortalURL, workspaceID: wsID)
            try? dependencies.openBrowser(targetURL)
            setError("Finish starting your plan in the browser, then click Refresh")
            return
        case .planUnavailable:
            try? dependencies.openBrowser(Self.accountPortalURL)
            return
        case .ready, .askOwner:
            workQueue.async { [weak self] in self?.connectSelectedDrive() }
        }
    }

    private func openExplorer() {
        lock.lock()
        let mp = activeMountPoint
        lock.unlock()
        guard let mp else { return }
        let target = mp.hasSuffix("\\") ? mp : mp + "\\"
        target.withCString { ptr in _ = paraair_win_open_explorer(ptr) }
    }

    private func showAbout() {
        lock.lock()
        let ui = isQuitting ? nil : uiHandle
        lock.unlock()
        guard let ui else { return }
        let body = "ParaAir for Windows (\(ParaAirCloudConfiguration.clientPlatform)/\(ParaAirCloudConfiguration.clientVersion))\n\n"
            + WinFspLicenseNotice.text
        "About ParaAir".withCString { titlePtr in
            body.withCString { bodyPtr in
                paraair_tray_show_message(ui, titlePtr, bodyPtr, 0)
            }
        }
    }

    private func toggleConnect() {
        lock.lock()
        let mounted = activeHost != nil
        let (step, issuer) = selectedStorageStepLocked()
        lock.unlock()
        if mounted {
            disconnectActiveDrive()
            return
        }
        if case .startTrial(let wsID, _) = step {
            try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: issuer ?? Self.accountPortalURL, workspaceID: wsID))
            setError("Finish starting your free trial in the browser, then click Refresh")
            return
        }
        if case .choosePlan(let wsID) = step {
            try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: issuer ?? Self.accountPortalURL, workspaceID: wsID))
            setError("Finish choosing a plan in the browser, then click Refresh")
            return
        }
        connectSelectedDrive()
    }

    /// Starts asynchronous browser PKCE sign-in without blocking `workQueue`, so Quit and status polling remain responsive.
    /// Waits for any cancelled prior sign-in task before starting a new flow, and serializes completion on `workQueue`
    /// so abandoned attempts clean up via `cancelUnfinished` without racing `signOut()` or newer sign-ins.
    private func startSignIn() {
        let gen = UUID()
        let previousTask: Task<Void, Never>?
        lock.lock()
        guard !isQuitting else { lock.unlock(); return }
        previousTask = signInTask
        signInTask = nil
        signInGeneration = gen
        busyMessage = "Signing in in browser..."
        errorMessage = nil
        let root = defaultStateRoot
        lock.unlock()
        previousTask?.cancel()
        pushSnapshot()

        let policy = dependencies.cloud.cloudPolicy
        let vault = dependencies.cloud.cloudVault
        let config = dependencies.cloud.cloudConfiguration
        let openBrowser = dependencies.openBrowser
        let issuer = ParaAirCloudConfiguration.baseURL(stateRoot: root, policy: policy)
            ?? ParaAirCloudConfiguration.defaultServiceURL

        let checkCancelled: @Sendable () -> Bool = { [weak self] in
            self?.isSignInCancelled(generation: gen) ?? true
        }
        let task = Task.detached { [weak self] in
            _ = await previousTask?.value
            if checkCancelled() || Task.isCancelled {
                self?.handleSignInCancelled(generation: gen)
                return
            }
            do {
                let res = try await ParaAirCloudSignIn.run(
                    issuer: issuer,
                    currentStateRoot: root,
                    policy: policy,
                    vault: vault,
                    configuration: config
                ) { url in
                    if checkCancelled() || Task.isCancelled { throw CancellationError() }
                    try openBrowser(url)
                }
                guard let self else {
                    await ParaAirCloudSignIn.cancelUnfinished(res, vault: vault)
                    return
                }
                let accepted = self.completeLiveSignInOnWorkQueue(res, issuer: issuer, generation: gen)
                if !accepted {
                    await ParaAirCloudSignIn.cancelUnfinished(res, vault: vault)
                }
            } catch is CancellationError {
                self?.handleSignInCancelled(generation: gen)
            } catch {
                self?.handleSignInFailed(error, generation: gen)
            }
        }
        lock.lock()
        if signInGeneration == gen && !isQuitting {
            signInTask = task
        } else {
            task.cancel()
        }
        lock.unlock()
    }

    private func completeLiveSignInOnWorkQueue(_ res: ParaAirCloudSignIn.Result, issuer: URL, generation: UUID) -> Bool {
        workQueue.sync {
            lock.lock()
            let valid = !isQuitting && signInGeneration == generation
            let sharedWithCurrent = signedInAccount?.account.id == res.account.id
            lock.unlock()
            guard valid else {
                let hasExistingDrive = ((try? ProfileStore(root: res.stateRoot).list().isEmpty) == false)
                // Return true when cleanup must be skipped because an existing drive or active account owns the credentials.
                return hasExistingDrive || sharedWithCurrent
            }
            finishSignIn(res, issuer: issuer, generation: generation)
            return true
        }
    }

    private func isSignInCancelled(generation: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return isQuitting || signInGeneration != generation
    }

    private func handleSignInCancelled(generation: UUID) {
        lock.lock()
        if signInGeneration == generation {
            signInTask = nil
            busyMessage = nil
        }
        lock.unlock()
        pushSnapshot()
    }

    private func handleSignInFailed(_ error: Error, generation: UUID) {
        lock.lock()
        guard signInGeneration == generation else { lock.unlock(); return }
        signInTask = nil
        busyMessage = nil
        errorMessage = error.localizedDescription
        lock.unlock()
        pushSnapshot()
    }

    public func completeSignInForTesting(account: CloudAccount,
                                         stateRoot: URL,
                                         me: ParaAirCloudMe,
                                         drives: [ParaAirCloudDrive],
                                         issuer: URL) {
        let gen: UUID = {
            lock.lock(); defer { lock.unlock() }
            signInGeneration = UUID()
            return signInGeneration
        }()
        finishSignIn(account: account, stateRoot: stateRoot, me: me, drives: drives, issuer: issuer, generation: gen)
    }

    private func finishSignIn(_ signedIn: ParaAirCloudSignIn.Result, issuer: URL, generation: UUID) {
        finishSignIn(
            account: signedIn.account,
            stateRoot: signedIn.stateRoot,
            me: signedIn.me,
            drives: signedIn.drives,
            issuer: issuer,
            generation: generation
        )
    }

    private func finishSignIn(account: CloudAccount,
                              stateRoot: URL,
                              me: ParaAirCloudMe,
                              drives: [ParaAirCloudDrive],
                              issuer: URL,
                              generation: UUID) {
        lock.lock()
        let activeAtStart = !isQuitting && signInGeneration == generation
        lock.unlock()
        guard activeAtStart else { return }

        let otherRoots = candidateStateRoots().filter { $0.standardizedFileURL != stateRoot.standardizedFileURL }
        let restored = CloudAccountCopies.restore(
            account,
            in: otherRoots,
            vault: dependencies.cloud.cloudVault,
            retryDelay: 0.2
        )

        var attachedIdentity: DriveIdentity?
        if let firstDrive = drives.first,
           ((try? ProfileStore(root: stateRoot).list().isEmpty) ?? true) {
            if let attached = try? CloudDriveSetup.attach(
                driveID: firstDrive.id,
                finderName: firstDrive.name,
                accountID: account.id,
                stateRoot: stateRoot,
                replace: true,
                cancellation: apiCancellation,
                dependencies: dependencies.cloud
            ) {
                attachedIdentity = DriveIdentity(
                    cloudAccountID: account.id,
                    cloudDriveID: attached.cloudDriveID ?? firstDrive.id,
                    stateRootPath: "",
                    profileName: ""
                )
            }
        }

        lock.lock()
        guard !isQuitting, signInGeneration == generation else { lock.unlock(); return }
        signInTask = nil
        cachedSummaries[account.id] = (issuer, me)
        lastSummaryRefresh = Date()
        cachedRemoteDrives[account.id] = drives
        signedInAccount = (account, stateRoot)
        busyMessage = nil
        if !restored.failed.isEmpty {
            errorMessage = "Signed in, but \(restored.failed.count) shared drive folder(s) could not be updated"
        } else {
            errorMessage = nil
        }
        reloadLocalStateLocked(remoteDrives: drives, preferredSelection: attachedIdentity)
        let (step, planIssuer) = selectedStorageStepLocked()
        lock.unlock()
        pushSnapshot()

        // Offer the free trial immediately during setup when the new workspace has 0 bytes of storage.
        if case .startTrial(let wsID, _) = step {
            try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: planIssuer ?? issuer, workspaceID: wsID))
        } else if case .choosePlan(let wsID) = step {
            try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: planIssuer ?? issuer, workspaceID: wsID))
        }
    }

    public func signOutSynchronously() {
        signOut()
    }

    private func signOut() {
        lock.lock()
        signInGeneration = UUID()
        let pendingTask = signInTask
        signInTask = nil
        let current = signedInAccount
        lock.unlock()
        pendingTask?.cancel()

        disconnectActiveDrive()
        guard let current else { return }
        setBusy("Signing out...")
        let vault = dependencies.cloud.cloudVault
        var localError: Error?
        var capturedTokens: OAuthTokens?
        do {
            capturedTokens = try CloudAccountStore(root: current.root).signOut(current.account.id, vault: vault)
        } catch {
            localError = error
        }

        let localSignedOut = (try? CloudAccountStore(root: current.root).load(current.account.id).state) == .signedOut
        guard localSignedOut else {
            setError((localError ?? DriveError(EIO, "Could not sign out of ParaAir Cloud")).localizedDescription)
            return
        }

        let otherRoots = candidateStateRoots().filter { $0.standardizedFileURL != current.root.standardizedFileURL }
        let copies = CloudAccountCopies.signOut(current.account, in: otherRoots, retryDelay: 0.2)

        if let tokens = capturedTokens, let issuer = try? ParaAirCloudIssuer.validate(current.account.issuer) {
            let policy = dependencies.cloud.cloudPolicy
            let config = dependencies.cloud.cloudConfiguration
            Task.detached {
                await ParaAirCloudSignIn.revoke(tokens, issuer: issuer, policy: policy, configuration: config)
            }
        }

        lock.lock()
        cachedRemoteDrives.removeValue(forKey: current.account.id)
        cachedSummaries.removeValue(forKey: current.account.id)
        signedInAccount = nil
        busyMessage = nil
        if let localError {
            errorMessage = localError.localizedDescription
        } else if !copies.failed.isEmpty {
            errorMessage = "Signed out, but \(copies.failed.count) shared drive folder(s) could not be updated"
        } else {
            errorMessage = nil
        }
        reloadLocalStateLocked()
        lock.unlock()
        pushSnapshot()
    }

    public func connectSelectedDriveSynchronously() {
        connectSelectedDrive()
    }

    private static func uniqueProfileName(base: String, in root: URL) -> String {
        let taken = Set(((try? ProfileStore(root: root).list()) ?? []).map(\.name))
        if !taken.contains(base) { return base }
        var suffix = 2
        while taken.contains("\(base)-\(suffix)") { suffix += 1 }
        return "\(base)-\(suffix)"
    }

    private func connectSelectedDrive() {
        lock.lock()
        guard !isQuitting, activeHost == nil else { lock.unlock(); return }
        winFspInstalled = dependencies.isWinFspAvailable()
        guard winFspInstalled else {
            errorMessage = "WinFsp 2.2 is required to mount drives"
            lock.unlock()
            pushSnapshot()
            return
        }
        guard selectedDriveIndex >= 0 && selectedDriveIndex < drives.count else {
            errorMessage = "Select a drive first"
            lock.unlock()
            pushSnapshot()
            return
        }
        let choice = drives[selectedDriveIndex]
        let preferredLetter = WinAppSnapshot.driveLetterChoices[min(max(selectedLetterIndex, 0), WinAppSnapshot.driveLetterChoices.count - 1)]
        lock.unlock()

        setBusy("Connecting \(choice.displayName)...")
        do {
            let profile: DriveProfile
            let stateDir: URL
            let loadedExisting = try? ProfileStore(root: choice.stateRoot).load(choice.profileName)
            let matchesChoice: Bool = {
                guard let existing = loadedExisting else { return false }
                if let remoteID = choice.remoteDriveID, let accountID = choice.accountID {
                    return existing.backend == .paraairCloud
                        && existing.cloudDriveID == remoteID
                        && existing.cloudAccountID == accountID
                }
                return existing.backend != .paraairCloud
            }()

            if let existing = loadedExisting, matchesChoice {
                profile = existing
                stateDir = choice.stateRoot
            } else if let remoteID = choice.remoteDriveID, let accountID = choice.accountID {
                let targetRoot: URL
                let existingProfiles = (try? ProfileStore(root: choice.stateRoot).list()) ?? []
                if existingProfiles.isEmpty {
                    targetRoot = choice.stateRoot
                } else if let account = try? CloudAccountStore(root: choice.stateRoot).load(accountID) {
                    targetRoot = try CloudDriveSetup.newStateRoot(
                        sharing: account,
                        vault: dependencies.cloud.cloudVault,
                        parent: dependencies.cloudDrivesParent
                    )
                } else {
                    targetRoot = choice.stateRoot
                }
                let uniqueSlug = Self.uniqueProfileName(base: choice.profileName, in: targetRoot)
                profile = try CloudDriveSetup.attach(
                    driveID: remoteID,
                    finderName: choice.displayName,
                    name: uniqueSlug,
                    accountID: accountID,
                    stateRoot: targetRoot,
                    replace: false,
                    cancellation: apiCancellation,
                    dependencies: dependencies.cloud
                )
                stateDir = targetRoot
                let attachedIdentity = DriveIdentity(cloudAccountID: accountID, cloudDriveID: remoteID, stateRootPath: "", profileName: "")
                lock.lock()
                reloadLocalStateLocked(preferredSelection: attachedIdentity)
                lock.unlock()
            } else {
                throw DriveError(ENOENT, "Drive profile '\(choice.profileName)' was not found")
            }

            // Check `/v1/me` before mounting a cloud drive so unpaid 0-byte workspaces offer the free trial instead of
            // mounting a 0-byte volume; offline / transient errors proceed so cached files remain readable.
            // A workspace the service takes no changes for (no storage yet and not the owner, or a read-only, ended or
            // suspended plan) mounts read-only: Windows has no review sheet for refused changes, so Explorer refuses
            // them instead of keeping them on this PC with no way to upload (audit 2026-12-15 AB-1).
            func mountsReadOnly(_ workspace: ParaAirCloudMe.Workspace) -> Bool {
                if case .askOwner = ParaAirCloudStorageStep.of(workspace) { return true }
                return WinBillingStatus.refusesChanges(workspace)
            }
            var mountWorkspaceID = profile.cloudWorkspaceID
            var mountReadOnly: Bool = {
                guard profile.backend == .paraairCloud,
                      let accountID = profile.cloudAccountID,
                      let wsID = profile.cloudWorkspaceID else { return false }
                lock.lock(); defer { lock.unlock() }
                guard let cachedMe = cachedSummaries[accountID]?.me,
                      let cachedWS = cachedMe.workspaces.first(where: { $0.id == wsID }) else { return false }
                return mountsReadOnly(cachedWS)
            }()
            if profile.backend == .paraairCloud, let accountID = profile.cloudAccountID {
                lock.lock(); let quittingBeforeCheck = isQuitting; lock.unlock()
                if quittingBeforeCheck { return }
                let (account, api) = try CloudDriveSetup.api(accountID: accountID, stateRoot: stateDir, dependencies: dependencies.cloud)
                api.cancellation = apiCancellation
                let issuer = (try? ParaAirCloudIssuer.validate(account.issuer)) ?? Self.accountPortalURL
                if let me = try? api.me() {
                    let wsID = profile.cloudWorkspaceID ?? profile.cloudDriveID.flatMap { try? api.drive($0).drive.workspaceId }
                    lock.lock()
                    cachedSummaries[accountID] = (issuer, me)
                    if accountID == signedInAccount?.account.id { lastSummaryRefresh = Date() }
                    lock.unlock()
                    mountWorkspaceID = wsID ?? mountWorkspaceID
                    if let wsID, let workspace = me.workspaces.first(where: { $0.id == wsID }) {
                        let step = ParaAirCloudStorageStep.of(workspace)
                        if step.offersCheckout {
                            try? dependencies.openBrowser(ParaAirCloudStorageStep.planPage(issuer: issuer, workspaceID: wsID))
                            setError("Start your free trial in the browser first, then click Refresh to connect")
                            return
                        }
                        mountReadOnly = mountsReadOnly(workspace)
                    }
                }
            }

            let engine = try Engine.open(profile: profile, stateRoot: stateDir, dependencies: dependencies.cloud)
            let volume = WinFspVolume(engine: engine, configuration: .init(volumeLabel: profile.finderName, readOnly: mountReadOnly))
            let host = WinFspHost(volume: volume, options: WinFspMountOptions(
                mountPoint: preferredLetter,
                filesystemName: "ParaAir",
                readOnly: mountReadOnly,
                networkDrive: false
            ))
            host.onDispatcherStopped = { [weak self] normally in
                if !normally {
                    self?.workQueue.async { self?.handleUnexpectedUnmount() }
                }
            }
            try host.mount()
            let mountedAt = host.activeMountPoint ?? preferredLetter ?? "Z:"
            lock.lock()
            if isQuitting {
                lock.unlock()
                engine.close()
                host.unmount()
                return
            }
            activeEngine = engine
            activeHost = host
            activeMountPoint = mountedAt
            activeWorkspace = profile.cloudAccountID.map { (accountID: $0, workspaceID: mountWorkspaceID) }
            activeMountReadOnly = mountReadOnly
            busyMessage = nil
            errorMessage = nil
            lock.unlock()
            pushSnapshot()
        } catch {
            setError(error.localizedDescription)
        }
    }

    private func disconnectActiveDrive() {
        lock.lock()
        let host = activeHost
        let engine = activeEngine
        activeHost = nil
        activeEngine = nil
        activeMountPoint = nil
        activeWorkspace = nil
        activeMountReadOnly = false
        uploadSummary = WinUploadSummary()
        lock.unlock()
        // Close the engine first so in-flight cloud calls in WinFsp dispatcher threads abort immediately instead of
        // stalling FspFileSystemStopDispatcher during host.unmount().
        engine?.close()
        host?.unmount()
        pushSnapshot()
    }

    private func handleUnexpectedUnmount() {
        lock.lock()
        guard !isQuitting else { lock.unlock(); return }
        lock.unlock()
        disconnectActiveDrive()
        setError("Drive disconnected unexpectedly")
    }

    /// Cancels any in-flight sign-in and clears `uiHandle` under `lock` immediately so subsequent queued work cannot
    /// touch the freed C tray handle, then tears down the mount on `workQueue` and posts `WM_APP_QUIT`.
    public func quit() {
        lock.lock()
        guard !isQuitting else { lock.unlock(); return }
        isQuitting = true
        signInGeneration = UUID()
        let pendingSignIn = signInTask
        signInTask = nil
        let timer = statusTimer
        statusTimer = nil
        let engineToStop = activeEngine
        let ui = uiHandle
        uiHandle = nil
        lock.unlock()

        apiCancellation.cancel()
        engineToStop?.close()
        pendingSignIn?.cancel()
        timer?.cancel()
        workQueue.async { [weak self] in
            self?.disconnectActiveDrive()
            if let ui { paraair_tray_quit(ui) }
        }
    }

    public func refreshSynchronously(fetchRemoteDrives: Bool = true) {
        refreshState(fetchRemoteDrives: fetchRemoteDrives)
    }

    private func refreshState(fetchRemoteDrives: Bool) {
        lock.lock()
        guard !isQuitting else { lock.unlock(); return }
        winFspInstalled = dependencies.isWinFspAvailable()
        autostartEnabled = paraair_win_get_autostart() != 0
        reloadLocalStateLocked()
        let currentAccount = signedInAccount
        lock.unlock()
        pushSnapshot()

        guard fetchRemoteDrives, let currentAccount else { return }
        lock.lock()
        let quittingBeforeFetch = isQuitting
        lastSummaryRefresh = Date()
        lock.unlock()
        guard !quittingBeforeFetch else { return }
        if let (account, api) = try? CloudDriveSetup.api(
            accountID: currentAccount.account.id,
            stateRoot: currentAccount.root,
            dependencies: dependencies.cloud
        ) {
            api.cancellation = apiCancellation
            let issuer = (try? ParaAirCloudIssuer.validate(account.issuer)) ?? Self.accountPortalURL
            let me = try? api.me()
            let remote = try? api.drives()
            lock.lock()
            if let me { cachedSummaries[account.id] = (issuer, me) }
            if let remote { cachedRemoteDrives[account.id] = remote }
            reloadLocalStateLocked(remoteDrives: remote)
            if remote != nil || me != nil { errorMessage = nil }
            lock.unlock()
            pushSnapshot()
        }
    }

    private func candidateStateRoots() -> [URL] {
        var seen = Set<String>()
        var roots: [URL] = []
        func append(_ url: URL) {
            let std = url.standardizedFileURL
            if seen.insert(std.path).inserted { roots.append(std) }
        }
        append(defaultStateRoot)
        if let subdirs = try? FileManager.default.contentsOfDirectory(at: dependencies.cloudDrivesParent, includingPropertiesForKeys: nil) {
            for sub in subdirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                append(sub)
            }
        }
        return roots
    }

    private func reloadLocalStateLocked(remoteDrives: [ParaAirCloudDrive]? = nil,
                                        preferredSelection: DriveIdentity? = nil) {
        let previousSelection: DriveIdentity? = preferredSelection ?? {
            guard selectedDriveIndex >= 0 && selectedDriveIndex < drives.count else { return nil }
            return drives[selectedDriveIndex].identity
        }()

        let candidateRoots = candidateStateRoots()
        var foundAccount: (CloudAccount, URL)?
        var foundChoices: [DriveChoice] = []
        var seenCloudPairs = Set<String>()

        for root in candidateRoots {
            let accountsInRoot = CloudAccountStore(root: root).list().accounts
            let signedInIDsInRoot = Set(accountsInRoot.filter { $0.state == .signedIn }.map(\.id))
            if foundAccount == nil, let acct = accountsInRoot.first(where: { $0.state == .signedIn }) {
                foundAccount = (acct, root)
            }
            if let profiles = try? ProfileStore(root: root).list() {
                for p in profiles {
                    if p.backend == .paraairCloud {
                        // Exclude signed-out cloud profiles so the panel offers Sign In instead of a broken Connect button.
                        guard let acctID = p.cloudAccountID, signedInIDsInRoot.contains(acctID) else { continue }
                        if let cid = p.cloudDriveID { seenCloudPairs.insert("\(acctID):\(cid)") }
                    }
                    foundChoices.append(DriveChoice(
                        displayName: p.finderName,
                        profileName: p.name,
                        stateRoot: root,
                        remoteDriveID: p.cloudDriveID,
                        accountID: p.cloudAccountID,
                        workspaceID: p.cloudWorkspaceID
                    ))
                }
            }
        }

        if let acct = foundAccount {
            if let remoteDrives {
                cachedRemoteDrives[acct.0.id] = remoteDrives
            }
            let effectiveRemote = remoteDrives ?? cachedRemoteDrives[acct.0.id] ?? []
            for drive in effectiveRemote where !seenCloudPairs.contains("\(acct.0.id):\(drive.id)") {
                foundChoices.append(DriveChoice(
                    displayName: drive.name,
                    profileName: CloudDriveSetup.profileName(for: drive.name),
                    stateRoot: acct.1,
                    remoteDriveID: drive.id,
                    accountID: acct.0.id,
                    workspaceID: drive.workspaceId
                ))
            }
        }

        signedInAccount = foundAccount
        drives = foundChoices
        if let wanted = previousSelection,
           let matchedIndex = drives.firstIndex(where: { $0.identity == wanted }) {
            selectedDriveIndex = matchedIndex
        } else if selectedDriveIndex >= drives.count {
            selectedDriveIndex = 0
        }
    }

    private func setBusy(_ message: String) {
        lock.lock()
        busyMessage = message
        errorMessage = nil
        lock.unlock()
        pushSnapshot()
    }

    private func setError(_ message: String) {
        lock.lock()
        busyMessage = nil
        errorMessage = message
        lock.unlock()
        pushSnapshot()
    }
}

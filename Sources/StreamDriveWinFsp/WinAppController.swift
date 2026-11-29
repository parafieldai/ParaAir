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
    public static func make(winFspInstalled: Bool,
                            signedInEmail: String?,
                            drives: [String],
                            selectedDriveIndex: Int,
                            selectedLetterIndex: Int,
                            activeMountPoint: String?,
                            pendingUploads: Int,
                            busyMessage: String?,
                            errorMessage: String?,
                            autostartEnabled: Bool) -> WinAppSnapshot {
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
            let status: String
            if let errorMessage {
                status = errorMessage
            } else if pendingUploads > 0 {
                status = "Connected (\(mountPoint)) - Uploading \(pendingUploads) file\(pendingUploads == 1 ? "" : "s")"
            } else {
                status = "Connected at \(mountPoint)"
            }
            return WinAppSnapshot(
                title: selectedName,
                statusText: status,
                primaryLabel: "Open in File Explorer",
                primaryEnabled: true,
                secondaryLabel: "Disconnect",
                secondaryEnabled: true,
                accountText: accountText,
                trayTooltip: "ParaAir - \(selectedName) (\(mountPoint))",
                mountPoint: mountPoint,
                tone: errorMessage != nil ? .warning : .connected,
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
        writeCString(WinFspLicenseNotice.text, into: &c.notice_text)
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
    public struct DriveChoice: Equatable, Sendable {
        public let displayName: String
        public let profileName: String
        public let stateRoot: URL
        public let remoteDriveID: String?
        public let accountID: String?
    }

    public static let winFspDownloadURL = URL(string: "https://github.com/winfsp/winfsp/releases/tag/v2.2")!
    public static let accountPortalURL = URL(string: "https://cloud.parafield.ai/account")!

    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "dev.streamdrive.winapp.work", qos: .userInitiated)
    private let defaultStateRoot: URL
    private var uiHandle: OpaquePointer?
    private var winFspInstalled: Bool
    private var signedInAccount: (account: CloudAccount, root: URL)?
    private var drives: [DriveChoice] = []
    private var selectedDriveIndex: Int = 0
    private var selectedLetterIndex: Int = 1 // Default to P:
    private var activeHost: WinFspHost?
    private var activeEngine: Engine?
    private var activeMountPoint: String?
    private var pendingUploads: Int = 0
    private var busyMessage: String?
    private var errorMessage: String?
    private var autostartEnabled: Bool
    private var statusTimer: DispatchSourceTimer?

    public init(stateRoot: URL? = nil) {
        self.defaultStateRoot = stateRoot ?? ProfileStore.resolveRoot(explicit: nil)
        self.winFspInstalled = WinFspHost.isWinFspAvailable
        self.autostartEnabled = paraair_win_get_autostart() != 0
        reloadLocalStateLocked()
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
        uiHandle = ui
        lock.unlock()
        pushSnapshot()
        startStatusTimer()
        // Refresh cloud drive list in the background if already signed in.
        workQueue.async { [weak self] in self?.refreshState(fetchRemoteDrives: true) }
    }

    public func currentSnapshot() -> WinAppSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return WinAppSnapshot.make(
            winFspInstalled: winFspInstalled,
            signedInEmail: signedInAccount?.account.email,
            drives: drives.map(\.displayName),
            selectedDriveIndex: selectedDriveIndex,
            selectedLetterIndex: selectedLetterIndex,
            activeMountPoint: activeMountPoint,
            pendingUploads: pendingUploads,
            busyMessage: busyMessage,
            errorMessage: errorMessage,
            autostartEnabled: autostartEnabled
        )
    }

    private func pushSnapshot() {
        let snapshot = currentSnapshot()
        lock.lock()
        let ui = uiHandle
        lock.unlock()
        guard let ui else { return }
        var cState = snapshot.toCState()
        paraair_tray_update(ui, &cState)
    }

    private func startStatusTimer() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.pollMountStatus() }
        timer.resume()
        lock.lock()
        statusTimer = timer
        lock.unlock()
    }

    private func pollMountStatus() {
        lock.lock()
        let engine = activeEngine
        lock.unlock()
        guard let engine else { return }
        let count = (try? engine.status().pendingUploads) ?? 0
        var changed = false
        lock.lock()
        if pendingUploads != count {
            pendingUploads = count
            changed = true
        }
        lock.unlock()
        if changed { pushSnapshot() }
    }

    // MARK: - Actions

    private func handleAction(_ raw: Int32, arg: Int32) {
        switch raw {
        case Int32(PARAAIR_ACTION_PRIMARY.rawValue):
            handlePrimary()
        case Int32(PARAAIR_ACTION_TOGGLE_CONNECT.rawValue):
            workQueue.async { [weak self] in self?.toggleConnect() }
        case Int32(PARAAIR_ACTION_OPEN_EXPLORER.rawValue):
            openExplorer()
        case Int32(PARAAIR_ACTION_SIGN_IN.rawValue):
            workQueue.async { [weak self] in self?.signIn() }
        case Int32(PARAAIR_ACTION_SIGN_OUT.rawValue):
            workQueue.async { [weak self] in self?.signOut() }
        case Int32(PARAAIR_ACTION_OPEN_ACCOUNT.rawValue):
            try? PlatformBrowser.open(Self.accountPortalURL)
        case Int32(PARAAIR_ACTION_INSTALL_WINFSP.rawValue):
            try? PlatformBrowser.open(Self.winFspDownloadURL)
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
            workQueue.async { [weak self] in self?.quit() }
        default:
            break
        }
    }

    private func handlePrimary() {
        let snap = currentSnapshot()
        if !snap.winFspInstalled {
            try? PlatformBrowser.open(Self.winFspDownloadURL)
            return
        }
        if !snap.isSignedIn && snap.driveNames.isEmpty {
            workQueue.async { [weak self] in self?.signIn() }
            return
        }
        if snap.isMounted {
            openExplorer()
            return
        }
        if snap.driveNames.isEmpty {
            try? PlatformBrowser.open(Self.accountPortalURL)
            return
        }
        workQueue.async { [weak self] in self?.connectSelectedDrive() }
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
        let ui = uiHandle
        lock.unlock()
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
        lock.unlock()
        if mounted {
            disconnectActiveDrive()
        } else {
            connectSelectedDrive()
        }
    }

    private func signIn() {
        setBusy("Signing in in browser...")
        let root = defaultStateRoot
        let policy = ParaAirCloudTransportPolicy.current
        let issuer = ParaAirCloudConfiguration.baseURL(stateRoot: root, policy: policy)
            ?? ParaAirCloudConfiguration.defaultServiceURL

        final class Box: @unchecked Sendable { var result: Result<ParaAirCloudSignIn.Result, Error>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let res = try await ParaAirCloudSignIn.run(issuer: issuer, currentStateRoot: root, policy: policy) { url in
                    try PlatformBrowser.open(url)
                }
                box.result = .success(res)
            } catch {
                box.result = .failure(error)
            }
            done.signal()
        }
        done.wait()

        switch box.result {
        case .success(let signedIn):
            // Auto-attach the first drive when none is attached yet.
            if let firstDrive = signedIn.drives.first,
               ((try? ProfileStore(root: signedIn.stateRoot).list().isEmpty) ?? true) {
                _ = try? CloudDriveSetup.attach(
                    driveID: firstDrive.id,
                    finderName: firstDrive.name,
                    accountID: signedIn.account.id,
                    stateRoot: signedIn.stateRoot,
                    replace: true
                )
            }
            lock.lock()
            signedInAccount = (signedIn.account, signedIn.stateRoot)
            errorMessage = nil
            busyMessage = nil
            reloadLocalStateLocked(remoteDrives: signedIn.drives)
            lock.unlock()
            pushSnapshot()
        case .failure(let error):
            setError(error.localizedDescription)
        case nil:
            setError("Sign-in did not complete")
        }
    }

    private func signOut() {
        disconnectActiveDrive()
        lock.lock()
        let current = signedInAccount
        lock.unlock()
        guard let current else { return }
        setBusy("Signing out...")
        let vault = CloudAccountStore.liveVault
        if let tokens = try? CloudAccountStore(root: current.root).signOut(current.account.id, vault: vault),
           let issuer = try? ParaAirCloudIssuer.validate(current.account.issuer) {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await ParaAirCloudSignIn.revoke(tokens, issuer: issuer, policy: .current)
                done.signal()
            }
            _ = done.wait(timeout: .now() + 5)
        }
        lock.lock()
        signedInAccount = nil
        drives = []
        selectedDriveIndex = 0
        busyMessage = nil
        errorMessage = nil
        reloadLocalStateLocked()
        lock.unlock()
        pushSnapshot()
    }

    private func connectSelectedDrive() {
        lock.lock()
        guard activeHost == nil else { lock.unlock(); return }
        winFspInstalled = WinFspHost.isWinFspAvailable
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
            // Attach on demand if this remote drive has no local profile yet.
            let profile: DriveProfile
            let stateDir: URL
            if let existing = try? ProfileStore(root: choice.stateRoot).load(choice.profileName) {
                profile = existing
                stateDir = choice.stateRoot
            } else if let remoteID = choice.remoteDriveID, let accountID = choice.accountID {
                let targetRoot: URL
                let existingProfiles = (try? ProfileStore(root: choice.stateRoot).list()) ?? []
                if existingProfiles.isEmpty {
                    targetRoot = choice.stateRoot
                } else if let account = try? CloudAccountStore(root: choice.stateRoot).load(accountID) {
                    targetRoot = try CloudDriveSetup.newStateRoot(sharing: account, vault: CloudAccountStore.liveVault)
                } else {
                    targetRoot = choice.stateRoot
                }
                profile = try CloudDriveSetup.attach(
                    driveID: remoteID,
                    finderName: choice.displayName,
                    name: choice.profileName,
                    accountID: accountID,
                    stateRoot: targetRoot,
                    replace: false
                )
                stateDir = targetRoot
                lock.lock()
                reloadLocalStateLocked()
                lock.unlock()
            } else {
                throw DriveError(ENOENT, "Drive profile '\(choice.profileName)' was not found")
            }

            let engine = try Engine.open(profile: profile, stateRoot: stateDir)
            let volume = WinFspVolume(engine: engine, configuration: .init(volumeLabel: profile.finderName))
            let host = WinFspHost(volume: volume, options: WinFspMountOptions(
                mountPoint: preferredLetter,
                filesystemName: "ParaAir",
                readOnly: false,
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
            activeEngine = engine
            activeHost = host
            activeMountPoint = mountedAt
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
        pendingUploads = 0
        lock.unlock()
        host?.unmount()
        engine?.close()
        pushSnapshot()
    }

    private func handleUnexpectedUnmount() {
        disconnectActiveDrive()
        setError("Drive disconnected unexpectedly")
    }

    private func quit() {
        lock.lock()
        let timer = statusTimer
        statusTimer = nil
        let ui = uiHandle
        lock.unlock()
        timer?.cancel()
        disconnectActiveDrive()
        if let ui { paraair_tray_quit(ui) }
    }

    private func refreshState(fetchRemoteDrives: Bool) {
        lock.lock()
        winFspInstalled = WinFspHost.isWinFspAvailable
        autostartEnabled = paraair_win_get_autostart() != 0
        reloadLocalStateLocked()
        let currentAccount = signedInAccount
        lock.unlock()
        pushSnapshot()

        guard fetchRemoteDrives, let currentAccount else { return }
        if let session = try? ParaAirCloudSession.shared(
            root: currentAccount.root,
            accountID: currentAccount.account.id,
            vault: CloudAccountStore.liveVault,
            configuration: .ephemeral,
            policy: .current
        ), let http = try? session.http(),
           let remote = try? ParaAirCloudAPI(http: http, tokens: session).drives() {
            lock.lock()
            reloadLocalStateLocked(remoteDrives: remote)
            errorMessage = nil
            lock.unlock()
            pushSnapshot()
        }
    }

    private func reloadLocalStateLocked(remoteDrives: [ParaAirCloudDrive] = []) {
        var candidateRoots: [URL] = [defaultStateRoot]
        let cloudDrivesDir = CloudDriveSetup.cloudDrivesFolder()
        if let subdirs = try? FileManager.default.contentsOfDirectory(at: cloudDrivesDir, includingPropertiesForKeys: nil) {
            candidateRoots.append(contentsOf: subdirs.sorted { $0.lastPathComponent < $1.lastPathComponent })
        }

        var foundAccount: (CloudAccount, URL)?
        var foundChoices: [DriveChoice] = []
        var seenDriveIDs = Set<String>()

        for root in candidateRoots {
            if foundAccount == nil,
               let acct = CloudAccountStore(root: root).list().accounts.first(where: { $0.state == .signedIn }) {
                foundAccount = (acct, root)
            }
            if let profiles = try? ProfileStore(root: root).list() {
                for p in profiles {
                    if let cid = p.cloudDriveID { seenDriveIDs.insert(cid) }
                    foundChoices.append(DriveChoice(
                        displayName: p.finderName,
                        profileName: p.name,
                        stateRoot: root,
                        remoteDriveID: p.cloudDriveID,
                        accountID: p.cloudAccountID
                    ))
                }
            }
        }

        if let acct = foundAccount {
            for drive in remoteDrives where !seenDriveIDs.contains(drive.id) {
                foundChoices.append(DriveChoice(
                    displayName: drive.name,
                    profileName: CloudDriveSetup.profileName(for: drive.name),
                    stateRoot: acct.1,
                    remoteDriveID: drive.id,
                    accountID: acct.0.id
                ))
            }
        }

        signedInAccount = foundAccount
        drives = foundChoices
        if selectedDriveIndex >= drives.count { selectedDriveIndex = 0 }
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

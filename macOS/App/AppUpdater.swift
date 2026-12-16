import AppKit
import DiskArbitration
import SwiftUI
import Combine
import Sparkle
import StreamDriveCore

/// Sparkle updates (feed and EdDSA key in Info.plist). The file system extension serving every
/// mounted drive runs from the app bundle an update replaces, so drives are ejected first
/// (UpdateGate). That covers both ways an update installs:
/// - Install and Relaunch: Sparkle asks to postpone the relaunch; ParaAir ejects, then lets it go.
/// - Install on quit: Sparkle installs when ParaAir terminates, so MenuModel.quit ejects first.
/// Development builds (no ParaAirReleaseTag) never start the updater.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    @Published private(set) var canCheckForUpdates = false
    /// A scheduled check found an update while ParaAir wasn't in front: "ParaAir 0.1.0 alpha 3".
    /// Shown as a row in the menu bar panel and home window (gentle reminders) instead of an
    /// alert that would open behind other apps, since ParaAir has no Dock icon.
    @Published private(set) var pendingUpdateTitle: String?
    /// A downloaded update installs when ParaAir quits.
    private(set) var hasPendingInstall = false
    private var controller: SPUStandardUpdaterController?
    private let ejectDrives: (@escaping (UpdateGate.Outcome) -> Void) -> Void

    static var isReleaseBuild: Bool { Bundle.main.object(forInfoDictionaryKey: "ParaAirReleaseTag") is String }

    init(ejectDrives: @escaping (@escaping (UpdateGate.Outcome) -> Void) -> Void) {
        self.ejectDrives = ejectDrives
        super.init()
        guard Self.isReleaseBuild else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }

    var isAvailable: Bool { controller != nil }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue; objectWillChange.send() }
    }

    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    // MARK: SPUStandardUserDriverDelegate (gentle reminders)

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle shows the alert itself only when it would be in front anyway (just after launch, or
    /// after the Mac was idle); otherwise ParaAir shows the reminder row.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let title = update.title ?? "ParaAir \(update.displayVersionString)"
        MainActor.assumeIsolated { if !handleShowingUpdate { pendingUpdateTitle = title } }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { pendingUpdateTitle = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { pendingUpdateTitle = nil }
    }

    // MARK: SPUUpdaterDelegate

    /// Adds `?build=<CFBundleVersion>` to every update check, so the site's aggregate count of update checks can tell
    /// alphas apart (they all share CFBundleShortVersionString 0.1.0). Only the build number goes out: no identifier,
    /// and Sparkle's system profile stays off (privacy policy 4.1 and 5.11; site-worker/index.js keeps a digits-only
    /// build and nothing else from the query).
    nonisolated func feedParameters(for updater: SPUUpdater, sendingSystemProfile sendingProfile: Bool) -> [[String: String]] {
        AppUpdater.buildFeedParameters(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
    }

    /// The `build` feed parameter for a digits-only build number of at most 6 digits; nothing for anything else.
    nonisolated static func buildFeedParameters(_ build: String?) -> [[String: String]] {
        guard let build, (1...6).contains(build.count), build.allSatisfy({ $0.isASCII && $0.isNumber }) else { return [] }
        return [["key": "build", "value": build, "displayKey": "Build", "displayValue": build]]
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { hasPendingInstall = true }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated { hasPendingInstall = true }
        return false
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            hasPendingInstall = true
            ejectThenInstall(installHandler)
        }
        return true
    }

    /// Ejects every drive, then installs. A busy drive keeps the update waiting: Try Again ejects
    /// again; Later leaves it to install when ParaAir quits (which ejects first too).
    private func ejectThenInstall(_ install: @escaping () -> Void) {
        ejectDrives { [weak self] outcome in
            switch outcome {
            case .install:
                install()
            case .blocked(let drives):
                let alert = NSAlert()
                alert.messageText = UpdateGate.blockedTitle(drives)
                alert.informativeText = UpdateGate.blockedMessage(drives)
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Later")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn { self?.ejectThenInstall(install) }
            }
        }
    }
}

/// The app menu's "Check for Updates…", enabled while Sparkle can start a check.
struct CheckForUpdatesButton: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!updater.canCheckForUpdates)
    }
}

/// Routes NSApplication's termination question to MenuModel.shouldTerminate, and paraair:// URLs to
/// MenuModel.handleExternalURL.
final class AppTermination: NSObject, NSApplicationDelegate {
    @MainActor static weak var model: MenuModel?
    /// URLs that arrived before the model existed (a launch by `open paraair://...`); the model takes them at init.
    @MainActor static var pendingURLs: [URL] = []

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { Self.model?.shouldTerminate() ?? .terminateNow }
    }

    /// Registered before launch finishes, so a URL that launches the app reaches this handler rather than SwiftUI's
    /// default, which would open a window for it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReplyEvent:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, let url = URL(string: text) else { return }
        MainActor.assumeIsolated {
            if let model = Self.model { model.handleExternalURL(url) } else { Self.pendingURLs.append(url) }
        }
    }
}

/// Every ParaAir drive mounted on this Mac, from any state folder. The file system extension
/// serving them runs from the installed app, so they are ejected before that app is replaced,
/// by an in-app update (UpdateGate) or by a newer copy opened from the disk image.
enum ParaAirVolumes {
    static func mountedPaths() -> [String] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard let mounts else { return [] }
        var paths: [String] = []
        for index in 0..<Int(count) {
            var entry = mounts[index]
            let type = withUnsafePointer(to: &entry.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            guard ParaAirBundle.volumeTypes.contains(type) else { continue }
            paths.append(withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            })
        }
        return paths.sorted()
    }

    /// ParaAir's mounted drives with the state folder each was mounted from: an FSKit mount names it in its source, as a
    /// file URL (NativeMountOperation.verifyMountedResource) or a plain path; on stand-in disk mounts (`source` is
    /// `/dev/diskN`), `blockDeviceMap` supplies a pre-fetched device-to-stateRoot map so the main actor never blocks on
    /// `hdiutil`.
    nonisolated static func mountedByStateRoot(blockDeviceMap: [String: String] = [:]) -> [(path: String, stateRoot: String?)] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard let mounts else { return [] }
        var result: [(path: String, stateRoot: String?)] = []
        for index in 0..<Int(count) {
            var entry = mounts[index]
            let type = withUnsafePointer(to: &entry.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            guard ParaAirBundle.volumeTypes.contains(type) else { continue }
            let source = withUnsafePointer(to: &entry.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let path = withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            result.append((path, SignedOutFolders.stateRoot(fromMountSource: source, resolveBlockDevice: { blockDeviceMap[$0] })))
        }
        return result
    }

    /// Snapshot of ParaAir mounts resolved off the main actor: queries `hdiutil info -plist` at most once (bounded to
    /// 3 seconds) and only when a mounted ParaAir volume has a `/dev/diskN` block-device source.
    nonisolated static func mountedByStateRootOffMainActor() -> [(path: String, stateRoot: String?)] {
        let initial = mountedByStateRoot()
        let needsBlockMap = initial.contains { $0.stateRoot == nil }
        guard needsBlockMap else { return initial }
        let map = StandInDiskConfig.attachedDeviceStateRoots(timeout: 3)
        guard !map.isEmpty else { return initial }
        return mountedByStateRoot(blockDeviceMap: map)
    }

    /// The mount points of drives mounted from `root` (with `savedMountPoints`, its drives' saved mount points, for a
    /// mount whose source doesn't name a folder).
    nonisolated static func mountedPaths(fromStateRoot root: URL, savedMountPoints: Set<String>,
                                         in snapshot: [(path: String, stateRoot: String?)]? = nil) -> [String] {
        SignedOutFolders.mounts(of: root, savedMountPoints: savedMountPoints, in: snapshot ?? mountedByStateRoot())
    }

    /// Ejects each drive without forcing open files closed; reports each drive's name and result.
    nonisolated static func eject(_ paths: [String]) -> [(name: String, ejected: Bool)] {
        paths.map { path in
            let name = FileManager.default.displayName(atPath: path)
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path, isDirectory: true))
                return (name, true)
            } catch {
                // On stand-in block-device mounts, StorageKit-backed eject can fail with 0x10;
                // fall back to direct Disk Arbitration unmount + eject.
                if ejectViaDiskArbitration(path) { return (name, true) }
                AppLog.mount.error("eject failed: \(error.localizedDescription, privacy: .public)")
                return (name, false)
            }
        }
    }

    private nonisolated static func ejectViaDiskArbitration(_ path: String, timeout: TimeInterval = 20) -> Bool {
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, URL(fileURLWithPath: path) as CFURL) else {
            return false
        }
        final class Box {
            let sem = DispatchSemaphore(value: 0)
            var status: DAReturn?
        }
        DASessionSetDispatchQueue(session, DispatchQueue(label: "dev.paraair.app.eject"))
        let unmountBox = Box()
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), { _, dissenter, ctx in
            guard let ctx else { return }
            let box = Unmanaged<Box>.fromOpaque(ctx).takeRetainedValue()
            box.status = dissenter.map { DADissenterGetStatus($0) }
            box.sem.signal()
        }, Unmanaged.passRetained(unmountBox).toOpaque())
        guard unmountBox.sem.wait(timeout: .now() + timeout) == .success, unmountBox.status == nil else {
            return false
        }
        let whole = DADiskCopyWholeDisk(disk) ?? disk
        let ejectBox = Box()
        DADiskEject(whole, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, ctx in
            guard let ctx else { return }
            let box = Unmanaged<Box>.fromOpaque(ctx).takeRetainedValue()
            box.status = dissenter.map { DADissenterGetStatus($0) }
            box.sem.signal()
        }, Unmanaged.passRetained(ejectBox).toOpaque())
        guard ejectBox.sem.wait(timeout: .now() + min(timeout, 15)) == .success, ejectBox.status == nil else {
            return false
        }
        return true
    }
}

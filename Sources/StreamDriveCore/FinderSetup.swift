import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

public struct FinderExtensionModule: Equatable, Sendable {
    public let bundleIdentifier: String
    public let path: String
    public let isEnabled: Bool
    public init(bundleIdentifier: String, path: String, isEnabled: Bool) {
        self.bundleIdentifier = bundleIdentifier; self.path = path; self.isEnabled = isEnabled
    }
}

/// On macOS 15.x, `FSClient.shared.installedExtensions` lists only Apple's built-in modules (`exfat`, `msdos`) and
/// omits third-party FSKit extensions. Unsandboxed host processes (ParaAir.app and the CLI) recover the exact same
/// discovery + enabled state via `pluginkit -m -v -i <bundleID>` and FSKit's per-user `enabledModules.plist`.
public enum MacOS15ExtensionDiscovery {
    public static func enabledModulesURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist")
    }

    public static func parsePluginKitPaths(_ output: String, bundleIdentifier: String) -> [String] {
        var paths: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains(bundleIdentifier + "(") || line.contains(bundleIdentifier + "\t") else { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if let path = fields.last, path.hasPrefix("/") {
                paths.append(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            }
        }
        return paths
    }

    public static func isEnabledInSettings(bundleIdentifier: String,
                                           home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let url = enabledModulesURL(home: home)
        guard let data = try? Data(contentsOf: url),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else {
            return false
        }
        return list.contains(bundleIdentifier)
    }

    public static func modules(bundleIdentifier: String,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               timeout: TimeInterval = 5) throws -> [FinderExtensionModule] {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-m", "-v", "-i", bundleIdentifier]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var bytes = Data()
            var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
            func set(_ value: Data) { lock.lock(); bytes = value; lock.unlock() }
        }
        let box = OutputBox()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            let captured = stdout.fileHandleForReading.readDataToEndOfFile()
            box.set(captured)
            reader.leave()
        }
        if exited.wait(timeout: .now() + max(0.5, timeout)) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 0.5)
            }
            try? stdout.fileHandleForReading.close()
            _ = reader.wait(timeout: .now() + 0.5)
            throw DriveError(ETIMEDOUT, "pluginkit extension discovery timed out")
        }
        process.waitUntilExit()
        _ = reader.wait(timeout: .now() + 1)
        try? stdout.fileHandleForReading.close()
        guard process.terminationStatus == 0 else {
            throw DriveError(EIO, "pluginkit extension discovery failed (exit \(process.terminationStatus))")
        }
        let text = String(decoding: box.data, as: UTF8.self)
        let enabled = isEnabledInSettings(bundleIdentifier: bundleIdentifier, home: home)
        return parsePluginKitPaths(text, bundleIdentifier: bundleIdentifier).map {
            FinderExtensionModule(bundleIdentifier: bundleIdentifier, path: $0, isEnabled: enabled)
        }
        #else
        _ = bundleIdentifier; _ = home; _ = timeout
        return []
        #endif
    }
}

public enum FinderExtensionState: Equatable, Sendable {
    case unchecked, enabled, disabled, notDiscovered, ambiguous, failed

    public static func resolve(_ modules: [FinderExtensionModule], bundleIdentifier: String,
                               expectedPath: String) -> Self {
        let matching = modules.filter { $0.bundleIdentifier == bundleIdentifier }
        guard !matching.isEmpty else { return .notDiscovered }
        // mount selects by filesystem type, so a different copy must not be
        // treated as approval for this app, even if one copy is enabled.
        guard matching.count == 1, matching[0].path == expectedPath else { return .ambiguous }
        return matching[0].isEnabled ? .enabled : .disabled
    }
}

/// When the app asks LaunchServices and PlugInKit to register its own file system extension again
/// (`lsregister -f` on the app, `pluginkit -a` on the extension).
///
/// After Sparkle replaces the app, macOS can lose the extension: PlugInKit no longer lists it, it is missing from the
/// File System Extensions list, and there is no switch to turn on (docs/macos-app-practices.md, "Post-update
/// registration"). Registering again is what a reinstall does, without asking the person to reinstall.
public enum ExtensionReregistration {
    public enum Reason: String, Equatable, Sendable {
        /// The first extension check of a build this Mac hasn't registered yet (an update, or a first install).
        case newBuild = "new-build"
        /// macOS doesn't list the extension at all.
        case notDiscovered = "not-discovered"
    }

    /// The reason to register again now, or nil.
    /// - `location`: only the installed copy in Applications registers itself. A copy on a disk image or translocated
    ///   moves itself first, and a developer build must never take over the installed app's registration.
    /// - `lastRegisteredBuild`: the build this Mac last tried to register (recorded on the attempt, so a failing tool
    ///   doesn't run on every launch); nil before the first attempt, so an update from a version without this check
    ///   registers too.
    /// - `state`: the extension state just read, or nil before the launch's first check.
    /// - `alreadyTried`: at most one registration per launch, whatever its outcome.
    /// - `driveMounted`: re-registering can restart the extension serving a mounted drive, so never while one is
    ///   mounted or still mounting.
    public static func decide(location: InstallLocation, currentBuild: String?, lastRegisteredBuild: String?,
                              state: FinderExtensionState?, alreadyTried: Bool, driveMounted: Bool) -> Reason? {
        guard location == .applications, !alreadyTried, !driveMounted else { return nil }
        if let currentBuild, !currentBuild.isEmpty, currentBuild != lastRegisteredBuild { return .newBuild }
        if state == .notDiscovered { return .notDiscovered }
        return nil
    }
}

/// Where the File System Extension switch that works lives, in the words the app, the CLI and integrators share.
/// On macOS 27.2 only the File System Extensions list (By Category) writes FSKit's enabled list
/// (`group.com.apple.fskit.settings/enabledModules.plist`). The switch in the app's own ⓘ sheet records an election
/// and flips back (docs/ci-cd.md, "Where FSKit enablement lives").
public enum ExtensionSetupGuidance {
    public static let location = "System Settings → General → Login Items & Extensions → By Category → File System Extensions"
    /// The switch's label in that list.
    public static let switchName = "ParaAir file system"
    /// The per-app sheet, by the labels a person sees: ⓘ beside "ParaAir Extensions", then "FSKit Modules".
    public static let sheetWarning = "The switch under ParaAir Extensions (FSKit Modules) doesn’t stay on."
    /// The one-line instruction for a disabled extension.
    public static let turnOn = "Turn on \(switchName) in \(location). \(sheetWarning)"
    /// The File System Extensions list, with ParaAir's switch, straight from a link: on macOS 27 when FSClient can't open
    /// it, and on macOS 26, where FSClient has no call for it (tested on 26.6.2, with System Settings closed or open).
    public static let settingsURL = "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.fskit.fsmodule"
    /// Login Items & Extensions, where the person chooses By Category: only if the list's link doesn't open.
    public static let loginItemsURL = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    /// The links to try, in order, after FSKit's own call (macOS 27). On macOS 26 an update can turn ParaAir's switch
    /// off (Sparkle's swap; FSKit drops the module), so getting there in one click matters there most.
    public static let settingsLinks = [settingsURL, loginItemsURL]
}

/// The other copies of the app that LaunchServices knows about. A record whose app is gone is stale and can be
/// forgotten; a copy that still exists can make macOS pick the wrong file system extension, so the person decides.
public struct OtherAppCopies: Equatable, Sendable {
    public var present: [String]
    public var missing: [String]

    public init(present: [String] = [], missing: [String] = []) { self.present = present; self.missing = missing }

    public var isEmpty: Bool { present.isEmpty && missing.isEmpty }

    /// `registered` and `current` are app bundle paths; trailing slashes and `.`/`..` are ignored, duplicates folded.
    public static func sort(registered: [String], current: String, exists: (String) -> Bool) -> OtherAppCopies {
        func normal(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
        let own = normal(current)
        var seen: Set<String> = [own], result = OtherAppCopies()
        for path in registered.map(normal) where seen.insert(path).inserted {
            if exists(path) { result.present.append(path) } else { result.missing.append(path) }
        }
        return result
    }
}

/// Every gate an automatic mount waits on, so the take decision and its log
/// line read one value. `description` carries no paths or identifiers.
public struct AutoMountReadiness: Equatable, Sendable, CustomStringConvertible {
    public var credentialCheckFinished: Bool
    public var storageBlocked: Bool
    public var extensionState: FinderExtensionState
    public var checkingExtension: Bool
    public var mounted: Bool
    public var mounting: Bool

    public init(credentialCheckFinished: Bool, storageBlocked: Bool, extensionState: FinderExtensionState,
                checkingExtension: Bool, mounted: Bool, mounting: Bool) {
        self.credentialCheckFinished = credentialCheckFinished; self.storageBlocked = storageBlocked
        self.extensionState = extensionState; self.checkingExtension = checkingExtension
        self.mounted = mounted; self.mounting = mounting
    }

    public var canStartMount: Bool {
        credentialCheckFinished && !storageBlocked && extensionState == .enabled && !checkingExtension && !mounted && !mounting
    }
    /// The first gate that prevents mounting, or nil when `canStartMount`.
    public var blockedGate: String? {
        if !credentialCheckFinished { return "credentials-pending" }
        if storageBlocked { return "storage-blocked" }
        if extensionState != .enabled { return "extension-\(extensionState)" }
        if checkingExtension { return "checking-extension" }
        if mounted { return "mounted" }
        if mounting { return "mounting" }
        return nil
    }
    public var description: String {
        "gate=\(blockedGate ?? "ready") credentialCheckFinished=\(credentialCheckFinished) storageBlocked=\(storageBlocked) "
            + "extension=\(extensionState) checkingExtension=\(checkingExtension) mounted=\(mounted) mounting=\(mounting)"
    }
}

/// State folders whose drive mounts at login. The selected folder always does. Signing in
/// to ParaAir Cloud switches to the cloud drive's own folder and keeps the folder it left,
/// so an existing drive never stops mounting at login (spec D5). Choose State Folder…
/// replaces the selected folder as before, except that choosing a kept folder keeps the
/// one it replaces. Paths are standardized state-folder paths.
public struct LoginMountFolders: Equatable, Sendable {
    /// Folders other than the selected one that also mount at login, oldest first.
    public private(set) var kept: [String]
    public init(kept: [String] = []) { self.kept = kept }

    /// A switch to the folder of a drive that just became ready (a ParaAir Cloud sign-in).
    public mutating func adopt(_ next: String, leaving previous: String, previousHasDrive: Bool) {
        select(next, keeping: previousHasDrive ? previous : nil)
    }
    /// A switch made with Choose State Folder….
    public mutating func choose(_ next: String, leaving previous: String, previousHasDrive: Bool) {
        select(next, keeping: previousHasDrive && kept.contains(next) ? previous : nil)
    }
    /// A folder another app asked to mount (a drive the paraair CLI attached in a folder of its own): it mounts at
    /// login too, beside the selected one.
    public mutating func keep(_ folder: String, selected: String) {
        guard folder != selected, !kept.contains(folder) else { return }
        kept.append(folder)
    }
    /// Remove from List: the folder no longer mounts at login.
    public mutating func forget(_ folder: String) {
        kept.removeAll { $0 == folder }
    }
    /// Folders to mount at login, the selected one first. Kept folders without a drive drop out.
    public mutating func targets(selected: String, hasDrive: (String) -> Bool) -> [String] {
        kept.removeAll { $0 == selected || !hasDrive($0) }
        return [selected] + kept
    }

    private mutating func select(_ next: String, keeping previous: String?) {
        kept.removeAll { $0 == next }
        if let previous, previous != next, !kept.contains(previous) { kept.append(previous) }
    }
}

/// Coordinates discovery and user intent without mounting or changing OS access.
@MainActor
public final class FinderSetupCoordinator {
    public private(set) var state: FinderExtensionState = .unchecked
    public var isRefreshing: Bool { inFlight != nil }
    public var hasPendingContinuation: Bool { pendingTarget != nil }
    private var pendingTarget: String?
    private var inFlight: (id: UUID, task: Task<FinderExtensionState, Never>)?
    private let bundleIdentifier: String
    private let expectedPath: String
    private let fetch: @MainActor () async throws -> [FinderExtensionModule]

    public init(bundleIdentifier: String, expectedPath: String,
                fetch: @escaping @MainActor () async throws -> [FinderExtensionModule]) {
        self.bundleIdentifier = bundleIdentifier; self.expectedPath = expectedPath; self.fetch = fetch
    }

    public func refresh() async -> FinderExtensionState {
        let operation: (id: UUID, task: Task<FinderExtensionState, Never>)
        if let inFlight { operation = inFlight }
        else {
            let task = Task { @MainActor [fetch, bundleIdentifier, expectedPath] in
                do {
                    return FinderExtensionState.resolve(try await fetch(), bundleIdentifier: bundleIdentifier,
                                                        expectedPath: expectedPath)
                } catch {
                    // Error payloads can contain local paths or opaque system data.
                    return FinderExtensionState.failed
                }
            }
            operation = (UUID(), task)
            inFlight = operation
        }
        let result = await operation.task.value
        if inFlight?.id == operation.id {
            state = result
            inFlight = nil
        }
        // An older waiter must not overwrite a newer completed refresh.
        return state
    }

    public func requestContinuation(for target: String) { pendingTarget = target }
    public func cancelContinuation() { pendingTarget = nil }
    public func takeContinuation(for target: String, readiness: AutoMountReadiness) -> Bool {
        guard pendingTarget == target else { return false }
        if readiness.mounted { pendingTarget = nil; return false }
        guard state == .enabled, !isRefreshing, readiness.canStartMount else { return false }
        pendingTarget = nil
        return true
    }
    public func takeContinuation(for target: String, storageReady: Bool, mounted: Bool, mounting: Bool) -> Bool {
        takeContinuation(for: target, readiness: AutoMountReadiness(
            credentialCheckFinished: true, storageBlocked: !storageReady, extensionState: state,
            checkingExtension: isRefreshing, mounted: mounted, mounting: mounting))
    }
}

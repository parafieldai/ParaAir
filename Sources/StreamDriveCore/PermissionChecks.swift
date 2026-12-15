import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What waits on a macOS permission right now. Nothing here asks macOS anything; the app fills it from its own state.
public struct PermissionWaits: Equatable, Sendable {
    /// A mount waits on the FSKit switch (ParaAir file system), or ParaAir just opened System Settings for it.
    public var extensionSwitch: Bool
    /// A mount waits on the macOS 26 /Volumes helper's approval in Login Items & Extensions.
    public var volumesHelper: Bool

    public init(extensionSwitch: Bool = false, volumesHelper: Bool = false) {
        self.extensionSwitch = extensionSwitch; self.volumesHelper = volumesHelper
    }

    public var any: Bool { extensionSwitch || volumesHelper }
}

/// When the app asks macOS again about a permission it waits on. The switch is noticed by events: FSKit rewriting its
/// enabled list (a file watcher, MacOS15ExtensionDiscovery.enabledModulesURL), ParaAir coming to the front, the Mac
/// waking. Timed checks are only a safety net: one every `safetyInterval` while something waits, a few quick retries
/// while macOS hasn't answered usefully yet (FSKit failed or hasn't listed the extension, as just after login), and
/// none at all while nothing waits.
///
/// Times are the caller's monotonic seconds.
public struct PermissionCheckSchedule: Equatable, Sendable {
    /// The longest a waiting mount goes without a check when no event arrives.
    public static let safetyInterval: TimeInterval = 300
    /// Activation events closer together than this are one event: the app becoming active, the menu bar panel or the
    /// home window appearing, the Mac waking. macOS often delivers two of them in the same second.
    public static let coalesceWindow: TimeInterval = 2
    /// Quick retries after a check whose answer isn't settled, then the safety interval.
    public static let retryDelays: [TimeInterval] = [10, 30, 90]

    /// The last activation handled.
    public private(set) var lastActivation: TimeInterval?
    /// The last permission check that ran, for any reason.
    public private(set) var lastCheck: TimeInterval?
    /// Checks in a row whose answer wasn't settled.
    public private(set) var unsettledChecks = 0

    public init() {}

    /// Whether an activation event at `now` should be handled; false for one within `coalesceWindow` of the last.
    public mutating func shouldHandleActivation(now: TimeInterval) -> Bool {
        if let lastActivation, now - lastActivation < Self.coalesceWindow, now >= lastActivation { return false }
        lastActivation = now
        return true
    }

    /// A check finished within `coalesceWindow` of `now`, so another one asked for by an event adds nothing.
    public func recentlyChecked(now: TimeInterval) -> Bool {
        guard let lastCheck else { return false }
        return now >= lastCheck && now - lastCheck < Self.coalesceWindow
    }

    /// A check ran at `now`. `settled` is false while macOS gave no useful answer (the FSKit listing failed, or the
    /// extension isn't listed yet), which earns a quick retry instead of the safety interval.
    public mutating func recordCheck(now: TimeInterval, settled: Bool = true) {
        lastCheck = now
        unsettledChecks = settled ? 0 : unsettledChecks + 1
    }

    /// Seconds until the next timed check, or nil for none: nothing is timed while nothing waits.
    public func nextTimedCheck(_ waits: PermissionWaits, now: TimeInterval) -> TimeInterval? {
        guard waits.any else { return nil }
        let interval: TimeInterval
        if waits.extensionSwitch, unsettledChecks > 0, unsettledChecks <= Self.retryDelays.count {
            interval = Self.retryDelays[unsettledChecks - 1]
        } else {
            interval = Self.safetyInterval
        }
        guard let lastCheck else { return interval }
        return min(interval, max(1, lastCheck + interval - now))
    }

    /// Whether a check's answer is settled enough to wait for an event: a failed or empty FSKit listing isn't.
    public static func isSettled(_ state: FinderExtensionState) -> Bool {
        switch state {
        case .failed, .notDiscovered, .unchecked: return false
        case .enabled, .disabled, .ambiguous: return true
        }
    }
}

/// The macOS 15 discovery (MacOS15ExtensionDiscovery.modules) spawns /usr/bin/pluginkit. Where the extension sits
/// changes only on install, update or registration, so the app runs pluginkit once and afterwards only re-reads the
/// enabled list, until something says the listing may have changed (`invalidate`).
public struct MacOS15DiscoveryCache: Equatable, Sendable {
    public private(set) var modules: [FinderExtensionModule]?

    public init(modules: [FinderExtensionModule]? = nil) { self.modules = modules }

    /// The cached listing with today's enabled state, or nil when pluginkit has to run: nothing cached, or the last
    /// listing didn't find exactly this app's one copy (not listed yet, another copy, several copies), which only
    /// pluginkit can settle.
    public func reuse(enabled: Bool, expectedPath: String) -> [FinderExtensionModule]? {
        guard let modules, modules.count == 1, modules[0].path == expectedPath else { return nil }
        return modules.map { FinderExtensionModule(bundleIdentifier: $0.bundleIdentifier, path: $0.path, isEnabled: enabled) }
    }

    public mutating func store(_ modules: [FinderExtensionModule]) { self.modules = modules }
    public mutating func invalidate() { modules = nil }
}

#if os(macOS)
/// Watches one directory for entries that are added, removed or replaced. A file written atomically (a temporary file
/// renamed over it, as FSKit writes `enabledModules.plist`) changes the directory, not the old file's vnode, so the
/// directory is what is watched. Events closer together than `debounce` are delivered once, after the last of them, so
/// the change is read when the rename has finished. While the directory doesn't exist yet its parent is watched, and
/// the watch moves down once it appears. Nothing is polled; an idle watch costs one file descriptor.
public final class DirectoryChangeWatcher: @unchecked Sendable {
    public let directory: URL
    private let queue: DispatchQueue
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var watchingParent = false
    private var pending: DispatchWorkItem?
    private var cancelled = false

    /// Starts watching at once. `onChange` runs on `queue`.
    public init(directory: URL, queue: DispatchQueue = .main, debounce: TimeInterval = 0.5,
                onChange: @escaping @Sendable () -> Void) {
        self.directory = directory.standardizedFileURL
        self.queue = queue
        self.debounce = debounce
        self.onChange = onChange
        queue.async { self.arm() }
    }

    /// True while a directory (the target or its parent) is watched.
    public var isWatching: Bool { queue.sync { source != nil } }
    /// True while only the parent is watched, because the directory doesn't exist yet.
    public var isWatchingParent: Bool { queue.sync { source != nil && watchingParent } }

    public func cancel() {
        queue.async {
            self.cancelled = true
            self.pending?.cancel(); self.pending = nil
            self.source?.cancel(); self.source = nil
        }
    }

    deinit { source?.cancel() }

    private func arm() {
        guard !cancelled else { return }
        source?.cancel(); source = nil
        if open(directory.path, parent: false) { return }
        _ = open(directory.deletingLastPathComponent().path, parent: true)
    }

    private func open(_ path: String, parent: Bool) -> Bool {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link, .extend, .attrib, .revoke], queue: queue)
        source.setEventHandler { [weak self] in self?.received(source.data) }
        source.setCancelHandler { Darwin.close(descriptor) }
        self.source = source
        watchingParent = parent
        source.resume()
        return true
    }

    private func received(_ event: DispatchSource.FileSystemEvent) {
        guard !cancelled else { return }
        // The watched directory itself went away or moved (or, for the parent, the directory may have appeared):
        // watch again from scratch once things settle.
        let rearm = watchingParent || !event.isDisjoint(with: [.delete, .rename, .revoke])
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.cancelled else { return }
            self.pending = nil
            if rearm { self.arm() }
            // While only the parent is watched, an unrelated sibling changed: nothing to report.
            if rearm, self.watchingParent { return }
            self.onChange()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}
#endif

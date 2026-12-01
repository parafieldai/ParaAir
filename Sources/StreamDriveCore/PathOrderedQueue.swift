import Foundation

/// Runs a mounted drive's file operations on a small pool of threads while keeping their order where it matters. An
/// operation waits for every earlier one whose scope overlaps its own when either of them changes something;
/// operations with separate scopes, and reads, run at the same time. So a lookup in one folder doesn't wait for a
/// rename's request to storage in another, while a write still follows the create before it and a rename waits for
/// what was asked of the folder before it.
///
/// Scopes (Access):
/// - `.change` covers a path and everything beneath it (a rename or removal moves or removes the whole subtree).
/// - `.read` and `.changeItem` cover one item: the path itself and, for a folder, the names directly in it. A listing
///   of a folder is ordered against changes to the folder, to a folder above it and to its direct children, but not
///   against a write three folders down, so a Finder refresh of "/" no longer waits for every write on the drive.
///
/// An operation's paths are worked out when it is considered for starting, not when it is queued: a rename that ran
/// before it may have moved its items. They are worked out again only after a `.change` has finished (the only kind
/// that may move paths), not on every pass. Once an operation starts, its paths stay claimed until it returns, so no
/// rename that touches them can start meanwhile. A `.change` at "/" is a barrier.
public final class PathOrderedQueue: @unchecked Sendable {
    public enum Access: Sendable {
        /// Reads the item at each path (for a folder, its listing).
        case read
        /// Changes each path and may change or move everything beneath it (rename, removal); may move paths.
        case change
        /// Changes only the item at each path (a write, a create, attributes, a close); never moves paths.
        case changeItem
        var changes: Bool { self != .read }
        var subtree: Bool { self == .change }
    }
    private final class Operation {
        let access: Access
        let paths: () -> [String]
        let work: () -> Void
        /// Paths worked out at `epoch`; reused until a `.change` finishes.
        var cached: [String] = []
        var cachedEpoch: UInt64?
        var claimed: [String] = []
        init(access: Access, paths: @escaping () -> [String], work: @escaping () -> Void) {
            self.access = access; self.paths = paths; self.work = work
        }
    }
    private let lock = NSLock()
    private var waiting: [Operation] = []
    private var running: [Operation] = []
    private var runningClaims = Claims()
    /// Bumped when a `.change` finishes: waiting operations work out their paths again.
    private var epoch: UInt64 = 0
    private let width: Int
    private let pool: DispatchQueue
    /// How many times a waiting operation's paths were worked out; for tests.
    private var pathEvaluations = 0

    /// `width`: how many operations run at once.
    public init(label: String, width: Int = 8, qos: DispatchQoS = .userInitiated) {
        self.width = max(1, width)
        pool = DispatchQueue(label: label, qos: qos, attributes: .concurrent)
    }

    /// Queues `work`, which reads or changes `paths` (canonical drive paths; empty: none). `paths` is called with this
    /// queue's lock held, so it must not queue anything itself.
    public func async(_ access: Access, paths: @escaping () -> [String], _ work: @escaping () -> Void) {
        let operation = Operation(access: access, paths: paths, work: work)
        let ready = lock.withLock { () -> [Operation] in waiting.append(operation); return startable() }
        ready.forEach(start)
    }

    /// Operations queued or running; for tests.
    public var pending: Int { lock.withLock { waiting.count + running.count } }
    /// How many times paths were worked out so far; for tests.
    var evaluations: Int { lock.withLock { pathEvaluations } }

    /// Under `lock`: moves every waiting operation that may start now to `running`, oldest first. One that has to wait
    /// keeps everything after it that overlaps it waiting too, so order holds among them. Each check costs the depth
    /// of its paths, not the number of operations queued.
    private func startable() -> [Operation] {
        var started: [Operation] = []
        var ahead = Claims()
        var index = 0
        while index < waiting.count, running.count < width {
            let operation = waiting[index]
            if operation.cachedEpoch != epoch {
                operation.cached = operation.paths(); operation.cachedEpoch = epoch; pathEvaluations += 1
            }
            let paths = operation.cached
            if runningClaims.conflicts(paths, operation.access) || ahead.conflicts(paths, operation.access) {
                ahead.add(paths, operation.access); index += 1
            } else {
                operation.claimed = paths
                runningClaims.add(paths, operation.access)
                waiting.remove(at: index); running.append(operation); started.append(operation)
            }
        }
        return started
    }
    private func start(_ operation: Operation) {
        pool.async { [self] in
            operation.work()
            let ready = lock.withLock { () -> [Operation] in
                running.removeAll { $0 === operation }
                runningClaims.remove(operation.claimed, operation.access)
                if operation.access == .change { epoch &+= 1 }
                return startable()
            }
            ready.forEach(start)
        }
    }

    /// Whether two operations must keep their order. Same rules as `Claims`, for one pair.
    static func conflict(_ a: [String], _ accessA: Access, _ b: [String], _ accessB: Access) -> Bool {
        var claims = Claims()
        claims.add(b, accessB)
        return claims.conflicts(a, accessA)
    }
    /// Equal, or one inside the other.
    public static func related(_ a: String, _ b: String) -> Bool {
        a == b || a == "/" || b == "/" || b.hasPrefix(a + "/") || a.hasPrefix(b + "/")
    }
    static func parent(_ path: String) -> String? {
        guard path != "/" else { return nil }
        guard let slash = path.lastIndex(of: "/"), slash > path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    /// Claimed paths by scope, indexed so that a conflict check walks a path's ancestors instead of every claim.
    struct Claims {
        /// Per kind of claim: how many claims sit at each path, strictly beneath each folder, and directly in each folder.
        private struct Index {
            var at: [String: Int] = [:], beneath: [String: Int] = [:], inFolder: [String: Int] = [:]
            var isEmpty: Bool { at.isEmpty }
            mutating func add(_ path: String, _ delta: Int) {
                Self.bump(&at, path, delta)
                guard let up = PathOrderedQueue.parent(path) else { return }
                Self.bump(&inFolder, up, delta)
                var folder: String? = up
                while let current = folder { Self.bump(&beneath, current, delta); folder = PathOrderedQueue.parent(current) }
            }
            private static func bump(_ map: inout [String: Int], _ key: String, _ delta: Int) {
                let value = (map[key] ?? 0) + delta
                map[key] = value > 0 ? value : nil
            }
            func at(_ path: String) -> Bool { at[path] != nil }
            func beneath(_ path: String) -> Bool { beneath[path] != nil }
            func inFolder(_ path: String) -> Bool { inFolder[path] != nil }
            /// A claim at `path` or a folder above it.
            func atOrAbove(_ path: String) -> Bool {
                var current: String? = path
                while let value = current { if at[value] != nil { return true }; current = PathOrderedQueue.parent(value) }
                return false
            }
        }
        /// `.change` claims (subtrees), and item claims that change and that read.
        private var subtrees = Index(), changedItems = Index(), readItems = Index()

        mutating func add(_ paths: [String], _ access: Access) { update(paths, access, 1) }
        mutating func remove(_ paths: [String], _ access: Access) { update(paths, access, -1) }
        private mutating func update(_ paths: [String], _ access: Access, _ delta: Int) {
            for path in paths {
                switch access {
                case .change: subtrees.add(path, delta)
                case .changeItem: changedItems.add(path, delta)
                case .read: readItems.add(path, delta)
                }
            }
        }
        func conflicts(_ paths: [String], _ access: Access) -> Bool {
            paths.contains { conflicts($0, access) }
        }
        private func conflicts(_ path: String, _ access: Access) -> Bool {
            let up = PathOrderedQueue.parent(path)
            // A subtree claimed at the path, above it, or (for an item) directly in it covers the item.
            func againstSubtrees() -> Bool {
                guard !subtrees.isEmpty else { return false }
                if subtrees.atOrAbove(path) { return true }
                return access.subtree ? subtrees.beneath(path) : subtrees.inFolder(path)
            }
            // An item claim overlaps a subtree at or above it, the same item, its folder, or a name directly in it.
            func againstItems(_ items: Index) -> Bool {
                guard !items.isEmpty else { return false }
                if access.subtree { return items.at(path) || items.beneath(path) || up.map(items.at) == true }
                return items.at(path) || items.inFolder(path) || up.map(items.at) == true
            }
            if access.changes { return againstSubtrees() || againstItems(changedItems) || againstItems(readItems) }
            return againstSubtrees() || againstItems(changedItems)
        }
    }
}

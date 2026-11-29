import Foundation

/// Runs a mounted drive's file operations on a small pool of threads while keeping their order where it matters. An
/// operation waits for every earlier one whose paths are related to its own (the same path, or one inside the other)
/// when either of them changes something; operations on unrelated paths, and reads of the same paths, run at the same
/// time. So a lookup in one folder doesn't wait for a rename's request to storage in another, while a write still
/// follows the create before it and a rename waits for what was asked of the folder before it.
///
/// An operation's paths are worked out when it is considered for starting, not when it is queued: a rename that ran
/// before it may have moved its items. Once it starts, they stay claimed until it returns, so no rename that touches
/// them can start meanwhile. "/" relates to every path: a change at "/" is a barrier.
public final class PathOrderedQueue: @unchecked Sendable {
    public enum Access: Sendable { case read, change }
    private final class Operation {
        let access: Access
        let paths: () -> [String]
        let work: () -> Void
        var claimed: [String] = []
        init(access: Access, paths: @escaping () -> [String], work: @escaping () -> Void) {
            self.access = access; self.paths = paths; self.work = work
        }
    }
    private let lock = NSLock()
    private var waiting: [Operation] = []
    private var running: [Operation] = []
    private let width: Int
    private let pool: DispatchQueue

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

    /// Under `lock`: moves every waiting operation that may start now to `running`, oldest first. One that has to wait
    /// keeps everything related after it waiting too (when either changes something), so order holds among them.
    private func startable() -> [Operation] {
        var started: [Operation] = []
        var ahead: [(paths: [String], access: Access)] = []
        var index = 0
        while index < waiting.count, running.count < width {
            let operation = waiting[index]
            let paths = operation.paths()
            let blocked = running.contains { Self.conflict(paths, operation.access, $0.claimed, $0.access) }
                || ahead.contains { Self.conflict(paths, operation.access, $0.paths, $0.access) }
            if blocked {
                ahead.append((paths, operation.access)); index += 1
            } else {
                operation.claimed = paths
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
                return startable()
            }
            ready.forEach(start)
        }
    }
    static func conflict(_ a: [String], _ accessA: Access, _ b: [String], _ accessB: Access) -> Bool {
        guard accessA == .change || accessB == .change else { return false }
        return a.contains { x in b.contains { y in related(x, y) } }
    }
    /// Equal, or one inside the other.
    public static func related(_ a: String, _ b: String) -> Bool {
        a == b || a == "/" || b == "/" || b.hasPrefix(a + "/") || a.hasPrefix(b + "/")
    }
}

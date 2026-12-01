import XCTest
@testable import StreamDriveCore

final class PathOrderedQueueTests: XCTestCase {
    /// Records the order things happened in, from any thread.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }
    private func held() -> (entered: DispatchSemaphore, release: DispatchSemaphore) { (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)) }
    private func waitIdle(_ queue: PathOrderedQueue, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while queue.pending > 0, Date() < deadline { usleep(1_000) }
        XCTAssertEqual(queue.pending, 0, "the queue didn't drain", file: file, line: line)
    }

    func testRelatedPaths() {
        XCTAssertTrue(PathOrderedQueue.related("/a", "/a"))
        XCTAssertTrue(PathOrderedQueue.related("/a", "/a/b"))
        XCTAssertTrue(PathOrderedQueue.related("/a/b", "/a"))
        XCTAssertTrue(PathOrderedQueue.related("/", "/x"))
        XCTAssertFalse(PathOrderedQueue.related("/a", "/ab"))
        XCTAssertFalse(PathOrderedQueue.related("/a/b", "/a/c"))
    }

    /// A change held in one folder (a rename waiting for storage) doesn't hold up work elsewhere, nor reads of other paths.
    func testUnrelatedOperationsRunWhileAChangeIsHeld() {
        let queue = PathOrderedQueue(label: "test"), log = Log(), rename = held()
        queue.async(.change, paths: { ["/a", "/b"] }) { rename.entered.signal(); _ = rename.release.wait(timeout: .now() + 5); log.add("rename") }
        XCTAssertEqual(rename.entered.wait(timeout: .now() + 5), .success)
        let others = DispatchGroup()
        for path in ["/c", "/d/x", "/ab"] {
            others.enter()
            queue.async(.change, paths: { [path] }) { log.add(path); others.leave() }
        }
        XCTAssertEqual(others.wait(timeout: .now() + 5), .success, "unrelated changes waited for a held rename")
        rename.release.signal()
        waitIdle(queue)
        XCTAssertEqual(log.all.last, "rename")
    }

    /// Operations on related paths keep the order they were queued in, when either changes something; reads of the same
    /// path run together.
    func testRelatedOperationsKeepTheirOrder() {
        let queue = PathOrderedQueue(label: "test"), log = Log(), first = held()
        queue.async(.change, paths: { ["/d"] }) { first.entered.signal(); _ = first.release.wait(timeout: .now() + 5); log.add("rename /d") }
        XCTAssertEqual(first.entered.wait(timeout: .now() + 5), .success)
        queue.async(.read, paths: { ["/d/x"] }) { log.add("lookup /d/x") }
        queue.async(.change, paths: { ["/d/x"] }) { log.add("write /d/x") }
        queue.async(.read, paths: { ["/d"] }) { log.add("list /d") }
        usleep(100_000)
        XCTAssertEqual(log.all, [], "an operation inside a folder being changed started early")
        first.release.signal()
        waitIdle(queue)
        XCTAssertEqual(log.all, ["rename /d", "lookup /d/x", "write /d/x", "list /d"])

        // Two reads of one path run at the same time.
        let reading = held(), second = DispatchSemaphore(value: 0)
        queue.async(.read, paths: { ["/r"] }) { reading.entered.signal(); _ = reading.release.wait(timeout: .now() + 5) }
        XCTAssertEqual(reading.entered.wait(timeout: .now() + 5), .success)
        queue.async(.read, paths: { ["/r"] }) { second.signal() }
        XCTAssertEqual(second.wait(timeout: .now() + 5), .success, "a read waited for another read")
        reading.release.signal()
        waitIdle(queue)
    }

    /// A later read doesn't overtake an earlier change that is itself waiting.
    func testAWaitingChangeKeepsLaterReadsBehindIt() {
        let queue = PathOrderedQueue(label: "test"), log = Log(), reading = held()
        queue.async(.read, paths: { ["/f"] }) { reading.entered.signal(); _ = reading.release.wait(timeout: .now() + 5); log.add("read 1") }
        XCTAssertEqual(reading.entered.wait(timeout: .now() + 5), .success)
        queue.async(.change, paths: { ["/f"] }) { log.add("write") }
        queue.async(.read, paths: { ["/f"] }) { log.add("read 2") }
        usleep(100_000)
        XCTAssertEqual(log.all, [])
        reading.release.signal()
        waitIdle(queue)
        XCTAssertEqual(log.all, ["read 1", "write", "read 2"])
    }

    /// Paths are worked out when an operation may start: one queued behind a rename of its folder claims the new path,
    /// so a change at the old path no longer waits for it.
    func testPathsAreWorkedOutWhenAnOperationStarts() {
        let queue = PathOrderedQueue(label: "test"), log = Log(), rename = held(), write = held()
        let lock = NSLock()
        var folder = "/old"
        queue.async(.change, paths: { ["/old", "/new"] }) {
            rename.entered.signal(); _ = rename.release.wait(timeout: .now() + 5)
            lock.withLock { folder = "/new" }; log.add("rename")
        }
        XCTAssertEqual(rename.entered.wait(timeout: .now() + 5), .success)
        queue.async(.change, paths: { [lock.withLock { folder } + "/x"] }) {
            log.add("write " + lock.withLock { folder } + "/x"); write.entered.signal(); _ = write.release.wait(timeout: .now() + 5)
        }
        rename.release.signal()
        XCTAssertEqual(write.entered.wait(timeout: .now() + 5), .success)
        let unrelated = DispatchSemaphore(value: 0)
        queue.async(.change, paths: { ["/old/x"] }) { log.add("create /old/x"); unrelated.signal() }
        XCTAssertEqual(unrelated.wait(timeout: .now() + 5), .success, "a change at the old path waited for the moved write")
        write.release.signal()
        waitIdle(queue)
        XCTAssertEqual(log.all, ["rename", "write /new/x", "create /old/x"])
    }

    /// A change at "/" waits for everything before it and holds everything after it; at most `width` run at once.
    func testABarrierAndTheWidth() {
        let queue = PathOrderedQueue(label: "test", width: 2), log = Log(), gate = DispatchSemaphore(value: 0)
        let running = NSLock()
        var now = 0, most = 0
        for index in 0..<4 {
            queue.async(.change, paths: { ["/f\(index)"] }) {
                running.withLock { now += 1; most = max(most, now) }
                _ = gate.wait(timeout: .now() + 5)
                running.withLock { now -= 1 }
                log.add("f\(index)")
            }
        }
        queue.async(.change, paths: { ["/"] }) { log.add("sync") }
        queue.async(.read, paths: { ["/z"] }) { log.add("after") }
        for _ in 0..<4 { usleep(50_000); gate.signal() }
        waitIdle(queue)
        XCTAssertEqual(most, 2)
        XCTAssertEqual(Array(log.all.suffix(2)), ["sync", "after"])
    }

    // MARK: Scopes and cost (2026-12-01 audit B5)

    /// A listing of "/" (a Finder refresh) doesn't wait for a write deep in the drive, nor does closing a folder; a
    /// listing still waits for a change to a name directly in it, and a rename still waits for a listing of its folder.
    func testAListingWaitsOnlyForItsOwnNames() {
        let queue = PathOrderedQueue(label: "test"), log = Log(), write = held()
        queue.async(.changeItem, paths: { ["/a/b/x"] }) { write.entered.signal(); _ = write.release.wait(timeout: .now() + 5); log.add("write") }
        XCTAssertEqual(write.entered.wait(timeout: .now() + 5), .success)
        let free = DispatchGroup()
        for (access, path) in [(PathOrderedQueue.Access.read, "/"), (.read, "/a"), (.changeItem, "/a"), (.changeItem, "/"), (.read, "/a/b/y")] {
            free.enter()
            queue.async(access, paths: { [path] }) { log.add("\(path)"); free.leave() }
        }
        XCTAssertEqual(free.wait(timeout: .now() + 5), .success, "a listing or close above a held write waited for it")
        queue.async(.read, paths: { ["/a/b"] }) { log.add("list /a/b") }
        queue.async(.read, paths: { ["/a/b/x"] }) { log.add("stat /a/b/x") }
        usleep(100_000)
        XCTAssertFalse(log.all.contains("list /a/b"), "a listing overtook a write to a name in it")
        XCTAssertFalse(log.all.contains("stat /a/b/x"))
        write.release.signal()
        waitIdle(queue)
        let order = log.all
        XCTAssertEqual(Set(order.suffix(2)), ["list /a/b", "stat /a/b/x"])
        XCTAssertEqual(order.dropLast(2).last, "write")

        // A rename of a folder waits for a listing of the folder it is in, and holds a later listing of it.
        let listing = held()
        queue.async(.read, paths: { ["/"] }) { listing.entered.signal(); _ = listing.release.wait(timeout: .now() + 5); log.add("list / again") }
        XCTAssertEqual(listing.entered.wait(timeout: .now() + 5), .success)
        queue.async(.change, paths: { ["/a", "/c"] }) { log.add("rename /a") }
        queue.async(.read, paths: { ["/"] }) { log.add("list / last") }
        usleep(100_000)
        XCTAssertFalse(log.all.contains("rename /a"))
        listing.release.signal()
        waitIdle(queue)
        XCTAssertEqual(Array(log.all.suffix(3)), ["list / again", "rename /a", "list / last"])
    }

    /// Waiting work's paths are worked out again only after a `.change` finishes, not on every pass: queueing N
    /// operations behind a barrier and draining them costs about 2N evaluations, not N².
    func testWaitingPathsAreNotWorkedOutOnEveryPass() {
        let queue = PathOrderedQueue(label: "test", width: 4), barrier = held(), count = 300
        queue.async(.change, paths: { ["/"] }) { barrier.entered.signal(); _ = barrier.release.wait(timeout: .now() + 5) }
        XCTAssertEqual(barrier.entered.wait(timeout: .now() + 5), .success)
        for index in 0..<count {
            queue.async(index % 3 == 0 ? .changeItem : .read, paths: { ["/f\(index % 50)/g\(index)"] }) { usleep(100) }
        }
        barrier.release.signal()
        waitIdle(queue)
        XCTAssertLessThanOrEqual(queue.evaluations, 2 * count + 2)
    }

    /// The indexed conflict check agrees with the scope rules, pair by pair, on paths around "/", nested folders and
    /// look-alike names.
    func testConflictsMatchTheScopeRules() {
        let paths = ["/", "/a", "/a/b", "/a/b/c", "/a/b/c/d", "/ab", "/a/bc", "/x", "/x/y"]
        let accesses: [PathOrderedQueue.Access] = [.read, .change, .changeItem]
        func parent(_ path: String) -> String? { PathOrderedQueue.parent(path) }
        func within(_ path: String, _ folder: String) -> Bool { folder == "/" || path == folder || path.hasPrefix(folder + "/") }
        // What each access covers: a subtree, or an item with the names directly in it.
        func overlaps(_ a: String, _ accessA: PathOrderedQueue.Access, _ b: String, _ accessB: PathOrderedQueue.Access) -> Bool {
            guard accessA != .read || accessB != .read else { return false }
            switch (accessA == .change, accessB == .change) {
            case (true, true): return PathOrderedQueue.related(a, b)
            case (true, false): return within(b, a) || parent(a) == b
            case (false, true): return within(a, b) || parent(b) == a
            case (false, false): return a == b || parent(a) == b || parent(b) == a
            }
        }
        for a in paths { for b in paths { for accessA in accesses { for accessB in accesses {
            XCTAssertEqual(PathOrderedQueue.conflict([a], accessA, [b], accessB), overlaps(a, accessA, b, accessB),
                           "\(accessA) \(a) vs \(accessB) \(b)")
        } } } }
    }
}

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
}

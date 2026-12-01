import XCTest
@testable import StreamDriveCore

/// The change budget shared by every process and drive of one account (2026-12-01 audit B2, B3).
final class ChangeBudgetTests: XCTestCase {
    private var work: URL!
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 1_000_000_000_000
        var now: UInt64 { lock.withLock { value } }
        func advance(_ seconds: Double) { lock.withLock { value += UInt64(seconds * 1e9) } }
        func set(_ uptime: UInt64) { lock.withLock { value = uptime } }
    }
    private let minute: UInt64 = 60_000_000_000

    override func setUpWithError() throws {
        work = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".runtime/tests/" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: work) }

    private func pair() throws -> (ChangeBudget, ChangeBudget, Clock) {
        let clock = Clock()
        let one = try ChangeBudget(directory: work, key: "acct"), two = try ChangeBudget(directory: work, key: "acct")
        one.uptime = { clock.now }; two.uptime = { clock.now }
        return (one, two, clock)
    }

    /// Two holders of one file (two processes) see each other's changes; the window frees them a minute later.
    func testHoldersOfOneFileShareTheWindow() throws {
        let (one, two, clock) = try pair()
        guard case .reserved(let first) = one.reserve(4, limit: 6, window: minute) else { return XCTFail("nothing reserved") }
        if case .reserved = two.reserve(4, limit: 6, window: minute) { XCTFail("the second holder ignored the first's reservation") }
        two.note(1, window: minute)
        XCTAssertEqual(one.used(window: minute), 5)
        one.finish(first, count: 4, window: minute)
        clock.advance(30)
        guard case .wait(let wait) = two.reserve(2, limit: 6, window: minute) else { return XCTFail("over the limit") }
        XCTAssertEqual(Double(wait) / 1e9, 30, accuracy: 0.01, "not told when the finished changes leave the window")
        clock.advance(31)
        if case .wait = two.reserve(6, limit: 6, window: minute) { XCTFail("the window didn't move") }
    }

    /// A refund frees only its own reservation; one left by a process that is gone stops counting.
    func testRefundsAndReservationsOfEndedProcesses() throws {
        let (one, two, _) = try pair()
        guard case .reserved(let a) = one.reserve(2, limit: 4, window: minute),
              case .reserved = two.reserve(2, limit: 4, window: minute) else { return XCTFail("nothing reserved") }
        one.refund(a, window: minute)
        XCTAssertEqual(two.used(window: minute), 2)
        // A reservation by a process that no longer runs.
        let file = work.appendingPathComponent("acct.json")
        var state = try JSONDecoder().decode(ChangeBudget.State.self, from: Data(contentsOf: file))
        state.entries.append(.init(id: UUID(), pid: Int32.max - 7, at: one.uptime(), count: 2, inFlight: true))
        try JSONEncoder().encode(state).write(to: file)
        XCTAssertEqual(one.used(window: minute), 2, "a gone process's reservation still counted")
    }

    /// A pause set by one holder holds back the other's reservations for as long as asked, at most 15 minutes; a
    /// restart of the computer (uptime going back) forgets it.
    func testAPauseIsSharedAndBounded() throws {
        let (one, two, clock) = try pair()
        one.pause(40_000_000_000, window: minute)
        XCTAssertEqual(two.reserve(1, limit: 10, window: minute), .paused(40_000_000_000))
        one.pause(1_000_000_000, window: minute)
        XCTAssertEqual(two.pausedFor(window: minute), 40_000_000_000, "a shorter pause cut a longer one")
        clock.advance(40)
        XCTAssertNil(two.pausedFor(window: minute))
        one.pause(10 * 3600 * 1_000_000_000, window: minute)
        XCTAssertEqual(two.pausedFor(window: minute), ChangeBudget.longestPause)
        clock.set(5_000_000_000)
        XCTAssertNil(two.pausedFor(window: minute), "a pause from before a restart held")
    }

    /// While another process holds the file past the lock timeout, nothing is read or written: no budget for the moment
    /// and changes go unrecorded, rather than overwriting that process's reservations.
    func testABusyFileIsNeverWrittenWithoutTheLock() throws {
        let (one, _, _) = try pair()
        one.lockTimeout = 0.05
        guard case .reserved = one.reserve(2, limit: 6, window: minute) else { return XCTFail("nothing reserved") }
        let file = work.appendingPathComponent("acct.json"), before = try Data(contentsOf: file)
        let holder = try StateLock(work.appendingPathComponent("acct.lock"))
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? holder.withLock { held.signal(); _ = release.wait(timeout: .now() + 10) }
            done.signal()
        }
        XCTAssertEqual(held.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(one.reserve(1, limit: 6, window: minute), .wait(100_000_000))
        one.note(3, window: minute); one.pause(5_000_000_000, window: minute)
        XCTAssertEqual(try Data(contentsOf: file), before, "the budget file was written without its lock")
        release.signal(); _ = done.wait(timeout: .now() + 5)
        XCTAssertEqual(one.used(window: minute), 2)
        XCTAssertNil(one.pausedFor(window: minute))
    }

    /// Keys become safe file names; anything unusual is hashed.
    func testFileNames() {
        XCTAssertEqual(ChangeBudget.fileName("acct_1-A"), "acct_1-A")
        XCTAssertTrue(ChangeBudget.fileName("../x").hasPrefix("h"))
        XCTAssertEqual(ChangeBudget.fileName("a/b"), ChangeBudget.fileName("a/b"))
        XCTAssertNotEqual(ChangeBudget.fileName("a/b"), ChangeBudget.fileName("a/c"))
    }
}

import XCTest
import Darwin
@testable import StreamDriveCore

/// Local fixture storage with injected failures. State is locked because uploads,
/// writers and background flushes call it from several threads.
private final class ObservedBackend: StorageBackend, @unchecked Sendable {
    let base: LocalDirectoryBackend
    private struct Values {
        var readBytes = 0
        var ranges: [(Int64, Int)] = []
        var reads: [(path: String, offset: Int64)] = []
        var offline = false
        var offlineSendsNothing = false
        var failAfterCommit = false
        var lostReplyErrno = ECONNRESET
        var failBeforeCommit = false
        var failNotDispatched: Int32?
        var failNotDispatchedPath: String?
        var failNotDispatchedError: DriveError?
        var failAbsent: Int32?
        var statusUnknown = false
        var loseMoveReply = false
        var commits = 0
        var committedPaths: [String] = []
        var statusCalls = 0
        var stats = 0
        var lists = 0
        var capacity: VolumeCapacity?
        var onCommit: (() -> Void)?
        var onCommitOf: ((String) -> Void)?
        var onList: ((String) -> Void)?
    }
    private let lock = NSLock()
    private var values = Values()
    private func with<T>(_ body: (inout Values) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&values) }
    var readBytes: Int { with { $0.readBytes } }
    /// Blocks read from storage at `path`, as block indexes of `size` bytes.
    func fetchedBlocks(_ path: String, size: Int64 = 4096) -> [Int64] { with { $0.reads.filter { $0.path == path }.map { $0.offset / size } } }
    var commits: Int { with { $0.commits } }
    var committedPaths: [String] { with { $0.committedPaths } }
    var statusCalls: Int { with { $0.statusCalls } }
    var stats: Int { with { $0.stats } }
    var lists: Int { with { $0.lists } }
    var offline: Bool { get { with { $0.offline } } set { with { $0.offline = newValue } } }
    /// Offline failures report that nothing was sent (`.attemptNotDispatched`), as ParaAir Cloud's transport does for
    /// no network; otherwise they leave the outcome unknown.
    var offlineSendsNothing: Bool { get { with { $0.offlineSendsNothing } } set { with { $0.offlineSendsNothing = newValue } } }
    var failAfterCommit: Bool { get { with { $0.failAfterCommit } } set { with { $0.failAfterCommit = newValue } } }
    /// The errno of the injected lost reply.
    var lostReplyErrno: Int32 { get { with { $0.lostReplyErrno } } set { with { $0.lostReplyErrno = newValue } } }
    var failBeforeCommit: Bool { get { with { $0.failBeforeCommit } } set { with { $0.failBeforeCommit = newValue } } }
    /// Rejects commits before anything is sent, like a failed sign-in or no network.
    var failNotDispatched: Int32? { get { with { $0.failNotDispatched } } set { with { $0.failNotDispatched = newValue } } }
    /// Limits `failNotDispatched` to commits of this path.
    var failNotDispatchedPath: String? { get { with { $0.failNotDispatchedPath } } set { with { $0.failNotDispatchedPath = newValue } } }
    /// Rejects commits with this error (not dispatched), such as EAGAIN with a Retry-After.
    var failNotDispatchedError: DriveError? { get { with { $0.failNotDispatchedError } } set { with { $0.failNotDispatchedError = newValue } } }
    /// Rejects commits with a fenced error, like quota_exceeded or parent_not_found.
    var failAbsent: Int32? { get { with { $0.failAbsent } } set { with { $0.failAbsent = newValue } } }
    var statusUnknown: Bool { get { with { $0.statusUnknown } } set { with { $0.statusUnknown = newValue } } }
    /// The next rename happens in storage, but its answer is lost.
    var loseMoveReply: Bool { get { with { $0.loseMoveReply } } set { with { $0.loseMoveReply = newValue } } }
    var capacityValue: VolumeCapacity? { get { with { $0.capacity } } set { with { $0.capacity = newValue } } }
    var onCommit: (() -> Void)? { get { with { $0.onCommit } } set { with { $0.onCommit = newValue } } }
    var onCommitOf: ((String) -> Void)? { get { with { $0.onCommitOf } } set { with { $0.onCommitOf = newValue } } }
    /// Runs inside list, after storage answered and before the engine records the result.
    var onList: ((String) -> Void)? { get { with { $0.onList } } set { with { $0.onList = newValue } } }
    init(_ root: URL) throws { base = try LocalDirectoryBackend(root: root) }
    func available() throws {
        let (down, unsent) = with { ($0.offline, $0.offlineSendsNothing) }
        if down { throw DriveError(ENETDOWN, "Fixture offline", disposition: unsent ? .attemptNotDispatched : .ambiguous) }
    }
    func stat(_ p: String) throws -> FileEntry { with { $0.stats += 1 }; try available(); return try base.stat(p) }
    func list(_ p: String) throws -> [FileEntry] {
        with { $0.lists += 1 }; try available()
        let entries = try base.list(p)
        if let hook = onList { onList = nil; hook(p) }
        return entries
    }
    func read(_ p: String, offset: Int64, length: Int) throws -> Data {
        try available(); let bytes = try base.read(p, offset: offset, length: length)
        with { $0.readBytes += bytes.count; $0.ranges.append((offset, length)); $0.reads.append((p, offset)) }; return bytes
    }
    func commit(_ c: FileCommit) throws -> FileEntry {
        with { $0.commits += 1 }
        do { try available() } catch let error as DriveError { throw error.with(.attemptNotDispatched) }
        let injected = with { $0 }
        injected.onCommit?()
        injected.onCommitOf?(c.path)
        if let code = injected.failNotDispatched, injected.failNotDispatchedPath.map({ $0 == c.path }) ?? true { throw DriveError(code, "Injected rejection before dispatch", disposition: .attemptNotDispatched) }
        if let error = injected.failNotDispatchedError { throw error }
        if let code = injected.failAbsent { throw DriveError(code, "Injected fenced rejection", disposition: .transactionAbsent) }
        if injected.failBeforeCommit { throw DriveError(EIO, "Injected before publication") }
        let result = try base.commit(c)
        with { $0.committedPaths.append(c.path) }
        if with({ values -> Bool in defer { values.failAfterCommit = false }; return values.failAfterCommit }) {
            throw DriveError(lostReplyErrno, "Injected lost reply")
        }
        return result
    }
    func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus {
        with { $0.statusCalls += 1 }
        try available()
        if statusUnknown { return .unknown }
        return try base.commitStatus(transactionID: transactionID, path: path, expectedVersion: expectedVersion)
    }
    func capacity() throws -> VolumeCapacity? { try available(); return try capacityValue ?? base.capacity() }
    func createDirectory(_ p: String) throws -> FileEntry { try available(); return try base.createDirectory(p) }
    func move(_ p: String, to d: String) throws {
        try available(); try base.move(p, to: d)
        if with({ values -> Bool in defer { values.loseMoveReply = false }; return values.loseMoveReply }) {
            throw DriveError(ECONNRESET, "Injected lost reply")
        }
    }
    func remove(_ p: String, directory: Bool) throws { try available(); try base.remove(p, directory: directory) }
}

/// Wraps `ObservedBackend` and holds chosen calls open, to observe the engine while
/// a fetch, refresh, listing or rename is in flight. A gate catches the next
/// matching call only. `.before` holds the call before it runs; `.after` runs it
/// first, so it returns what storage said before the release.
private final class GatedBackend: StorageBackend, @unchecked Sendable {
    enum Operation: String { case stat, list, read, readSnapshot, move, mkdir, remove }
    enum Timing { case before, after }
    final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        fileprivate let timing: Timing, offset: Int64?, failure: DriveError?
        fileprivate init(timing: Timing, offset: Int64?, failure: DriveError?) { self.timing = timing; self.offset = offset; self.failure = failure }
    }
    let base: ObservedBackend
    private let lock = NSLock()
    private var gates: [String: [Gate]] = [:]
    private var snapshots: [String: Int] = [:]
    private var duplicates = false
    init(_ base: ObservedBackend) { self.base = base }
    @discardableResult
    func hold(_ operation: Operation, _ path: String, offset: Int64? = nil, timing: Timing = .before, failing failure: DriveError? = nil) -> Gate {
        let gate = Gate(timing: timing, offset: offset, failure: failure)
        lock.withLock { gates[operation.rawValue + " " + path, default: []].append(gate) }
        return gate
    }
    /// `readSnapshot` calls for `path`, held or not.
    func snapshotReads(_ path: String) -> Int { lock.withLock { snapshots[path] ?? 0 } }
    /// Lists every entry twice, like a backend that pages inconsistently.
    var duplicateListings: Bool { get { lock.withLock { duplicates } } set { lock.withLock { duplicates = newValue } } }
    private func pass<T>(_ operation: Operation, _ path: String, offset: Int64? = nil, _ body: () throws -> T) throws -> T {
        let gate = lock.withLock { () -> Gate? in
            let key = operation.rawValue + " " + path
            guard let index = gates[key]?.firstIndex(where: { $0.offset == nil || $0.offset == offset }) else { return nil }
            return gates[key]?.remove(at: index)
        }
        guard let gate else { return try body() }
        let result = gate.timing == .after ? Result { try body() } : nil
        gate.entered.signal()
        _ = gate.release.wait(timeout: .now() + 10)
        if let failure = gate.failure { throw failure }
        return try result?.get() ?? body()
    }
    func stat(_ path: String) throws -> FileEntry { try pass(.stat, path) { try base.stat(path) } }
    func list(_ path: String) throws -> [FileEntry] {
        try pass(.list, path) { let entries = try base.list(path); return duplicateListings ? entries + entries : entries }
    }
    func read(_ path: String, offset: Int64, length: Int) throws -> Data {
        try pass(.read, path, offset: offset) { try base.read(path, offset: offset, length: length) }
    }
    /// The cancellation scope each `readSnapshot` ran in, by path and offset.
    func scope(_ path: String, offset: Int64) -> ParaAirCloudCancellation? { lock.withLock { scopes[path + "@" + String(offset)] } }
    private var scopes: [String: ParaAirCloudCancellation] = [:]
    func readSnapshot(_ path: String, version: String, offset: Int64, length: Int) throws -> Data {
        lock.withLock { snapshots[path, default: 0] += 1; scopes[path + "@" + String(offset)] = ParaAirCloudCancellation.scoped }
        return try pass(.readSnapshot, path, offset: offset) { try base.readSnapshot(path, version: version, offset: offset, length: length) }
    }
    func move(_ source: String, to destination: String) throws { try pass(.move, source) { try base.move(source, to: destination) } }
    func commit(_ commit: FileCommit) throws -> FileEntry { try base.commit(commit) }
    func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus {
        try base.commitStatus(transactionID: transactionID, path: path, expectedVersion: expectedVersion)
    }
    func capacity() throws -> VolumeCapacity? { try base.capacity() }
    func createDirectory(_ path: String) throws -> FileEntry { try pass(.mkdir, path) { try base.createDirectory(path) } }
    func remove(_ path: String, directory: Bool) throws { try pass(.remove, path) { try base.remove(path, directory: directory) } }
}

/// A settable uptime for ChangeBudget.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000_000
    var now: UInt64 { lock.withLock { value } }
    func advance(seconds: Double) { lock.withLock { value += UInt64(seconds * 1e9) } }
}

/// Runs one engine call on another thread.
private final class Background<T>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcome: Result<T, Error>?
    init(_ body: @escaping () throws -> T) {
        DispatchQueue.global().async { [self] in
            let result = Result { try body() }
            lock.withLock { outcome = result }
            done.signal()
        }
    }
    var finished: Bool { lock.withLock { outcome != nil } }
    func result(timeout: TimeInterval = 10) throws -> T {
        guard done.wait(timeout: .now() + timeout) == .success else { throw DriveError(ETIMEDOUT, "Background call did not finish") }
        done.signal()
        return try lock.withLock { outcome! }.get()
    }
}

/// The persisted journal fields that `UploadRecord` does not expose.
private struct JournalProbe: Decodable {
    var transactionID: String
    var sealed: Bool
    var state: String
    var mayHaveApplied: Bool?
    var failures: Int?
    var nextAttemptAt: Int64?
    struct Tail: Decodable { var size: Int64 }
    var tail: Tail?
}

final class EngineTests: XCTestCase {
    private var work: URL!
    private var remote: URL!
    private var state: URL!
    private var backend: ObservedBackend!
    override func setUpWithError() throws {
        work = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".runtime/tests/" + UUID().uuidString)
        remote = work.appendingPathComponent("remote"); state = work.appendingPathComponent("state")
        backend = try ObservedBackend(remote)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: work) }
    private func engine(cache: Int64 = 8192, journal: Int64 = 1024 * 1024) throws -> Engine {
        try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: cache, minFreeBytes: 0, blockSize: 4096, maxJournalBytes: journal)
    }
    private func seed(_ name: String, _ data: Data) throws { try data.write(to: remote.appendingPathComponent(name)) }
    private func seed(_ data: Data) throws { try seed("file", data) }
    private func remoteData(_ name: String = "file") throws -> Data { try Data(contentsOf: remote.appendingPathComponent(name)) }
    private func journal(_ path: String) throws -> JournalProbe? {
        try Database(state.appendingPathComponent("state.sqlite3")).get("journal", path)
    }
    private func transaction(_ drive: Engine, _ path: String = "/file") throws -> String {
        try XCTUnwrap(drive.uploads().first { $0.path == path }).transactionID
    }
    private func expectError(_ code: Int32, _ action: @autoclosure () throws -> Any, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) { XCTAssertEqual(($0 as? DriveError)?.code, code, file: file, line: line) }
    }
    private func nanoseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }

    func testPendingWritesPreserveAccessTimeAcrossRestart() throws {
        try seed(Data("initial".utf8))
        let times = [timeval(tv_sec: 200000000, tv_usec: 123456), timeval(tv_sec: 400000000, tv_usec: 654321)]
        XCTAssertEqual(times.withUnsafeBufferPointer { Darwin.utimes(remote.appendingPathComponent("file").path, $0.baseAddress) }, 0)
        var drive: Engine? = try engine()
        _ = try drive!.write("/file", offset: 0, data: Data("updated".utf8))
        drive = nil
        let reopened = try engine()
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened.stat("/file"))) as! [String: Any]
        XCTAssertEqual((json["accessedNanoseconds"] as? NSNumber)?.int64Value, 200000000123456000)
        let created = try reopened.create("/new", directory: false)
        let createdJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(created)) as! [String: Any]
        let initialAccess = try XCTUnwrap((createdJSON["accessedNanoseconds"] as? NSNumber)?.int64Value)
        _ = try reopened.write("/new", offset: 0, data: Data("new".utf8))
        let updatedJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened.stat("/new"))) as! [String: Any]
        XCTAssertEqual((updatedJSON["accessedNanoseconds"] as? NSNumber)?.int64Value, initialAccess)
    }

    /// With a listing lifetime (ParaAir Cloud), a folder listing answers again without storage until a change drops it
    /// (this Mac's own change, or one the change feed names) or the lifetime ends. Pending local files still show.
    func testAFreshListingAnswersWithoutStorageUntilAChangeDropsIt() throws {
        try seed("a", Data("a".utf8))
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 8192, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20, tuning: EngineTuning(listingLifetimeNanoseconds: 300_000_000))
        XCTAssertEqual(try drive.list("/").map(\.name), ["a"])
        XCTAssertEqual(try drive.list("/").map(\.name), ["a"])
        XCTAssertEqual(backend.lists, 1, "a fresh listing answers without storage")
        _ = try drive.create("/b", directory: false)
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "b"], "a pending local file shows in a reused listing")
        XCTAssertEqual(backend.lists, 1)
        try seed("c", Data("c".utf8))
        _ = try drive.applyRemoteChanges([ParaAirCloudChange(cursor: 1, change: "write", kind: "file", path: "/c", at: "", author: ParaAirCloudAuthor())])
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "b", "c"], "a change the feed names drops the listing")
        XCTAssertEqual(backend.lists, 2)
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        let published = try backend.stat("/b")
        XCTAssertEqual(try drive.list("/").first { $0.name == "b" }?.version, published.version,
                       "this Mac's own upload goes into the saved listing")
        XCTAssertEqual(backend.lists, 2)
        usleep(350_000)
        _ = try drive.list("/")
        XCTAssertEqual(backend.lists, 3, "after the listing lifetime, storage is asked again")
        let plain = try engine()
        _ = try plain.list("/"); _ = try plain.list("/")
        XCTAssertEqual(backend.lists, 5, "without a listing lifetime (your own storage), every listing asks storage")
    }

    func testAListingInFlightWhileAnotherProcessPublishesIsNotSaved() throws {
        try seed("a", Data("a".utf8))
        let tuning = EngineTuning(listingLifetimeNanoseconds: 60_000_000_000)
        func open() throws -> Engine {
            try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 8192, minFreeBytes: 0, blockSize: 4096,
                       maxJournalBytes: 1 << 20, tuning: tuning)
        }
        // The extension lists "/" while the app (another Engine on the same state) publishes a new file in it.
        let mount = try open(), app = try open()
        backend.onList = { _ in
            do { _ = try app.create("/b", directory: false); XCTAssertTrue(try app.flushUploads().isEmpty) }
            catch { XCTFail("publishing from the other engine failed: \(error)") }
        }
        XCTAssertEqual(try mount.list("/").map(\.name), ["a"], "storage answered before the upload")
        XCTAssertEqual(try mount.list("/").map(\.name), ["a", "b"], "the earlier answer wasn't saved over the upload")
        XCTAssertEqual(backend.lists, 2)
    }
    func testAPinEnumeratesStorageEvenWithAFreshListing() throws {
        try seed("a", Data("a".utf8))
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 1 << 20, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20, tuning: EngineTuning(listingLifetimeNanoseconds: 60_000_000_000))
        XCTAssertEqual(try drive.list("/").map(\.name), ["a"])
        try seed("c", Data("c".utf8)) // added on another Mac; the feed hasn't arrived
        let before = backend.lists
        try drive.pin("/")
        XCTAssertGreaterThan(backend.lists, before, "a pin lists storage rather than the saved listing")
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "c"])
    }

    func testListingIsMetadataOnlyAndDistantReadFetchesOneBlock() throws {
        let file = remote.appendingPathComponent("video")
        let fd = Darwin.open(file.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0); defer { Darwin.close(fd) }
        XCTAssertEqual(Darwin.ftruncate(fd, 128 * 1024 * 1024), 0)
        let drive = try engine()
        XCTAssertEqual(try drive.list("/").map(\.name), ["video"]); XCTAssertEqual(backend.readBytes, 0)
        XCTAssertEqual(try drive.read("/video", offset: 64 * 1024 * 1024 + 7, length: 17), Data(count: 17))
        XCTAssertEqual(backend.readBytes, 4096)
        _ = try drive.read("/video", offset: 64 * 1024 * 1024 + 9, length: 31)
        XCTAssertEqual(backend.readBytes, 4096)
        XCTAssertLessThan(try drive.allocatedLocalBytes("/video"), 128 * 1024 * 1024)
    }
    func testOverlappingWritesSurviveRestartAndPublish() throws {
        try seed(Data("abcdefghij".utf8))
        var drive: Engine? = try engine()
        XCTAssertEqual(try drive!.write("/file", offset: 2, data: Data("XYZ".utf8)), 3)
        XCTAssertEqual(try drive!.write("/file", offset: 4, data: Data("12".utf8)), 2)
        drive = nil; drive = try engine()
        XCTAssertEqual(try drive!.read("/file", offset: 0, length: 10), Data("abXY12ghij".utf8))
        XCTAssertEqual(try drive!.uploads().count, 1)
        XCTAssertTrue(try drive!.flushUploads().isEmpty)
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("file")), Data("abXY12ghij".utf8))
        XCTAssertEqual(try drive!.status().pendingWriteBytes, 0)
    }
    func testTruncateThenExtendDoesNotResurrectBaseOrJournalBytes() throws {
        try seed(Data("abcdefghij".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 1, data: Data("1234567".utf8))
        try drive.truncate("/file", size: 4); try drive.truncate("/file", size: 10)
        let expected = Data("a123".utf8) + Data(count: 6)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 10), expected)
        try drive.fsync("/file")
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("file")), expected)
    }
    func testConcurrentRemoteEditCreatesConflictAndRetainsAcknowledgedWrite() throws {
        try seed(Data("initial".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("local!!".utf8))
        try seed(Data("remote!".utf8))
        XCTAssertThrowsError(try drive.fsync("/file")) { XCTAssertEqual(($0 as? DriveError)?.code, ESTALE) }
        XCTAssertEqual(try drive.uploads().first?.state, "conflict")
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 7), Data("local!!".utf8))
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("file")), Data("remote!".utf8))
        XCTAssertGreaterThan(try drive.status().pendingWriteBytes, 0)
    }
    func testLostRemoteAcknowledgementReplaysWithoutLosingSubsequentEdits() throws {
        try seed(Data("old".utf8))
        var drive: Engine? = try engine()
        _ = try drive!.write("/file", offset: 0, data: Data("one".utf8))
        backend.failAfterCommit = true
        XCTAssertThrowsError(try drive!.fsync("/file"))
        drive = nil; drive = try engine()
        // This must reconcile the sealed first transaction before assigning a
        // new identity, or retrying its receipt would silently discard "two".
        _ = try drive!.write("/file", offset: 0, data: Data("two".utf8))
        try drive!.fsync("/file")
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("file")), Data("two".utf8))
        XCTAssertTrue(try drive!.uploads().isEmpty)
    }
    func testFailedUploadSurvivesAndSuccessfulRetryClearsJournal() throws {
        let drive = try engine()
        _ = try drive.create("/new", directory: false)
        _ = try drive.write("/new", offset: 9000, data: Data("tail".utf8))
        backend.failBeforeCommit = true
        XCTAssertEqual(try drive.flushUploads().count, 1)
        XCTAssertEqual(try drive.read("/new", offset: 8998, length: 6), Data([0, 0]) + Data("tail".utf8))
        backend.failBeforeCommit = false
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try backend.stat("/new").size, 9004)
    }
    func testPinProtectsContentDuringEvictionAndWorksOfflineAfterRestart() throws {
        try seed("pinned", Data(repeating: 8, count: 8192)); try seed("other", Data(repeating: 1, count: 8192))
        var drive: Engine? = try engine()
        try drive!.pin("/pinned")
        _ = try drive!.read("/other", offset: 0, length: 8192)
        XCTAssertGreaterThan(try drive!.evictCache(), 0)
        XCTAssertEqual(try drive!.status().cacheBytes, 0)
        XCTAssertGreaterThan(try drive!.status().pinnedBytes, 0)
        backend.offline = true; drive = nil; drive = try engine()
        XCTAssertEqual(try drive!.read("/pinned", offset: 4090, length: 20), Data(repeating: 8, count: 20))
        try drive!.unpin("/pinned"); _ = try drive!.evictCache()
        XCTAssertThrowsError(try drive!.read("/pinned", offset: 0, length: 20))
    }
    func testCacheLimitAndEvictionNeverDiscardPendingWrites() throws {
        try seed(Data(repeating: 1, count: 32 * 1024))
        let drive = try engine(cache: 4096)
        _ = try drive.read("/file", offset: 0, length: 32 * 1024)
        XCTAssertLessThanOrEqual(try drive.status().cacheBytes, 4096)
        _ = try drive.write("/file", offset: 0, data: Data("dirty".utf8))
        let before = try drive.status().pendingWriteBytes
        _ = try drive.evictCache()
        XCTAssertEqual(try drive.status().pendingWriteBytes, before)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 5), Data("dirty".utf8))
    }
    func testRemoteChangesInvalidatePinAndRepinReleasesOldVersions() throws {
        try seed(Data(repeating: 1, count: 8192))
        let drive = try engine()
        try drive.pin("/file")
        let before = try drive.status().pinnedBytes
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
        try seed(Data(repeating: 2, count: 8192))
        _ = try drive.list("/") // refreshes metadata without downloading content
        XCTAssertFalse(try XCTUnwrap(drive.status().pins.first).complete)
        try drive.pin("/file")
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
        XCTAssertEqual(try drive.status().pinnedBytes, before)
        backend.offline = true
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 8192), Data(repeating: 2, count: 8192))
    }
    func testDirectoryRepinReleasesBlocksOfRemotelyDeletedFiles() throws {
        try seed("removed", Data(repeating: 1, count: 8192)); try seed("retained", Data(repeating: 2, count: 8192))
        let drive = try engine()
        try drive.pin("/")
        XCTAssertGreaterThan(try drive.allocatedLocalBytes("/removed"), 0)
        try backend.remove("/removed", directory: false)
        try drive.pin("/")
        XCTAssertEqual(try drive.allocatedLocalBytes("/removed"), 0)
        XCTAssertGreaterThan(try drive.allocatedLocalBytes("/retained"), 0)
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
    }
    func testJournalAdmissionRejectsBeforeAcknowledgingAndReservesOldData() throws {
        try seed(Data("original".utf8))
        let drive = try engine(journal: 4096)
        _ = try drive.write("/file", offset: 0, data: Data("first".utf8))
        XCTAssertThrowsError(try drive.write("/file", offset: 0, data: Data(repeating: 1, count: 4097))) {
            XCTAssertEqual(($0 as? DriveError)?.code, ENOSPC)
        }
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 5), Data("first".utf8))
    }
    func testTwoEngineInstancesShareJournalAndDoNotLoseEdits() throws {
        try seed(Data("abcdefgh".utf8))
        let one = try engine(), two = try engine()
        _ = try one.write("/file", offset: 0, data: Data("12".utf8))
        _ = try two.write("/file", offset: 6, data: Data("78".utf8))
        XCTAssertEqual(try one.read("/file", offset: 0, length: 8), Data("12cdef78".utf8))
        try two.fsync("/file"); XCTAssertTrue(try one.uploads().isEmpty)
    }
    func testRemoteUploadDoesNotHoldTheLocalStateLock() throws {
        try seed("upload", Data("upload".utf8)); try seed("other", Data("cached".utf8))
        let drive = try engine()
        _ = try drive.read("/other", offset: 0, length: 6)
        _ = try drive.write("/upload", offset: 0, data: Data("saved!".utf8))
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "remote publication completes")
        backend.onCommit = { started.signal(); _ = release.wait(timeout: .now() + 3) }
        DispatchQueue.global().async {
            do { try drive.fsync("/upload") } catch { XCTFail("Upload failed: \(error)") }
            finished.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
        let begin = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(try drive.status().pendingUploads, 1)
        XCTAssertEqual(try drive.read("/other", offset: 0, length: 6), Data("cached".utf8))
        _ = try drive.write("/other", offset: 0, data: Data("local!".utf8))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e9
        release.signal()
        XCTAssertLessThan(elapsed, 1, "Local cache, status and unrelated edits must not wait for remote publication")
        wait(for: [finished], timeout: 4)
    }
    func testSymlinkAndReservedPathsCannotEscapeFixture() throws {
        try FileManager.default.createSymbolicLink(at: remote.appendingPathComponent("escape"), withDestinationURL: work)
        XCTAssertThrowsError(try backend.stat("/escape"))
        XCTAssertThrowsError(try engine().create("/.streamdrive/junk", directory: false))
    }
    func testSamePathRenameSucceedsWithoutFlushingJournal() throws {
        try seed(Data("original".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("changed!".utf8))
        try drive.move("/file", to: "/file")
        XCTAssertEqual(try drive.uploads().count, 1)
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("file")), Data("original".utf8))
        _ = try drive.create("/folder", directory: true)
        try drive.move("/folder", to: "/folder")
        XCTAssertEqual(try drive.stat("/folder").kind, .directory)
        XCTAssertThrowsError(try drive.move("/missing", to: "/missing")) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
    }

    // MARK: E2: block size

    func testBlockSizeChangeInvalidatesPinsAndReclaimsBlocks() throws {
        try seed("pinned", Data(repeating: 7, count: 16384)); try seed("other", Data(repeating: 3, count: 8192))
        func open(_ size: Int) throws -> Engine {
            try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: size, maxJournalBytes: 1 << 20)
        }
        let marker = state.appendingPathComponent("block.size"), cacheFiles = state.appendingPathComponent("cache")
        var drive: Engine? = try open(4096)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "4096")
        try drive!.pin("/pinned")
        _ = try drive!.read("/other", offset: 0, length: 8192)
        XCTAssertGreaterThan(try drive!.status().pinnedBytes, 0)
        XCTAssertGreaterThan(try drive!.status().cacheBytes, 0)
        // The same size, or a state folder from before the marker existed, keeps everything.
        drive = nil; drive = try open(4096)
        XCTAssertTrue(try XCTUnwrap(drive!.status().pins.first).complete)
        drive = nil; try FileManager.default.removeItem(at: marker); drive = try open(4096)
        XCTAssertTrue(try XCTUnwrap(drive!.status().pins.first).complete)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "4096")
        // A new size releases every block and cache file; the pin must be refreshed.
        drive = nil; drive = try open(8192)
        let pin = try XCTUnwrap(drive!.status().pins.first)
        XCTAssertFalse(pin.complete)
        XCTAssertEqual(pin.lastError, "Block size changed; pin again to refresh the offline snapshot")
        XCTAssertEqual(try drive!.status().pinnedBytes, 0)
        XCTAssertEqual(try drive!.status().cacheBytes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: cacheFiles.path).isEmpty)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "8192")
        try drive!.pin("/pinned")
        XCTAssertTrue(try XCTUnwrap(drive!.status().pins.first).complete)
        backend.offline = true
        XCTAssertEqual(try drive!.read("/pinned", offset: 8190, length: 4), Data(repeating: 7, count: 4))
    }

    // MARK: E3: failed uploads and the commit fence

    func testAbsentFailureRotatesTransactionAndAllowsOfflineWrites() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        let before = try transaction(drive)
        backend.failAbsent = EDQUOT
        expectError(EDQUOT, try drive.fsync("/file"))
        let record = try XCTUnwrap(drive.uploads().first)
        XCTAssertNotEqual(record.transactionID, before, "A fenced rejection must rotate the identity")
        XCTAssertEqual(record.state, "pending")
        XCTAssertEqual(record.lastErrno, EDQUOT)
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertFalse(probe.sealed)
        XCTAssertEqual(probe.mayHaveApplied, false)
        // Unsealed again: later writes stay local, even offline, and never reach storage.
        backend.offline = true
        let commits = backend.commits, statuses = backend.statusCalls
        XCTAssertEqual(try drive.write("/file", offset: 3, data: Data("two".utf8)), 3)
        XCTAssertEqual(backend.commits, commits)
        XCTAssertEqual(backend.statusCalls, statuses)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 6), Data("onetwo".utf8))
        backend.offline = false; backend.failAbsent = nil
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try remoteData(), Data("onetwo".utf8))
    }

    func testNotDispatchedFailureRotatesOnlyWithoutPriorAmbiguousAttempt() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        let first = try transaction(drive)
        backend.failNotDispatched = EAGAIN
        expectError(EAGAIN, try drive.fsync("/file"))
        let rotated = try transaction(drive)
        XCTAssertNotEqual(rotated, first)
        XCTAssertFalse(try XCTUnwrap(journal("/file")).sealed)
        // An ambiguous attempt makes the identity sticky...
        backend.failNotDispatched = nil; backend.failBeforeCommit = true
        expectError(EIO, try drive.fsync("/file"))
        XCTAssertEqual(try transaction(drive), rotated)
        XCTAssertTrue(try XCTUnwrap(journal("/file")).sealed)
        // ...so a later failure before dispatch keeps it sealed under the same identity.
        backend.failBeforeCommit = false; backend.failNotDispatched = EAGAIN
        expectError(EAGAIN, try drive.fsync("/file"))
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.transactionID, rotated)
        XCTAssertTrue(probe.sealed)
        XCTAssertEqual(probe.mayHaveApplied, true)
        backend.failNotDispatched = nil
        try drive.fsync("/file")
        XCTAssertTrue(try drive.uploads().isEmpty)
        XCTAssertEqual(try remoteData(), Data("one".utf8))
    }

    func testPreDispatchFailureAfterLostAcknowledgementDoesNotRotateIdentity() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        let identity = try transaction(drive)
        backend.failAfterCommit = true
        expectError(ECONNRESET, try drive.fsync("/file"))
        XCTAssertEqual(try remoteData(), Data("one".utf8), "The lost reply hid a successful publication")
        backend.failNotDispatched = ENETDOWN
        expectError(ENETDOWN, try drive.fsync("/file"))
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.transactionID, identity, "Rotating now would turn the published attempt into a false conflict")
        XCTAssertTrue(probe.sealed)
        XCTAssertEqual(probe.mayHaveApplied, true)
        backend.failNotDispatched = nil
        try drive.fsync("/file")
        XCTAssertTrue(try drive.uploads().isEmpty, "The replay must hit the receipt, not conflict")
        XCTAssertEqual(try remoteData(), Data("one".utf8))
    }

    /// A writer never waits for, settles or makes an upload: a change to a file whose earlier upload is sealed (in
    /// flight, or with an unknown outcome) goes on top, and the next upload settles the earlier one first.
    func testWriterAddsToASealedJournalWithoutSettlingOrUploading() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        backend.failAfterCommit = true
        expectError(ECONNRESET, try drive.fsync("/file"))
        let identity = try transaction(drive)
        var commits = backend.commits, statusCalls = backend.statusCalls
        XCTAssertEqual(try drive.write("/file", offset: 0, data: Data("two".utf8)), 3)
        XCTAssertEqual(backend.commits, commits, "A writer must never upload")
        XCTAssertEqual(backend.statusCalls, statusCalls, "nor settle the earlier upload")
        var probe = try XCTUnwrap(journal("/file"))
        XCTAssertTrue(probe.sealed)
        XCTAssertEqual(probe.transactionID, identity, "the sealed identity stays fixed for its replay")
        XCTAssertNotNil(probe.tail)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 3), Data("two".utf8))
        // The applied first upload replays to its receipt, then the change on top uploads in the same fsync.
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data("two".utf8))
        XCTAssertTrue(try drive.uploads().isEmpty)
        // A failed attempt that may still have applied keeps its sealed identity; the change sits on top of it.
        _ = try drive.write("/file", offset: 0, data: Data("3".utf8))
        backend.failBeforeCommit = true
        expectError(EIO, try drive.fsync("/file"))
        backend.failBeforeCommit = false
        commits = backend.commits
        XCTAssertEqual(try drive.write("/file", offset: 1, data: Data("4".utf8)), 1)
        XCTAssertEqual(backend.commits, commits)
        probe = try XCTUnwrap(journal("/file"))
        XCTAssertTrue(probe.sealed)
        XCTAssertNotNil(probe.tail)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 3), Data("34o".utf8))
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data("34o".utf8))
        XCTAssertTrue(try drive.uploads().isEmpty)
    }

    /// A write that arrives while the file uploads lands at once (no waiting for the upload) and uploads after it.
    func testAWriteDuringAnUploadLandsAtOnceAndUploadsNext() throws {
        let drive = try engine()
        _ = try drive.create("/live", directory: false)
        _ = try drive.write("/live", offset: 0, data: Data("first".utf8))
        var during: Result<Int, Error>?
        backend.onCommit = {
            self.backend.onCommit = nil
            during = Result { try drive.write("/live", offset: 5, data: Data(" second".utf8)) }
        }
        try drive.fsync("/live")
        XCTAssertEqual(try XCTUnwrap(during).get(), 7)
        // The fsync covers what was written before it; the change made during it is the next journal.
        XCTAssertEqual(backend.committedPaths, ["/live"])
        XCTAssertEqual(try remoteData("live"), Data("first".utf8))
        XCTAssertEqual(try drive.read("/live", offset: 0, length: 64), Data("first second".utf8))
        XCTAssertEqual(try drive.uploads().map(\.path), ["/live"])
        try drive.fsync("/live")
        XCTAssertEqual(try remoteData("live"), Data("first second".utf8))
        XCTAssertTrue(try drive.uploads().isEmpty)
    }

    /// Under journal pressure, a change larger than an upload part goes up in parts, each on top of the last, all in one
    /// fsync; with room to spare it goes up in one commit.
    func testALargeChangeUploadsInPartsUnderPressure() throws {
        let relaxed = try Engine(backend: backend, stateDirectory: state.appendingPathComponent("relaxed"), cacheLimitBytes: 8192, minFreeBytes: 0,
                                 blockSize: 4096, maxJournalBytes: 1 << 30)
        _ = try relaxed.create("/whole", directory: false)
        for half in 0..<2 { _ = try relaxed.write("/whole", offset: Int64(half * (50 << 20)), data: Data(repeating: 7, count: 50 << 20)) }
        try relaxed.fsync("/whole")
        XCTAssertEqual(backend.committedPaths, ["/whole"])
        let drive = try engine(journal: 160 << 20)
        _ = try drive.create("/big", directory: false)
        // Three separate 40 MiB runs (gaps between them), each its own payload.
        let run = 40 << 20
        for index in 0..<3 { _ = try drive.write("/big", offset: Int64(index * (run + 4096)), data: Data(repeating: UInt8(index + 1), count: run)) }
        // When the second part starts, storage holds the first part only: a shorter copy, not zero-filled holes.
        var sizeBeforeSecond: Int?
        var calls = 0
        backend.onCommit = {
            calls += 1
            if calls == 2 { sizeBeforeSecond = try? self.remoteData("big").count }
        }
        try drive.fsync("/big")
        XCTAssertEqual(sizeBeforeSecond, run)
        XCTAssertEqual(backend.committedPaths, ["/whole", "/big", "/big", "/big"])
        let uploaded = try remoteData("big")
        XCTAssertEqual(uploaded.count, 3 * run + 2 * 4096)
        XCTAssertEqual(uploaded[2 * (run + 4096)], 3)
        XCTAssertEqual(uploaded[run], 0, "the gaps stay zero")
        XCTAssertTrue(try drive.uploads().isEmpty)
    }

    /// While an earlier upload's outcome is unknown (unreachable fence), writes and truncations still land locally on
    /// top of it, and upload once the connection returns.
    func testChangesDuringAnUnknownOutcomeWaitForTheConnection() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        backend.failAfterCommit = true
        expectError(ECONNRESET, try drive.fsync("/file"))
        let identity = try transaction(drive), commits = backend.commits
        backend.statusUnknown = true
        XCTAssertEqual(try drive.write("/file", offset: 0, data: Data("two".utf8)), 3)
        backend.statusUnknown = false; backend.offline = true
        try drive.truncate("/file", size: 2)
        XCTAssertEqual(backend.commits, commits)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 3), Data("tw".utf8))
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.transactionID, identity)
        XCTAssertTrue(probe.sealed)
        backend.offline = false
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data("tw".utf8))
        XCTAssertTrue(try drive.uploads().isEmpty)
    }

    func testNamespaceRejectionBecomesConflict() throws {
        let drive = try engine()
        for code in [ENOENT, ENOTDIR, EISDIR] {
            let path = "/file-\(code)"
            _ = try drive.create(path, directory: false)
            _ = try drive.write(path, offset: 0, data: Data("kept".utf8))
            backend.failAbsent = code
            expectError(code, try drive.fsync(path))
            backend.failAbsent = nil
            let record = try XCTUnwrap(drive.uploads().first { $0.path == path })
            XCTAssertEqual(record.state, "conflict", "errno \(code)")
            XCTAssertEqual(record.lastErrno, code)
            expectError(ESTALE, try drive.write(path, offset: 0, data: Data("more".utf8)))
            expectError(ESTALE, try drive.fsync(path))
            XCTAssertEqual(try drive.read(path, offset: 0, length: 4), Data("kept".utf8))
        }
        // The same errno without the fence is not a namespace change.
        _ = try drive.create("/plain", directory: false)
        backend.failNotDispatched = ENOENT
        expectError(ENOENT, try drive.fsync("/plain"))
        backend.failNotDispatched = nil
        XCTAssertEqual(try XCTUnwrap(drive.uploads().first { $0.path == "/plain" }).state, "pending")
        try drive.fsync("/plain")
        XCTAssertEqual(try drive.uploads().filter { $0.state == "conflict" }.count, 3)
    }

    func testBackoffPersistsNextAttempt() throws {
        try seed(Data("old".utf8))
        let quick = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1, respectsBackoff: true)
        var drive: Engine? = try engine()
        _ = try drive!.write("/file", offset: 0, data: Data("one".utf8))
        backend.failNotDispatched = EAGAIN
        var start = nanoseconds()
        XCTAssertEqual(try drive!.flushUploads(policy: quick).first?.lastErrno, EAGAIN)
        var probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.failures, 1)
        var next = try XCTUnwrap(probe.nextAttemptAt)
        // Up to a quarter earlier, so files that failed together don't come due together (retryDelay).
        XCTAssertGreaterThanOrEqual(next, start + 1_500_000_000)
        XCTAssertLessThanOrEqual(next, nanoseconds() + 2_000_000_000)
        // The schedule survives a restart: background passes leave the file alone.
        drive = nil; drive = try engine()
        XCTAssertEqual(try drive!.flushUploads(policy: quick).count, 1)
        XCTAssertEqual(backend.commits, 1)
        // An explicit flush retries; each failure doubles the delay.
        start = nanoseconds()
        XCTAssertEqual(try drive!.flushUploads().count, 1)
        XCTAssertEqual(backend.commits, 2)
        probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.failures, 2)
        next = try XCTUnwrap(probe.nextAttemptAt)
        XCTAssertGreaterThanOrEqual(next, start + 3_000_000_000)
        XCTAssertLessThanOrEqual(next, nanoseconds() + 4_000_000_000)
        for _ in 0..<10 { _ = try drive!.flushUploads() }
        probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.failures, 12)
        XCTAssertLessThanOrEqual(try XCTUnwrap(probe.nextAttemptAt), nanoseconds() + 900_000_000_000, "The delay is capped at 15 minutes")
        XCTAssertGreaterThan(try XCTUnwrap(probe.nextAttemptAt), nanoseconds() + 600_000_000_000)
        backend.failNotDispatched = nil
        XCTAssertTrue(try drive!.flushUploads().isEmpty)
        XCTAssertNil(try journal("/file"))
    }

    /// Files that failed together get spread-out retry times, so they don't all come due in the same pass again
    /// (audit DE-1: a small file stayed in step with a large one that didn't fit).
    func testRetryTimesOfFilesThatFailedTogetherAreSpread() throws {
        let drive = try engine(journal: 4 << 20)
        for index in 0..<8 { _ = try drive.create("/f\(index)", directory: false); _ = try drive.write("/f\(index)", offset: 0, data: Data("x".utf8)) }
        backend.failNotDispatched = EAGAIN
        let start = nanoseconds()
        XCTAssertEqual(try drive.flushUploads().count, 8)
        let times = try (0..<8).map { try XCTUnwrap(journal("/f\($0)")?.nextAttemptAt) }
        for time in times {
            XCTAssertGreaterThanOrEqual(time, start + 1_500_000_000)
            XCTAssertLessThanOrEqual(time, nanoseconds() + 2_000_000_000)
        }
        XCTAssertGreaterThan(times.max()! - times.min()!, 100_000_000)
    }

    /// A full drive is tried again within two minutes however long it has been full, so an upgrade or freed space
    /// takes effect soon even without a capacity read (audit DE-3; other failures back off to 15 minutes).
    func testFullDriveRetriesWithinTwoMinutes() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("one".utf8))
        backend.failNotDispatched = EDQUOT
        for _ in 0..<12 { _ = try drive.flushUploads() }
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertEqual(probe.failures, 12)
        XCTAssertLessThanOrEqual(try XCTUnwrap(probe.nextAttemptAt), nanoseconds() + 120_000_000_000)
        XCTAssertGreaterThan(try XCTUnwrap(probe.nextAttemptAt), nanoseconds() + 60_000_000_000)
    }

    func testMixedVersionLegacyLockExcludesOldBinary() throws {
        try seed(Data("old".utf8)); try seed("other", Data("other".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("new".utf8))
        // An older binary holds upload.lock exclusively for its whole upload.
        let legacy = Darwin.open(state.appendingPathComponent("upload.lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(legacy, 0); defer { Darwin.close(legacy) }
        XCTAssertEqual(flock(legacy, LOCK_EX), 0)
        let waited = expectation(description: "upload waits for the older binary")
        DispatchQueue.global().async {
            do { try drive.fsync("/file") } catch { XCTFail("Upload failed: \(error)") }
            waited.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(backend.commits, 0, "No upload may start while an older binary uploads")
        XCTAssertEqual(flock(legacy, LOCK_UN), 0)
        wait(for: [waited], timeout: 5)
        XCTAssertEqual(try remoteData(), Data("new".utf8))
        // While a new binary uploads, an older one cannot start, but other new uploads can.
        _ = try drive.write("/file", offset: 0, data: Data("two".utf8))
        _ = try drive.write("/other", offset: 0, data: Data("OTHER".utf8))
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        backend.onCommitOf = { path in if path == "/file" { started.signal(); _ = release.wait(timeout: .now() + 5) } }
        let gated = expectation(description: "gated upload finishes")
        DispatchQueue.global().async {
            do { try drive.fsync("/file") } catch { XCTFail("Upload failed: \(error)") }
            gated.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(flock(legacy, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)
        try drive.fsync("/other")
        XCTAssertEqual(try remoteData("other"), Data("OTHER".utf8))
        release.signal()
        wait(for: [gated], timeout: 5)
        XCTAssertEqual(flock(legacy, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(flock(legacy, LOCK_UN), 0)
        XCTAssertEqual(try remoteData(), Data("two".utf8))
        // Published files leave no per-path lock files behind.
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("uploads").path).isEmpty)
    }

    // MARK: E4: upload only closed or idle files

    func testBackgroundPolicySkipsRecentWritesAndOpenFiles() throws {
        let drive = try engine()
        for name in ["/closed", "/open"] {
            _ = try drive.create(name, directory: false)
            _ = try drive.write(name, offset: 0, data: Data(name.utf8))
        }
        XCTAssertEqual(try drive.flushUploads(policy: .background) { _ in false }.count, 2)
        XCTAssertEqual(backend.commits, 0, "Files written moments ago are not idle yet")
        let policy = UploadPolicy(closedIdleNanoseconds: 50_000_000, openIdleNanoseconds: 60_000_000_000, pressureFraction: 0.5, respectsBackoff: true)
        Thread.sleep(forTimeInterval: 0.1)
        var asked: [String] = []
        let remaining = try drive.flushUploads(policy: policy) { asked.append($0); return $0 == "/open" }
        XCTAssertEqual(remaining.map(\.path), ["/open"])
        XCTAssertEqual(backend.committedPaths, ["/closed"])
        XCTAssertEqual(Set(asked), ["/closed", "/open"])
        XCTAssertEqual(try remoteData("closed"), Data("/closed".utf8))
        // Once closed, the idle file uploads.
        XCTAssertTrue(try drive.flushUploads(policy: policy) { _ in false }.isEmpty)
        // An immediate flush ignores idleness and open files.
        _ = try drive.write("/open", offset: 0, data: Data("again".utf8))
        XCTAssertTrue(try drive.flushUploads(policy: .immediate) { _ in true }.isEmpty)
        XCTAssertEqual(try remoteData("open"), Data("again".utf8))
    }

    func testJournalPressureMakesOpenFilesEligible() throws {
        let drive = try engine(journal: 64 * 1024)
        for (name, count) in [("/small", 4096), ("/large", 32 * 1024)] {
            _ = try drive.create(name, directory: false)
            if name == "/small" {
                _ = try drive.write(name, offset: 0, data: Data(repeating: 1, count: count))
                XCTAssertEqual(try drive.flushUploads(policy: .background) { _ in true }.count, 1, "Below pressure, open files wait")
            } else { _ = try drive.write(name, offset: 0, data: Data(repeating: 2, count: count)) }
        }
        // Half the journal is used: open, recent files upload too, largest first.
        XCTAssertTrue(try drive.flushUploads(policy: .background) { _ in true }.isEmpty)
        XCTAssertEqual(backend.committedPaths, ["/large", "/small"])
        XCTAssertEqual(try drive.status().pendingWriteBytes, 0)
    }

    func testWriteAtJournalLimitDrainsThenContinues() throws {
        let drive = try engine(journal: 3 * 4096)
        for name in ["/a", "/b", "/c"] {
            _ = try drive.create(name, directory: false)
            _ = try drive.write(name, offset: 0, data: Data(repeating: UInt8(name.utf8.last!), count: 4096))
        }
        XCTAssertEqual(backend.commits, 0)
        // Full: this write uploads one part of the largest change to make room (not everything), then lands locally.
        XCTAssertEqual(try drive.write("/c", offset: 4096, data: Data(repeating: 9, count: 4096)), 4096)
        XCTAssertEqual(backend.committedPaths.count, 1, "only what the write needs")
        let drained = try XCTUnwrap(backend.committedPaths.first)
        XCTAssertEqual(try remoteData(String(drained.dropFirst())), Data(repeating: UInt8(drained.utf8.last!), count: 4096))
        XCTAssertEqual(Set(try drive.uploads().map(\.path)), Set(["/a", "/b", "/c"]).subtracting([drained]).union(["/c"]))
        XCTAssertEqual(try drive.read("/c", offset: 4094, length: 4), Data([UInt8(ascii: "c"), UInt8(ascii: "c"), 9, 9]))
        try drive.fsync("/c")
        XCTAssertEqual(try remoteData("c"), Data(repeating: UInt8(ascii: "c"), count: 4096) + Data(repeating: 9, count: 4096))
        // A write that can never fit fails at once without uploading anything.
        let commits = backend.commits
        expectError(ENOSPC, try drive.write("/a", offset: 0, data: Data(count: 4 * 4096)))
        XCTAssertEqual(backend.commits, commits)
    }

    func testDrainAtLimitIsSkippedOffline() throws {
        let drive = try engine(journal: 2 * 4096)
        for name in ["/a", "/b"] {
            _ = try drive.create(name, directory: false)
            _ = try drive.write(name, offset: 0, data: Data(repeating: 1, count: 4096))
        }
        backend.failNotDispatched = ENETDOWN
        expectError(ENETDOWN, try drive.fsync("/a"))
        backend.failNotDispatched = nil
        XCTAssertTrue(try drive.status().offline)
        let commits = backend.commits
        expectError(ENOSPC, try drive.write("/b", offset: 4096, data: Data(repeating: 2, count: 4096)))
        XCTAssertEqual(backend.commits, commits, "Offline, a full journal fails at once instead of draining")
        XCTAssertEqual(try drive.uploads().count, 2)
        // Back online, uploads clear the offline state and the write succeeds.
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try drive.write("/b", offset: 4096, data: Data(repeating: 2, count: 4096)), 4096)
    }

    func testWriterAtLimitAndBackgroundFlushDoNotDeadlock() throws {
        let drive = try engine(journal: 4 * 4096)
        let names = ["/f0", "/f1", "/f2", "/f3"], rounds = 16
        for name in names { _ = try drive.create(name, directory: false) }
        let quick = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 0.5, respectsBackoff: true)
        let finished = DispatchGroup(), stop = DispatchSemaphore(value: 0)
        let failure = NSLock(); var errors: [Error] = []
        DispatchQueue.global().async(group: finished) {
            do {
                for round in 0..<rounds {
                    for name in names { _ = try drive.write(name, offset: Int64(round * 4096), data: Data(repeating: UInt8(round), count: 4096)) }
                }
            } catch { failure.lock(); errors.append(error); failure.unlock() }
            stop.signal()
        }
        DispatchQueue.global().async(group: finished) {
            while stop.wait(timeout: .now()) == .timedOut {
                do { _ = try drive.flushUploads(policy: quick) } catch { failure.lock(); errors.append(error); failure.unlock(); return }
            }
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "A writer at the limit and a background flush deadlocked")
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        for name in names {
            let data = try remoteData(String(name.dropFirst()))
            XCTAssertEqual(data.count, rounds * 4096)
            for round in 0..<rounds { XCTAssertEqual(data[round * 4096], UInt8(round)) }
        }
    }

    func testFailedBackgroundUploadBacksOffButExplicitFlushRetries() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("new".utf8))
        let quick = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1, respectsBackoff: true)
        backend.failNotDispatched = EAGAIN
        XCTAssertEqual(try drive.flushUploads(policy: quick).first?.lastErrno, EAGAIN)
        XCTAssertEqual(backend.commits, 1)
        backend.failNotDispatched = nil
        // Backed off: background passes leave the file alone although it is closed and idle.
        XCTAssertEqual(try drive.flushUploads(policy: quick).count, 1)
        XCTAssertEqual(backend.commits, 1)
        // An explicit flush (sync, the CLI, a drain) retries at once.
        XCTAssertTrue(try drive.flushUploads(policy: .immediate).isEmpty)
        XCTAssertEqual(backend.commits, 2)
        XCTAssertEqual(try remoteData(), Data("new".utf8))
        // Offline, background passes do nothing and probe storage at most every 15 s.
        _ = try drive.write("/file", offset: 0, data: Data("off".utf8))
        backend.failNotDispatched = ENETDOWN
        _ = try drive.flushUploads()
        backend.failNotDispatched = nil; backend.offline = true
        let stats = backend.stats, commits = backend.commits
        XCTAssertEqual(try drive.flushUploads(policy: quick).count, 1)
        XCTAssertEqual(backend.stats, stats + 1, "One reachability probe")
        XCTAssertEqual(try drive.flushUploads(policy: quick).count, 1)
        XCTAssertEqual(backend.stats, stats + 1, "No second probe within 15 s")
        XCTAssertEqual(backend.commits, commits)
    }

    func testCapacityExcludesPendingJournal() throws {
        let drive = try engine()
        XCTAssertNil(try drive.capacity())
        backend.capacityValue = VolumeCapacity(totalBytes: 1 << 20, availableBytes: 1 << 20)
        XCTAssertEqual(try drive.capacity(), VolumeCapacity(totalBytes: 1 << 20, availableBytes: 1 << 20))
        _ = try drive.create("/new", directory: false)
        _ = try drive.write("/new", offset: 0, data: Data(repeating: 1, count: 4096))
        XCTAssertEqual(try drive.capacity(), VolumeCapacity(totalBytes: 1 << 20, availableBytes: (1 << 20) - 4096))
        backend.capacityValue = VolumeCapacity(totalBytes: 1 << 20, availableBytes: 1024)
        XCTAssertEqual(try drive.capacity()?.availableBytes, 0)
    }

    // MARK: E6: the state lock is never held across network calls

    private func gatedEngine(_ gated: GatedBackend, cache: Int64 = 65536, lifetime: Int64 = 60_000_000_000,
                             readahead: ReadaheadPolicy = .disabled) throws -> Engine {
        try Engine(backend: gated, stateDirectory: state, cacheLimitBytes: cache, minFreeBytes: 0, blockSize: 4096, maxJournalBytes: 1 << 20,
                   tuning: EngineTuning(readahead: readahead, metadataLifetimeNanoseconds: lifetime))
    }
    private func seconds(_ body: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    func testColdFetchDoesNotHoldStateLock() throws {
        try seed("cold", Data(repeating: 5, count: 8192)); try seed("cached", Data(repeating: 6, count: 4096)); try seed("other", Data("other".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        XCTAssertEqual(try drive.read("/cached", offset: 0, length: 4096), Data(repeating: 6, count: 4096))
        let gate = gated.hold(.readSnapshot, "/cold")
        let cold = Background { try drive.read("/cold", offset: 4090, length: 100) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let elapsed = try seconds {
            XCTAssertEqual(try drive.read("/cached", offset: 10, length: 10), Data(repeating: 6, count: 10))
            XCTAssertEqual(try drive.stat("/other").size, 5)
            XCTAssertEqual(try drive.write("/other", offset: 0, data: Data("OTHER".utf8)), 5)
            XCTAssertEqual(try drive.status().pendingUploads, 1)
            XCTAssertEqual(try drive.list("/").map(\.name), ["cached", "cold", "other"])
            XCTAssertGreaterThan(try drive.allocatedLocalBytes("/cached"), 0)
        }
        XCTAssertLessThan(elapsed, 1, "Local work waited for a cold fetch")
        XCTAssertFalse(cold.finished)
        gate.release.signal()
        XCTAssertEqual(try cold.result(), Data(repeating: 5, count: 100))
    }

    func testCachedReadCompletesWhileStatIsGated() throws {
        try seed("cached", Data(repeating: 6, count: 4096)); try seed("slow", Data("slow".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        XCTAssertEqual(try drive.read("/cached", offset: 0, length: 4096), Data(repeating: 6, count: 4096))
        let gate = gated.hold(.stat, "/slow")
        let slow = Background { try drive.stat("/slow") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let elapsed = try seconds {
            XCTAssertEqual(try drive.read("/cached", offset: 100, length: 50), Data(repeating: 6, count: 50))
            XCTAssertEqual(try drive.stat("/cached").size, 4096)
        }
        XCTAssertLessThan(elapsed, 1, "A cached read waited for a metadata refresh of another file")
        gate.release.signal()
        XCTAssertEqual(try slow.result().size, 4)
    }

    func testConcurrentReadersOfOneBlockShareOneFetch() throws {
        let content = Data((0..<4096).map { UInt8($0 % 251) })
        try seed(content)
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        _ = try drive.stat("/file")
        let gate = gated.hold(.readSnapshot, "/file")
        let first = Background { try drive.read("/file", offset: 0, length: 100) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let second = Background { try drive.read("/file", offset: 50, length: 100) }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(second.finished, "The second reader fetched on its own instead of joining the fetch in flight")
        gate.release.signal()
        XCTAssertEqual(try first.result(), content.subdata(in: 0..<100))
        XCTAssertEqual(try second.result(), content.subdata(in: 50..<150))
        XCTAssertEqual(gated.snapshotReads("/file"), 1)
        XCTAssertEqual(backend.readBytes, 4096)
    }

    func testReadRetriesWhenRemoteChangesDuringFetch() throws {
        try seed(Data(repeating: 1, count: 4096))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        _ = try drive.stat("/file")
        let gate = gated.hold(.readSnapshot, "/file")
        let reader = Background { try drive.read("/file", offset: 0, length: 4096) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        try seed(Data(repeating: 2, count: 4096))
        gate.release.signal()
        XCTAssertEqual(try reader.result(), Data(repeating: 2, count: 4096))
        XCTAssertEqual(gated.snapshotReads("/file"), 2, "One stale attempt, then one fetch of the new version")
        XCTAssertEqual(try drive.stat("/file").version, try backend.stat("/file").version)
    }

    func testReadAcrossConcurrentPublicationNeverMixesVersions() throws {
        try seed(Data(repeating: 1, count: 8192))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 4096), Data(repeating: 1, count: 4096))
        // The first block is cached at the old version; the second is fetched while a new version publishes.
        let gate = gated.hold(.readSnapshot, "/file", offset: 4096)
        let reader = Background { try drive.read("/file", offset: 0, length: 8192) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try drive.write("/file", offset: 0, data: Data(repeating: 2, count: 8192)), 8192)
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data(repeating: 2, count: 8192))
        gate.release.signal()
        XCTAssertEqual(try reader.result(), Data(repeating: 2, count: 8192), "A read mixed blocks of two versions")
    }

    func testSlowListCannotRegressMetadataAfterPublication() throws {
        try seed(Data("old!".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        let before = try drive.stat("/file")
        let gate = gated.hold(.list, "/", timing: .after)
        let lister = Background { try drive.list("/") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        _ = try drive.write("/file", offset: 0, data: Data("new!".utf8))
        try drive.fsync("/file")
        let published = try backend.stat("/file")
        gate.release.signal()
        XCTAssertEqual(try lister.result().map(\.version), [before.version], "The listing reports what storage said when it ran")
        XCTAssertEqual(try drive.stat("/file").version, published.version, "A slow listing regressed metadata recorded by a publication")
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 4), Data("new!".utf8))
    }

    func testConcurrentRefreshDoesNotInvalidatePin() throws {
        try seed(Data(repeating: 1, count: 4096))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        _ = try drive.stat("/file")
        // Storage answers this refresh with the first version; the answer arrives late.
        let gate = gated.hold(.stat, "/file", timing: .after)
        let refresher = Background { try drive.stat("/file") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        try seed(Data(repeating: 2, count: 4096))
        try drive.pin("/file")
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
        gate.release.signal()
        _ = try refresher.result()
        let pin = try XCTUnwrap(drive.status().pins.first)
        XCTAssertTrue(pin.complete, "A refresh that started before the pin invalidated it with older metadata")
        XCTAssertNil(pin.lastError)
        backend.offline = true
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 4096), Data(repeating: 2, count: 4096))
    }

    func testPinDoesNotBlockOtherReadsAndRejectsEditsDuringPin() throws {
        try seed("big", Data(repeating: 3, count: 3 * 4096)); try seed("other", Data(repeating: 4, count: 4096))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        let gate = gated.hold(.readSnapshot, "/big", offset: 4096)
        let pinning = Background { try drive.pin("/big") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let elapsed = try seconds {
            XCTAssertEqual(try drive.read("/other", offset: 0, length: 4096), Data(repeating: 4, count: 4096))
            XCTAssertEqual(try drive.read("/big", offset: 0, length: 10), Data(repeating: 3, count: 10))
            XCTAssertEqual(try drive.write("/big", offset: 0, data: Data("edit".utf8)), 4)
        }
        XCTAssertLessThan(elapsed, 1, "Reads and edits waited for a pin")
        gate.release.signal()
        XCTAssertThrowsError(try pinning.result()) { XCTAssertEqual(($0 as? DriveError)?.code, EBUSY) }
        let pin = try XCTUnwrap(drive.status().pins.first)
        XCTAssertFalse(pin.complete)
        XCTAssertNotNil(pin.lastError)
        XCTAssertEqual(try drive.read("/big", offset: 0, length: 6), Data("edit".utf8) + Data(repeating: 3, count: 2))
        // Once the edit uploads, pinning again completes.
        try drive.fsync("/big")
        try drive.pin("/big")
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
    }

    func testSupersededVersionIsNotPersistedIntoPinnedSpace() throws {
        try seed(Data(repeating: 1, count: 8192))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        try drive.pin("/file")
        let pinned = try drive.status().pinnedBytes
        XCTAssertGreaterThan(pinned, 0)
        try seed(Data(repeating: 2, count: 8192))
        // Storage returns the second version's block, then a third version is recorded before it lands.
        let gate = gated.hold(.readSnapshot, "/file", offset: 0, timing: .after)
        let reader = Background { try drive.read("/file", offset: 0, length: 4096) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        try seed(Data(repeating: 3, count: 8192))
        XCTAssertEqual(try drive.stat("/file").version, try backend.stat("/file").version)
        gate.release.signal()
        XCTAssertEqual(try reader.result(), Data(repeating: 2, count: 4096), "The read returns one consistent version")
        XCTAssertEqual(try drive.status().pinnedBytes, pinned, "A superseded block took pinned space")
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 4096), Data(repeating: 3, count: 4096))
    }

    func testDuplicatePathsInListingDoNotTrap() throws {
        try seed("a", Data("a".utf8)); try seed("b", Data("b".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        gated.duplicateListings = true
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "b"])
        _ = try drive.create("/c", directory: false)
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "b", "c"])
        backend.offline = true
        XCTAssertEqual(try drive.list("/").map(\.name), ["a", "b", "c"])
    }

    // MARK: E8: sequential readahead, cloud tuning only

    private func movie(_ name: String = "movie", blocks: Int = 32) throws -> Data {
        let content = Data((0..<(blocks * 4096)).map { UInt8(truncatingIfNeeded: ($0 / 4096) &* 37 &+ $0 % 7) })
        try seed(name, content)
        return content
    }
    private func blockOf(_ content: Data, _ index: Int) -> Data { content.subdata(in: (index * 4096)..<((index + 1) * 4096)) }
    private func cloud(maxConcurrent: Int) -> ReadaheadPolicy { ReadaheadPolicy(maxBlocks: 8, maxConcurrent: maxConcurrent) }

    func testSequentialReadsPrefetchWithinCacheBudget() throws {
        let movie = try self.movie(), second = try self.movie("second"), third = try self.movie("third")
        // A 64 KiB cache of 4 KiB blocks: each window is at most min(8, 16 / 4) = 4
        // blocks, and all windows together at most 8 (half the cache).
        let drive = try gatedEngine(GatedBackend(backend), readahead: cloud(maxConcurrent: 2))
        for index in 0..<12 {
            XCTAssertEqual(try drive.read("/movie", offset: Int64(index * 4096), length: 4096), blockOf(movie, index))
            drive.waitForReadahead()
            let furthest = try XCTUnwrap(backend.fetchedBlocks("/movie").max())
            XCTAssertLessThanOrEqual(furthest, Int64(index + 4), "Readahead ran past its window")
            if index >= 1 { XCTAssertGreaterThan(furthest, Int64(index), "Sequential reads did not prefetch") }
            XCTAssertLessThanOrEqual(drive.readaheadWindows()["/movie"] ?? 0, 4)
        }
        let fetched = backend.fetchedBlocks("/movie")
        XCTAssertEqual(fetched.count, Set(fetched).count, "A prefetched block was fetched again")
        // Three streams at once share the budget.
        for index in 12..<20 {
            for (name, content) in [("movie", movie), ("second", second), ("third", third)] {
                let at = name == "movie" ? index : index - 12
                XCTAssertEqual(try drive.read("/" + name, offset: Int64(at * 4096), length: 4096), blockOf(content, at))
            }
            drive.waitForReadahead()
            let windows = drive.readaheadWindows()
            XCTAssertLessThanOrEqual(windows.values.reduce(0, +), 8, "Readahead windows exceed half the cache: \(windows)")
            XCTAssertTrue(windows.values.allSatisfy { $0 <= 4 }, "\(windows)")
        }
        XCTAssertLessThanOrEqual(try drive.status().cacheBytes, 65536)
    }

    func testStandardReadaheadKeepsSixFetchesInFlight() throws {
        let movie = try self.movie(blocks: 40)
        let gated = GatedBackend(backend)
        let gates = (1...17).map { gated.hold(.readSnapshot, "/movie", offset: Int64($0 * 4096)) }
        // A 1 MiB cache: the window may grow to min(16, 256 / 4) = 16 blocks.
        let drive = try gatedEngine(gated, cache: 1 << 20, readahead: .standard)
        // Five sequential reads inside block 0 grow the window to 2, 4, 8, then 16 blocks.
        for piece in 0..<5 {
            XCTAssertEqual(try drive.read("/movie", offset: Int64(piece * 512), length: 512),
                           movie.subdata(in: (piece * 512)..<((piece + 1) * 512)))
        }
        XCTAssertEqual(drive.readaheadWindows()["/movie"], 16)
        Thread.sleep(forTimeInterval: 0.5)
        let inFlight = gates.filter { $0.entered.wait(timeout: .now()) == .success }.count
        XCTAssertEqual(inFlight, ReadaheadPolicy.standard.maxConcurrent, "Prefetches in flight")
        gates.forEach { $0.release.signal() }
        drive.waitForReadahead()
        XCTAssertEqual(try drive.read("/movie", offset: 16 * 4096, length: 4096), blockOf(movie, 16))
    }

    func testRandomReadsDoNotPrefetch() throws {
        let movie = try self.movie()
        let drive = try gatedEngine(GatedBackend(backend), readahead: cloud(maxConcurrent: 2))
        let order = [9, 2, 14, 5, 11, 0, 7, 20, 3]
        for index in order {
            XCTAssertEqual(try drive.read("/movie", offset: Int64(index * 4096), length: 4096), blockOf(movie, index))
            drive.waitForReadahead()
        }
        XCTAssertEqual(Set(backend.fetchedBlocks("/movie")), Set(order.map(Int64.init)))
        XCTAssertTrue(drive.readaheadWindows().isEmpty)
    }

    func testSeekCancelsQueuedPrefetch() throws {
        let movie = try self.movie()
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, readahead: cloud(maxConcurrent: 1))
        let gate = gated.hold(.readSnapshot, "/movie", offset: 2 * 4096)
        XCTAssertEqual(try drive.read("/movie", offset: 0, length: 4096), blockOf(movie, 0))
        XCTAssertEqual(try drive.read("/movie", offset: 4096, length: 4096), blockOf(movie, 1))
        // Blocks 2 and 3 are queued; block 2 is in flight, block 3 waits behind it.
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try drive.read("/movie", offset: 20 * 4096, length: 4096), blockOf(movie, 20))
        gate.release.signal()
        drive.waitForReadahead()
        XCTAssertEqual(Set(backend.fetchedBlocks("/movie")), [0, 1, 2, 20], "A seek did not cancel queued readahead")
        XCTAssertNil(drive.readaheadWindows()["/movie"])
    }

    func testSeekCancelsPrefetchesInFlight() throws {
        let movie = try self.movie()
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, readahead: cloud(maxConcurrent: 2))
        let two = gated.hold(.readSnapshot, "/movie", offset: 2 * 4096), three = gated.hold(.readSnapshot, "/movie", offset: 3 * 4096)
        XCTAssertEqual(try drive.read("/movie", offset: 0, length: 4096), blockOf(movie, 0))
        XCTAssertEqual(try drive.read("/movie", offset: 4096, length: 4096), blockOf(movie, 1))
        // Blocks 2 and 3 are both in flight, each in a cancellation scope of its own.
        XCTAssertEqual(two.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(three.entered.wait(timeout: .now() + 5), .success)
        let scopeTwo = try XCTUnwrap(gated.scope("/movie", offset: 2 * 4096))
        let scopeThree = try XCTUnwrap(gated.scope("/movie", offset: 3 * 4096))
        XCTAssertNil(gated.scope("/movie", offset: 0), "A reader's own fetch ran in a prefetch scope")
        // Jumping to block 3 keeps its prefetch, which the reader joins, and cancels block 2's.
        let reader = DispatchGroup(); var read: Result<Data, Error>?
        reader.enter()
        DispatchQueue.global().async { read = Result { try drive.read("/movie", offset: 3 * 4096, length: 4096) }; reader.leave() }
        let deadline = Date().addingTimeInterval(5)
        while !scopeTwo.isCancelled, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(scopeTwo.isCancelled, "A prefetch behind the new position kept downloading")
        XCTAssertFalse(scopeThree.isCancelled, "The prefetch of the block being read was cancelled")
        two.release.signal(); three.release.signal()
        XCTAssertEqual(reader.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try read?.get(), blockOf(movie, 3))
        drive.waitForReadahead()

        // A far seek cancels every prefetch in flight.
        let five = gated.hold(.readSnapshot, "/movie", offset: 5 * 4096), six = gated.hold(.readSnapshot, "/movie", offset: 6 * 4096)
        XCTAssertEqual(try drive.read("/movie", offset: 4 * 4096, length: 4096), blockOf(movie, 4))
        XCTAssertEqual(five.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(six.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try drive.read("/movie", offset: 25 * 4096, length: 4096), blockOf(movie, 25))
        XCTAssertTrue(try XCTUnwrap(gated.scope("/movie", offset: 5 * 4096)).isCancelled)
        XCTAssertTrue(try XCTUnwrap(gated.scope("/movie", offset: 6 * 4096)).isCancelled)
        five.release.signal(); six.release.signal()
        drive.waitForReadahead()
    }

    func testPrefetchSkipsFilesWithPendingWrites() throws {
        let movie = try self.movie()
        let drive = try gatedEngine(GatedBackend(backend), readahead: cloud(maxConcurrent: 2))
        XCTAssertEqual(try drive.write("/movie", offset: 0, data: Data("edit".utf8)), 4)
        for index in 0..<6 {
            let expected = index == 0 ? Data("edit".utf8) + blockOf(movie, 0).dropFirst(4) : blockOf(movie, index)
            XCTAssertEqual(try drive.read("/movie", offset: Int64(index * 4096), length: 4096), expected)
            drive.waitForReadahead()
        }
        XCTAssertEqual(Set(backend.fetchedBlocks("/movie")), Set(0..<6), "A file with local edits was prefetched")
        XCTAssertTrue(drive.readaheadWindows().isEmpty)
    }

    func testPrefetchStopsOnStaleVersion() throws {
        let movie = try self.movie()
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, readahead: cloud(maxConcurrent: 1))
        let gate = gated.hold(.readSnapshot, "/movie", offset: 2 * 4096)
        XCTAssertEqual(try drive.read("/movie", offset: 0, length: 4096), blockOf(movie, 0))
        XCTAssertEqual(try drive.read("/movie", offset: 4096, length: 4096), blockOf(movie, 1))
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let replaced = Data(repeating: 9, count: 32 * 4096)
        try seed("movie", replaced)
        gate.release.signal()
        drive.waitForReadahead()
        XCTAssertEqual(gated.snapshotReads("/movie"), 3, "Readahead continued after the file changed")
        XCTAssertNil(drive.readaheadWindows()["/movie"])
        XCTAssertEqual(try drive.read("/movie", offset: 2 * 4096, length: 4096), blockOf(replaced, 2))
    }

    func testPrefetchErrorDoesNotFailForegroundReader() throws {
        let movie = try self.movie()
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, readahead: cloud(maxConcurrent: 1))
        let gate = gated.hold(.readSnapshot, "/movie", offset: 2 * 4096, failing: DriveError(ECONNRESET, "Injected prefetch failure"))
        XCTAssertEqual(try drive.read("/movie", offset: 0, length: 4096), blockOf(movie, 0))
        XCTAssertEqual(try drive.read("/movie", offset: 4096, length: 4096), blockOf(movie, 1))
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        // The reader joins the failing prefetch's fetch.
        let reader = Background { try drive.read("/movie", offset: 2 * 4096, length: 4096) }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(reader.finished, "The reader did not wait for the prefetch in flight")
        gate.release.signal()
        XCTAssertEqual(try reader.result(), blockOf(movie, 2))
        drive.waitForReadahead()
        XCTAssertFalse(try drive.status().offline, "A failed prefetch marked the drive offline")
    }

    func testReadaheadDisabledForBYOTuning() throws {
        XCTAssertEqual(EngineTuning.byo.readahead, .disabled)
        XCTAssertEqual(EngineTuning.paraairCloud.readahead, .standard)
        let movie = try self.movie()
        let drive = try engine(cache: 65536)
        for index in 0..<8 {
            XCTAssertEqual(try drive.read("/movie", offset: Int64(index * 4096), length: 4096), blockOf(movie, index))
        }
        drive.waitForReadahead()
        XCTAssertEqual(backend.fetchedBlocks("/movie"), (0..<8).map(Int64.init))
        XCTAssertTrue(drive.readaheadWindows().isEmpty)
    }

    // MARK: Folder readahead, cloud tuning only

    private func folderEngine(_ gated: GatedBackend? = nil, cache: Int64 = 1 << 20, lifetime: Int64 = 60_000_000_000,
                              policy: FolderReadaheadPolicy = FolderReadaheadPolicy(maxFiles: 8, maxConcurrent: 4, maxFileBytes: 4096)) throws -> Engine {
        try Engine(backend: gated ?? GatedBackend(backend), stateDirectory: state, cacheLimitBytes: cache, minFreeBytes: 0, blockSize: 4096,
                   maxJournalBytes: 1 << 20, tuning: EngineTuning(metadataLifetimeNanoseconds: lifetime, folderReadahead: policy))
    }
    /// `count` small files /docs/f00…, each 100 bytes of its own content.
    private func smallFiles(_ count: Int, folder: String = "docs") throws -> [String: Data] {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent(folder), withIntermediateDirectories: true)
        var files: [String: Data] = [:]
        for index in 0..<count {
            let name = String(format: "f%02d", index), content = Data(repeating: UInt8(index + 1), count: 100)
            try seed(folder + "/" + name, content)
            files["/" + folder + "/" + name] = content
        }
        return files
    }
    private func fetchedFiles(_ files: [String: Data]) -> Set<String> { Set(files.keys.filter { !backend.fetchedBlocks($0).isEmpty }) }

    func testFolderReadInNameOrderPrefetchesNextSmallFiles() throws {
        let files = try smallFiles(20)
        try seed("docs/large", Data(repeating: 7, count: 8192))
        let drive = try folderEngine()
        XCTAssertEqual(try drive.list("/docs").count, 21)
        let names = files.keys.sorted()
        XCTAssertEqual(try drive.read(names[0], offset: 0, length: 100), files[names[0]])
        drive.waitForFolderReadahead()
        XCTAssertEqual(fetchedFiles(files), [names[0]], "One read fetched ahead")
        XCTAssertEqual(try drive.read(names[1], offset: 0, length: 100), files[names[1]])
        drive.waitForFolderReadahead()
        XCTAssertEqual(fetchedFiles(files), Set(names[0...5]), "The second read in name order did not fetch the next four files")
        XCTAssertEqual(drive.folderReadaheadWindows()["/docs"], 4)
        for name in names[2...] {
            XCTAssertEqual(try drive.read(name, offset: 0, length: 100), files[name])
            drive.waitForFolderReadahead()
        }
        XCTAssertEqual(fetchedFiles(files), Set(names))
        for name in names { XCTAssertEqual(backend.fetchedBlocks(name).count, 1, "\(name) was fetched twice") }
        XCTAssertTrue(backend.fetchedBlocks("/docs/large").isEmpty, "A file over the size limit was fetched ahead")
        XCTAssertLessThanOrEqual(drive.folderReadaheadWindows()["/docs"] ?? 0, 8)
    }

    func testFolderReadaheadWaitsForASecondForwardRead() throws {
        let files = try smallFiles(12)
        let drive = try folderEngine()
        _ = try drive.list("/docs")
        let names = files.keys.sorted()
        // Browsing, one read, rereading it, and a read further back fetch nothing ahead.
        for name in [names[6], names[6], names[2]] {
            XCTAssertEqual(try drive.read(name, offset: 0, length: 100), files[name])
            XCTAssertEqual(try drive.read(name, offset: 10, length: 10), files[name]?.subdata(in: 10..<20))
            drive.waitForFolderReadahead()
        }
        XCTAssertEqual(fetchedFiles(files), [names[6], names[2]])
        XCTAssertTrue(drive.folderReadaheadWindows().isEmpty)
    }

    func testFolderReadaheadSkipsEditedAndStaleFiles() throws {
        let files = try smallFiles(8)
        let names = files.keys.sorted()
        let drive = try folderEngine()
        _ = try drive.list("/docs")
        XCTAssertEqual(try drive.write(names[3], offset: 0, data: Data("edit".utf8)), 4)
        XCTAssertEqual(try drive.read(names[0], offset: 0, length: 100), files[names[0]])
        XCTAssertEqual(try drive.read(names[1], offset: 0, length: 100), files[names[1]])
        drive.waitForFolderReadahead()
        XCTAssertEqual(fetchedFiles(files), Set([names[0], names[1], names[2], names[4], names[5]]),
                       "A file with local edits was fetched ahead, or the window didn't count it")
    }

    func testFolderReadaheadNeedsFreshMetadata() throws {
        let files = try smallFiles(8)
        let names = files.keys.sorted()
        // Metadata older than its lifetime may name a version storage no longer has: nothing is fetched ahead.
        let drive = try folderEngine(lifetime: 0)
        _ = try drive.list("/docs")
        for name in names[0..<3] {
            XCTAssertEqual(try drive.read(name, offset: 0, length: 100), files[name])
            drive.waitForFolderReadahead()
        }
        XCTAssertEqual(fetchedFiles(files), Set(names[0..<3]))
    }

    func testReaderJoinsFolderPrefetchInFlight() throws {
        let files = try smallFiles(8)
        let names = files.keys.sorted()
        let gated = GatedBackend(backend), drive = try folderEngine(gated, policy: FolderReadaheadPolicy(maxFiles: 4, maxConcurrent: 1, maxFileBytes: 4096))
        _ = try drive.list("/docs")
        let gate = gated.hold(.readSnapshot, names[2])
        XCTAssertEqual(try drive.read(names[0], offset: 0, length: 100), files[names[0]])
        XCTAssertEqual(try drive.read(names[1], offset: 0, length: 100), files[names[1]])
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let reader = Background { try drive.read(names[2], offset: 0, length: 100) }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(reader.finished, "The reader did not wait for the fetch in flight")
        gate.release.signal()
        XCTAssertEqual(try reader.result(), files[names[2]])
        drive.waitForFolderReadahead()
        XCTAssertEqual(backend.fetchedBlocks(names[2]).count, 1, "The reader fetched a file a prefetch was already fetching")
    }

    func testFailedFolderPrefetchPausesReadaheadWithoutMarkingOffline() throws {
        let files = try smallFiles(10)
        let names = files.keys.sorted()
        let gated = GatedBackend(backend), drive = try folderEngine(gated, policy: FolderReadaheadPolicy(maxFiles: 4, maxConcurrent: 1, maxFileBytes: 4096))
        _ = try drive.list("/docs")
        let gate = gated.hold(.readSnapshot, names[3], failing: DriveError(ENETDOWN, "Injected offline prefetch failure"))
        XCTAssertEqual(try drive.read(names[0], offset: 0, length: 100), files[names[0]])
        XCTAssertEqual(try drive.read(names[1], offset: 0, length: 100), files[names[1]])
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        gate.release.signal()
        drive.waitForFolderReadahead()
        // No reader fetched anything since the failure, so nothing else could have cleared the flag.
        XCTAssertFalse(try drive.status().offline, "A failed folder prefetch marked the drive offline")
        XCTAssertEqual(fetchedFiles(files), Set(names[0...2]), "Queued fetches continued after a failure")
        XCTAssertNil(drive.folderReadaheadWindows()["/docs"])
        // Paused: further neighbouring reads fetch only what they read.
        for name in names[2...5] {
            XCTAssertEqual(try drive.read(name, offset: 0, length: 100), files[name])
            drive.waitForFolderReadahead()
        }
        XCTAssertEqual(fetchedFiles(files), Set(names[0...5]), "Readahead resumed while paused")
    }

    func testFolderReadaheadNeedsNeighbouringReads() throws {
        // Unrelated files opened in rising name order fetch nothing ahead.
        let files = try smallFiles(20)
        let names = files.keys.sorted()
        let drive = try folderEngine()
        _ = try drive.list("/docs")
        for name in [names[0], names[5], names[10], names[15]] {
            XCTAssertEqual(try drive.read(name, offset: 0, length: 100), files[name])
            drive.waitForFolderReadahead()
        }
        XCTAssertEqual(fetchedFiles(files), [names[0], names[5], names[10], names[15]])
        XCTAssertTrue(drive.folderReadaheadWindows().isEmpty)
    }

    func testFolderReadaheadIgnoresNaturalOrderReaders() throws {
        // page1, page10…page19, page2, page20…page29, page3… in name order; a viewer opens page1, page2, page3.
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("scan"), withIntermediateDirectories: true)
        for index in 1...40 { try seed("scan/page\(index)", Data(repeating: UInt8(index), count: 100)) }
        let drive = try folderEngine()
        _ = try drive.list("/scan")
        for index in 1...3 {
            XCTAssertEqual(try drive.read("/scan/page\(index)", offset: 0, length: 100), Data(repeating: UInt8(index), count: 100))
            drive.waitForFolderReadahead()
        }
        for index in 4...40 { XCTAssertTrue(backend.fetchedBlocks("/scan/page\(index)").isEmpty, "page\(index) was fetched ahead") }
    }

    func testFolderReadaheadStaysWithinCacheBudget() throws {
        let files = try smallFiles(30)
        let names = files.keys.sorted()
        // A 32 KiB cache of 4 KiB blocks allows 32 KiB / 4 / 4 KiB = 2 files ahead.
        let drive = try folderEngine(cache: 32768, policy: FolderReadaheadPolicy(maxFiles: 32, maxConcurrent: 4, maxFileBytes: 4096))
        _ = try drive.list("/docs")
        for name in names[0..<6] { _ = try drive.read(name, offset: 0, length: 100); drive.waitForFolderReadahead() }
        XCTAssertEqual(drive.folderReadaheadWindows()["/docs"], 2)
        XCTAssertEqual(fetchedFiles(files), Set(names[0..<8]), "Readahead didn't run, or ran past its cache budget")
    }

    func testFolderReadaheadSharesOneBudgetAcrossFolders() throws {
        let first = try smallFiles(12, folder: "a"), second = try smallFiles(12, folder: "b")
        let a = first.keys.sorted(), b = second.keys.sorted()
        // A 128 KiB cache allows 128 KiB / 4 / 4 KiB = 8 files ahead across all folders.
        let drive = try folderEngine(cache: 131072, policy: FolderReadaheadPolicy(maxFiles: 8, maxConcurrent: 4, maxFileBytes: 4096))
        _ = try drive.list("/a"); _ = try drive.list("/b")
        for name in a[0..<3] { _ = try drive.read(name, offset: 0, length: 100); drive.waitForFolderReadahead() }
        XCTAssertEqual(drive.folderReadaheadWindows()["/a"], 8)
        for name in b[0..<3] { _ = try drive.read(name, offset: 0, length: 100); drive.waitForFolderReadahead() }
        let windows = drive.folderReadaheadWindows()
        XCTAssertLessThanOrEqual(windows.values.reduce(0, +), 8, "Folder readahead windows exceed the budget: \(windows)")
        XCTAssertEqual(fetchedFiles(second), Set(b[0..<3]), "A second folder fetched ahead past the shared budget")
    }

    func testFolderReadaheadOffForBYOTuning() throws {
        let files = try smallFiles(12)
        let names = files.keys.sorted()
        let drive = try engine(cache: 1 << 20)
        _ = try drive.list("/docs")
        for name in names[0..<6] { _ = try drive.read(name, offset: 0, length: 100) }
        drive.waitForFolderReadahead()
        XCTAssertEqual(EngineTuning.byo.folderReadahead, .disabled)
        XCTAssertEqual(EngineTuning.paraairCloud.folderReadahead, .standard)
        XCTAssertEqual(fetchedFiles(files), Set(names[0..<6]), "BYO tuning fetched ahead")
        XCTAssertTrue(drive.folderReadaheadWindows().isEmpty)
    }

    // MARK: Review fixes (2026-10-12)

    /// Another device publishes a second version; while this engine refreshes it, an
    /// unrelated file is created here. The refresh still counts.
    func testWriterRefreshOverlappingAnotherCreateBasesJournalOnFetchedVersion() throws {
        try seed(Data("aaaa".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        XCTAssertEqual(try drive.stat("/file").size, 4)
        try seed(Data("bbbbbbbb".utf8))
        let gate = gated.hold(.stat, "/file", timing: .after)
        let writer = Background { try drive.write("/file", offset: 0, data: Data("X".utf8)) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        _ = try drive.create("/other", directory: false)
        gate.release.signal()
        XCTAssertEqual(try writer.result(), 1)
        XCTAssertEqual(try drive.stat("/file").size, 8, "The journal is based on the version recorded before the refresh")
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 8), Data("Xbbbbbbb".utf8))
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data("Xbbbbbbb".utf8))
    }

    func testStatRefreshOverlappingAnotherCreateReturnsFetchedVersion() throws {
        try seed(Data("aaaa".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        XCTAssertEqual(try drive.stat("/file").size, 4)
        try seed(Data("bbbbbbbb".utf8))
        var gate = gated.hold(.stat, "/file", timing: .after)
        let changed = Background { try drive.stat("/file") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        _ = try drive.create("/other", directory: false)
        gate.release.signal()
        XCTAssertEqual(try changed.result().size, 8)
        // A removal seen across another change is recorded too: offline, the file is not reported.
        try FileManager.default.removeItem(at: remote.appendingPathComponent("file"))
        gate = gated.hold(.stat, "/file", timing: .after)
        let removed = Background { try drive.stat("/file") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        _ = try drive.create("/another", directory: false)
        gate.release.signal()
        XCTAssertThrowsError(try removed.result()) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
        backend.offline = true
        XCTAssertThrowsError(try drive.stat("/file"), "Offline, the removed file's old metadata answered") {
            XCTAssertEqual(($0 as? DriveError)?.code, ENETDOWN)
        }
    }

    func testReadWhoseRefreshesOverlapOtherChangesReturnsNewVersion() throws {
        try seed(Data("aaaa".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 4), Data("aaaa".utf8))
        try seed(Data("bbbbbbbb".utf8))
        let gates = (0..<3).map { _ in gated.hold(.stat, "/file", timing: .after) }
        let reader = Background { try drive.read("/file", offset: 0, length: 8) }
        // Every refresh of /file the read makes overlaps a create elsewhere.
        for (index, gate) in gates.enumerated() {
            var entered = false
            while !entered && !reader.finished { entered = gate.entered.wait(timeout: .now() + 0.05) == .success }
            guard entered else { break }
            _ = try drive.create("/other-\(index)", directory: false)
            gate.release.signal()
        }
        for gate in gates { gate.release.signal() }
        XCTAssertEqual(try reader.result(), Data("bbbbbbbb".utf8))
    }

    private func cacheFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("cache").path).filter { !$0.hasPrefix(".") }.sorted()
    }

    func testBlockWhoseCacheFileWasDeletedIsCachedAgain() throws {
        let content = Data((0..<10_000).map { UInt8($0 % 251) })
        try seed(content)
        let drive = try engine(cache: 65536)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 10_000), content)
        let names = try cacheFiles()
        XCTAssertEqual(names.count, 3)
        for name in names { try FileManager.default.removeItem(at: state.appendingPathComponent("cache/" + name)) }
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 10_000), content)
        XCTAssertEqual(try cacheFiles(), names, "Blocks whose cache files were deleted are fetched but never cached again")
        let fetched = backend.readBytes
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 10_000), content)
        XCTAssertEqual(backend.readBytes, fetched)
        backend.offline = true
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 10_000), content)
    }

    func testRepinAfterLostCacheFilesRestoresOfflineData() throws {
        let content = Data((0..<8192).map { UInt8($0 % 241) })
        try seed(content)
        let drive = try engine(cache: 65536)
        try drive.pin("/file")
        let names = try cacheFiles()
        XCTAssertEqual(names.count, 2)
        for name in names { try FileManager.default.removeItem(at: state.appendingPathComponent("cache/" + name)) }
        try drive.pin("/file")
        XCTAssertTrue(try XCTUnwrap(drive.status().pins.first).complete)
        XCTAssertEqual(try cacheFiles(), names, "A pin reported complete without its offline data")
        XCTAssertGreaterThan(try drive.status().pinnedBytes, 0)
        backend.offline = true
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 8192), content)
    }

    func testCleanupFailureAfterPublicationDoesNotFailTheUpload() throws {
        try seed(Data("old".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("first".utf8))
        // An orphan payload that cannot be deleted makes the cleanup after publication fail.
        let orphan = state.appendingPathComponent("journal/" + UUID().uuidString + ".data")
        try Data("x".utf8).write(to: orphan)
        XCTAssertEqual(chflags(orphan.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(orphan.path, 0) }
        XCTAssertNoThrow(try drive.fsync("/file"), "A published upload was reported as failed")
        XCTAssertEqual(try remoteData(), Data("first".utf8))
        XCTAssertTrue(try drive.uploads().isEmpty)
        _ = try drive.write("/file", offset: 5, data: Data("-second".utf8))
        try drive.fsync("/file")
        XCTAssertEqual(try remoteData(), Data("first-second".utf8))
    }

    /// While an upload is in flight its journal leaves the table and a writer starts a
    /// new transaction, as after a publication. The failed upload must not put its
    /// sealed snapshot back over the writer's journal.
    func testFailedUploadNeverOverwritesAnotherTransactionsJournal() throws {
        try seed(Data("base".utf8))
        let drive = try engine()
        _ = try drive.write("/file", offset: 0, data: Data("first".utf8))
        let sealed = try transaction(drive)
        let database = state.appendingPathComponent("state.sqlite3")
        var written: Int?
        backend.failBeforeCommit = true
        backend.onCommitOf = { [weak backend] _ in
            backend?.onCommitOf = nil
            try? Database(database).delete("journal", "/file")
            written = try? Background { try drive.write("/file", offset: 0, data: Data("second".utf8)) }.result()
        }
        expectError(EIO, try drive.fsync("/file"))
        XCTAssertEqual(written, 6)
        let probe = try XCTUnwrap(journal("/file"))
        XCTAssertNotEqual(probe.transactionID, sealed, "The failed upload put its journal back over a newer one")
        XCTAssertFalse(probe.sealed)
        XCTAssertEqual(try drive.read("/file", offset: 0, length: 6), Data("second".utf8))
        backend.failBeforeCommit = false
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try remoteData(), Data("second".utf8))
    }

    func testNewFileUnderRemotelyRemovedDirectoryBecomesConflict() throws {
        let drive = try engine()
        _ = try drive.create("/d", directory: true)
        _ = try drive.create("/d/x", directory: false)
        _ = try drive.write("/d/x", offset: 0, data: Data("hello".utf8))
        // Another device removes the directory before the file uploads.
        try FileManager.default.removeItem(at: remote.appendingPathComponent("d"))
        expectError(ENOENT, try drive.fsync("/d/x"))
        let record = try XCTUnwrap(drive.uploads().first)
        XCTAssertEqual(record.state, "conflict", "A publishing rename that failed for a missing parent kept retrying")
        XCTAssertEqual(record.lastErrno, ENOENT)
        let commits = backend.commits
        XCTAssertEqual(try drive.flushUploads().count, 1)
        XCTAssertEqual(backend.commits, commits, "A conflict is not uploaded again")
        XCTAssertEqual(try drive.read("/d/x", offset: 0, length: 5), Data("hello".utf8))
        expectError(ESTALE, try drive.write("/d/x", offset: 5, data: Data("!".utf8)))
    }

    /// A namespace errno from a commit that did publish (a retried storage transaction)
    /// is not a conflict: the fence finds the receipt and the replay settles it.
    func testNamespaceErrnoAfterPublicationIsNotAConflict() throws {
        let drive = try engine()
        _ = try drive.create("/new", directory: false)
        _ = try drive.write("/new", offset: 0, data: Data("data".utf8))
        backend.lostReplyErrno = ENOENT
        backend.failAfterCommit = true
        expectError(ENOENT, try drive.fsync("/new"))
        XCTAssertEqual(try remoteData("new"), Data("data".utf8))
        let probe = try XCTUnwrap(journal("/new"))
        XCTAssertEqual(probe.state, "pending")
        XCTAssertTrue(probe.sealed)
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try remoteData("new"), Data("data".utf8))
    }

    // MARK: Paths storage doesn't have (2026-11-29)

    /// Metadata and absences last a minute, like ParaAir Cloud's; `listings` reuses folder listings for as long.
    private func cloudLikeEngine(_ storage: StorageBackend? = nil, listings: Bool = false) throws -> Engine {
        try Engine(backend: storage ?? backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                   maxJournalBytes: 1 << 20, tuning: EngineTuning(metadataLifetimeNanoseconds: 60_000_000_000,
                                                                listingLifetimeNanoseconds: listings ? 60_000_000_000 : 0))
    }
    private func change(_ cursor: Int64, _ change: String, _ kind: String, _ path: String, from: String? = nil) -> ParaAirCloudChange {
        ParaAirCloudChange(cursor: cursor, change: change, kind: kind, path: path, fromPath: from, at: "", author: ParaAirCloudAuthor())
    }

    /// A lookup storage answers ENOENT is remembered: the create that follows it (FSKit looks a name up first) and
    /// later lookups don't ask storage again.
    func testAPathStorageDoesNotHaveIsAskedOnceAndCreatedWithoutAskingAgain() throws {
        let drive = try cloudLikeEngine()
        _ = try drive.stat("/")
        let start = backend.stats
        expectError(ENOENT, try drive.stat("/new"))
        expectError(ENOENT, try drive.stat("/new"))
        XCTAssertEqual(backend.stats - start, 1)
        _ = try drive.create("/new", directory: false)
        XCTAssertEqual(backend.stats - start, 1, "the create's own existence check was answered by the lookup's")
        XCTAssertEqual(try drive.stat("/new").size, 0)
        expectError(ENOENT, try drive.stat("/folder"))
        XCTAssertEqual(try drive.create("/folder", directory: true).kind, .directory)
        XCTAssertEqual(try drive.stat("/folder").kind, .directory)
        XCTAssertEqual(backend.stats - start, 2)
    }

    /// mkdir still claims the name in storage: a folder another device made after this Mac's lookup fails with EEXIST,
    /// and the stale absence goes with it.
    func testMkdirStillFailsWhenAnotherDeviceMadeTheFolderAfterTheLookup() throws {
        let drive = try cloudLikeEngine()
        expectError(ENOENT, try drive.stat("/claim"))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("claim"), withIntermediateDirectories: false)
        expectError(EEXIST, try drive.create("/claim", directory: true))
        XCTAssertEqual(try drive.stat("/claim").kind, .directory)
    }

    /// The change feed, and the end of the metadata lifetime, end a remembered absence.
    func testTheChangeFeedAndTheLifetimeEndARememberedAbsence() throws {
        let drive = try cloudLikeEngine()
        expectError(ENOENT, try drive.stat("/c"))
        try seed("c", Data("c".utf8))
        expectError(ENOENT, try drive.stat("/c"))
        _ = try drive.applyRemoteChanges([change(1, "create", "file", "/c")])
        XCTAssertEqual(try drive.stat("/c").size, 1)
        // A folder the feed names takes the absences inside it along: here it was moved in from elsewhere.
        expectError(ENOENT, try drive.stat("/d/x"))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        try seed("d/x", Data("xx".utf8))
        expectError(ENOENT, try drive.stat("/d/x"))
        _ = try drive.applyRemoteChanges([change(2, "move", "directory", "/d", from: "/e")])
        XCTAssertEqual(try drive.stat("/d/x").size, 2)
        let brief = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20, tuning: EngineTuning(metadataLifetimeNanoseconds: 200_000_000))
        expectError(ENOENT, try brief.stat("/late"))
        try seed("late", Data("late".utf8))
        expectError(ENOENT, try brief.stat("/late"))
        usleep(250_000)
        XCTAssertEqual(try brief.stat("/late").size, 4)
    }

    /// A fresh listing of the folder answers for names it doesn't have, without storage; a pending local file still shows.
    func testAFreshListingAnswersThatANameIsAbsent() throws {
        try seed("a", Data("a".utf8))
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.stat("/")
        _ = try drive.list("/")
        let start = backend.stats
        expectError(ENOENT, try drive.stat("/b"))
        XCTAssertEqual(try drive.stat("/a").size, 1)
        _ = try drive.create("/b", directory: false)
        XCTAssertEqual(try drive.stat("/b").size, 0, "a file created here shows at once")
        XCTAssertEqual(backend.stats, start)
        try seed("z", Data("z".utf8))
        _ = try drive.applyRemoteChanges([change(1, "create", "file", "/z")])
        XCTAssertEqual(try drive.stat("/z").size, 1, "a change the feed names drops the listing")
    }

    /// An ENOENT storage gave for a path that this process, or another on the drive's state, created meanwhile isn't
    /// remembered.
    func testAnAbsenceSeenAcrossALocalCreateIsNotRemembered() throws {
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        var gate = gated.hold(.stat, "/p", timing: .after)
        var lookup = Background { try drive.stat("/p") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let other = try cloudLikeEngine()
        XCTAssertEqual(try other.create("/p", directory: true).kind, .directory)
        gate.release.signal()
        expectError(ENOENT, try lookup.result())
        XCTAssertEqual(try drive.stat("/p").kind, .directory, "the ENOENT from before another process made the folder was kept")
        gate = gated.hold(.stat, "/q", timing: .after)
        lookup = Background { try drive.stat("/q") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        _ = try drive.create("/q", directory: false)
        try drive.fsync("/q")
        gate.release.signal()
        expectError(ENOENT, try lookup.result())
        XCTAssertEqual(try drive.stat("/q").size, 0, "the ENOENT from before this process made the file was kept")
    }

    /// This Mac's own rename and delete leave the old names known absent; the destination shows.
    func testARenameAndADeleteRememberTheOldNameAsAbsent() throws {
        try seed("a", Data("a".utf8)); try seed("b", Data("b".utf8))
        let drive = try cloudLikeEngine()
        expectError(ENOENT, try drive.stat("/c"))
        try drive.move("/a", to: "/c")
        XCTAssertEqual(try drive.stat("/c").size, 1, "the destination remembered as absent shows")
        try drive.remove("/b", directory: false)
        let start = backend.stats
        expectError(ENOENT, try drive.stat("/a"))
        expectError(ENOENT, try drive.stat("/b"))
        XCTAssertEqual(backend.stats, start)
    }

    // MARK: Renames and removals forget only what they touch (2026-11-29)

    /// A rename drops what this Mac remembers at both names and beneath them, and the two folders' listings. Everything
    /// else (other files, other folders' listings) still answers without storage.
    func testARenameForgetsOnlyWhatItTouched() throws {
        try seed("a", Data("a".utf8)); try seed("b", Data("b".utf8))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        try seed("d/x", Data("x".utf8))
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.list("/"); _ = try drive.list("/d")
        for path in ["/a", "/b", "/d", "/d/x"] { _ = try drive.stat(path) }
        let (stats, lists) = (backend.stats, backend.lists)
        try drive.move("/a", to: "/c")
        for path in ["/b", "/d", "/d/x"] { _ = try drive.stat(path) }
        XCTAssertEqual(try drive.list("/d").map(\.name), ["x"])
        expectError(ENOENT, try drive.stat("/a"))
        XCTAssertEqual(backend.stats, stats, "a rename sent other names' lookups to storage")
        XCTAssertEqual(backend.lists, lists, "a rename dropped another folder's listing")
        XCTAssertEqual(try drive.list("/").map(\.name), ["b", "c", "d"])
        XCTAssertEqual(backend.lists, lists + 1, "the destination's folder is listed again (this storage doesn't give the moved entry)")
        XCTAssertEqual(try drive.stat("/c").size, 1)
        // A folder's rename takes everything beneath it along.
        try drive.move("/d", to: "/e")
        XCTAssertEqual(try drive.stat("/e/x").size, 1)
        expectError(ENOENT, try drive.stat("/d/x"))
        XCTAssertEqual(try drive.list("/e").map(\.name), ["x"])
        XCTAssertEqual(try drive.stat("/b").size, 1)
    }

    /// A removal drops what this Mac remembers at the path and beneath it and takes it out of its folder's saved listing;
    /// the rest still answers without storage.
    func testARemovalForgetsOnlyWhatItTouched() throws {
        try seed("a", Data("a".utf8)); try seed("b", Data("b".utf8))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.list("/"); _ = try drive.list("/d")
        for path in ["/a", "/b", "/d"] { _ = try drive.stat(path) }
        let (stats, lists) = (backend.stats, backend.lists)
        try drive.remove("/a", directory: false)
        XCTAssertEqual(try drive.list("/").map(\.name), ["b", "d"])
        XCTAssertEqual(try drive.stat("/b").size, 1)
        try drive.remove("/d", directory: true)
        XCTAssertEqual(try drive.list("/").map(\.name), ["b"])
        expectError(ENOENT, try drive.stat("/a")); expectError(ENOENT, try drive.stat("/d"))
        XCTAssertEqual(backend.stats, stats); XCTAssertEqual(backend.lists, lists)
    }

    /// A folder this Mac makes is known empty: lookups in it (FSKit's, before each create) don't ask storage, and the
    /// folder shows in its parent's saved listing.
    func testAFolderMadeHereIsKnownEmpty() throws {
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.stat("/"); _ = try drive.list("/")
        let (stats, lists) = (backend.stats, backend.lists)
        _ = try drive.create("/new", directory: true)
        for name in ["a", "b", "c"] {
            expectError(ENOENT, try drive.stat("/new/" + name))
            _ = try drive.create("/new/" + name, directory: false)
        }
        XCTAssertEqual(try drive.list("/new").map(\.name), ["a", "b", "c"])
        XCTAssertEqual(try drive.list("/").map(\.name), ["new"])
        XCTAssertEqual(backend.stats, stats); XCTAssertEqual(backend.lists, lists)
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(try drive.list("/new").map(\.size), [0, 0, 0])
        XCTAssertEqual(backend.lists, lists, "this Mac's uploads went into the saved listing")
    }

    /// Another process on the drive's state renames a file while this one lists its folder and looks it up: neither
    /// answer, which storage gave before the rename, is kept.
    func testALookupAndListingInFlightAcrossAnotherProcesssRenameAreNotKept() throws {
        try seed("a", Data("a".utf8))
        let gated = GatedBackend(backend)
        let drive = try Engine(backend: gated, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20, tuning: EngineTuning(metadataLifetimeNanoseconds: 60_000_000_000,
                                                                            listingLifetimeNanoseconds: 60_000_000_000))
        let other = try cloudLikeEngine(listings: true)
        let listGate = gated.hold(.list, "/", timing: .after), statGate = gated.hold(.stat, "/a", timing: .after)
        let listing = Background { try drive.list("/") }, lookup = Background { try drive.stat("/a") }
        XCTAssertEqual(listGate.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(statGate.entered.wait(timeout: .now() + 5), .success)
        try other.move("/a", to: "/c")
        listGate.release.signal(); statGate.release.signal()
        XCTAssertEqual(try listing.result().map(\.name), ["a"], "storage answered before the rename")
        XCTAssertEqual(try lookup.result().size, 1)
        expectError(ENOENT, try drive.stat("/a"))
        XCTAssertEqual(try drive.list("/").map(\.name), ["c"])
    }

    // MARK: Renames, removals and mkdirs in storage don't hold the state lock (2026-11-29)

    /// While a rename, a removal or a mkdir waits for storage, the rest of the drive goes on: cached reads, lookups,
    /// new files and other renames elsewhere.
    func testNamespaceChangesInStorageDoNotHoldTheStateLock() throws {
        try seed("a", Data("a".utf8)); try seed("b", Data("bbbb".utf8)); try seed("gone", Data("g".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated)
        XCTAssertEqual(try drive.read("/b", offset: 0, length: 4), Data("bbbb".utf8))
        _ = try drive.stat("/"); _ = try drive.stat("/gone")
        for (operation, path, change) in [(GatedBackend.Operation.move, "/a", { try drive.move("/a", to: "/a2") }),
                                          (.remove, "/gone", { try drive.remove("/gone", directory: false) }),
                                          (.mkdir, "/folder", { _ = try drive.create("/folder", directory: true) })] {
            let gate = gated.hold(operation, path)
            let held = Background { try change() }
            XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
            let elapsed = try seconds {
                XCTAssertEqual(try drive.read("/b", offset: 1, length: 2), Data("bb".utf8))
                XCTAssertEqual(try drive.stat("/b").size, 4)
                let name = "/new-" + operation.rawValue
                _ = try drive.create(name, directory: false)
                _ = try drive.write(name, offset: 0, data: Data("n".utf8))
            }
            XCTAssertLessThan(elapsed, 2, "\(operation) in storage held up the drive")
            XCTAssertFalse(held.finished)
            gate.release.signal()
            try held.result()
        }
        XCTAssertEqual(try drive.stat("/a2").size, 1)
        expectError(ENOENT, try drive.stat("/gone"))
        XCTAssertEqual(try drive.stat("/folder").kind, .directory)
    }

    /// A write to a file inside a folder whose rename is in storage waits for it (here from another engine on the
    /// drive's state, as the CLI would), then finds the file gone instead of starting a journal at the old path.
    func testAWriteUnderAFolderBeingRenamedWaitsAndLeavesNoJournalBehind() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        try seed("d/x", Data("x".utf8))
        let gated = GatedBackend(backend), mover = try gatedEngine(gated), writer = try cloudLikeEngine()
        XCTAssertEqual(try writer.stat("/d/x").size, 1)
        let gate = gated.hold(.move, "/d")
        let rename = Background { try mover.move("/d", to: "/e") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let write = Background { try writer.write("/d/x", offset: 0, data: Data("late".utf8)) }
        usleep(300_000)
        XCTAssertFalse(write.finished, "a write under a folder being renamed didn't wait for it")
        gate.release.signal()
        try rename.result()
        XCTAssertThrowsError(try write.result()) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
        XCTAssertTrue(try writer.uploads().isEmpty, "the write left a journal at the old path")
        XCTAssertEqual(try writer.read("/e/x", offset: 0, length: 1), Data("x".utf8))
    }

    /// Fences of a process that is gone (a crash during a rename) don't hold anything up.
    func testAFenceOfAProcessThatIsGoneIsIgnored() throws {
        struct Fence: Codable { var id: String; var paths: [String]; var pid: Int32; var at: Int64 }
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run(); finished.waitUntilExit()
        let drive = try cloudLikeEngine()
        try Database(state.appendingPathComponent("state.sqlite3"))
            .put("nsbusy", "stale", Fence(id: "stale", paths: ["/"], pid: finished.processIdentifier, at: nanoseconds()))
        let elapsed = try seconds {
            _ = try drive.create("/f", directory: false)
            _ = try drive.write("/f", offset: 0, data: Data("f".utf8))
            _ = try drive.create("/dir", directory: true)
        }
        XCTAssertLessThan(elapsed, 2)
        let left: [Fence] = try Database(state.appendingPathComponent("state.sqlite3")).all("nsbusy")
        XCTAssertTrue(left.isEmpty, "the stale fence was kept")
    }

    // MARK: Absences without a live change feed, fence waits (2026-12-01 audit B1, B4)

    /// Without a live change feed, a file another device makes shows at the next lookup after a short while, not after
    /// the metadata lifetime; while a follower says the feed is live (noteChangeFeedLive), the absence holds as before.
    func testAnAbsenceIsTrustedBrieflyUnlessTheFeedIsLive() throws {
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20,
                               tuning: EngineTuning(metadataLifetimeNanoseconds: 120_000_000_000, listingLifetimeNanoseconds: 120_000_000_000,
                                                    unfollowedAbsenceLifetimeNanoseconds: 200_000_000))
        XCTAssertThrowsError(try drive.stat("/elsewhere")) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
        try seed("elsewhere", Data("made on another device".utf8))
        let asked = backend.stats
        XCTAssertThrowsError(try drive.stat("/elsewhere"), "a lookup right after asked storage again")
        XCTAssertEqual(backend.stats, asked)
        usleep(300_000)
        XCTAssertEqual(try drive.stat("/elsewhere").size, 22, "another device's file stayed missing without a live feed")

        // With the feed live, a recorded absence and a saved listing that lacks a name hold for the metadata lifetime.
        try drive.noteChangeFeedLive(for: 60)
        XCTAssertThrowsError(try drive.stat("/later"))
        _ = try drive.list("/")
        try seed("later", Data("x".utf8)); try seed("listed", Data("y".utf8))
        usleep(300_000)
        let before = backend.stats
        XCTAssertThrowsError(try drive.stat("/later")); XCTAssertThrowsError(try drive.stat("/listed"))
        XCTAssertEqual(backend.stats, before, "a live feed's absence asked storage")
        // The follower stops: absences are short-lived again.
        try drive.noteChangeFeedDown()
        XCTAssertEqual(try drive.stat("/later").size, 1)
        XCTAssertEqual(try drive.stat("/listed").size, 1)
    }

    /// Offline, what was found absent within the metadata lifetime still answers ENOENT once the brief trust has run out
    /// (storage can't be asked), so a file can be created offline in a folder listed a while ago.
    func testAnAbsenceStillAnswersOffline() throws {
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20,
                               tuning: EngineTuning(metadataLifetimeNanoseconds: 120_000_000_000, listingLifetimeNanoseconds: 120_000_000_000,
                                                    unfollowedAbsenceLifetimeNanoseconds: 100_000_000))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: true)
        try seed("d/here", Data("h".utf8))
        _ = try drive.list("/"); _ = try drive.list("/d")
        XCTAssertThrowsError(try drive.stat("/d/gone"))
        usleep(200_000)
        backend.offline = true
        XCTAssertThrowsError(try drive.stat("/d/gone")) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
        XCTAssertEqual(try drive.create("/d/new offline", directory: false).path, "/d/new offline")
        _ = try drive.write("/d/new offline", offset: 0, data: Data("n".utf8))
        backend.offline = false
        XCTAssertTrue(try drive.flushUploads().isEmpty)
    }

    /// A create after another process's lease expired asks storage, so it doesn't make a file that already exists there.
    func testACreateAsksStorageOnceTheFeedLeaseLapses() throws {
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20,
                               tuning: EngineTuning(metadataLifetimeNanoseconds: 120_000_000_000, listingLifetimeNanoseconds: 120_000_000_000,
                                                    unfollowedAbsenceLifetimeNanoseconds: 100_000_000))
        try drive.noteChangeFeedLive(for: 0.2)
        XCTAssertThrowsError(try drive.stat("/report.txt"))
        try seed("report.txt", Data("theirs".utf8))
        usleep(300_000)
        XCTAssertThrowsError(try drive.create("/report.txt", directory: false)) { XCTAssertEqual(($0 as? DriveError)?.code, EEXIST) }
    }

    /// A write waiting for a rename above it (its fence) checks the fence in the state database, not storage: a
    /// rename held for 300 ms costs the writer a stat or two, not one every 5 ms.
    func testAWriterWaitingOnAFenceDoesNotAskStorage() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: true)
        try seed("d/x", Data("x".utf8))
        let gated = GatedBackend(backend), drive = try gatedEngine(gated, lifetime: 0)
        _ = try drive.stat("/d/x")
        let gate = gated.hold(.move, "/d")
        let rename = Background { try drive.move("/d", to: "/e") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let asked = backend.stats
        let write = Background { try drive.write("/d/x", offset: 0, data: Data("y".utf8)) }
        usleep(300_000)
        XCTAssertFalse(write.finished)
        XCTAssertLessThanOrEqual(backend.stats - asked, 2, "a writer waiting on a fence asked storage over and over")
        gate.release.signal()
        try rename.result()
        // The folder moved; whatever the write then found, it finished once the fence lifted.
        _ = try? write.result()
        XCTAssertTrue(write.finished)
    }

    // MARK: Background uploads side by side (2026-11-29)

    private func sideBySideEngine(lanes: Int, changesPerMinute: Int? = nil) throws -> Engine {
        try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                   maxJournalBytes: 64 << 20, tuning: EngineTuning(uploadLanes: lanes, changesPerMinute: changesPerMinute))
    }
    /// The background pass's choice of files, without waiting for them to go idle.
    private let backgroundNow = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1,
                                             respectsBackoff: true, uploadsSideBySide: true)
    /// Commits in flight at once, as storage sees them, and the most seen.
    private final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var now = 0, most = 0
        private(set) var whenLarge = 0
        func enter(_ path: String) { lock.withLock { now += 1; most = max(most, now); if path == "/large" { whenLarge = now } } }
        func leave() { lock.withLock { now -= 1 } }
        var highest: Int { lock.withLock { most } }
    }

    /// A background pass uploads small files several at a time; a large one goes alone. An explicit flush still goes
    /// one file at a time.
    func testABackgroundPassUploadsSmallFilesSideBySide() throws {
        let drive = try sideBySideEngine(lanes: 4), inFlight = InFlight()
        backend.onCommitOf = { path in inFlight.enter(path); usleep(100_000); inFlight.leave() }
        for index in 0..<8 {
            _ = try drive.create("/small\(index)", directory: false)
            _ = try drive.write("/small\(index)", offset: 0, data: Data("s\(index)".utf8))
        }
        _ = try drive.create("/large", directory: false)
        _ = try drive.write("/large", offset: 0, data: Data(repeating: 7, count: 5 << 20))
        XCTAssertTrue(try drive.flushUploads(policy: backgroundNow).isEmpty)
        XCTAssertEqual(inFlight.highest, 4)
        XCTAssertEqual(inFlight.whenLarge, 1, "a large file uploaded beside others")
        XCTAssertEqual(try remoteData("small7"), Data("s7".utf8))
        XCTAssertEqual(try remoteData("large").count, 5 << 20)
        let explicit = InFlight()
        backend.onCommitOf = { path in explicit.enter(path); usleep(20_000); explicit.leave() }
        for index in 0..<4 { _ = try drive.write("/small\(index)", offset: 0, data: Data("t".utf8)) }
        XCTAssertTrue(try drive.flushUploads().isEmpty)
        XCTAssertEqual(explicit.highest, 1, "an explicit flush uploaded side by side")
    }

    /// A pass stops starting uploads once the minute's change budget is spent (each upload counts two); the next pass
    /// goes on from there, and an explicit flush isn't held back.
    func testTheChangeBudgetStopsABackgroundPass() throws {
        let drive = try sideBySideEngine(lanes: 4, changesPerMinute: 6)
        for index in 0..<5 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 2)
        XCTAssertEqual(backend.commits, 3)
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 2, "the next pass in the same minute sent more")
        XCTAssertTrue(try drive.flushUploads(policy: .immediate).isEmpty)
        XCTAssertEqual(backend.commits, 5)
    }

    /// The service throttling this person (EAGAIN, rate_limited) ends the pass and pauses background uploads (15 s
    /// when it doesn't say how long): the next pass a second later starts none. Once the pause ends, the file that was
    /// refused waits for its retry and the others go.
    func testStorageAskingToSlowDownEndsABackgroundPass() throws {
        let drive = try sideBySideEngine(lanes: 1, changesPerMinute: 480)
        let budget = ChangeBudget(), clock = Clock()
        budget.uptime = { clock.now }
        drive.useChangeBudget(budget)
        for index in 0..<4 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        backend.failNotDispatchedError = throttled()
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 4)
        XCTAssertEqual(backend.commits, 1, "the pass went on after storage asked it to slow down")
        backend.failNotDispatchedError = nil
        XCTAssertEqual(drive.uploadsPausedFor ?? 0, 15, accuracy: 0.01)
        clock.advance(seconds: 1)
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 4)
        XCTAssertEqual(backend.commits, 1, "a background pass started uploads while storage had asked to slow down")
        clock.advance(seconds: 15)
        XCTAssertNil(drive.uploadsPausedFor)
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).map(\.path), ["/f0"], "the refused file didn't wait for its retry")
        XCTAssertEqual(backend.commits, 4)
    }

    /// Two drives of one account (or the app and the extension on one drive) draw from one budget: what one sent this
    /// minute holds back the other's background pass.
    func testDrivesOfOneAccountShareTheChangeBudget() throws {
        let first = try sideBySideEngine(lanes: 4, changesPerMinute: 6)
        let otherRemote = work.appendingPathComponent("remote2"), otherState = work.appendingPathComponent("state2")
        let otherBackend = try ObservedBackend(otherRemote)
        let second = try Engine(backend: otherBackend, stateDirectory: otherState, cacheLimitBytes: 65536, minFreeBytes: 0, blockSize: 4096,
                                maxJournalBytes: 64 << 20, tuning: EngineTuning(uploadLanes: 4, changesPerMinute: 6))
        let directory = work.appendingPathComponent("budgets")
        // Separate objects on one file, as in separate processes.
        first.useChangeBudget(try ChangeBudget(directory: directory, key: "account-1"))
        second.useChangeBudget(try ChangeBudget(directory: directory, key: "account-1"))
        for index in 0..<2 { _ = try first.create("/a\(index)", directory: false); _ = try first.write("/a\(index)", offset: 0, data: Data("a".utf8)) }
        for index in 0..<3 { _ = try second.create("/b\(index)", directory: false); _ = try second.write("/b\(index)", offset: 0, data: Data("b".utf8)) }
        XCTAssertTrue(try first.flushUploads(policy: backgroundNow).isEmpty)
        XCTAssertEqual(try second.flushUploads(policy: backgroundNow).count, 2, "the second drive ignored the first's changes")
        XCTAssertEqual(otherBackend.commits, 1)
    }

    private func throttled(retryAfter: Int? = nil) -> DriveError {
        DriveError(EAGAIN, "ParaAir Cloud is busy", disposition: .attemptNotDispatched, rateLimited: true, retryAfterSeconds: retryAfter)
    }

    /// Only the service throttling this person pauses the account: another EAGAIN (one busy chunk, a locked keychain)
    /// ends the pass as before, and the next pass goes on.
    func testOnlyAThrottlePausesUploads() throws {
        let drive = try sideBySideEngine(lanes: 1, changesPerMinute: 480)
        for index in 0..<2 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        backend.failNotDispatched = EAGAIN
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 2)
        XCTAssertEqual(backend.commits, 1)
        backend.failNotDispatched = nil
        XCTAssertNil(drive.uploadsPausedFor, "an EAGAIN that wasn't a throttle paused the account")
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).map(\.path), ["/f0"])
        XCTAssertEqual(backend.commits, 2)
    }

    /// A `.sync` pass (FSKit `synchronize`) while the account is throttled returns at once, as one that met the 429
    /// itself did, instead of waiting out the pause; so does one throttled midway.
    func testASyncPassDoesNotWaitOutAThrottle() throws {
        let drive = try sideBySideEngine(lanes: 2, changesPerMinute: 480)
        for index in 0..<3 {
            _ = try drive.create("/s\(index)", directory: false)
            _ = try drive.write("/s\(index)", offset: 0, data: Data("s".utf8))
        }
        drive.changeBudget.pause(600_000_000_000, window: 60_000_000_000)
        var left: [UploadRecord] = []
        XCTAssertLessThan(try seconds { left = try drive.flushUploads(policy: .sync) }, 2, "a sync waited out the pause")
        XCTAssertEqual(left.count, 3)
        XCTAssertEqual(backend.commits, 0)
        drive.useChangeBudget(ChangeBudget())
        backend.failNotDispatchedError = throttled(retryAfter: 600)
        XCTAssertLessThan(try seconds { left = try drive.flushUploads(policy: .sync) }, 2, "a sync throttled midway waited")
        XCTAssertEqual(left.count, 3)
        backend.failNotDispatchedError = nil
    }

    /// The pause lasts as long as storage said (Retry-After), and an explicit flush isn't held back by it.
    func testASlowDownPausesForRetryAfterButNotAnExplicitFlush() throws {
        let drive = try sideBySideEngine(lanes: 2, changesPerMinute: 480)
        let budget = ChangeBudget(), clock = Clock()
        budget.uptime = { clock.now }
        drive.useChangeBudget(budget)
        _ = try drive.create("/a", directory: false)
        _ = try drive.write("/a", offset: 0, data: Data("a".utf8))
        backend.failNotDispatchedError = throttled(retryAfter: 40)
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 1)
        backend.failNotDispatchedError = nil
        XCTAssertEqual(drive.uploadsPausedFor ?? 0, 40, accuracy: 0.01)
        clock.advance(seconds: 30)
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 1, "a background pass ignored Retry-After")
        XCTAssertTrue(try drive.flushUploads(policy: .immediate).isEmpty, "an explicit flush waited for the pause")
    }

    /// A non-pressure `.sync` flush (FSKit `synchronize`) uploads small files across `tuning.uploadLanes` at once,
    /// includes newly written and open files immediately, skips files still in retry backoff, and tries even when the
    /// drive was marked offline.
    func testSyncPolicyUploadsSmallFilesSideBySide() throws {
        let drive = try sideBySideEngine(lanes: 4)
        _ = try drive.create("/failing", directory: false)
        _ = try drive.write("/failing", offset: 0, data: Data("fail".utf8))
        backend.failNotDispatched = ENETDOWN
        XCTAssertEqual(try drive.flushUploads(policy: .sync).map(\.lastErrno), [ENETDOWN])
        XCTAssertTrue(try drive.status().offline)
        backend.failNotDispatched = nil

        let inFlight = InFlight()
        backend.onCommitOf = { path in inFlight.enter(path); usleep(100_000); inFlight.leave() }
        for index in 0..<8 {
            _ = try drive.create("/small\(index)", directory: false)
            _ = try drive.write("/small\(index)", offset: 0, data: Data("s\(index)".utf8))
        }
        _ = try drive.create("/large", directory: false)
        _ = try drive.write("/large", offset: 0, data: Data(repeating: 7, count: 5 << 20))

        // `.sync` does not wait for the 15 s offline probe, uploads open files at 0 s idle, and leaves `/failing` in backoff.
        let remaining = try drive.flushUploads(policy: .sync) { $0 == "/small0" }
        XCTAssertEqual(remaining.map(\.path), ["/failing"])
        XCTAssertEqual(inFlight.highest, 4, ".sync fell back to single-lane uploads")
        XCTAssertEqual(inFlight.whenLarge, 1, "a large file uploaded beside others")
        XCTAssertFalse(try drive.status().offline)
        XCTAssertEqual(try remoteData("small0"), Data("s0".utf8))
        XCTAssertEqual(try remoteData("small7"), Data("s7".utf8))
        XCTAssertEqual(try remoteData("large").count, 5 << 20)
    }

    /// When pending small files exceed one window's `changesPerMinute` budget, `.sync` paces across windows using all
    /// upload lanes and drains every non-backoff upload cleanly without triggering 429 (`EAGAIN`).
    func testSyncPolicyPacesAcrossChangeBudgetWithoutHittingRateLimits() throws {
        let windowNs: UInt64 = 250_000_000
        let drive = try sideBySideEngine(lanes: 4, changesPerMinute: 8)
        drive.changeBudgetWindowNanoseconds = windowNs

        final class RateLimiter: @unchecked Sendable {
            private let lock = NSLock()
            private var seenAt: [UInt64] = []
            private(set) var rateLimited = 0
            let windowNs: UInt64
            let maxCommitsPerWindow: Int
            init(windowNs: UInt64, maxCommitsPerWindow: Int) {
                self.windowNs = windowNs; self.maxCommitsPerWindow = maxCommitsPerWindow
            }
            func check() throws {
                try lock.withLock {
                    let now = DispatchTime.now().uptimeNanoseconds
                    seenAt.removeAll { now &- $0 >= windowNs }
                    if seenAt.count + 1 > maxCommitsPerWindow {
                        rateLimited += 1
                        throw DriveError(EAGAIN, "rate_limited", disposition: .attemptNotDispatched)
                    }
                    seenAt.append(now)
                }
            }
        }

        let limiter = RateLimiter(windowNs: windowNs, maxCommitsPerWindow: 4)
        let inFlight = InFlight()
        backend.onCommitOf = { path in
            inFlight.enter(path)
            usleep(40_000)
            inFlight.leave()
            try? limiter.check()
        }
        for index in 0..<10 {
            _ = try drive.create("/p\(index)", directory: false)
            _ = try drive.write("/p\(index)", offset: 0, data: Data("p\(index)".utf8))
        }
        XCTAssertTrue(try drive.flushUploads(policy: .sync).isEmpty, "non-backoff uploads were left pending after .sync")
        XCTAssertEqual(inFlight.highest, 4)
        XCTAssertEqual(limiter.rateLimited, 0, ".sync exceeded the per-window change budget")
        XCTAssertEqual(backend.commits, 10)
    }

    /// Path components over 255 UTF-8 bytes fail with ENAMETOOLONG rather than EINVAL or creating a stuck local journal.
    func testPathComponentOver255BytesThrowsNameTooLong() throws {
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.list("/")
        let ok255 = "/" + String(repeating: "n", count: 251) + ".txt"
        let bad256 = "/" + String(repeating: "n", count: 252) + ".txt"
        _ = try drive.create(ok255, directory: false)
        expectError(ENAMETOOLONG, try drive.create(bad256, directory: false))
        expectError(ENAMETOOLONG, try drive.create(bad256, directory: true))
        expectError(ENAMETOOLONG, try drive.move(ok255, to: bad256))
    }

    /// An upload running longer than `changeBudgetWindowNanoseconds` keeps its reservation pinned while in flight and
    /// starts its rolling expiry window only when the commit completes.
    func testLongInFlightUploadRetainsBudgetReservationUntilCompletion() throws {
        let drive = try sideBySideEngine(lanes: 2, changesPerMinute: 2)
        drive.changeBudgetWindowNanoseconds = 80_000_000 // 80 ms
        _ = try drive.create("/slow", directory: false)
        _ = try drive.write("/slow", offset: 0, data: Data("slow".utf8))
        _ = try drive.create("/after", directory: false)
        _ = try drive.write("/after", offset: 0, data: Data("after".utf8))

        backend.onCommitOf = { path in
            if path == "/slow" { usleep(150_000) } // 150 ms > 80 ms window
        }
        // Background pass (non-waiting): `/slow` consumes the 2-change budget and runs 150 ms; `/after` stops for budget.
        var firstOnce = true
        let origHook = backend.onCommitOf
        backend.onCommitOf = { path in
            origHook?(path)
            if path == "/slow", firstOnce { firstOnce = false }
        }
        let rem1 = try drive.flushUploads(policy: backgroundNow)
        XCTAssertEqual(rem1.map(\.path), ["/after"])
        // Immediately after `/slow` finishes, its 80 ms window has JUST started (not expired during the 150 ms upload),
        // so an immediate second non-waiting background pass still sees the budget full!
        let rem2 = try drive.flushUploads(policy: backgroundNow)
        XCTAssertEqual(rem2.map(\.path), ["/after"], "in-flight reservation was pruned before completion")
        usleep(100_000)
        XCTAssertTrue(try drive.flushUploads(policy: backgroundNow).isEmpty)
    }

    /// When a concurrent write arrives during `.sync` after `syncOne` began, `.sync` skips that newer tail immediately
    /// without sleeping on `reserveChangeBudget` for another budget window.
    func testSyncPolicySkipsPostStartConcurrentTailWithoutWaitingForBudget() throws {
        let drive = try sideBySideEngine(lanes: 1, changesPerMinute: 2)
        drive.changeBudgetWindowNanoseconds = 5_000_000_000 // 5 s window — waiting on it would take ~5 s!
        _ = try drive.create("/active", directory: false)
        _ = try drive.write("/active", offset: 0, data: Data("v1".utf8))

        var wroteConcurrently = false
        backend.onCommitOf = { path in
            if path == "/active", !wroteConcurrently {
                wroteConcurrently = true
                _ = try? drive.write("/active", offset: 2, data: Data("-tail".utf8))
            }
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let rem = try drive.flushUploads(policy: .sync)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000
        XCTAssertEqual(rem.map(\.path), ["/active"], "post-start concurrent tail remains for next pass")
        XCTAssertLessThan(elapsedMs, 1500, ".sync unnecessarily waited on the 5 s change budget for an ineligible tail")
    }

    // MARK: Review fixes (2026-11-29)

    /// A rename whose answer is lost may have happened: nothing this Mac remembered there (the destination's absence,
    /// the source's details) answers afterwards.
    func testARenameWhoseAnswerIsLostForgetsBothNames() throws {
        try seed("a", Data("a".utf8))
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.list("/"); _ = try drive.stat("/a")
        expectError(ENOENT, try drive.stat("/b"))
        backend.loseMoveReply = true
        expectError(ECONNRESET, try drive.move("/a", to: "/b"))
        XCTAssertEqual(try drive.stat("/b").size, 1)
        expectError(ENOENT, try drive.stat("/a"))
        XCTAssertEqual(try drive.list("/").map(\.name), ["b"])
    }

    /// mkdir's EEXIST also ends an absence a saved listing of the folder answered.
    func testMkdirsEEXISTDropsTheFoldersListing() throws {
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.list("/")
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("x"), withIntermediateDirectories: false)
        expectError(ENOENT, try drive.stat("/x"))
        expectError(EEXIST, try drive.create("/x", directory: true))
        XCTAssertEqual(try drive.stat("/x").kind, .directory)
        XCTAssertEqual(try drive.list("/").map(\.name), ["x"])
    }

    /// Another process renames a folder from start to end while this one looks a file in it up before writing: the
    /// write asks storage again instead of starting a journal at the old path.
    func testAWriteWhoseLookupPredatesAnotherProcesssRenameAsksAgain() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        try seed("d/x", Data("x".utf8))
        let gated = GatedBackend(backend), writer = try gatedEngine(gated, lifetime: 0), mover = try cloudLikeEngine()
        let gate = gated.hold(.stat, "/d/x", timing: .after)
        let write = Background { try writer.write("/d/x", offset: 0, data: Data("late".utf8)) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        try mover.move("/d", to: "/e")
        gate.release.signal()
        XCTAssertThrowsError(try write.result()) { XCTAssertEqual(($0 as? DriveError)?.code, ENOENT) }
        XCTAssertTrue(try writer.uploads().isEmpty, "the write started a journal at the old path")
    }

    /// Upgraded databases contain cached rows written before `seq` existed; explicit Decodable defaults missing `seq`
    /// to zero instead of failing with `keyNotFound`.
    func testLegacyStateRecordsWithoutSeqDecodeCleanly() throws {
        try seed("legacy.txt", Data("ok".utf8))
        let drive = try cloudLikeEngine(listings: true)
        _ = try drive.stat("/legacy.txt")
        let rawDB = try Database(state.appendingPathComponent("state.sqlite3"))
        let nowNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        struct LegacyMeta: Encodable { var entry: FileEntry; var verified: Int64 }
        struct LegacyStamp: Encodable { var verified: Int64 }
        struct LegacyMark: Encodable { var at: Int64 }
        let entry = FileEntry(id: 1, path: "/legacy.txt", kind: .file, size: 2, modifiedNanoseconds: nowNs, version: "v1", mode: 0o644)
        try rawDB.put("metadata", "/legacy.txt", LegacyMeta(entry: entry, verified: nowNs))
        try rawDB.put("absent", "/missing.txt", LegacyStamp(verified: nowNs))
        try rawDB.put("listingat", "/", LegacyStamp(verified: nowNs))
        try rawDB.put("feed", "invalidated", LegacyMark(at: nowNs - 1_000_000_000))
        try rawDB.put("feed", "listings", LegacyMark(at: nowNs - 1_000_000_000))

        XCTAssertEqual(try drive.stat("/legacy.txt").size, 2)
        expectError(ENOENT, try drive.stat("/missing.txt"))
    }

    /// Two concurrent forced stats sharing a nonzero `startSeq` must not let the slower response or a delayed ENOENT
    /// overwrite or erase metadata recorded by the faster response.
    func testDelayedConcurrentStatSharingNonzeroStartSeqDoesNotClobberNewerMetadata() throws {
        try seed("race.txt", Data("v1".utf8))
        let gated = GatedBackend(backend)
        let drive = try gatedEngine(gated, lifetime: 60_000_000_000)
        // Advance ("feed", "seq") to a nonzero value first.
        _ = try drive.create("/warmup", directory: true)

        let slowENOENT = gated.hold(.stat, "/race.txt", timing: .before, failing: DriveError(ENOENT, "stale ENOENT"))
        let slowStat = Background { try drive.statFromStorage("/race.txt") }
        XCTAssertEqual(slowENOENT.entered.wait(timeout: .now() + 5), .success)

        // Second stat starts at the SAME nonzero startSeq, finishes first, and records "/race.txt" ("v1", 2 bytes).
        XCTAssertEqual(try drive.statFromStorage("/race.txt").size, 2)

        // Release the delayed ENOENT from the earlier concurrent stat; it must NOT delete the recorded metadata.
        slowENOENT.release.signal()
        _ = try? slowStat.result()
        // Cached metadata must still answer 2 bytes without hitting a newly seeded ENOENT.
        XCTAssertEqual(try drive.stat("/race.txt").size, 2)
    }

    /// SQLite triggers enforce `nsbusy` inside `state.sqlite3` so an older binary bypassing `fenced()` cannot commit
    /// a journal write under a path whose rename, removal, or mkdir is in flight.
    func testSQLiteTriggerBlocksUnfencedLegacyWriteDuringNamespaceFence() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("src"), withIntermediateDirectories: false)
        try seed("src/file.txt", Data("x".utf8))
        let gated = GatedBackend(backend)
        let drive = try gatedEngine(gated, lifetime: 0)
        let moveGate = gated.hold(.move, "/src", timing: .before)
        let moving = Background { try drive.move("/src", to: "/dst") }
        XCTAssertEqual(moveGate.entered.wait(timeout: .now() + 5), .success)

        let rawDB = try Database(state.appendingPathComponent("state.sqlite3"))
        struct DummyJournal: Encodable { var path: String }
        XCTAssertThrowsError(try rawDB.put("journal", "/src/file.txt", DummyJournal(path: "/src/file.txt"))) { err in
            XCTAssertEqual((err as? DriveError)?.code, EBUSY)
        }
        // Unrelated paths remain writable even to raw SQLite callers.
        XCTAssertNoThrow(try rawDB.put("metadata", "/unrelated", DummyJournal(path: "/unrelated")))
        try? rawDB.delete("metadata", "/unrelated")

        moveGate.release.signal()
        XCTAssertNoThrow(try moving.result())
    }

    // MARK: Audit fixes (2026-12-01)

    /// A2: a mkdir, rename or removal that never reached storage (offline, nothing sent) changed nothing, so what this
    /// Mac knows stays: a pinned folder is still listed, looked up and read offline.
    func testANamespaceChangeThatNeverReachedStorageKeepsAPinnedFolderReadableOffline() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("p"), withIntermediateDirectories: false)
        try seed("p/a", Data("pinned".utf8))
        let drive = try cloudLikeEngine(listings: true)
        try drive.pin("/p")
        XCTAssertEqual(try drive.list("/p").map(\.name), ["a"])
        expectError(ENOENT, try drive.stat("/p/new"))
        backend.offline = true; backend.offlineSendsNothing = true
        expectError(ENETDOWN, try drive.move("/p/a", to: "/p/b"))
        expectError(ENETDOWN, try drive.remove("/p/a", directory: false))
        expectError(ENETDOWN, try drive.create("/p/new", directory: true))
        XCTAssertEqual(try drive.list("/p").map(\.name), ["a"], "a change that sent nothing dropped the pinned folder's listing")
        XCTAssertEqual(try drive.stat("/p/a").size, 6)
        XCTAssertEqual(try drive.read("/p/a", offset: 0, length: 6), Data("pinned".utf8))
        expectError(ENOENT, try drive.stat("/p/b"))
    }

    /// A3: an offline `.sync` with a backlog larger than the minute's change budget ends at the first upload that couldn't
    /// connect and refunds what it reserved, instead of booking the whole budget and waiting for the next minute. The
    /// budget is intact for the next pass.
    func testAnOfflineSyncEndsAtOnceAndLeavesTheChangeBudgetUnspent() throws {
        let drive = try sideBySideEngine(lanes: 4, changesPerMinute: 8)
        for index in 0..<20 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        backend.failNotDispatched = ENETDOWN
        let elapsed = try seconds { XCTAssertEqual(try drive.flushUploads(policy: .sync).count, 20) }
        XCTAssertLessThan(elapsed, 5, "an offline sync waited for the change budget")
        XCTAssertLessThanOrEqual(backend.commits, 4, "the pass went on offline")
        backend.failNotDispatched = nil
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).count, 16)
        XCTAssertEqual(backend.committedPaths.count, 4, "failed attempts that couldn't connect spent the change budget")
    }

    /// A full drive (EDQUOT) doesn't end a side-by-side pass: a file that doesn't fit says nothing about a smaller one
    /// that does (audit DE-1). Only the refused file waits.
    func testAFullDriveDoesNotEndASideBySidePass() throws {
        let drive = try sideBySideEngine(lanes: 4)
        for index in 0..<20 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        backend.failNotDispatched = EDQUOT
        backend.failNotDispatchedPath = "/f0"
        XCTAssertEqual(try drive.flushUploads(policy: backgroundNow).map(\.path), ["/f0"])
        XCTAssertEqual(backend.committedPaths.count, 19)
    }

    /// A3: one file's failure that says nothing about the others (a 5xx or short read before the commit, reported as EIO
    /// not sent) doesn't end the pass: the other files upload.
    func testOneFilesTransientFailureDoesntEndASideBySidePass() throws {
        let drive = try sideBySideEngine(lanes: 4, changesPerMinute: 480)
        for index in 0..<8 {
            _ = try drive.create("/f\(index)", directory: false)
            _ = try drive.write("/f\(index)", offset: 0, data: Data("f".utf8))
        }
        backend.failNotDispatched = EIO; backend.failNotDispatchedPath = "/f0"
        XCTAssertEqual(try drive.flushUploads(policy: .sync).map(\.path), ["/f0"], "one file's EIO ended the pass")
        XCTAssertEqual(backend.committedPaths.count, 7)
    }

    /// A4: on ParaAir Cloud, names that would reach storage are held to the service's rules where they are made: a whole
    /// path over 1,024 bytes (ENAMETOOLONG), a new name starting with a combining mark (EINVAL), for new files and
    /// folders, rename targets and kept copies. Before, such a file was accepted here and refused at every upload.
    func testNamesTheServiceRefusesAreRefusedWhenMade() throws {
        let drive = try Engine(backend: backend, stateDirectory: state, cacheLimitBytes: 8192, minFreeBytes: 0, blockSize: 4096,
                               maxJournalBytes: 1 << 20, tuning: EngineTuning(serviceNameRules: true))
        let deep = (0..<4).map { _ in "/" + String(repeating: "d", count: 250) }.joined() // 1,004 bytes
        let long = deep + "/" + String(repeating: "f", count: 20)
        expectError(ENAMETOOLONG, try drive.create(long, directory: false))
        expectError(ENAMETOOLONG, try drive.create(long, directory: true))
        // In a folder: at the root, "/" and a mark after it are one character, which canonicalPath already refuses.
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("p"), withIntermediateDirectories: false)
        expectError(EINVAL, try drive.create("/p/\u{0301}accent", directory: false))
        expectError(EINVAL, try drive.create("/p/\u{0301}", directory: true))
        try seed("p/a", Data("a".utf8))
        expectError(ENAMETOOLONG, try drive.move("/p/a", to: long))
        expectError(EINVAL, try drive.move("/p/a", to: "/p/\u{20DD}ring"))
        expectError(ENAMETOOLONG, try drive.keepMine(deep + "/x", as: String(repeating: "k", count: 20)))
        expectError(EINVAL, try drive.keepMine("/p/a", as: "\u{0301}copy"))
        XCTAssertTrue(try drive.uploads().isEmpty)
        // Only the new name is checked for a mark: a folder that already has such a name takes new files.
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("p/\u{0301}old"), withIntermediateDirectories: false)
        XCTAssertNoThrow(try drive.create("/p/\u{0301}old/new", directory: false))
        // A file that stays on this Mac never reaches storage: its path isn't held to the service's length (the fixture's
        // own folder may still refuse it, past macOS's PATH_MAX).
        XCTAssertThrowsError(try drive.create(deep + "/._" + String(repeating: "h", count: 30), directory: false)) {
            XCTAssertNotEqual(($0 as? DriveError)?.message, "File path exceeds 1,024 bytes")
        }
        XCTAssertNoThrow(try Engine.validateServicePath(String(repeating: "/" + String(repeating: "x", count: 255), count: 4))) // 1,024
        expectError(ENAMETOOLONG, try Engine.validateServicePath("/" + String(repeating: "x", count: 1024)))
        XCTAssertNoThrow(try Engine.validateServicePath("/caf\u{0065}\u{0301}"), "a mark after the first character is fine")
    }

    /// A4: other storage keeps its own rules: only the 255-byte component limit applies there.
    func testOtherStorageIsNotHeldToTheServicesNameRules() throws {
        let drive = try engine()
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("p"), withIntermediateDirectories: false)
        XCTAssertNoThrow(try drive.create("/p/\u{0301}accent", directory: false))
        let deep = (0..<4).map { _ in "/" + String(repeating: "d", count: 250) }.joined()
        XCTAssertThrowsError(try drive.create(deep + "/" + String(repeating: "f", count: 20), directory: false)) {
            XCTAssertNotEqual(($0 as? DriveError)?.message, "File path exceeds 1,024 bytes")
        }
        expectError(ENAMETOOLONG, try drive.create("/" + String(repeating: "x", count: 256), directory: false))
    }

    /// A5: after the wall clock steps forward and back, metadata stamped while it was ahead expires instead of answering
    /// until the clock catches up (a per-process clock floor kept it fresh for good).
    func testCachedMetadataExpiresAfterTheClockStepsForwardAndBack() throws {
        try seed("a", Data("a".utf8))
        let drive = try cloudLikeEngine()
        let real = nanoseconds(), day: Int64 = 86_400_000_000_000
        drive.wallClock = { real + day }
        XCTAssertEqual(try drive.stat("/a").size, 1)
        drive.wallClock = { real }
        try seed("a", Data("longer".utf8))
        XCTAssertEqual(try drive.stat("/a").size, 6, "metadata stamped before the clock went back never expired")
    }

    /// A5: an upload's retry backoff, set while the clock was a day ahead, elapses once the clock is back, rather than
    /// holding the file for a day.
    func testUploadBackoffElapsesAfterTheClockStepsBack() throws {
        let drive = try engine()
        let policy = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1, respectsBackoff: true,
                                  waitsWhileOffline: false)
        let real = nanoseconds(), day: Int64 = 86_400_000_000_000
        drive.wallClock = { real + day }
        _ = try drive.create("/f", directory: false)
        _ = try drive.write("/f", offset: 0, data: Data("f".utf8))
        backend.failNotDispatched = EACCES
        XCTAssertEqual(try drive.flushUploads(policy: policy).count, 1)
        backend.failNotDispatched = nil
        XCTAssertEqual(try drive.flushUploads(policy: policy).count, 1, "the backoff didn't hold")
        drive.wallClock = { real }
        XCTAssertTrue(try drive.flushUploads(policy: policy).isEmpty, "the backoff waited out the clock step")
    }

    /// A5: pruning keeps another process's fresh fence and change mark after this engine's clock went ahead and back,
    /// and keeps ones stamped in the future; only those more than 10 minutes old go.
    func testPruningKeepsFreshAndFutureFencesAndChangeMarks() throws {
        struct Fence: Codable { var id: String; var paths: [String]; var pid: Int32; var at: Int64 }
        struct Mark: Codable { var path: String; var at: Int64; var seq: UInt64 }
        let drive = try cloudLikeEngine()
        let real = nanoseconds(), hour: Int64 = 3_600_000_000_000
        drive.wallClock = { real + 24 * hour }
        _ = try drive.create("/ahead", directory: false)
        drive.wallClock = { real }
        let db = try Database(state.appendingPathComponent("state.sqlite3")), alive = getppid()
        for (name, at) in [("fresh", real), ("future", real + hour), ("old", real - hour)] {
            try db.put("nsbusy", name, Fence(id: name, paths: ["/elsewhere/" + name], pid: alive, at: at))
            try db.put("nschange", "/mark-" + name, Mark(path: "/mark-" + name, at: at, seq: 1))
        }
        for index in 0..<256 { _ = try drive.create("/f\(index)", directory: false) }
        let fences: [Fence] = try db.all("nsbusy"), marks: [Mark] = try db.all("nschange")
        XCTAssertEqual(Set(fences.map(\.id)), ["fresh", "future"])
        XCTAssertTrue(marks.contains { $0.path == "/mark-fresh" }, "another process's fresh change mark was pruned")
        XCTAssertTrue(marks.contains { $0.path == "/mark-future" })
        XCTAssertFalse(marks.contains { $0.path == "/mark-old" })
    }

    /// A6: a removal that happened in storage is recorded even when the payload cleanup after it fails: the file reads
    /// as gone, not as still there.
    func testARemovalInStorageIsRecordedEvenWhenCleanupFails() throws {
        try seed("a", Data("a".utf8))
        let drive = try cloudLikeEngine(listings: true)
        XCTAssertEqual(try drive.list("/").map(\.name), ["a"])
        try withUnremovableOrphan {
            XCTAssertNoThrow(try drive.remove("/a", directory: false))
        }
        expectError(ENOENT, try drive.stat("/a"))
        XCTAssertEqual(try drive.list("/").map(\.name), [])
    }

    /// A6: a rename that happened in storage is recorded even when the cleanup after moving its housekeeping files fails.
    func testARenameInStorageIsRecordedEvenWhenCleanupFails() throws {
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("d"), withIntermediateDirectories: false)
        try seed("d/x", Data("x".utf8))
        let drive = try cloudLikeEngine(listings: true)
        XCTAssertEqual(try drive.list("/").map(\.name), ["d"])
        _ = try drive.create("/d/.DS_Store", directory: false)
        _ = try drive.write("/d/.DS_Store", offset: 0, data: Data("finder".utf8))
        try withUnremovableOrphan {
            XCTAssertNoThrow(try drive.move("/d", to: "/e"))
        }
        expectError(ENOENT, try drive.stat("/d"))
        XCTAssertEqual(try drive.stat("/e/x").size, 1)
        XCTAssertEqual(try drive.list("/").map(\.name), ["e"])
    }
    /// After the clock went back, an fsync under journal pressure still uploads every part of what was written before
    /// it: parts written while the clock was ahead carry a later `modified` than the fsync's start, so a wall-clock
    /// comparison stopped after the first part, and a rename or removal waiting on the file failed EBUSY.
    func testAnFsyncUploadsEveryPartAfterTheClockWentBack() throws {
        let drive = try engine(journal: 100 << 20)
        let real = nanoseconds(), day: Int64 = 86_400_000_000_000, run = 40 << 20
        drive.wallClock = { real + day }
        _ = try drive.create("/big", directory: false)
        for index in 0..<2 { _ = try drive.write("/big", offset: Int64(index * (run + 4096)), data: Data(repeating: UInt8(index + 1), count: run)) }
        drive.wallClock = { real }
        try drive.fsync("/big")
        XCTAssertEqual(backend.committedPaths, ["/big", "/big"])
        XCTAssertTrue(try drive.uploads().isEmpty, "part of the file was left behind")
        XCTAssertNoThrow(try drive.move("/big", to: "/moved"))
    }
    /// Runs `body` while the journal folder holds a leftover payload that can't be deleted, so recoverOrphans throws.
    private func withUnremovableOrphan(_ body: () throws -> Void) throws {
        let folder = state.appendingPathComponent("journal")
        try Data().write(to: folder.appendingPathComponent(".tmp-orphan"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try body()
    }
}

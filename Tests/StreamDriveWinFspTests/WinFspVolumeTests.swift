import XCTest
import StreamDriveCore
import StreamDriveWinFsp
import StreamDriveWinFspCLI
import CWinFspBridge

/// Wraps `LocalDirectoryBackend` and counts bytes/paths sent to storage so tests can verify
/// bounded partial-range streaming and housekeeping isolation.
private final class CountingBackend: StorageBackend, @unchecked Sendable {
    let base: LocalDirectoryBackend
    private let lock = NSLock()
    private var _readBytes: Int64 = 0
    private var _readCalls: Int = 0
    private var _seenPaths: [String] = []
    /// Failure injection: a move whose source is listed throws ENETDOWN; a remove of a listed path throws its errno.
    var failMovesFrom: Set<String> = []
    var failRemoves: [String: Int32] = [:]
    /// When set, `move` signals `moveEntered` and waits on `moveGate` before moving.
    var moveEntered: DispatchSemaphore?
    var moveGate: DispatchSemaphore?

    init(_ root: URL) throws { base = try LocalDirectoryBackend(root: root) }
    var readBytes: Int64 { lock.lock(); defer { lock.unlock() }; return _readBytes }
    var readCalls: Int { lock.lock(); defer { lock.unlock() }; return _readCalls }
    var seenPaths: [String] { lock.lock(); defer { lock.unlock() }; return _seenPaths }
    func resetCounts() { lock.lock(); _readBytes = 0; _readCalls = 0; lock.unlock() }
    private func record(_ paths: String...) { lock.lock(); _seenPaths.append(contentsOf: paths); lock.unlock() }

    func stat(_ path: String) throws -> FileEntry { record(path); return try base.stat(path) }
    func list(_ path: String) throws -> [FileEntry] { record(path); return try base.list(path) }
    func read(_ path: String, offset: Int64, length: Int) throws -> Data {
        record(path)
        let data = try base.read(path, offset: offset, length: length)
        lock.lock(); _readBytes += Int64(data.count); _readCalls += 1; lock.unlock()
        return data
    }
    func commit(_ commit: FileCommit) throws -> FileEntry { record(commit.path); return try base.commit(commit) }
    func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus {
        record(path); return try base.commitStatus(transactionID: transactionID, path: path, expectedVersion: expectedVersion)
    }
    func createDirectory(_ path: String) throws -> FileEntry { record(path); return try base.createDirectory(path) }
    func move(_ source: String, to destination: String) throws {
        record(source, destination)
        if failMovesFrom.contains(source) { throw DriveError(ENETDOWN, "Injected move failure") }
        if let gate = moveGate { moveEntered?.signal(); gate.wait() }
        try base.move(source, to: destination)
    }
    func remove(_ path: String, directory: Bool) throws {
        record(path)
        if let code = failRemoves[path] { throw DriveError(code, "Injected remove failure") }
        try base.remove(path, directory: directory)
    }
    func capacity() throws -> VolumeCapacity? { VolumeCapacity(totalBytes: 100_000_000, availableBytes: 42_000_000) }
}

/// Thread-safe holder for values a test collects from callbacks on other threads.
private final class Collected<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return _value }
    func update(_ body: (inout Value) -> Void) { lock.lock(); body(&_value); lock.unlock() }
}

final class WinFspVolumeTests: XCTestCase {
    private var work: URL!
    private var remote: URL!
    private var backend: CountingBackend!
    private var engine: Engine!
    private var volume: WinFspVolume!

    override func setUpWithError() throws {
        work = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".runtime/tests/winfsp-" + UUID().uuidString)
        remote = work.appendingPathComponent("remote")
        backend = try CountingBackend(remote)
        engine = try Engine(backend: backend, stateDirectory: work.appendingPathComponent("state"),
                            cacheLimitBytes: 8 << 20, minFreeBytes: 0, blockSize: 65_536, maxJournalBytes: 8 << 20)
        volume = WinFspVolume(engine: engine, configuration: .init(volumeLabel: "Team Drive"))
    }

    override func tearDownWithError() throws {
        volume?.stopBackgroundTasks()
        engine?.close()
        volume = nil; engine = nil; backend = nil
        try? FileManager.default.removeItem(at: work)
    }

    private func seed(_ relPath: String, data: Data) throws {
        let url = remote.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    // MARK: - Streaming partial-range reads

    func testStreamingReadFetchesOnlyTouchedBlocksNotWholeFile() throws {
        // Seed a 1 MiB file (16 blocks of 64 KiB).
        var payload = Data(count: 1 << 20)
        payload.withUnsafeMutableBytes { raw in
            for i in 0..<raw.count { raw[i] = UInt8((i / 4096) & 0xFF) }
        }
        try seed("video/clip.mp4", data: payload)
        backend.resetCounts()

        // Metadata queries and open must NOT read file data.
        guard case .success(let attrs) = volume.getSecurityByName("\\video\\clip.mp4") else {
            return XCTFail("getSecurityByName failed")
        }
        XCTAssertEqual(attrs & WinFspFileAttributes.directory.rawValue, 0)
        guard case .success(let (handle, info)) = volume.open("\\VIDEO\\CLIP.MP4", createOptions: [.nonDirectoryFile], grantedAccess: 0x0000_0001) else {
            return XCTFail("case-insensitive open failed")
        }
        defer { volume.close(handle: handle) }
        XCTAssertEqual(info.fileSize, UInt64(1 << 20))
        XCTAssertEqual(backend.readBytes, 0, "open/stat must never hydrate file bytes")

        // Seek into the middle (offset 512 KiB, length 4 KiB) -> only 1 block (64 KiB) fetched.
        guard case .success(let slice) = volume.read(handle: handle, offset: 512 * 1024, length: 4096) else {
            return XCTFail("ranged read failed")
        }
        XCTAssertEqual(slice.count, 4096)
        XCTAssertEqual(slice, payload.subdata(in: (512 * 1024)..<(512 * 1024 + 4096)))
        XCTAssertLessThanOrEqual(backend.readBytes, 65_536, "streaming read must fetch only touched block")

        // Read at/past EOF must return STATUS_END_OF_FILE (required by WinFsp).
        XCTAssertEqual(volume.read(handle: handle, offset: UInt64(1 << 20), length: 4096).status, NTStatus.endOfFile)
        XCTAssertEqual(volume.read(handle: handle, offset: UInt64(2 << 20), length: 4096).status, NTStatus.endOfFile)
    }

    // MARK: - Journaled writes, append, constrained I/O, truncate & allocation size

    func testCreateWriteAppendConstrainedIOAndFlushToStorage() throws {
        guard case .success(let (handle, created)) = volume.create("\\notes.txt",
                                                                 createOptions: [.nonDirectoryFile],
                                                                 grantedAccess: WinFspAccessMask.genericWrite,
                                                                 fileAttributes: WinFspFileAttributes.archive.rawValue,
                                                                 allocationSize: 4096) else {
            return XCTFail("create failed")
        }
        // AllocationSize on create does not advance EOF.
        XCTAssertEqual(created.fileSize, 0)

        // Write initial bytes.
        guard case .success(let (w1, info1)) = volume.write(handle: handle, data: Data("hello".utf8), offset: 0,
                                                            writeToEndOfFile: false, constrainedIo: false) else {
            return XCTFail("write failed")
        }
        XCTAssertEqual(w1, 5)
        XCTAssertEqual(info1.fileSize, 5)

        // Append with writeToEndOfFile.
        guard case .success(let (w2, info2)) = volume.write(handle: handle, data: Data(" world".utf8), offset: 0,
                                                            writeToEndOfFile: true, constrainedIo: false) else {
            return XCTFail("append failed")
        }
        XCTAssertEqual(w2, 6)
        XCTAssertEqual(info2.fileSize, 11)

        // Constrained paging I/O must NOT extend past EOF (offset 8, len 10 -> clamps to 3 bytes).
        guard case .success(let (w3, info3)) = volume.write(handle: handle, data: Data("XYZ1234567".utf8), offset: 8,
                                                            writeToEndOfFile: false, constrainedIo: true) else {
            return XCTFail("constrained write failed")
        }
        XCTAssertEqual(w3, 3)
        XCTAssertEqual(info3.fileSize, 11)

        // Growing allocation size must not change EOF; shrinking allocation size truncates EOF.
        guard case .success(let allocGrow) = volume.setFileSize(handle: handle, newSize: 65_536, setAllocationSize: true) else {
            return XCTFail("grow alloc failed")
        }
        XCTAssertEqual(allocGrow.fileSize, 11)

        guard case .success(let allocShrink) = volume.setFileSize(handle: handle, newSize: 8, setAllocationSize: true) else {
            return XCTFail("shrink alloc failed")
        }
        XCTAssertEqual(allocShrink.fileSize, 8)

        // Flush + close + background upload publishes exact bytes to storage.
        XCTAssertEqual(volume.flush(handle: handle).status, NTStatus.success)
        volume.close(handle: handle)
        volume.flushPendingUploads(immediate: true)

        let stored = try Data(contentsOf: remote.appendingPathComponent("notes.txt"))
        XCTAssertEqual(String(data: stored, encoding: .utf8), "hello wo")
    }

    func testOverwriteAndThreePhaseDeleteSemantics() throws {
        try seed("dir/sub.txt", data: Data("original".utf8))

        // Overwrite truncates content to 0.
        guard case .success(let (fh, _)) = volume.open("\\dir\\sub.txt", createOptions: [.nonDirectoryFile], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        guard case .success(let ovInfo) = volume.overwrite(handle: fh, fileAttributes: 0, replaceAttributes: false, allocationSize: 0) else {
            return XCTFail("overwrite failed")
        }
        XCTAssertEqual(ovInfo.fileSize, 0)
        volume.close(handle: fh)

        // Non-empty directory cannot be deleted.
        guard case .success(let (dh, _)) = volume.open("\\dir", createOptions: [.directoryFile], grantedAccess: 0x0001_0000) else {
            return XCTFail("open dir failed")
        }
        XCTAssertEqual(volume.canDelete(handle: dh, windowsPath: "\\dir"), NTStatus.directoryNotEmpty)
        XCTAssertEqual(volume.setDelete(handle: dh, windowsPath: "\\dir", deleteFile: true), NTStatus.directoryNotEmpty)
        volume.close(handle: dh)

        // Three-phase delete of file: open -> setDelete(true) -> cleanup(.delete) -> close.
        guard case .success(let (delFile, _)) = volume.open("\\dir\\sub.txt", createOptions: [], grantedAccess: 0x0001_0000) else {
            return XCTFail("open file for delete failed")
        }
        XCTAssertEqual(volume.setDelete(handle: delFile, windowsPath: "\\dir\\sub.txt", deleteFile: true), NTStatus.success)
        volume.cleanup(handle: delFile, windowsPath: "\\dir\\sub.txt", flags: [.delete])
        volume.close(handle: delFile)
        XCTAssertEqual(volume.getSecurityByName("\\dir\\sub.txt").status, NTStatus.objectNameNotFound)

        // Now empty directory deletes cleanly.
        guard case .success(let (delDir, _)) = volume.open("\\dir", createOptions: [.directoryFile], grantedAccess: 0x0001_0000) else {
            return XCTFail("open empty dir failed")
        }
        XCTAssertEqual(volume.canDelete(handle: delDir, windowsPath: "\\dir"), NTStatus.success)
        volume.cleanup(handle: delDir, windowsPath: "\\dir", flags: [.delete])
        volume.close(handle: delDir)
        XCTAssertEqual(volume.getSecurityByName("\\dir").status, NTStatus.objectNameNotFound)
    }

    // MARK: - Rename, replaceIfExists, and directory pagination

    func testRenameReplaceIfExistsAndDirectoryPagination() throws {
        try seed("a.txt", data: Data("alpha".utf8))
        try seed("b.txt", data: Data("beta".utf8))
        try seed("c.txt", data: Data("gamma".utf8))

        // Open a.txt and attempt rename over b.txt with replaceIfExists == false -> collision.
        guard case .success(let (h, _)) = volume.open("\\a.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        XCTAssertEqual(volume.rename(handle: h, fromWindowsPath: "\\a.txt", toWindowsPath: "\\b.txt", replaceIfExists: false),
                       NTStatus.objectNameCollision)
        // With replaceIfExists == true -> replaces b.txt and updates open handle path!
        XCTAssertEqual(volume.rename(handle: h, fromWindowsPath: "\\a.txt", toWindowsPath: "\\b.txt", replaceIfExists: true),
                       NTStatus.success)
        guard case .success(let content) = volume.read(handle: h, offset: 0, length: 64) else {
            return XCTFail("read after rename failed")
        }
        XCTAssertEqual(String(data: content, encoding: .utf8), "alpha")
        volume.close(handle: h)

        // ReadDirectory + marker pagination.
        guard case .success(let (rootH, _)) = volume.open("\\", createOptions: [.directoryFile], grantedAccess: 1) else {
            return XCTFail("open root failed")
        }
        defer { volume.close(handle: rootH) }
        guard case .success(let all) = volume.readDirectory(handle: rootH, pattern: "*", marker: nil) else {
            return XCTFail("readDirectory failed")
        }
        XCTAssertEqual(all.map(\.name), ["b.txt", "c.txt"])
        guard case .success(let page2) = volume.readDirectory(handle: rootH, pattern: "*", marker: "b.txt") else {
            return XCTFail("readDirectory page2 failed")
        }
        XCTAssertEqual(page2.map(\.name), ["c.txt"])
    }

    // MARK: - Replacing a case variant (audit A1) and delete on cleanup (audit A7)

    private func readAll(_ windowsPath: String) -> String? {
        guard case .success(let (h, _)) = volume.open(windowsPath, createOptions: [.nonDirectoryFile], grantedAccess: 1) else { return nil }
        defer { volume.close(handle: h) }
        guard case .success(let data) = volume.read(handle: h, offset: 0, length: 4096) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func rootNames() throws -> [String] {
        try engine.list("/").map(\.name).sorted()
    }

    func testReplacingCaseVariantKeepsTargetWhenMoveFails() throws {
        try seed("report.txt", data: Data("old".utf8))
        try seed("draft.txt", data: Data("new".utf8))
        guard case .success(let (h, _)) = volume.open("\\draft.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        defer { volume.close(handle: h) }
        backend.failMovesFrom = ["/draft.txt"]
        let status = volume.rename(handle: h, fromWindowsPath: "\\draft.txt", toWindowsPath: "\\Report.txt", replaceIfExists: true)
        XCTAssertNotEqual(status, NTStatus.success)
        // The failed rename changed nothing: the file it would have replaced is still there with its content.
        XCTAssertEqual(readAll("\\report.txt"), "old")
        XCTAssertEqual(readAll("\\draft.txt"), "new")
        XCTAssertEqual(String(data: try Data(contentsOf: remote.appendingPathComponent("report.txt")), encoding: .utf8), "old")
    }

    func testReplacingCaseVariantTakesTypedSpelling() throws {
        try seed("report.txt", data: Data("old".utf8))
        try seed("draft.txt", data: Data("new".utf8))
        guard case .success(let (h, _)) = volume.open("\\draft.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        defer { volume.close(handle: h) }
        XCTAssertEqual(volume.rename(handle: h, fromWindowsPath: "\\draft.txt", toWindowsPath: "\\Report.txt", replaceIfExists: true),
                       NTStatus.success)
        XCTAssertEqual(try rootNames(), ["Report.txt"])
        XCTAssertEqual(readAll("\\Report.txt"), "new")
        guard case .success(let data) = volume.read(handle: h, offset: 0, length: 64) else { return XCTFail("read via moved handle failed") }
        XCTAssertEqual(String(data: data, encoding: .utf8), "new")
    }

    func testReplacingCaseVariantReportsDoneWhenOnlyRespellingFails() throws {
        try seed("report.txt", data: Data("old".utf8))
        try seed("draft.txt", data: Data("new".utf8))
        guard case .success(let (h, _)) = volume.open("\\draft.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        defer { volume.close(handle: h) }
        backend.failMovesFrom = ["/report.txt"]
        XCTAssertEqual(volume.rename(handle: h, fromWindowsPath: "\\draft.txt", toWindowsPath: "\\Report.txt", replaceIfExists: true),
                       NTStatus.success)
        // The replace happened; the name differs from the typed one only in case, which Windows treats as the same name.
        XCTAssertEqual(try rootNames(), ["report.txt"])
        XCTAssertEqual(readAll("\\Report.txt"), "new")
        guard case .success(let data) = volume.read(handle: h, offset: 0, length: 64) else { return XCTFail("read via moved handle failed") }
        XCTAssertEqual(String(data: data, encoding: .utf8), "new")
    }

    func testRenameBarrierCoversStoredSpellingOfReplacedFile() throws {
        try seed("report.txt", data: Data("old".utf8))
        try seed("draft.txt", data: Data("new".utf8))
        guard case .success(let (source, _)) = volume.open("\\draft.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite),
              case .success(let (other, _)) = volume.open("\\REPORT.TXT", createOptions: [.nonDirectoryFile], grantedAccess: 1) else {
            return XCTFail("open failed")
        }
        defer { volume.close(handle: source); volume.close(handle: other) }
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        backend.moveEntered = entered
        backend.moveGate = gate
        let renamed = expectation(description: "rename finished")
        DispatchQueue.global().async {
            XCTAssertEqual(self.volume.rename(handle: source, fromWindowsPath: "\\draft.txt", toWindowsPath: "\\Report.txt",
                                              replaceIfExists: true), NTStatus.success)
            renamed.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success, "rename never reached storage")
        // While storage replaces "report.txt", an operation on a handle open under that spelling must wait.
        let readDone = DispatchSemaphore(value: 0)
        let readResult = Collected<String?>(nil)
        DispatchQueue.global().async {
            if case .success(let data) = self.volume.read(handle: other, offset: 0, length: 64) {
                readResult.update { $0 = String(data: data, encoding: .utf8) }
            }
            readDone.signal()
        }
        XCTAssertEqual(readDone.wait(timeout: .now() + 0.3), .timedOut, "read ran during the replace")
        backend.moveGate = nil
        gate.signal(); gate.signal()
        wait(for: [renamed], timeout: 10)
        XCTAssertEqual(readDone.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(readResult.value, "new")
    }

    /// With `PostCleanupWhenModifiedOnly` a read-only handle never gets a user-mode Cleanup and its Close can come late.
    /// WinFsp's delete flag on the deleting handle's cleanup must still remove the file.
    func testDeleteFlagRemovesFileWhileReadOnlyHandleAwaitsClose() throws {
        try seed("shared.txt", data: Data("x".utf8))
        guard case .success(let (reader, _)) = volume.open("\\shared.txt", createOptions: [.nonDirectoryFile], grantedAccess: 1),
              case .success(let (deleter, _)) = volume.open("\\shared.txt", createOptions: [], grantedAccess: 0x0001_0000) else {
            return XCTFail("open failed")
        }
        XCTAssertEqual(volume.setDelete(handle: deleter, windowsPath: "\\shared.txt", deleteFile: true), NTStatus.success)
        XCTAssertEqual(volume.cleanup(handle: deleter, windowsPath: "\\shared.txt", flags: [.delete]), NTStatus.success)
        volume.close(handle: deleter)
        XCTAssertEqual(volume.getSecurityByName("\\shared.txt").status, NTStatus.objectNameNotFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appendingPathComponent("shared.txt").path))
        // The reader's late Close changes nothing.
        volume.close(handle: reader)
        XCTAssertEqual(volume.getSecurityByName("\\shared.txt").status, NTStatus.objectNameNotFound)
    }

    /// WinFsp sends the delete flag only on the last cleanup of a file marked for deletion (SetDelete or
    /// FILE_DELETE_ON_CLOSE); cleanups without it, including that of a delete-on-close handle, must not delete.
    func testOnlyCleanupDeleteFlagDeletes() throws {
        try seed("temp.txt", data: Data("x".utf8))
        guard case .success(let (doc, _)) = volume.open("\\temp.txt", createOptions: [.deleteOnClose], grantedAccess: 0x0001_0000),
              case .success(let (marker, _)) = volume.open("\\temp.txt", createOptions: [], grantedAccess: 0x0001_0000) else {
            return XCTFail("open failed")
        }
        XCTAssertEqual(volume.setDelete(handle: marker, windowsPath: "\\temp.txt", deleteFile: true), NTStatus.success)
        XCTAssertEqual(volume.cleanup(handle: marker, windowsPath: "\\temp.txt", flags: []), NTStatus.success)
        volume.close(handle: marker)
        XCTAssertEqual(readAll("\\temp.txt"), "x")
        XCTAssertEqual(volume.cleanup(handle: doc, windowsPath: "\\temp.txt", flags: [.delete]), NTStatus.success)
        volume.close(handle: doc)
        XCTAssertEqual(volume.getSecurityByName("\\temp.txt").status, NTStatus.objectNameNotFound)
    }

    /// After a case-variant replace, a stale read-only handle on the replaced file shares the new file's path. It must
    /// not keep the new file from being deleted.
    func testStaleHandleOnReplacedFileDoesNotBlockDelete() throws {
        try seed("report.txt", data: Data("old".utf8))
        try seed("draft.txt", data: Data("new".utf8))
        guard case .success(let (stale, _)) = volume.open("\\report.txt", createOptions: [.nonDirectoryFile], grantedAccess: 1),
              case .success(let (source, _)) = volume.open("\\draft.txt", createOptions: [], grantedAccess: WinFspAccessMask.genericWrite) else {
            return XCTFail("open failed")
        }
        XCTAssertEqual(volume.rename(handle: source, fromWindowsPath: "\\draft.txt", toWindowsPath: "\\Report.txt", replaceIfExists: true),
                       NTStatus.success)
        volume.cleanup(handle: source, windowsPath: "\\Report.txt", flags: [])
        volume.close(handle: source)
        guard case .success(let (deleter, _)) = volume.open("\\Report.txt", createOptions: [], grantedAccess: 0x0001_0000) else {
            return XCTFail("open for delete failed")
        }
        XCTAssertEqual(volume.setDelete(handle: deleter, windowsPath: "\\Report.txt", deleteFile: true), NTStatus.success)
        XCTAssertEqual(volume.cleanup(handle: deleter, windowsPath: "\\Report.txt", flags: [.delete]), NTStatus.success)
        volume.close(handle: deleter)
        XCTAssertEqual(try rootNames(), [])
        volume.close(handle: stale)
    }

    func testFailedDeleteOnCleanupIsReportedAndExplorerRefreshed() throws {
        try seed("dir/sub.txt", data: Data("still here".utf8))
        guard case .success(let (h, _)) = volume.open("\\dir\\sub.txt", createOptions: [], grantedAccess: 0x0001_0000) else {
            return XCTFail("open failed")
        }
        XCTAssertEqual(volume.setDelete(handle: h, windowsPath: "\\dir\\sub.txt", deleteFile: true), NTStatus.success)
        backend.failRemoves = ["/dir/sub.txt": ENETDOWN]
        let notified = Collected<[String]>([])
        volume.onRemoteChange = { path, _ in notified.update { $0.append(path) } }
        let status = volume.cleanup(handle: h, windowsPath: "\\dir\\sub.txt", flags: [.delete])
        volume.close(handle: h)
        volume.onRemoteChange = nil
        XCTAssertNotEqual(status, NTStatus.success)
        XCTAssertEqual(notified.value, ["\\dir\\sub.txt"])
        backend.failRemoves = [:]
        XCTAssertEqual(readAll("\\dir\\sub.txt"), "still here")
    }

    // MARK: - Windows illegal characters, housekeeping, and read-only volume

    func testWindowsHousekeepingStaysLocal() throws {
        // Windows housekeeping: desktop.ini, Thumbs.db, ~$Report.docx stay local; $RECYCLE.BIN is refused.
        XCTAssertTrue(Housekeeping.isLocalOnly("/desktop.ini"))
        XCTAssertTrue(Housekeeping.isLocalOnly("/sub/Thumbs.db"))
        XCTAssertTrue(Housekeeping.isLocalOnly("/~$Report.docx"))
        XCTAssertTrue(Housekeeping.isRefused("/$RECYCLE.BIN"))
        XCTAssertTrue(Housekeeping.isRefused("/System Volume Information/IndexerVolumeGuid"))

        guard case .success(let (iniH, _)) = volume.create("\\desktop.ini", createOptions: [.nonDirectoryFile],
                                                           grantedAccess: WinFspAccessMask.genericWrite,
                                                           fileAttributes: 0, allocationSize: 0) else {
            return XCTFail("create desktop.ini failed")
        }
        _ = volume.write(handle: iniH, data: Data("[.ShellClassInfo]".utf8), offset: 0, writeToEndOfFile: false, constrainedIo: false)
        volume.close(handle: iniH)
        volume.flushPendingUploads(immediate: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appendingPathComponent("desktop.ini").path))
        XCTAssertEqual(volume.create("\\$RECYCLE.BIN", createOptions: [.directoryFile],
                                     grantedAccess: WinFspAccessMask.genericWrite,
                                     fileAttributes: 0, allocationSize: 0).status, NTStatus.accessDenied)
    }

    func testReadOnlyVolumeBlocksAllMutations() throws {
        try seed("locked.txt", data: Data("readonly".utf8))
        let roVolume = WinFspVolume(engine: engine, configuration: .init(volumeLabel: "RO", readOnly: true))
        XCTAssertEqual(roVolume.create("\\new.txt", createOptions: [.nonDirectoryFile],
                                       grantedAccess: WinFspAccessMask.genericWrite, fileAttributes: 0, allocationSize: 0).status,
                       NTStatus.mediaWriteProtected)
        XCTAssertEqual(roVolume.open("\\locked.txt", createOptions: [.nonDirectoryFile],
                                     grantedAccess: WinFspAccessMask.genericWrite).status,
                       NTStatus.mediaWriteProtected)
        guard case .success(let (h, info)) = roVolume.open("\\locked.txt", createOptions: [.nonDirectoryFile], grantedAccess: 1) else {
            return XCTFail("read-only open failed")
        }
        defer { roVolume.close(handle: h) }
        XCTAssertNotEqual(info.fileAttributes & WinFspFileAttributes.readOnly.rawValue, 0)
        guard case .success(let bytes) = roVolume.read(handle: h, offset: 0, length: 32) else {
            return XCTFail("read-only read failed")
        }
        XCTAssertEqual(String(data: bytes, encoding: .utf8), "readonly")
    }

    // MARK: - C-ABI callback table round-trip & CLI parser

    func testCABICallbackTableRoundTrip() throws {
        let context = WinFspHost.BridgeContext(volume: volume)
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        let userCtx = retained.toOpaque()
        let cb = WinFspHost.makeCallbacks()

        // GetVolumeInfo through C-ABI pointer.
        var volInfo = paraair_winfsp_volume_info_t()
        XCTAssertEqual(cb.get_volume_info(userCtx, &volInfo), NTStatus.success)
        XCTAssertEqual(volInfo.total_bytes, 100_000_000)
        XCTAssertEqual(volInfo.free_bytes, 42_000_000)
        let label = withUnsafePointer(to: &volInfo.volume_label) {
            $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
        }
        XCTAssertEqual(label, "Team Drive")

        // Create -> Write -> Read -> Close through raw C callbacks.
        var handle: UInt64 = 0
        var fileInfo = paraair_winfsp_file_info_t()
        let createStatus = "\\abi.txt".withCString { pathPtr in
            cb.create(userCtx, pathPtr, WinFspCreateOptions.nonDirectoryFile.rawValue,
                      WinFspAccessMask.genericWrite, WinFspFileAttributes.archive.rawValue,
                      0, &handle, &fileInfo)
        }
        XCTAssertEqual(createStatus, NTStatus.success)
        XCTAssertNotEqual(handle, 0)

        let message = Data("via-c-abi".utf8)
        var written: UInt32 = 0
        let writeStatus = message.withUnsafeBytes { raw in
            cb.write(userCtx, handle, raw.baseAddress, 0, UInt32(message.count), 0, 0, &written, &fileInfo)
        }
        XCTAssertEqual(writeStatus, NTStatus.success)
        XCTAssertEqual(written, UInt32(message.count))

        var readBuf = [UInt8](repeating: 0, count: 32)
        var readLen: UInt32 = 0
        let readStatus = readBuf.withUnsafeMutableBytes { raw in
            cb.read(userCtx, handle, raw.baseAddress, 0, 32, &readLen)
        }
        XCTAssertEqual(readStatus, NTStatus.success)
        XCTAssertEqual(Data(readBuf.prefix(Int(readLen))), message)

        cb.close(userCtx, handle)
    }

    func testWinFspCLIParserAndNotice() throws {
        let signIn = try WinFspCLIParser.parse(["sign-in", "--drive", "drv-123", "--profile", "team", "--no-browser"])
        XCTAssertEqual(signIn, .signIn(SignInRequest(driveID: "drv-123", profileName: "team", noBrowser: true)))

        let attach = try WinFspCLIParser.parse(["attach", "--drive", "drv-123", "--name", "Team Drive", "--replace"])
        XCTAssertEqual(attach, .attach(AttachRequest(driveID: "drv-123", name: "Team Drive", replace: true)))
        XCTAssertThrowsError(try WinFspCLIParser.parse(["attach"]))

        let mount = try WinFspCLIParser.parse(["mount", "--profile", "team", "--mount-point", "P:", "--read-only"])
        XCTAssertEqual(mount, .mount(MountRequest(profile: "team", mountPoint: "P:", readOnly: true)))

        let svc = try WinFspCLIParser.parse(["service", "--profile", "team", "--service-name", "ParaAirTeam", "--network", "--volume-prefix", "\\paraair\\team"])
        XCTAssertEqual(svc, .service(MountRequest(profile: "team", volumePrefix: "\\paraair\\team", networkDrive: true), serviceName: "ParaAirTeam"))

        // WinFsp.Launcher substitutes full UNC (\ParaAir\team) into %1 when invoked via `net use P: \\ParaAir\team`.
        let launcherSvc = try WinFspCLIParser.parse(["service", "--profile", "\\ParaAir\\team", "--mount-point", "P:"])
        XCTAssertEqual(launcherSvc, .service(MountRequest(profile: "team", mountPoint: "P:", volumePrefix: "\\ParaAir\\team", networkDrive: true), serviceName: "ParaAir"))

        XCTAssertThrowsError(try WinFspCLIParser.parse(["mount"]))
        XCTAssertThrowsError(try WinFspCLIParser.parse(["mount", "--profile", "team", "--mount-point", "bad"]))

        let notice = WinFspCLI.execute(["notice"])
        XCTAssertEqual(notice.exitCode, 0)
        XCTAssertTrue(notice.stdout.contains("WinFsp"))
        XCTAssertTrue(notice.stdout.contains("https://github.com/winfsp/winfsp"))

        let status = WinFspCLI.execute(["status", "--state-dir", work.path, "--json"])
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.stdout.contains("\"winfspAvailable\""))
    }

    func testEngineNFCResolutionAndFileConnectionVault() throws {
        let nfc = "r\u{00E9}sum\u{00E9}.txt"
        let nfd = "re\u{0301}sume\u{0301}.txt"
        try seed(nfc, data: Data("cv".utf8))
        XCTAssertEqual(try engine.resolveExistingPath("/" + nfd), "/" + nfc)
        XCTAssertEqual(try engine.resolveExistingPath("/R\u{00C9}SUM\u{00C9}.TXT", caseInsensitive: true), "/" + nfc)

        let vault = FileConnectionVault(service: "test.service", directory: work.appendingPathComponent("vault"))
        let id = UUID().uuidString.lowercased()
        let secrets = ConnectionSecrets(binding: "abc", oauth: OAuthTokens(accessToken: "tok", refreshToken: "ref", expiresAt: Date().addingTimeInterval(3600), tokenType: "Bearer", scope: "drive"))
        try vault.save(secrets, id: id)
        let loaded = try vault.load(id: id)
        XCTAssertEqual(loaded.oauth?.accessToken, "tok")
        try vault.remove(id: id)
        XCTAssertThrowsError(try vault.load(id: id))
    }

    func testCaseSensitiveRemoteSiblingsColonAndReservedNamesThroughWinFspVolume() throws {
        // In-memory case-sensitive backend simulating a ParaAir Cloud drive with Mac/Linux files
        // that Windows cannot natively represent without PUA escaping and disambiguation.
        final class CaseSensitiveMemoryBackend: StorageBackend, @unchecked Sendable {
            private let lock = NSLock()
            private var files: [String: Data] = [
                "/README.md": Data("UPPER".utf8),
                "/readme.md": Data("lower".utf8),
                "/clip 12:34.mp4": Data("colon-video".utf8),
                "/what?now.txt": Data("question".utf8),
                "/CON.txt": Data("reserved-device".utf8)
            ]
            func stat(_ path: String) throws -> FileEntry {
                lock.lock(); defer { lock.unlock() }
                if path == "/" { return FileEntry(id: 1, path: "/", kind: .directory, size: 0, modifiedNanoseconds: 1_000, version: "d1") }
                guard let data = files[path] else { throw DriveError(ENOENT, "not found") }
                return FileEntry(id: UInt64(abs(path.hashValue)), path: path, kind: .file,
                                 size: Int64(data.count), modifiedNanoseconds: 1_000, version: "v:\(data.count)")
            }
            func list(_ path: String) throws -> [FileEntry] {
                guard path == "/" else { throw DriveError(ENOENT, "not found") }
                lock.lock(); let keys = files.keys.sorted(); lock.unlock()
                return try keys.map { try stat($0) }
            }
            func read(_ path: String, offset: Int64, length: Int) throws -> Data {
                lock.lock(); defer { lock.unlock() }
                guard let data = files[path] else { throw DriveError(ENOENT, "not found") }
                let start = Int(min(offset, Int64(data.count)))
                let end = min(data.count, start + length)
                return data.subdata(in: start..<end)
            }
            func commit(_ commit: FileCommit) throws -> FileEntry { throw DriveError(EROFS, "ro") }
            func createDirectory(_ path: String) throws -> FileEntry { throw DriveError(EROFS, "ro") }
            func move(_ source: String, to destination: String) throws { throw DriveError(EROFS, "ro") }
            func remove(_ path: String, directory: Bool) throws { throw DriveError(EROFS, "ro") }
        }

        let memEngine = try Engine(backend: CaseSensitiveMemoryBackend(),
                                   stateDirectory: work.appendingPathComponent("mem-state"),
                                   cacheLimitBytes: 1 << 20, minFreeBytes: 0, blockSize: 4096, maxJournalBytes: 1 << 20)
        defer { memEngine.close() }
        let memVol = WinFspVolume(engine: memEngine, configuration: .init(volumeLabel: "Cloud", readOnly: true))

        guard case .success(let (rootH, _)) = memVol.open("\\", createOptions: [.directoryFile], grantedAccess: 1),
              case .success(let entries) = memVol.readDirectory(handle: rootH, pattern: "*", marker: nil) else {
            return XCTFail("list failed")
        }
        memVol.close(handle: rootH)
        let names = Set(entries.map(\.name))
        XCTAssertTrue(names.contains("README.md"))
        XCTAssertTrue(names.contains("readme (Case Conflict 2).md"))
        XCTAssertTrue(names.contains("clip 12\u{F022}34.mp4"))
        XCTAssertTrue(names.contains("what\u{F025}now.txt"))
        XCTAssertTrue(names.contains("CON (reserved).txt"))

        // Read every single one cleanly through its Windows-visible name!
        func readText(_ winPath: String) -> String? {
            guard case .success(let (h, _)) = memVol.open(winPath, createOptions: [.nonDirectoryFile], grantedAccess: 1) else { return nil }
            defer { memVol.close(handle: h) }
            guard case .success(let d) = memVol.read(handle: h, offset: 0, length: 64) else { return nil }
            return String(data: d, encoding: .utf8)
        }
        XCTAssertEqual(readText("\\README.md"), "UPPER")
        XCTAssertEqual(readText("\\readme (Case Conflict 2).md"), "lower")
        XCTAssertEqual(readText("\\clip 12\u{F022}34.mp4"), "colon-video")
        XCTAssertEqual(readText("\\what\u{F025}now.txt"), "question")
        XCTAssertEqual(readText("\\CON (reserved).txt"), "reserved-device")
    }
}

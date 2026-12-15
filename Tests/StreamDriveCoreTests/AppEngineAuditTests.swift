import XCTest
import Darwin
@testable import StreamDriveCore

/// Storage-engine edge cases from the 2026-12-15 pre-launch audit (lane drive-edges: DE-1 to DE-4, NEW-1, NEW-2), through
/// the real Engine over `ParaAirCloudBackend` over the in-memory service.
final class AppEngineAuditTests: XCTestCase {
    private let reserveRoute = "POST /v1/drives/{d}/uploads"
    private var fake: FakeParaAirCloud!
    private var account: FakeParaAirCloud.Account!
    private var root: URL!
    private var vault: TestConnectionVault!
    private var record: CloudAccount!
    private var profile: DriveProfile!

    override func setUpWithError() throws {
        fake = FakeParaAirCloud(); account = fake.createAccount(); root = try cloudTestRoot(self); vault = TestConnectionVault()
        record = try fake.saveAccount(account, root: root, vault: vault)
        profile = try CloudDriveSetup.attach(driveID: account.driveID, finderName: "ParaAir Cloud", accountID: record.id,
                                             stateRoot: root, dependencies: fake.dependencies(vault: vault))
    }

    private func open(backend: ParaAirCloudBackend.Options = .init()) throws -> Engine {
        var dependencies = fake.dependencies(vault: vault)
        dependencies.cloudBackendOptions = backend
        return try Engine.open(profile: profile, stateRoot: root, dependencies: dependencies)
    }
    private func put(_ engine: Engine, _ path: String, _ data: Data) throws {
        _ = try engine.create(path, directory: false)
        _ = try engine.write(path, offset: 0, data: data)
    }
    private func pending(_ engine: Engine) throws -> [String: Int32?] {
        Dictionary(uniqueKeysWithValues: try engine.uploads().map { ($0.path, $0.lastErrno) })
    }
    private func leaveFree(_ bytes: Int64) {
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: fake.usedBytes(workspaceID: account.workspaceID) + bytes)
    }
    private func reservedPaths() -> [String] {
        fake.requests(reserveRoute).compactMap { request in
            (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["path"] as? String
        }
    }
    private func expectError(_ code: Int32, _ action: @autoclosure () throws -> Any, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) { XCTAssertEqual(($0 as? DriveError)?.code, code, file: file, line: line) }
    }

    // MARK: DE-1: one large file that doesn't fit holds back the small ones that do

    /// An explicit retry (`paraair uploads --retry`, a sync): with 6 MiB free, an 8 MiB file waits and the 2 KiB note and
    /// the 3 MiB photo saved after it upload.
    func testBigFileThatDoesNotFitLetsSmallFilesUpload() throws {
        let engine = try open()
        leaveFree(6 << 20)
        try put(engine, "/big.bin", seededBytes(8 << 20, seed: 1))
        try put(engine, "/note.txt", seededBytes(2048, seed: 2))
        try put(engine, "/photo.jpg", seededBytes(3 << 20, seed: 3))
        let left = try engine.flushUploads()
        XCTAssertEqual(left.map(\.path), ["/big.bin"])
        XCTAssertEqual(left.first?.lastErrno, EDQUOT)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/note.txt"), seededBytes(2048, seed: 2))
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/photo.jpg"), seededBytes(3 << 20, seed: 3))
        // Within the cooldown a file at least as large as the refused one is refused here, without asking the service.
        fake.clearLog()
        XCTAssertEqual(try engine.flushUploads().map(\.path), ["/big.bin"])
        XCTAssertEqual(fake.requests(reserveRoute).count, 0)
    }

    /// The same in the passes the app runs by itself (side by side, oldest first): a full answer for the big file
    /// doesn't end the pass.
    func testFullAnswerDoesNotEndASideBySidePass() throws {
        let engine = try open()
        leaveFree(6 << 20)
        try put(engine, "/big.bin", seededBytes(8 << 20, seed: 4))
        try put(engine, "/note.txt", seededBytes(2048, seed: 5))
        try put(engine, "/photo.jpg", seededBytes(3 << 20, seed: 6))
        XCTAssertEqual(try engine.flushUploads(policy: .sync).map(\.path), ["/big.bin"])
        XCTAssertNotNil(fake.contents(driveID: account.driveID, path: "/note.txt"))
        XCTAssertNotNil(fake.contents(driveID: account.driveID, path: "/photo.jpg"))
    }

    /// An explicit retry goes oldest first, as background passes do, unless the journal is under pressure.
    func testExplicitRetryGoesOldestFirst() throws {
        let engine = try open()
        try put(engine, "/first.txt", seededBytes(1000, seed: 7))
        try put(engine, "/second.bin", seededBytes(3 << 20, seed: 8))
        try put(engine, "/third.txt", seededBytes(2000, seed: 9))
        fake.clearLog()
        XCTAssertTrue(try engine.flushUploads().isEmpty)
        XCTAssertEqual(reservedPaths(), ["/first.txt", "/second.bin", "/third.txt"])
    }

    // MARK: DE-3: an upgrade takes effect at once

    /// After the plan grows, the next explicit retry uploads instead of answering "full" from the client's cooldown.
    func testUpgradeTakesEffectOnTheNextRetry() throws {
        let engine = try open()
        leaveFree(1 << 20)
        try put(engine, "/big.bin", seededBytes(8 << 20, seed: 10))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EDQUOT)
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: nil)
        XCTAssertTrue(try engine.flushUploads().isEmpty)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/big.bin"), seededBytes(8 << 20, seed: 10))
    }

    /// The volume's capacity read (every minute from macOS), or a background pass's own, learns of the upgrade, so the
    /// files go at once instead of waiting out the backoff of a long full period.
    func testCapacityShowingRoomMakesFullFilesDueAgain() throws {
        // Every capacity read asks the service here; the app's are cached for a minute (Options.capacityLifetime).
        var options = ParaAirCloudBackend.Options(); options.capacityLifetime = 0
        let engine = try open(backend: options)
        leaveFree(1 << 20)
        try put(engine, "/big.bin", seededBytes(8 << 20, seed: 11))
        for _ in 0..<6 { _ = try engine.flushUploads() }
        XCTAssertEqual(try engine.uploads().first?.failures, 6)
        let quick = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1, respectsBackoff: true)
        fake.clearLog()
        XCTAssertEqual(try engine.flushUploads(policy: quick).count, 1, "waiting for its retry")
        XCTAssertEqual(fake.requests(reserveRoute).count, 0)
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: nil)
        _ = try engine.capacity()
        XCTAssertEqual(try engine.flushUploads(policy: quick).map { "\($0.path) \($0.lastError ?? "")" }, [])
    }

    // MARK: "Full" answers that storage's free bytes don't explain

    private let quickPass = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 1, respectsBackoff: true)

    /// Too many files (a plan not started yet allows 100): storage refuses empty new files with room for 0 bytes. A
    /// capacity that stays the same must not send them back every pass; an upgrade still lets them go at once.
    func testFileLimitRefusalsDoNotRetryEveryPass() throws {
        var options = ParaAirCloudBackend.Options(); options.capacityLifetime = 0
        let engine = try open(backend: options)
        leaveFree(0)
        fake.setMaxNodes(workspaceID: account.workspaceID, fake.nodeCount(workspaceID: account.workspaceID))
        for index in 0..<5 { try put(engine, "/empty\(index).txt", Data()) }
        XCTAssertEqual(Set(try engine.flushUploads(policy: quickPass).map(\.lastErrno)), [EDQUOT])
        fake.clearLog()
        for _ in 0..<8 { XCTAssertEqual(try engine.flushUploads(policy: quickPass).count, 5) }
        XCTAssertLessThanOrEqual(fake.requests(reserveRoute).count, 1, "\(reservedPaths())")
        fake.setMaxNodes(workspaceID: account.workspaceID, 1_000_000)
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: nil)
        _ = try engine.capacity()
        XCTAssertEqual(try engine.flushUploads(policy: quickPass).map { "\($0.path) \($0.lastError ?? "")" }, [])
    }

    /// A refusal for too many files doesn't cancel the cooldown of a large file refused for its size.
    func testFileLimitRefusalKeepsTheSizeCooldown() throws {
        let engine = try open()
        leaveFree(1 << 20)
        try put(engine, "/big.bin", seededBytes(8 << 20, seed: 20))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EDQUOT)
        fake.setMaxNodes(workspaceID: account.workspaceID, fake.nodeCount(workspaceID: account.workspaceID))
        try put(engine, "/empty.txt", Data())
        fake.clearLog()
        XCTAssertEqual(Set(try engine.flushUploads().map(\.lastErrno)), [EDQUOT])
        XCTAssertFalse(reservedPaths().contains("/big.bin"), "\(reservedPaths())")
        // The volume reads the capacity (macOS, every minute): still 1 MiB free, which doesn't end the size cooldown.
        _ = try engine.capacity()
        fake.clearLog()
        XCTAssertEqual(try engine.flushUploads().count, 2)
        XCTAssertFalse(reservedPaths().contains("/big.bin"), "\(reservedPaths())")
    }

    /// Storage's own check of the bytes it holds can refuse a change its free bytes have room for (after a downgrade,
    /// say). Until the free space grows, a change as large is refused on this Mac and its chunks aren't sent again.
    func testRefusalThatTheFreeBytesDontShowHoldsUntilTheyGrow() throws {
        var options = ParaAirCloudBackend.Options(); options.capacityLifetime = 0
        let engine = try open(backend: options)
        try put(engine, "/photo.jpg", seededBytes(3 << 20, seed: 21))
        fake.inject(route: "PUT /v1/drives/{d}/chunks/{sha}", status: 507, code: "quota_exceeded", times: 100)
        XCTAssertEqual(try engine.flushUploads(policy: quickPass).first?.lastErrno, EDQUOT)
        fake.clearLog()
        for _ in 0..<8 { XCTAssertEqual(try engine.flushUploads(policy: quickPass).count, 1) }
        XCTAssertEqual(fake.requests(reserveRoute).count, 0)
        XCTAssertEqual(fake.requests("PUT /v1/drives/{d}/chunks/{sha}").count, 0)
    }

    // MARK: DE-2: a chunk cut off mid-upload

    /// The service frees a cut-off chunk after its lease (15 s in production, 1 s here); the client used to hold it
    /// for 120 s, so every retry failed at once without sending anything.
    func testCutOffChunkGoesAgainOnceTheServiceLetsItGo() throws {
        fake.cutOffLease = 1
        let engine = try open()
        let data = seededBytes(8 << 20, seed: 12)
        try put(engine, "/video.mov", data)
        fake.injectTransport(.networkConnectionLost, route: "PUT /v1/drives/{d}/chunks/{sha}")
        let started = Date()
        XCTAssertTrue(try engine.flushUploads().isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/video.mov"), data)
    }

    // MARK: NEW-1 / DE-4: deleting and renaming a file whose change storage refuses for now

    /// Over the limit, deleting the file whose edit pushed it over works: the waiting edit goes with the file.
    func testDeleteFileWhoseGrowthWasRefused() throws {
        fake.seedFile(driveID: account.driveID, path: "/y.bin", data: seededBytes(2 << 20, seed: 13))
        let engine = try open()
        _ = try engine.read("/y.bin", offset: 0, length: 1)
        leaveFree(512 << 10)
        _ = try engine.write("/y.bin", offset: 2 << 20, data: seededBytes(1 << 20, seed: 14))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EDQUOT)
        try engine.remove("/y.bin", directory: false)
        XCTAssertNil(fake.contents(driveID: account.driveID, path: "/y.bin"))
        XCTAssertTrue(try engine.uploads().isEmpty)
        expectError(ENOENT, try engine.stat("/y.bin"))
    }

    /// Over the limit, renaming that file works too: it is renamed in storage and the waiting edit follows it, then
    /// uploads under the new name once there is room.
    func testRenameFileWhoseGrowthWasRefused() throws {
        let old = seededBytes(2 << 20, seed: 15), grown = old + seededBytes(1 << 20, seed: 16)
        fake.seedFile(driveID: account.driveID, path: "/y.bin", data: old)
        // Capacity is asked again at once, so the upgrade at the end shows without waiting (`quotaRecheck`).
        var options = ParaAirCloudBackend.Options(); options.quotaRecheck = 0
        let engine = try open(backend: options)
        _ = try engine.read("/y.bin", offset: 0, length: 1)
        leaveFree(512 << 10)
        _ = try engine.write("/y.bin", offset: 2 << 20, data: seededBytes(1 << 20, seed: 16))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EDQUOT)
        try engine.move("/y.bin", to: "/y2.bin")
        XCTAssertNil(fake.contents(driveID: account.driveID, path: "/y.bin"))
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/y2.bin"), old)
        XCTAssertEqual(try engine.uploads().map(\.path), ["/y2.bin"])
        XCTAssertEqual(try engine.read("/y2.bin", offset: 0, length: grown.count), grown)
        expectError(ENOENT, try engine.stat("/y.bin"))
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: nil)
        XCTAssertEqual(try engine.flushUploads().map { "\($0.path) \($0.state) \($0.lastError ?? "")" }, [])
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/y2.bin"), grown)
        XCTAssertNil(fake.contents(driveID: account.driveID, path: "/y.bin"))
    }

    /// Read-only (a payment problem, or deletion pending): renaming and deleting files with a waiting edit work, as
    /// policy 16.1 says; the edits stay on this Mac and upload when the workspace is active again.
    func testRenameAndDeleteWithWaitingEditsWhileReadOnly() throws {
        fake.seedFile(driveID: account.driveID, path: "/doc.txt", data: Data("old".utf8))
        fake.seedFile(driveID: account.driveID, path: "/gone.txt", data: Data("bye".utf8))
        let engine = try open()
        _ = try engine.read("/doc.txt", offset: 0, length: 1); _ = try engine.read("/gone.txt", offset: 0, length: 1)
        fake.setStatus(workspaceID: account.workspaceID, "read_only")
        _ = try engine.write("/doc.txt", offset: 0, data: Data("new".utf8))
        _ = try engine.write("/gone.txt", offset: 0, data: Data("BYE".utf8))
        XCTAssertEqual(Set(try engine.flushUploads().map(\.lastErrno)), [EROFS])
        try engine.move("/doc.txt", to: "/renamed.txt")
        try engine.remove("/gone.txt", directory: false)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/renamed.txt"), Data("old".utf8))
        XCTAssertNil(fake.contents(driveID: account.driveID, path: "/gone.txt"))
        XCTAssertEqual(try engine.read("/renamed.txt", offset: 0, length: 3), Data("new".utf8))
        XCTAssertEqual(try engine.uploads().map(\.path), ["/renamed.txt"])
        fake.setStatus(workspaceID: account.workspaceID, "active")
        XCTAssertTrue(try engine.flushUploads().isEmpty)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/renamed.txt"), Data("new".utf8))
    }

    /// Read-only: a new file that never reached storage is renamed on this Mac, and uploads under its new name later.
    func testRenameNewFileWhileReadOnly() throws {
        let engine = try open()
        fake.setStatus(workspaceID: account.workspaceID, "read_only")
        try put(engine, "/draft.txt", Data("draft".utf8))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EROFS)
        try engine.move("/draft.txt", to: "/final.txt")
        XCTAssertEqual(try engine.uploads().map(\.path), ["/final.txt"])
        XCTAssertEqual(try engine.read("/final.txt", offset: 0, length: 5), Data("draft".utf8))
        expectError(ENOENT, try engine.stat("/draft.txt"))
        fake.setStatus(workspaceID: account.workspaceID, "active")
        XCTAssertTrue(try engine.flushUploads().isEmpty)
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/final.txt"), Data("draft".utf8))
        XCTAssertNil(fake.contents(driveID: account.driveID, path: "/draft.txt"))
    }

    /// A rename onto a name storage already has, while the waiting change can't upload, is refused as before: nothing
    /// in storage is replaced by a file that exists only on this Mac.
    func testRenameNewFileOntoAStoredNameWhileReadOnlyIsRefused() throws {
        fake.seedFile(driveID: account.driveID, path: "/taken.txt", data: Data("kept".utf8))
        let engine = try open()
        fake.setStatus(workspaceID: account.workspaceID, "read_only")
        try put(engine, "/draft.txt", Data("draft".utf8))
        XCTAssertEqual(try engine.flushUploads().first?.lastErrno, EROFS)
        expectError(EROFS, try engine.move("/draft.txt", to: "/taken.txt"))
        XCTAssertEqual(try engine.uploads().map(\.path), ["/draft.txt"])
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/taken.txt"), Data("kept".utf8))
    }

    // MARK: NEW-2: over the limit, changes that don't grow the drive still upload

    /// The service lets a same-size overwrite and a shrink through while the workspace is over its limit; a new file is
    /// refused. (The in-memory service refused the first two, so this path had no coverage.)
    func testOverTheLimitSameSizeAndShrinkingChangesUpload() throws {
        fake.seedFile(driveID: account.driveID, path: "/x.bin", data: seededBytes(2 << 20, seed: 17))
        fake.seedFile(driveID: account.driveID, path: "/y.bin", data: seededBytes(2 << 20, seed: 18))
        let engine = try open()
        _ = try engine.read("/x.bin", offset: 0, length: 1); _ = try engine.read("/y.bin", offset: 0, length: 1)
        fake.setQuotaOverride(workspaceID: account.workspaceID, bytes: 1 << 20)
        _ = try engine.write("/x.bin", offset: 0, data: seededBytes(2 << 20, seed: 19))
        XCTAssertTrue(try engine.flushUploads().isEmpty, "same size")
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/x.bin"), seededBytes(2 << 20, seed: 19))
        try engine.truncate("/y.bin", size: 1 << 20)
        XCTAssertTrue(try engine.flushUploads().isEmpty, "shrinking")
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/y.bin")?.count, 1 << 20)
        try put(engine, "/new.bin", Data("hi".utf8))
        XCTAssertEqual(try engine.flushUploads().map(\.path), ["/new.bin"])
        // A shrink right after a refusal isn't held back by the client's cooldown either.
        try engine.truncate("/x.bin", size: 1000)
        XCTAssertEqual(try engine.flushUploads().map(\.path), ["/new.bin"])
        XCTAssertEqual(fake.contents(driveID: account.driveID, path: "/x.bin")?.count, 1000)
    }
}

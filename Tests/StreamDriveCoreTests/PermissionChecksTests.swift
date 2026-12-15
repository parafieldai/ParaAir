import XCTest
@testable import StreamDriveCore

final class PermissionChecksTests: XCTestCase {
    private let switchWait = PermissionWaits(extensionSwitch: true)
    private let helperWait = PermissionWaits(volumesHelper: true)

    func testNothingIsTimedWhileNothingWaits() {
        var schedule = PermissionCheckSchedule()
        XCTAssertNil(schedule.nextTimedCheck(PermissionWaits(), now: 0))
        schedule.recordCheck(now: 10, settled: false)
        XCTAssertNil(schedule.nextTimedCheck(PermissionWaits(), now: 10), "an unsettled answer alone schedules nothing")
        XCTAssertFalse(PermissionWaits().any)
    }

    func testSafetyCheckIsFiveMinutesWhileSomethingWaits() {
        XCTAssertEqual(PermissionCheckSchedule.safetyInterval, 300)
        var schedule = PermissionCheckSchedule()
        XCTAssertEqual(schedule.nextTimedCheck(switchWait, now: 0), 300, "no check yet: one in five minutes")
        schedule.recordCheck(now: 100)
        XCTAssertEqual(schedule.nextTimedCheck(switchWait, now: 100), 300)
        XCTAssertEqual(schedule.nextTimedCheck(helperWait, now: 250), 150, "counted from the last check, whatever ran it")
        XCTAssertEqual(schedule.nextTimedCheck(switchWait, now: 1000), 1, "overdue: at once, never a busy loop")
        // Never faster than every five minutes once answers are settled, whatever waits.
        for waits in [switchWait, helperWait, PermissionWaits(extensionSwitch: true, volumesHelper: true)] {
            XCTAssertGreaterThanOrEqual(schedule.nextTimedCheck(waits, now: 100) ?? 0, 300)
        }
    }

    func testUnsettledAnswersRetryAFewTimesThenFallBackToTheSafetyInterval() {
        var schedule = PermissionCheckSchedule()
        var delays: [TimeInterval] = []
        var now: TimeInterval = 0
        for _ in 0..<6 {
            schedule.recordCheck(now: now, settled: false)
            let delay = schedule.nextTimedCheck(switchWait, now: now) ?? -1
            delays.append(delay)
            now += delay
        }
        XCTAssertEqual(delays, [10, 30, 90, 300, 300, 300])
        // Three quick retries in total, never seconds apart: no 3-second loop survives.
        XCTAssertTrue(delays.allSatisfy { $0 >= 10 })
        schedule.recordCheck(now: now, settled: true)
        XCTAssertEqual(schedule.nextTimedCheck(switchWait, now: now), 300)
        XCTAssertEqual(schedule.unsettledChecks, 0)
        // The helper's wait has no unsettled answers of its own: always the safety interval.
        schedule.recordCheck(now: now, settled: false)
        XCTAssertEqual(schedule.nextTimedCheck(helperWait, now: now), 300)
    }

    func testSettledStates() {
        XCTAssertTrue(PermissionCheckSchedule.isSettled(.enabled))
        XCTAssertTrue(PermissionCheckSchedule.isSettled(.disabled))
        XCTAssertTrue(PermissionCheckSchedule.isSettled(.ambiguous))
        XCTAssertFalse(PermissionCheckSchedule.isSettled(.failed))
        XCTAssertFalse(PermissionCheckSchedule.isSettled(.notDiscovered))
        XCTAssertFalse(PermissionCheckSchedule.isSettled(.unchecked))
    }

    /// The logs showed "extension refresh trigger=app-active" twice in the same second on 9 of 14 activations.
    func testActivationsInTheSameMomentAreOne() {
        var schedule = PermissionCheckSchedule()
        XCTAssertTrue(schedule.shouldHandleActivation(now: 100))
        XCTAssertFalse(schedule.shouldHandleActivation(now: 100), "the same second")
        XCTAssertFalse(schedule.shouldHandleActivation(now: 101.5), "the panel appearing with its activation")
        XCTAssertTrue(schedule.shouldHandleActivation(now: 102.5), "a later activation counts")
        XCTAssertFalse(schedule.shouldHandleActivation(now: 103))
        XCTAssertTrue(schedule.shouldHandleActivation(now: 200))
        // A clock that went backwards (another process's uptime) never swallows activations.
        XCTAssertTrue(schedule.shouldHandleActivation(now: 50))
    }

    func testAWindowOpeningRightAfterACheckDoesNotCheckAgain() {
        var schedule = PermissionCheckSchedule()
        XCTAssertFalse(schedule.recentlyChecked(now: 0))
        schedule.recordCheck(now: 10)
        XCTAssertTrue(schedule.recentlyChecked(now: 10.5))
        XCTAssertFalse(schedule.recentlyChecked(now: 13))
    }

    func testMacOS15DiscoveryReusesOneListingAndReadsOnlyTheSwitch() {
        let path = "/Applications/ParaAir.app/Contents/Extensions/StreamDriveFS.appex"
        let id = "dev.streamdrive.app.filesystem"
        var cache = MacOS15DiscoveryCache()
        XCTAssertNil(cache.reuse(enabled: true, expectedPath: path), "nothing cached: pluginkit runs")
        cache.store([FinderExtensionModule(bundleIdentifier: id, path: path, isEnabled: false)])
        XCTAssertEqual(cache.reuse(enabled: true, expectedPath: path), [FinderExtensionModule(bundleIdentifier: id, path: path, isEnabled: true)],
                       "the switch comes from the enabled list read now, not from the cached listing")
        XCTAssertEqual(cache.reuse(enabled: false, expectedPath: path)?.first?.isEnabled, false)
        XCTAssertNil(cache.reuse(enabled: true, expectedPath: "/Users/maya/Downloads/ParaAir.app/Contents/Extensions/StreamDriveFS.appex"),
                     "another copy's listing is never reused")
        cache.invalidate()
        XCTAssertNil(cache.reuse(enabled: true, expectedPath: path))
        cache.store([])
        XCTAssertNil(cache.reuse(enabled: true, expectedPath: path), "not listed yet: only pluginkit can say when it is")
        cache.store([FinderExtensionModule(bundleIdentifier: id, path: path, isEnabled: true),
                     FinderExtensionModule(bundleIdentifier: id, path: "/tmp/Other.app/Contents/Extensions/StreamDriveFS.appex", isEnabled: true)])
        XCTAssertNil(cache.reuse(enabled: true, expectedPath: path), "several copies: pluginkit again")
    }

    /// FSKit replaces enabledModules.plist atomically (a temporary file renamed over it): the directory's watcher sees
    /// it, once, after the burst.
    func testWatcherSeesAnAtomicReplaceOfTheEnabledList() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-watch-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let list = MacOS15ExtensionDiscovery.enabledModulesURL(home: home)
        try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["com.apple.fskit.exfat"], format: .binary, options: 0).write(to: list)

        let changed = expectation(description: "change seen")
        changed.assertForOverFulfill = false
        let counter = Counter()
        let queue = DispatchQueue(label: "watch-test")
        let watcher = DirectoryChangeWatcher(directory: list.deletingLastPathComponent(), queue: queue, debounce: 0.2) {
            counter.increment(); changed.fulfill()
        }
        defer { watcher.cancel() }
        XCTAssertTrue(watcher.isWatching)
        XCTAssertFalse(watcher.isWatchingParent)
        let data = try PropertyListSerialization.data(fromPropertyList: ["com.apple.fskit.exfat", "dev.streamdrive.app.filesystem"],
                                                      format: .binary, options: 0)
        try data.write(to: list, options: .atomic)
        wait(for: [changed], timeout: 5)
        XCTAssertTrue(MacOS15ExtensionDiscovery.isEnabledInSettings(bundleIdentifier: "dev.streamdrive.app.filesystem", home: home))
        // Debounced: one atomic write is one change.
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(counter.value, 1)
    }

    /// Before FSKit's settings exist, the parent is watched; the watch moves into the folder once it appears.
    func testWatcherWaitsForTheFolderToAppear() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-watch-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = parent.appendingPathComponent("group.com.apple.fskit.settings")
        let changed = expectation(description: "change seen")
        changed.assertForOverFulfill = false
        let queue = DispatchQueue(label: "watch-test")
        let watcher = DirectoryChangeWatcher(directory: folder, queue: queue, debounce: 0.1) { changed.fulfill() }
        defer { watcher.cancel() }
        XCTAssertTrue(watcher.isWatchingParent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Let the watch move down into the new folder.
        let moved = Date().addingTimeInterval(3)
        while watcher.isWatchingParent, Date() < moved { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(watcher.isWatchingParent)
        try Data("x".utf8).write(to: folder.appendingPathComponent("enabledModules.plist"), options: .atomic)
        wait(for: [changed], timeout: 5)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }
}

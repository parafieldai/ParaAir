import XCTest
import Darwin
@testable import StreamDriveCore

/// The app's background work stays small: one shared URLSession per process, tokens cached until they come due,
/// background checks that back off, and a renewal sweep that sleeps until a token is due.
final class BackgroundWorkTests: XCTestCase {
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date()
        var now: Date { lock.lock(); defer { lock.unlock() }; return value }
        func advance(_ seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
    }

    private var fake: FakeParaAirCloud!
    private var root: URL!
    private var vault: CountingVault!
    private let policy = ParaAirCloudTransportPolicy(allowsLoopbackHTTP: false)

    override func setUpWithError() throws {
        fake = FakeParaAirCloud(); root = try cloudTestRoot(self); vault = CountingVault()
    }

    private func session(_ record: CloudAccount, clock: TestClock, root: URL? = nil) throws -> ParaAirCloudSession {
        try ParaAirCloudSession(root: root ?? self.root, accountID: record.id, vault: vault, configuration: fake.configuration,
                                policy: policy, now: { clock.now })
    }

    // MARK: One shared URLSession

    func testEverySessionOfAProcessSendsThroughOneURLSession() throws {
        let account = fake.createAccount()
        let record = try fake.saveAccount(account, root: root, vault: vault)
        let otherRoot = try cloudTestRoot(self)
        let copy = try fake.saveAccount(account, root: otherRoot, vault: vault)
        let clock = TestClock()
        // The renewal sweep's sessions, the summary's and another folder's: one URLSession for all their clients.
        let first = try session(record, clock: clock), second = try session(record, clock: clock)
        let third = try session(copy, clock: clock, root: otherRoot)
        let shared = try ParaAirCloudSession.shared(root: root, accountID: record.id, vault: vault, configuration: fake.configuration, policy: policy)
        let sign = try ParaAirCloudHTTP(baseURL: try first.http().baseURL, policy: policy, configuration: fake.configuration)
        let urlSession = try first.http().urlSession
        for other in [try second.http(), try third.http(), try shared.http(), sign] {
            XCTAssertTrue(other.urlSession === urlSession)
        }
        // Each client keeps its own state: closing one (sign-in does) leaves the others working.
        sign.invalidate()
        expectDriveError(EBADF) { _ = try sign.sendSync(.init(method: "GET", path: "/v1/me"), bearer: nil) }
        for session in [first, third, shared] { _ = try ParaAirCloudAPI(http: try session.http(), tokens: session).me() }
        XCTAssertEqual(fake.requests("GET /v1/me").count, 3)

        let configuration = urlSession.configuration
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(configuration.httpMaximumConnectionsPerHost, 8)
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertGreaterThanOrEqual(configuration.timeoutIntervalForRequest, ParaAirCloudConfiguration.chunkUploadTimeout)
        XCTAssertLessThanOrEqual(configuration.timeoutIntervalForResource, 600)

        // Another configuration object (another process's, a test's) gets a URLSession of its own.
        let separate = URLSessionConfiguration.ephemeral
        separate.protocolClasses = fake.configuration.protocolClasses
        XCTAssertFalse(try ParaAirCloudHTTP(baseURL: sign.baseURL, policy: policy, configuration: separate).urlSession === urlSession)
    }

    func testAClientsOfflineBackoffIsItsOwn() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault)
        let clock = TestClock()
        let offline = try session(record, clock: clock), other = try session(record, clock: clock)
        fake.injectTransport(.cannotConnectToHost, route: "GET /v1/me")
        XCTAssertThrowsError(try ParaAirCloudAPI(http: try offline.http(), tokens: offline).me())
        XCTAssertTrue(try offline.http().inOfflineBackoff)
        XCTAssertFalse(try other.http().inOfflineBackoff)
        XCTAssertNoThrow(try ParaAirCloudAPI(http: try other.http(), tokens: other).me())
    }

    func testChecksMadeWithSessionsOfTheirOwnReadTheKeychainOnce() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault)
        let configuration = fake.configuration
        func check() throws {
            // As the plan summary and another folder's storage step do: a session for the call, let go after it.
            let session = try ParaAirCloudSession.shared(root: root, accountID: record.id, vault: vault, configuration: configuration,
                                                         policy: policy)
            _ = try ParaAirCloudAPI(http: try session.http(), tokens: session).me()
        }
        for _ in 0..<5 { try check() }
        XCTAssertEqual(vault.loads, 1, "the tokens this process read are used until they come due")
        XCTAssertEqual(fake.requests("GET /v1/me").count, 5)
        // A rejected token isn't handed to the next session: it reads the Keychain.
        do {
            let session = try ParaAirCloudSession.shared(root: root, accountID: record.id, vault: vault, configuration: configuration, policy: policy)
            session.tokenRejected(try session.accessToken())
        }
        XCTAssertEqual(vault.loads, 1)
        _ = try ParaAirCloudSession.shared(root: root, accountID: record.id, vault: vault, configuration: configuration, policy: policy).accessToken()
        XCTAssertEqual(vault.loads, 2)
    }

    // MARK: Tokens cached until due

    func testNoKeychainReadWhileTheCachedTokenIsNotDue() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 3600)
        let clock = TestClock()
        let session = try session(record, clock: clock)
        let token = try session.accessToken()
        XCTAssertEqual(vault.loads, 1)
        // Every 30 s for most of the hour, as the old sweep ran: the account record is read now and then, never the Keychain.
        for _ in 0..<110 {
            clock.advance(30)
            XCTAssertEqual(try session.accessToken(), token)
            XCTAssertFalse(try session.refreshIfDue(within: 120))
        }
        XCTAssertEqual(vault.loads, 1)
        XCTAssertEqual(fake.tokenRequests, 0)
        XCTAssertNotNil(session.cachedExpiry)
        // Due: read and renewed.
        clock.advance(3600 - 110 * 30 - 100)
        XCTAssertTrue(try session.refreshIfDue(within: 120))
        XCTAssertGreaterThan(vault.loads, 1)
        XCTAssertEqual(fake.tokenRequests, 1)
        XCTAssertNotEqual(try session.accessToken(), token)
    }

    func testARejectedTokenIsReadAgain() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 3600)
        let clock = TestClock()
        let session = try session(record, clock: clock)
        let token = try session.accessToken()
        let loads = vault.loads
        session.tokenRejected(token)
        XCTAssertNotEqual(try session.accessToken(), token)
        XCTAssertGreaterThan(vault.loads, loads, "a 401 reads the Keychain again")
        XCTAssertEqual(fake.tokenRequests, 1, "the Keychain held the rejected token too, so it renewed")
        // Through the API: the service answers 401, the session reads the Keychain again and the call is retried.
        let api = ParaAirCloudAPI(http: try session.http(), tokens: session)
        _ = try api.me()
        fake.expireAccessTokens()
        let before = vault.loads
        XCTAssertNoThrow(try api.me())
        XCTAssertGreaterThan(vault.loads, before)
        XCTAssertEqual(fake.tokenRequests, 2)
    }

    func testPicksUpARenewalMadeByAnotherProcess() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 3600)
        let clock = TestClock()
        // The extension (this session) and the app (`app`) share the Keychain item.
        let extensionSession = try session(record, clock: clock), app = try session(record, clock: clock)
        let old = try extensionSession.accessToken()
        let readsAfterFirstUse = vault.loads
        // The app renews early; the extension's copy isn't due, so it keeps its token without reading the Keychain.
        clock.advance(600)
        XCTAssertTrue(try app.refreshIfDue(within: 7200))
        let renewed = try app.accessToken()
        XCTAssertNotEqual(renewed, old)
        let readsAfterAppRenewal = vault.loads
        XCTAssertEqual(try extensionSession.accessToken(), old)
        XCTAssertEqual(vault.loads, readsAfterAppRenewal)
        XCTAssertGreaterThan(readsAfterAppRenewal, readsAfterFirstUse)
        // When its copy comes due it reads the Keychain and takes the app's tokens, with no request of its own.
        clock.advance(3600 - 600 - 20)
        XCTAssertEqual(try extensionSession.accessToken(), renewed)
        XCTAssertEqual(fake.tokenRequests, 1)

        // And on a 401 before that: a third process's copy is rejected and it reads the renewal at once.
        let third = try session(record, clock: clock)
        XCTAssertEqual(try third.accessToken(), renewed)
        clock.advance(60)
        XCTAssertTrue(try app.refreshIfDue(within: 7200))
        let newest = try app.accessToken()
        third.tokenRejected(renewed)
        XCTAssertEqual(try third.accessToken(), newest)
        XCTAssertEqual(fake.tokenRequests, 2)
    }

    func testASignOutIsSeenWithoutAKeychainRead() throws {
        let record = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 3600)
        let clock = TestClock()
        let session = try session(record, clock: clock)
        _ = try session.accessToken()
        _ = try CloudAccountStore(root: root).signOut(record.id, vault: vault)
        let loads = vault.loads
        clock.advance(61)
        expectDriveError(EACCES) { _ = try session.accessToken() }
        // signOut itself read the vault once; the session read only the record.
        XCTAssertEqual(vault.loads, loads)
    }

    func testRenewalReportsTheEarliestCachedExpiry() async throws {
        let soon = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 900)
        _ = try fake.saveAccount(fake.createAccount(), root: root, vault: vault, accessTTL: 3600)
        let renewal = CloudAccountRenewal(root: root, vault: vault, configuration: fake.configuration, policy: policy)
        let none = await renewal.earliestExpiry()
        XCTAssertNil(none)
        _ = await renewal.renewDue(within: 120)
        let earliest = await renewal.earliestExpiry()
        let expected = vault.stored(soon.id)?.expiresAt
        XCTAssertEqual(earliest, expected)
        let loads = vault.loads
        _ = await renewal.renewDue(within: 120)
        XCTAssertEqual(vault.loads, loads, "a second sweep before anything is due reads no Keychain item")
        // A sign-in that ended waits for the person: its (past) expiry doesn't hold the sweep at 30 s.
        fake.revokeRefreshTokens()
        let outcomes = await renewal.renewDue(within: 7200)
        XCTAssertEqual(outcomes[soon.id], .authorizationEnded)
        let remaining = await renewal.earliestExpiry()
        XCTAssertNil(remaining)
    }

    // MARK: Background checks back off

    func testBackgroundRetryDoublesUpToItsMaximum() {
        var retry = BackgroundRetry(initial: 30, maximum: 300)
        let start = Date()
        XCTAssertTrue(retry.allows(now: start))
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            retry.failed(now: start)
            waits.append(retry.retryAt!.timeIntervalSince(start))
        }
        XCTAssertEqual(waits, [30, 60, 120, 240, 300, 300])
        XCTAssertFalse(retry.allows(now: start.addingTimeInterval(299)))
        XCTAssertTrue(retry.allows(now: start.addingTimeInterval(300)))
        retry.succeeded()
        XCTAssertTrue(retry.allows(now: start))
        XCTAssertEqual(retry.failures, 0)
    }

    func testCheckCacheKeepsASuccessFreshAndBacksOffAfterFailures() {
        var cache = BackgroundCheckCache<ParaAirCloudStorageStep>(freshFor: 600, retry: BackgroundRetry(initial: 30, maximum: 1800))
        let start = Date()
        XCTAssertTrue(cache.isDue("/a", now: start))
        cache.record("/a", value: .ready, succeeded: true, now: start)
        XCTAssertFalse(cache.isDue("/a", now: start.addingTimeInterval(599)))
        XCTAssertTrue(cache.isDue("/a", now: start.addingTimeInterval(600)))
        XCTAssertEqual(cache.value("/a"), .ready)

        // Offline: 30 s, then 60 s, then 120 s between attempts, instead of one every sweep.
        var now = start
        for wait in [30.0, 60, 120] {
            cache.record("/b", value: .ready, succeeded: false, now: now)
            XCTAssertFalse(cache.isDue("/b", now: now.addingTimeInterval(wait - 1)))
            XCTAssertTrue(cache.isDue("/b", now: now.addingTimeInterval(wait)))
            now = now.addingTimeInterval(wait)
        }
        cache.record("/b", value: .ready, succeeded: true, now: now)
        XCTAssertFalse(cache.isDue("/b", now: now.addingTimeInterval(30)), "a success starts the fresh period, not a retry")

        cache.invalidate("/a")
        XCTAssertTrue(cache.isDue("/a", now: start))
        cache.retain(["/a"])
        XCTAssertNil(cache.value("/b"))
    }

    // MARK: Sweep scheduling

    func testSweepSleepsUntilTheEarliestTokenComesDue() {
        let now = Date()
        // Due in 58 minutes: the sweep waits the idle ceiling, then (within it) for expiry less the renewal window.
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(3480), pending: false),
                       RenewalSweepSchedule.idleCeiling)
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(3480), pending: false, ceiling: 7200),
                       3480 - RenewalSweepSchedule.renewalWindow)
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(300), pending: false), 180)
        // Already due (a renewal that failed for now) or soon: the old 30 s cadence, never faster.
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(100), pending: false), 30)
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(-5), pending: false), 30)
        // Nothing signed in: the ceiling.
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: nil, pending: false), RenewalSweepSchedule.idleCeiling)
        // A mount waiting on credentials: 30 s whatever the tokens.
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: now.addingTimeInterval(3480), pending: true), 30)
        XCTAssertEqual(RenewalSweepSchedule.delay(now: now, earliestExpiry: nil, pending: true), 30)
    }

    func testConnectionRenewalReportsTheEarliestExpiry() async throws {
        let root = try cloudTestRoot(self)
        let report = await ConnectionRenewal(root: root, vault: vault).renewDueConnections()
        XCTAssertNil(report.earliestExpiry)
        var merged = ConnectionRenewalReport()
        let later = Date().addingTimeInterval(3600), sooner = Date().addingTimeInterval(1200)
        merged.noteExpiry(later); merged.noteExpiry(nil); merged.noteExpiry(sooner)
        XCTAssertEqual(merged.earliestExpiry, sooner)
    }
}

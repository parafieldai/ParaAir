import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import StreamDriveCore
import StreamDriveWinFsp
import CWinTrayUI

/// Review of the audit 2026-12-15 app-windows fixes: account deletion wording, a plan cancelled during payment retries,
/// upload progress next to a plan problem, a cancelled plan as information, the Windows client header waiting for the
/// service, and the background plan read off the tray's work queue.
final class AppWindowsAuditReviewTests: XCTestCase {
    private func workspace(status: String = "active", role: String = "owner", _ billing: ParaAirCloudBilling?) -> ParaAirCloudMe.Workspace {
        .init(id: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC", name: "Personal", kind: "personal", role: role, status: status,
              plan: nil, usage: nil, billing: billing)
    }

    private let late = Date(timeIntervalSince1970: 1_798_759_980) // Dec 31, 2026 23:33 UTC

    // MARK: Account deletion

    func testAccountDeletionIsNamedEvenThoughTheWorkspaceIsSuspended() {
        for billingStatus in [ParaAirCloudBilling.Status.active, .none, .readOnly] {
            let status = WinBillingStatus.make(workspace(status: "suspended", .init(
                provider: .stripe, status: billingStatus, plan: billingStatus == .active ? .personal : nil,
                interval: billingStatus == .active ? .month : nil, checkoutAvailable: true, portalAvailable: true,
                readOnlyReason: .accountDeletion)))
            XCTAssertEqual(status?.status, "Read-only: account being deleted", "\(billingStatus)")
            XCTAssertNil(status?.action, "\(billingStatus)")
            XCTAssertEqual(status?.readOnly, true)
            XCTAssertEqual(status?.problem, true)
        }
        // Suspended for any other reason keeps its own wording.
        XCTAssertEqual(WinBillingStatus.make(workspace(status: "suspended", nil))?.status, "Workspace suspended")
    }

    // MARK: Cancelled during payment retries

    func testCancelledDuringPaymentRetriesWithANewPlanOnOfferSaysItWasCancelled() {
        let status = WinBillingStatus.make(workspace(.init(
            provider: .stripe, status: .pastDue, plan: .personal, interval: .month, cancelAtPeriodEnd: true,
            graceEndsAt: late, checkoutAvailable: true, portalAvailable: true)))
        XCTAssertEqual(status?.status, "Plan cancelled, ends Dec 31, 2026")
        XCTAssertEqual(status?.tooltip,
                       "ParaAir - The plan is cancelled. Everything keeps working until Dec 31, 2026 23:33 UTC. Choose a plan to keep full access.")
        XCTAssertEqual(status?.action, .choosePlan(workspaceID: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC"))
        XCTAssertLessThanOrEqual(status?.tooltip.utf8.count ?? 0, 127)
        // A failed payment the owner didn't cancel still says the plan ended.
        XCTAssertEqual(WinBillingStatus.make(workspace(.init(
            provider: .stripe, status: .pastDue, plan: .personal, interval: .month, graceEndsAt: late,
            checkoutAvailable: true, portalAvailable: true)))?.status, "Payment failed, plan ended")
    }

    // MARK: Cancelled plan is information until its last week

    func testCancelledPlanIsInformationUntilItsLastWeek() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        func cancelled(endingIn days: Double) -> WinBillingStatus? {
            WinBillingStatus.make(workspace(.init(
                provider: .stripe, status: .active, plan: .personal, interval: .year,
                currentPeriodEnd: now.addingTimeInterval(days * 86_400), cancelAtPeriodEnd: true, portalAvailable: true)), now: now)
        }
        XCTAssertEqual(cancelled(endingIn: 200)?.problem, false)
        XCTAssertEqual(cancelled(endingIn: 8)?.problem, false)
        XCTAssertEqual(cancelled(endingIn: 6.5)?.problem, true)
        XCTAssertEqual(cancelled(endingIn: 200)?.status.hasPrefix("Plan cancelled, ends "), true)
    }

    // MARK: Upload progress next to a plan problem

    private func connected(billing: WinBillingStatus?, uploads: WinUploadSummary) -> WinAppSnapshot {
        WinAppSnapshot.make(winFspInstalled: true, signedInEmail: "win@example.com", drives: ["Archive"], selectedDriveIndex: 0,
                            selectedLetterIndex: 1, activeMountPoint: "P:", pendingUploads: uploads.total, busyMessage: nil,
                            errorMessage: nil, autostartEnabled: false, billing: billing, uploads: uploads)
    }

    func testUploadsStayVisibleWhileThePlanNeedsAttention() {
        let pastDue = WinBillingStatus(status: "Payment failed. Update by Dec 20, 2026",
                                       tooltip: "ParaAir - Your last payment failed.", problem: true, readOnly: false,
                                       action: .updatePayment)
        let uploading = connected(billing: pastDue, uploads: WinUploadSummary(uploading: 2))
        XCTAssertEqual(uploading.statusText, "Connected (P:) - Uploading 2 files")
        XCTAssertEqual(uploading.trayTooltip, "ParaAir - Your last payment failed.")
        XCTAssertEqual(uploading.tone, .warning)
        // Nothing uploading: the plan's problem takes the line.
        let idle = connected(billing: pastDue, uploads: WinUploadSummary())
        XCTAssertEqual(idle.statusText, "Payment failed. Update by Dec 20, 2026 (P:)")
        XCTAssertEqual(idle.tone, .warning)
    }

    // MARK: Windows client header

    func testWindowsSendsItsVersionHeaderNowThatTheServiceAcceptsIt() {
        // cloud.parafield.ai accepts win/ since paraair-cloud#62 deployed (2026-12-15), so the floors can stop a Windows build.
        XCTAssertTrue(ParaAirCloudConfiguration.serviceAcceptsWindowsHeader)
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.140", environment: [:]), "win/0.1.140")
        XCTAssertNil(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.140", environment: [:], windowsAccepted: false))
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.140", environment: [:],
                                                              windowsAccepted: true), "win/0.1.140")
        // `auto` sends the computed header, for testing against a service that accepts it.
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.140",
                                                              environment: ["PARAAIR_CLOUD_CLIENT_HEADER": "auto"]), "win/0.1.140")
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "mac", version: "0.1.72", environment: [:]), "mac/0.1.72")
    }

    func testWindowsBuildNumberIsTheThirdNumberSent() {
        func version(_ v: [Int]) -> String {
            ParaAirCloudConfiguration.clientVersion(info: ParaAirCloudConfiguration.VersionInfo.windowsInfo(productVersion: v))
        }
        // build.ps1 writes the commit count as the fourth VERSIONINFO number for every build, releases included, so a
        // later build always sends a larger version whatever its marketing version or prerelease number.
        XCTAssertEqual(version([0, 1, 0, 140]), "0.1.140") // 0.1.0-alpha.23
        XCTAssertEqual(version([0, 1, 0, 141]), "0.1.141") // 0.1.0
        XCTAssertEqual(version([0, 1, 1, 150]), "0.1.150") // 0.1.1-alpha.1
        XCTAssertEqual(version([0, 1, 0, 0]), "0.1.0")     // no build number: a hand build
    }
}

// MARK: Background plan read

/// A service whose `GET /v1/me` can be held, to show the tray doesn't wait for it.
private final class SlowMeCloud: @unchecked Sendable {
    static let shared = SlowMeCloud()
    let lock = NSLock()
    var hold: DispatchSemaphore?
    var started = DispatchSemaphore(value: 0)

    func reset() { lock.withLock { hold = nil; started = DispatchSemaphore(value: 0) } }
}

private final class SlowMeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url?.path == "/v1/me" {
            let (hold, started) = SlowMeCloud.shared.lock.withLock { (SlowMeCloud.shared.hold, SlowMeCloud.shared.started) }
            if let hold {
                started.signal()
                hold.wait()
            }
        }
        let (status, body) = AuditMockCloud.shared.handle(request)
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SlowMeVault: ConnectionVault, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: ConnectionSecrets] = [:]
    func load(id: String) throws -> ConnectionSecrets {
        lock.lock(); defer { lock.unlock() }
        guard let v = storage[id] else { throw DriveError(ENOENT, "Missing credentials") }
        return v
    }
    func save(_ secrets: ConnectionSecrets, id: String) throws { lock.lock(); storage[id] = secrets; lock.unlock() }
    func remove(id: String) throws { lock.lock(); storage.removeValue(forKey: id); lock.unlock() }
}

final class AppWindowsAuditBackgroundRefreshTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        AuditMockCloud.shared.reset()
        SlowMeCloud.shared.reset()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("winapp-audit-bg-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        SlowMeCloud.shared.lock.withLock { SlowMeCloud.shared.hold }?.signal()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    private func signedInController() throws -> WinAppController {
        let stateRoot = tempDir.appendingPathComponent("default-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("Cloud Drives"), withIntermediateDirectories: true)
        let vault = SlowMeVault()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SlowMeURLProtocol.self]
        let deps = WinAppController.Dependencies(
            cloud: EngineOpenDependencies(cloudVault: vault, cloudConfiguration: cfg, cloudPolicy: .init(allowsLoopbackHTTP: false)),
            cloudDrivesParent: tempDir.appendingPathComponent("Cloud Drives"), isWinFspAvailable: { true }, openBrowser: { _ in })
        let account = CloudAccount(issuer: "https://cloud.parafield.ai", userID: AuditMockCloud.shared.userID, email: "win@example.com")
        try CloudAccountStore(root: stateRoot).signIn(account, tokens: OAuthTokens(
            accessToken: "pca_windows_audit_access_token_1234567890", refreshToken: "pcr_windows_audit_refresh_token_1234567890",
            expiresAt: Date().addingTimeInterval(3600), scope: "drive offline_access"), vault: vault)
        let controller = WinAppController(stateRoot: stateRoot, dependencies: deps)
        controller.refreshSynchronously(fetchRemoteDrives: true)
        XCTAssertEqual(controller.currentSnapshot().statusText, "Ready to connect")
        return controller
    }

    func testStatusTickDoesNotWaitForTheNetwork() throws {
        let controller = try signedInController()
        let hold = DispatchSemaphore(value: 0)
        SlowMeCloud.shared.lock.withLock { SlowMeCloud.shared.hold = hold }
        AuditMockCloud.shared.set(status: "active", billing: AuditMockCloud.billing(
            status: "past_due", plan: "personal", checkout: false, portal: true, grace: "2026-12-20T09:30:00.000Z"))

        // Lets the read answer after 3 s whatever happens, so a tick that waits fails instead of hanging.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { hold.signal() }
        let started = Date()
        controller.statusTickForTesting(now: Date().addingTimeInterval(WinAppController.summaryRefreshInterval + 1))
        // The tray's timer runs the tick on its work queue, where Connect, Disconnect, Refresh and Sign out run too: it
        // must hand the read off rather than hold the queue for up to a request timeout.
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "the tick waited for GET /v1/me")
        XCTAssertEqual(SlowMeCloud.shared.started.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(controller.currentSnapshot().statusText, "Ready to connect")

        hold.signal()
        controller.waitForBackgroundRefreshForTesting()
        XCTAssertEqual(controller.currentSnapshot().statusText, "Payment failed. Update by Dec 20, 2026")
    }

    func testBackgroundReadIsDroppedAfterSignOut() throws {
        let controller = try signedInController()
        let hold = DispatchSemaphore(value: 0)
        SlowMeCloud.shared.lock.withLock { SlowMeCloud.shared.hold = hold }
        AuditMockCloud.shared.set(status: "read_only", billing: AuditMockCloud.billing(
            status: "read_only", plan: nil, checkout: true, deletion: "2027-01-05T14:03:00.000Z", reason: "payment_failed"))
        controller.statusTickForTesting(now: Date().addingTimeInterval(WinAppController.summaryRefreshInterval + 1))
        XCTAssertEqual(SlowMeCloud.shared.started.wait(timeout: .now() + 5), .success)

        // Sign out while the read is held; let it answer afterwards.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { hold.signal() }
        controller.signOutSynchronously()
        controller.waitForBackgroundRefreshForTesting()
        let snap = controller.currentSnapshot()
        XCTAssertFalse(snap.isSignedIn)
        XCTAssertFalse(snap.statusText.contains("Read-only"), snap.statusText)
    }
}

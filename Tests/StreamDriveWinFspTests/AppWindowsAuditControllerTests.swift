import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StreamDriveCore
import StreamDriveWinFsp
import CWinTrayUI

// Audit 2026-12-15 AB-1: the Windows tray showed nothing about a workspace's plan beyond "No storage yet", so a
// read-only, past-due or ending workspace read "Ready to connect". These drive the controller through a fake service.

private final class AuditVault: ConnectionVault, @unchecked Sendable {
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

/// The service's `GET /v1/me`, `/v1/drives` and drive replies for one personal workspace whose status and billing each
/// test sets.
final class AuditMockCloud: @unchecked Sendable {
    static let shared = AuditMockCloud()
    let lock = NSLock()
    let workspaceID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC"
    let userID = "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"
    let driveID = "3f0c2a7e-6b1d-4e0a-9c2f-1d2e3f4a5b6c"
    var workspaceStatus = "active"
    var role = "owner"
    var billing: [String: Any] = [:]
    var meReads = 0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        workspaceStatus = "active"; role = "owner"; meReads = 0
        billing = Self.billing(status: "active", plan: "personal")
    }

    func set(status: String, billing: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        workspaceStatus = status; self.billing = billing
    }

    static func billing(status: String, plan: String?, checkout: Bool = false, portal: Bool = true, cancel: Bool = false,
                        grace: String? = nil, deletion: String? = nil, trialEnds: String? = nil, reason: String? = nil) -> [String: Any] {
        var b: [String: Any] = [
            "provider": "stripe", "status": status,
            "plan": plan.map { $0 as Any } ?? NSNull(), "interval": plan == nil ? NSNull() : "month",
            "seats": plan == nil ? NSNull() : 1, "extraStorageTb": 0,
            "currentPeriodEnd": plan == nil ? NSNull() : "2026-12-31T00:00:00.000Z",
            "cancelAtPeriodEnd": cancel, "graceEndsAt": grace.map { $0 as Any } ?? NSNull(),
            "readOnlyAt": NSNull(), "deletionAt": deletion.map { $0 as Any } ?? NSNull(),
            "checkoutAvailable": checkout, "portalAvailable": portal,
            "trialDays": NSNull(), "trialEndsAt": trialEnds.map { $0 as Any } ?? NSNull()
        ]
        if let reason { b["readOnlyReason"] = reason }
        return b
    }

    func handle(_ req: URLRequest) -> (Int, Data) {
        lock.lock(); defer { lock.unlock() }
        let path = req.url?.path ?? ""
        let drive: [String: Any] = [
            "id": driveID, "workspaceId": workspaceID, "name": "Archive", "role": role, "writable": workspaceStatus == "active",
            "chunkSize": 4_194_304, "createdAt": "2026-11-30T00:00:00.000Z"
        ]
        if path == "/v1/me" {
            meReads += 1
            let quota: Int64 = 1_000_000_000_000
            return reply(200, [
                "user": ["id": userID, "email": "win@example.com", "createdAt": "2026-11-30T00:00:00.000Z"],
                "session": ["id": "grt_01J9ZX5Q4WJ3M8K2V7N6R1T0YE", "clientId": "paraair-macos",
                            "createdAt": "2026-11-30T00:00:00.000Z", "expiresAt": "2027-11-30T00:00:00.000Z"],
                "workspaces": [[
                    "id": workspaceID, "name": "Personal", "kind": "personal", "role": role, "status": workspaceStatus,
                    "plan": ["id": "personal", "name": "Personal", "storageLimitBytes": quota, "transferAllowanceBytes": quota * 3,
                             "retentionDays": 30, "retentionCapBytes": quota * 15 / 100, "seats": 1, "manageUrl": NSNull()],
                    "usage": ["storedBytes": 0, "retainedBytes": 0, "reservedBytes": 0, "transferBytes": 0, "uploadedBytes": 0,
                              "periodStart": "2026-12-01T00:00:00.000Z", "periodEnd": "2027-01-01T00:00:00.000Z",
                              "throttled": false, "reconciledAt": NSNull()],
                    "billing": billing
                ]]
            ])
        }
        if path == "/v1/drives" { return reply(200, ["drives": [drive]]) }
        if path == "/v1/drives/\(driveID)" {
            return reply(200, [
                "drive": drive,
                "capacity": ["quotaBytes": 1_000_000_000_000 as Int64, "usedBytes": 0, "retainedBytes": 0, "reservedBytes": 0,
                             "availableBytes": 1_000_000_000_000 as Int64],
                "limits": ["chunkSize": 4_194_304, "maxFileBytes": 1_099_511_627_776 as Int64, "maxManifestChunks": 262_144,
                           "maxListPage": 1000, "maxMoveDescendants": 50_000, "readTokenSeconds": 900]
            ])
        }
        return reply(404, ["error": ["code": "not_found", "message": "Not found"]])
    }

    private func reply(_ status: Int, _ obj: [String: Any]) -> (Int, Data) {
        (status, (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
    }
}

private final class AuditURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = AuditMockCloud.shared.handle(request)
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AuditOpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    func append(_ u: URL) { lock.lock(); items.append(u); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return items }
}

final class AppWindowsAuditControllerTests: XCTestCase {
    private var tempDir: URL!
    private var stateRoot: URL!
    private var vault: AuditVault!
    private let issuer = URL(string: "https://cloud.parafield.ai")!
    private let opened = AuditOpenedURLs()

    override func setUpWithError() throws {
        try super.setUpWithError()
        AuditMockCloud.shared.reset()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("winapp-audit-\(UUID().uuidString)", isDirectory: true)
        stateRoot = tempDir.appendingPathComponent("default-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("Cloud Drives"), withIntermediateDirectories: true)
        vault = AuditVault()
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    private func dependencies() -> WinAppController.Dependencies {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [AuditURLProtocol.self]
        let opened = self.opened
        return WinAppController.Dependencies(
            cloud: EngineOpenDependencies(cloudVault: vault, cloudConfiguration: cfg, cloudPolicy: .init(allowsLoopbackHTTP: false)),
            cloudDrivesParent: tempDir.appendingPathComponent("Cloud Drives"),
            isWinFspAvailable: { true },
            openBrowser: { opened.append($0) }
        )
    }

    /// Signs in through the controller's own completion with the fake service's current account and drives.
    private func signedInController() throws -> WinAppController {
        let account = CloudAccount(issuer: issuer.absoluteString, userID: AuditMockCloud.shared.userID, email: "win@example.com")
        let tokens = OAuthTokens(accessToken: "pca_windows_audit_access_token_1234567890",
                                 refreshToken: "pcr_windows_audit_refresh_token_1234567890",
                                 expiresAt: Date().addingTimeInterval(3600), scope: "drive offline_access")
        try CloudAccountStore(root: stateRoot).signIn(account, tokens: tokens, vault: vault)
        let stored = try CloudAccountStore(root: stateRoot).load(account.id)
        let (_, api) = try CloudDriveSetup.api(accountID: stored.id, stateRoot: stateRoot, dependencies: dependencies().cloud)
        let controller = WinAppController(stateRoot: stateRoot, dependencies: dependencies())
        controller.completeSignInForTesting(account: stored, stateRoot: stateRoot, me: try api.me(), drives: try api.drives(), issuer: issuer)
        return controller
    }

    func testReadOnlyWorkspaceSaysWhyAndOffersAPlanInsteadOfReady() throws {
        AuditMockCloud.shared.set(status: "read_only", billing: AuditMockCloud.billing(
            status: "read_only", plan: nil, checkout: true, portal: true, deletion: "2027-01-05T14:03:00.000Z",
            reason: "first_charge_declined"))
        let controller = try signedInController()
        let snap = controller.currentSnapshot()
        XCTAssertEqual(snap.statusText, "Read-only: first payment declined")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - First payment declined. Read-only until Jan 5, 2027 14:03 UTC. Choose a plan by then to keep the files.")
        XCTAssertEqual(snap.primaryLabel, "Choose a Plan")
        XCTAssertEqual(snap.secondaryLabel, "Connect")
        XCTAssertTrue(snap.secondaryEnabled)
        XCTAssertEqual(snap.tone, .warning)

        let before = opened.urls.count
        controller.performActionForTesting(Int32(PARAAIR_ACTION_PRIMARY.rawValue))
        XCTAssertEqual(opened.urls.count, before + 1)
        XCTAssertEqual(opened.urls.last?.path, "/account/plan")
        XCTAssertEqual(opened.urls.last?.query, "workspace=\(AuditMockCloud.shared.workspaceID)")
    }

    func testPastDueOwnerIsAskedToUpdatePaymentByTheGraceDeadline() throws {
        AuditMockCloud.shared.set(status: "active", billing: AuditMockCloud.billing(
            status: "past_due", plan: "personal", checkout: false, portal: true, grace: "2026-12-20T09:30:00.000Z"))
        let controller = try signedInController()
        let snap = controller.currentSnapshot()
        XCTAssertEqual(snap.statusText, "Payment failed. Update by Dec 20, 2026")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - Your last payment failed. Update your payment method by Dec 20, 2026 09:30 UTC to keep your plan.")
        XCTAssertEqual(snap.primaryLabel, "Update Payment")
        XCTAssertEqual(snap.tone, .warning)

        controller.performActionForTesting(Int32(PARAAIR_ACTION_PRIMARY.rawValue))
        XCTAssertEqual(opened.urls.last, issuer.appendingPathComponent("account"))
        XCTAssertFalse(controller.currentSnapshot().isMounted)
    }

    func testDisputeKeepsSubscriptionActiveButShowsReadOnly() throws {
        AuditMockCloud.shared.set(status: "read_only", billing: AuditMockCloud.billing(
            status: "active", plan: "personal", checkout: false, portal: true, reason: "dispute"))
        let snap = try signedInController().currentSnapshot()
        XCTAssertEqual(snap.statusText, "Read-only: payment disputed")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - A payment was disputed. Read-only. Open Account for details.")
        XCTAssertEqual(snap.primaryLabel, "Connect Read-Only")
    }

    func testUnknownReadOnlyReasonIsShownGenerically() throws {
        AuditMockCloud.shared.set(status: "read_only", billing: AuditMockCloud.billing(
            status: "read_only", plan: nil, checkout: true, deletion: "2027-01-05T14:03:00.000Z", reason: "something_newer"))
        let snap = try signedInController().currentSnapshot()
        XCTAssertEqual(snap.statusText, "Read-only workspace")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - Read-only until Jan 5, 2027 14:03 UTC. Open Account for details.")
    }

    func testMemberOfReadOnlyWorkspaceIsAskedToTalkToTheOwner() throws {
        AuditMockCloud.shared.lock.withLock { AuditMockCloud.shared.role = "editor" }
        AuditMockCloud.shared.set(status: "read_only", billing: AuditMockCloud.billing(
            status: "read_only", plan: nil, checkout: false, portal: false, deletion: "2027-01-05T14:03:00.000Z", reason: "payment_failed"))
        let snap = try signedInController().currentSnapshot()
        XCTAssertEqual(snap.statusText, "Read-only: payment failed")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - Payments failed. Read-only until Jan 5, 2027 14:03 UTC. Ask the workspace owner to choose a plan by then.")
        XCTAssertEqual(snap.primaryLabel, "Connect Read-Only")
    }
}

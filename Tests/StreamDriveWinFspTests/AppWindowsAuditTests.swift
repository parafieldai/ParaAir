import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif
@testable import StreamDriveCore
import StreamDriveWinFsp
import CWinTrayUI

/// Audit 2026-12-15 AB-1 (the tray's text for a connected drive, and re-reading the plan while it runs) and AB-2 (the
/// Windows client version header).
final class AppWindowsAuditTests: XCTestCase {
    private func connected(billing: WinBillingStatus? = nil, uploads: WinUploadSummary, reconnectToWrite: Bool = false) -> WinAppSnapshot {
        WinAppSnapshot.make(winFspInstalled: true, signedInEmail: "win@example.com", drives: ["Archive"], selectedDriveIndex: 0,
                            selectedLetterIndex: 1, activeMountPoint: "P:", pendingUploads: uploads.total, busyMessage: nil,
                            errorMessage: nil, autostartEnabled: false, billing: billing, uploads: uploads,
                            reconnectToWrite: reconnectToWrite)
    }

    private static let readOnlyPlan = WinBillingStatus(status: "Read-only: payment failed",
                                                       tooltip: "ParaAir - Payments failed. Read-only until Jan 5, 2027 14:03 UTC. Choose a plan by then to keep the files.",
                                                       problem: true, readOnly: true)

    // MARK: AB-1, connected drive

    func testConnectedReadOnlyWorkspaceNeverSaysUploading() {
        let snap = connected(billing: Self.readOnlyPlan, uploads: WinUploadSummary(uploading: 1, readOnly: 2))
        XCTAssertEqual(snap.statusText, "Read-only: payment failed (P:)")
        XCTAssertEqual(snap.trayTooltip, Self.readOnlyPlan.tooltip)
        XCTAssertEqual(snap.tone, .warning)
        XCTAssertEqual(snap.primaryLabel, "Open in File Explorer")
    }

    func testChangesRefusedAsReadOnlyBeforeThePlanIsReReadDontCountAsUploading() {
        let snap = connected(uploads: WinUploadSummary(uploading: 0, readOnly: 3))
        XCTAssertEqual(snap.statusText, "Read-only: 3 changes can't upload (P:)")
        XCTAssertFalse(snap.statusText.contains("Uploading"))
        XCTAssertEqual(snap.tone, .warning)
    }

    func testFullStorageSaysSoInsteadOfUploading() {
        let snap = connected(uploads: WinUploadSummary(uploading: 1, quota: 2))
        XCTAssertEqual(snap.statusText, "Storage full: 2 files waiting (P:)")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - Your ParaAir Cloud storage is full. 2 files will upload when space is available.")
        XCTAssertEqual(snap.tone, .warning)
    }

    func testOnlyChangesOnTheirWayCountAsUploading() {
        XCTAssertEqual(connected(uploads: WinUploadSummary(uploading: 1)).statusText, "Connected (P:) - Uploading 1 file")
        XCTAssertEqual(connected(uploads: WinUploadSummary(uploading: 2, refused: 1)).statusText, "Connected (P:) - Uploading 2 files")
        let refused = connected(uploads: WinUploadSummary(refused: 2))
        XCTAssertEqual(refused.statusText, "Connected (P:) - 2 changes can't upload")
        XCTAssertEqual(refused.tone, .warning)
        XCTAssertEqual(connected(uploads: WinUploadSummary()).statusText, "Connected at P:")
        XCTAssertEqual(connected(uploads: WinUploadSummary()).tone, .connected)
    }

    func testPastDueShowsWhileConnectedAndUploadsStillCount() {
        let pastDue = WinBillingStatus(status: "Payment failed. Update by Dec 20, 2026", tooltip: "ParaAir - x", problem: true, readOnly: false,
                                       action: .updatePayment)
        let uploading = connected(billing: pastDue, uploads: WinUploadSummary(uploading: 2))
        XCTAssertEqual(uploading.statusText, "Connected (P:) - Uploading 2 files")
        XCTAssertEqual(uploading.trayTooltip, "ParaAir - x")
        XCTAssertEqual(uploading.tone, .warning)
        XCTAssertEqual(connected(billing: pastDue, uploads: WinUploadSummary()).statusText,
                       "Payment failed. Update by Dec 20, 2026 (P:)")
        // A trial's end date is information, not a problem: the connected line stays as it was.
        let trial = WinBillingStatus(status: "Free trial until Dec 20, 2026", tooltip: "ParaAir - y", problem: false, readOnly: false)
        XCTAssertEqual(connected(billing: trial, uploads: WinUploadSummary()).statusText, "Connected at P:")
    }

    func testReadOnlyMountOfAWorkspaceThatTakesChangesAgainAsksToReconnect() {
        let snap = connected(uploads: WinUploadSummary(), reconnectToWrite: true)
        XCTAssertEqual(snap.statusText, "Reconnect to make changes (P:)")
        XCTAssertEqual(snap.trayTooltip, "ParaAir - This drive is connected read-only. Disconnect and connect again to make changes.")
    }

    func testUploadsAreSortedByWhyTheyWait() {
        func record(_ state: String, _ errno: Int32?) -> UploadRecord {
            UploadRecord(transactionID: UUID().uuidString, path: "/f", logicalSize: 1, pendingBytes: 1, state: state, lastError: nil, lastErrno: errno)
        }
        let summary = WinUploadSummary([record("pending", nil), record("pending", EIO), record("pending", EROFS), record("pending", EROFS),
                                        record("pending", EDQUOT), record("pending", EACCES), record("conflict", nil), record("pending", EPERM)])
        XCTAssertEqual(summary, WinUploadSummary(uploading: 2, readOnly: 2, quota: 1, signIn: 1, refused: 2))
        XCTAssertEqual(summary.total, 8)
    }

    // MARK: AB-1, plan wording

    private func workspace(status: String = "active", role: String = "owner", _ billing: ParaAirCloudBilling?) -> ParaAirCloudMe.Workspace {
        .init(id: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC", name: "Personal", kind: "personal", role: role, status: status,
              plan: nil, usage: nil, billing: billing)
    }

    private let late = Date(timeIntervalSince1970: 1_798_759_980) // Dec 31, 2026 23:33 UTC: the longest month and day.

    func testEveryPlanStateFitsTheTrayAndUsesPlainText() {
        var cases: [WinBillingStatus?] = []
        for role in ["owner", "editor"] {
            for checkout in [true, false] {
                for date in [late, nil] as [Date?] {
                    let stripe = ParaAirCloudBilling.Provider.stripe
                    let reasons: [ParaAirCloudBilling.ReadOnlyReason?] = ParaAirCloudBilling.ReadOnlyReason.known.map { Optional($0) } + [nil, .init(rawValue: "x")]
                    for reason in reasons {
                        cases.append(WinBillingStatus.make(workspace(status: "read_only", role: role, .init(
                            provider: stripe, status: .readOnly, deletionAt: date, checkoutAvailable: checkout, portalAvailable: true,
                            readOnlyReason: reason))))
                        cases.append(WinBillingStatus.make(workspace(status: "read_only", role: role, .init(
                            provider: stripe, status: .active, plan: .personal, interval: .month, checkoutAvailable: checkout,
                            readOnlyReason: reason))))
                    }
                    for cancel in [true, false] {
                        cases.append(WinBillingStatus.make(workspace(role: role, .init(
                            provider: stripe, status: .pastDue, plan: .personal, interval: .month, cancelAtPeriodEnd: cancel,
                            graceEndsAt: date, checkoutAvailable: checkout, portalAvailable: true))))
                        cases.append(WinBillingStatus.make(workspace(role: role, .init(
                            provider: stripe, status: .active, plan: .personal, interval: .month, currentPeriodEnd: date,
                            cancelAtPeriodEnd: cancel, checkoutAvailable: checkout, portalAvailable: true, trialEndsAt: date))))
                    }
                    for status in [ParaAirCloudBilling.Status.pendingDeletion, .deleting, .deleted] {
                        cases.append(WinBillingStatus.make(workspace(status: "read_only", role: role, .init(
                            provider: stripe, status: status, deletionAt: date, checkoutAvailable: checkout))))
                    }
                }
            }
        }
        cases.append(WinBillingStatus.make(workspace(status: "suspended", nil)))
        cases.append(WinBillingStatus.make(workspace(status: "read_only", nil)))
        let shown = cases.compactMap { $0 }
        XCTAssertGreaterThan(shown.count, 100)
        for status in shown {
            // The status line shows about 45 characters before its ellipsis; the tooltip holds 127 bytes.
            XCTAssertLessThanOrEqual(status.status.count, 40, status.status)
            XCTAssertLessThanOrEqual(status.tooltip.utf8.count, 127, status.tooltip)
            XCTAssertLessThanOrEqual((status.action?.label ?? "").utf8.count, 63)
            for text in [status.status, status.tooltip] {
                XCTAssertTrue(text.unicodeScalars.allSatisfy { $0.isASCII }, text)
                XCTAssertFalse(text.contains("  ") || text.contains(" ."), text)
            }
            XCTAssertTrue(status.tooltip.hasPrefix("ParaAir - "), status.tooltip)
        }
    }

    func testReadOnlyStatesMountReadOnlyAndActivePlansDont() {
        let stripe = ParaAirCloudBilling.Provider.stripe
        XCTAssertTrue(WinBillingStatus.refusesChanges(workspace(status: "read_only", .init(provider: stripe, status: .active, plan: .personal, interval: .month))))
        XCTAssertTrue(WinBillingStatus.refusesChanges(workspace(status: "suspended", nil)))
        for status in [ParaAirCloudBilling.Status.readOnly, .pendingDeletion, .deleting, .deleted] {
            XCTAssertTrue(WinBillingStatus.refusesChanges(workspace(.init(provider: stripe, status: status))))
        }
        XCTAssertFalse(WinBillingStatus.refusesChanges(workspace(.init(provider: stripe, status: .pastDue, plan: .personal, interval: .month))))
        XCTAssertFalse(WinBillingStatus.refusesChanges(workspace(nil)))
        XCTAssertNil(WinBillingStatus.make(workspace(.init(provider: stripe, status: .active, plan: .personal, interval: .month))))
        XCTAssertNil(WinBillingStatus.make(workspace(.init(provider: stripe, status: .none))))
    }

    func testCancelledDuringPaymentRetriesOffersNoPaymentUpdate() {
        let snap = WinBillingStatus.make(workspace(.init(provider: .stripe, status: .pastDue, plan: .personal, interval: .month,
                                                         cancelAtPeriodEnd: true, graceEndsAt: late, portalAvailable: true)))
        XCTAssertEqual(snap?.status, "Plan cancelled, ends Dec 31, 2026")
        XCTAssertNil(snap?.action)
    }

    // MARK: AB-2

    func testWindowsSendsItsVersionHeaderOnceTheServiceAcceptsIt() {
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.22", environment: [:], windowsAccepted: true), "win/0.1.22")
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "mac", version: "0.1.72", environment: [:]), "mac/0.1.72")
        // The override stays for testing against another service build, off macOS only.
        XCTAssertNil(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.22", environment: ["PARAAIR_CLOUD_CLIENT_HEADER": "none"]))
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "win", version: "0.1.22", environment: ["PARAAIR_CLOUD_CLIENT_HEADER": "win/9.9.9"]), "win/9.9.9")
        XCTAssertEqual(ParaAirCloudConfiguration.clientHeader(platform: "mac", version: "0.1.72", environment: ["PARAAIR_CLOUD_CLIENT_HEADER": "none"]), "mac/0.1.72")
        // Linux ships nothing and the service refuses unknown prefixes.
        XCTAssertNil(ParaAirCloudConfiguration.clientHeader(platform: "linux", version: "0.1.0", environment: [:]))
    }

    func testWindowsVersionComesFromTheExecutablesVersionInfo() {
        func version(_ v: [Int]?) -> String {
            ParaAirCloudConfiguration.clientVersion(info: ParaAirCloudConfiguration.VersionInfo.windowsInfo(productVersion: v))
        }
        XCTAssertEqual(version([0, 1, 0, 140]), "0.1.140") // built at commit 140 (scripts/windows/build.ps1)
        XCTAssertEqual(version([0, 2, 0, 0]), "0.2.0")     // no build number: a hand build without git history
        XCTAssertEqual(version([1, 4, 2, 0]), "1.4.2")
        XCTAssertEqual(version(nil), "dev")               // no VERSIONINFO: a plain swift build
        XCTAssertEqual(version([0, 1, 0]), "dev")
        XCTAssertEqual(version([0, 1, 0, 70_000]), "dev")
    }
}

/// AB-1: the tray re-reads the account's plans every five minutes while it runs, not only on Connect and Refresh.
final class AppWindowsAuditRefreshTests: XCTestCase {
    func testPlanIsReReadEveryFiveMinutes() throws {
        AuditMockCloud.shared.reset()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("winapp-audit-refresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateRoot = tempDir.appendingPathComponent("default-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("Cloud Drives"), withIntermediateDirectories: true)
        let vault = RefreshVault()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RefreshURLProtocol.self]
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
        let reads = AuditMockCloud.shared.lock.withLock { AuditMockCloud.shared.meReads }

        // The renewal fails while the tray runs.
        AuditMockCloud.shared.set(status: "active", billing: AuditMockCloud.billing(
            status: "past_due", plan: "personal", checkout: false, portal: true, grace: "2026-12-20T09:30:00.000Z"))
        controller.statusTickForTesting(now: Date().addingTimeInterval(60))
        controller.waitForBackgroundRefreshForTesting()
        XCTAssertEqual(AuditMockCloud.shared.lock.withLock { AuditMockCloud.shared.meReads }, reads)
        XCTAssertEqual(controller.currentSnapshot().statusText, "Ready to connect")

        controller.statusTickForTesting(now: Date().addingTimeInterval(WinAppController.summaryRefreshInterval + 1))
        controller.waitForBackgroundRefreshForTesting()
        XCTAssertEqual(AuditMockCloud.shared.lock.withLock { AuditMockCloud.shared.meReads }, reads + 1)
        XCTAssertEqual(controller.currentSnapshot().statusText, "Payment failed. Update by Dec 20, 2026")
        XCTAssertEqual(WinAppController.summaryRefreshInterval, 300)
    }
}

private final class RefreshVault: ConnectionVault, @unchecked Sendable {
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

private final class RefreshURLProtocol: URLProtocol {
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

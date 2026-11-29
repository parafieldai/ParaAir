import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StreamDriveCore
import StreamDriveWinFsp
import CWinTrayUI

private final class ControllerVault: ConnectionVault, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: ConnectionSecrets] = [:]

    func load(id: String) throws -> ConnectionSecrets {
        lock.lock(); defer { lock.unlock() }
        guard let v = storage[id] else { throw DriveError(ENOENT, "Missing credentials") }
        return v
    }

    func save(_ secrets: ConnectionSecrets, id: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage[id] = secrets
    }

    func remove(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: id)
    }
}

private final class ControllerMockCloud: @unchecked Sendable {
    static let shared = ControllerMockCloud()
    let lock = NSLock()
    var quotaBytes: Int64 = 0
    var billingStatus: String = "none"
    var trialDays: Int? = 7
    var failRemote: Bool = false
    var drivesPayload: [[String: Any]] = []

    let workspaceID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC"
    let userID = "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"
    let driveA = "3f0c2a7e-6b1d-4e0a-9c2f-1d2e3f4a5b6c"
    let driveB = "4a1d3b8f-7c2e-4f1b-8d3a-2e3f4a5b6c7d"

    func reset() {
        lock.lock(); defer { lock.unlock() }
        quotaBytes = 0
        billingStatus = "none"
        trialDays = 7
        failRemote = false
        drivesPayload = [
            [
                "id": driveA,
                "workspaceId": workspaceID,
                "name": "Archive",
                "role": "owner",
                "writable": false,
                "chunkSize": 4_194_304,
                "createdAt": "2026-11-30T00:00:00.000Z"
            ],
            [
                "id": driveB,
                "workspaceId": workspaceID,
                "name": "Archive!",
                "role": "owner",
                "writable": false,
                "chunkSize": 4_194_304,
                "createdAt": "2026-11-30T00:00:00.000Z"
            ]
        ]
    }

    func handle(_ req: URLRequest) throws -> (Int, Data) {
        lock.lock(); defer { lock.unlock() }
        if failRemote { throw URLError(.notConnectedToInternet) }
        let path = req.url?.path ?? ""
        if path == "/v1/me" {
            let billing: [String: Any] = [
                "provider": "stripe",
                "status": billingStatus,
                "plan": billingStatus == "none" ? NSNull() : "personal",
                "interval": billingStatus == "none" ? NSNull() : "month",
                "seats": billingStatus == "none" ? NSNull() : 1,
                "extraStorageTb": 0,
                "currentPeriodEnd": billingStatus == "none" ? NSNull() : "2026-12-06T00:00:00.000Z",
                "cancelAtPeriodEnd": false,
                "graceEndsAt": NSNull(),
                "readOnlyAt": NSNull(),
                "deletionAt": NSNull(),
                "checkoutAvailable": true,
                "portalAvailable": billingStatus != "none",
                "trialDays": trialDays.map { $0 as Any } ?? NSNull(),
                "trialEndsAt": billingStatus == "none" ? NSNull() : "2026-12-06T00:00:00.000Z"
            ]
            return reply(200, [
                "user": [
                    "id": userID,
                    "email": "win@example.com",
                    "createdAt": "2026-11-30T00:00:00.000Z"
                ],
                "session": [
                    "id": "grt_01J9ZX5Q4WJ3M8K2V7N6R1T0YE",
                    "clientId": "paraair-macos",
                    "createdAt": "2026-11-30T00:00:00.000Z",
                    "expiresAt": "2027-11-30T00:00:00.000Z"
                ],
                "workspaces": [[
                    "id": workspaceID,
                    "name": "Personal",
                    "kind": "personal",
                    "role": "owner",
                    "status": "active",
                    "plan": [
                        "id": "personal",
                        "name": "Personal",
                        "storageLimitBytes": quotaBytes,
                        "transferAllowanceBytes": quotaBytes * 3,
                        "retentionDays": 30,
                        "retentionCapBytes": quotaBytes * 15 / 100,
                        "seats": 1,
                        "manageUrl": NSNull()
                    ],
                    "usage": [
                        "storedBytes": 0,
                        "retainedBytes": 0,
                        "reservedBytes": 0,
                        "transferBytes": 0,
                        "uploadedBytes": 0,
                        "periodStart": "2026-11-01T00:00:00.000Z",
                        "periodEnd": "2026-12-01T00:00:00.000Z",
                        "throttled": false,
                        "reconciledAt": NSNull()
                    ],
                    "billing": billing
                ]]
            ])
        }
        if path == "/v1/drives" {
            return reply(200, ["drives": drivesPayload])
        }
        for d in drivesPayload {
            if let id = d["id"] as? String, path == "/v1/drives/\(id)" {
                return reply(200, [
                    "drive": d,
                    "capacity": [
                        "quotaBytes": quotaBytes,
                        "usedBytes": 0,
                        "retainedBytes": 0,
                        "reservedBytes": 0,
                        "availableBytes": quotaBytes
                    ],
                    "limits": [
                        "chunkSize": 4_194_304,
                        "maxFileBytes": 1_099_511_627_776 as Int64,
                        "maxManifestChunks": 262_144,
                        "maxListPage": 1000,
                        "maxMoveDescendants": 50_000,
                        "readTokenSeconds": 900
                    ]
                ])
            }
        }
        if path == "/oauth/revoke" {
            return reply(200, [:])
        }
        return reply(404, ["error": ["code": "not_found", "message": "Not found"]])
    }

    private func reply(_ status: Int, _ obj: [String: Any]) -> (Int, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return (status, data)
    }
}

private final class ControllerURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try ControllerMockCloud.shared.handle(request)
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

final class WinAppControllerTests: XCTestCase {
    private var tempDir: URL!
    private var stateRoot: URL!
    private var cloudDrivesDir: URL!
    private var vault: ControllerVault!
    private let issuer = URL(string: "https://cloud.parafield.ai")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        ControllerMockCloud.shared.reset()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("winapp-tests-\(UUID().uuidString)", isDirectory: true)
        stateRoot = tempDir.appendingPathComponent("default-root", isDirectory: true)
        cloudDrivesDir = tempDir.appendingPathComponent("Cloud Drives", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudDrivesDir, withIntermediateDirectories: true)
        vault = ControllerVault()
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    private func makeDependencies(openedURLs: @escaping @Sendable (URL) -> Void = { _ in }) -> WinAppController.Dependencies {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ControllerURLProtocol.self]
        let cloudDeps = EngineOpenDependencies(
            cloudVault: vault,
            cloudConfiguration: cfg,
            cloudPolicy: .init(allowsLoopbackHTTP: false)
        )
        return WinAppController.Dependencies(
            cloud: cloudDeps,
            cloudDrivesParent: cloudDrivesDir,
            isWinFspAvailable: { true },
            openBrowser: openedURLs
        )
    }

    private func seedSignedInAccount(in root: URL) throws -> CloudAccount {
        let account = CloudAccount(
            issuer: issuer.absoluteString,
            userID: ControllerMockCloud.shared.userID,
            email: "win@example.com"
        )
        let tokens = OAuthTokens(
            accessToken: "pca_windows_test_access_token_1234567890",
            refreshToken: "pcr_windows_test_refresh_token_1234567890",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "drive offline_access"
        )
        try CloudAccountStore(root: root).signIn(account, tokens: tokens, vault: vault)
        return try CloudAccountStore(root: root).load(account.id)
    }

    func testSnapshotWhenWinFspMissingPromptsInstall() {
        let snap = WinAppSnapshot.make(
            winFspInstalled: false,
            signedInEmail: nil,
            drives: [],
            selectedDriveIndex: 0,
            selectedLetterIndex: 1,
            activeMountPoint: nil,
            pendingUploads: 0,
            busyMessage: nil,
            errorMessage: nil,
            autostartEnabled: false
        )
        XCTAssertEqual(snap.tone, .warning)
        XCTAssertEqual(snap.primaryLabel, "Install WinFsp 2.2")
        XCTAssertTrue(snap.primaryEnabled)
        XCTAssertFalse(snap.secondaryEnabled)
        XCTAssertFalse(snap.winFspInstalled)
    }

    func testSnapshotProgressionAndTrialDuringSetupLabels() {
        let trialSnap = WinAppSnapshot.make(
            winFspInstalled: true,
            signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0,
            selectedLetterIndex: 1,
            activeMountPoint: nil,
            pendingUploads: 0,
            busyMessage: nil,
            errorMessage: nil,
            autostartEnabled: false,
            selectedDriveStorageStep: .startTrial(workspaceID: "ws_123", days: 7)
        )
        XCTAssertEqual(trialSnap.tone, .warning)
        XCTAssertEqual(trialSnap.primaryLabel, "Start 7-Day Free Trial")
        XCTAssertEqual(trialSnap.secondaryLabel, "Start Trial")
        XCTAssertTrue(trialSnap.primaryEnabled)
        XCTAssertTrue(trialSnap.secondaryEnabled)

        let chooseSnap = WinAppSnapshot.make(
            winFspInstalled: true,
            signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0,
            selectedLetterIndex: 1,
            activeMountPoint: nil,
            pendingUploads: 0,
            busyMessage: nil,
            errorMessage: nil,
            autostartEnabled: false,
            selectedDriveStorageStep: .choosePlan(workspaceID: "ws_123")
        )
        XCTAssertEqual(chooseSnap.primaryLabel, "Choose a Plan")

        let connected = WinAppSnapshot.make(
            winFspInstalled: true,
            signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0,
            selectedLetterIndex: 1,
            activeMountPoint: "P:",
            pendingUploads: 0,
            busyMessage: nil,
            errorMessage: nil,
            autostartEnabled: true
        )
        XCTAssertEqual(connected.tone, .connected)
        XCTAssertEqual(connected.statusText, "Connected at P:")
        XCTAssertEqual(connected.primaryLabel, "Open in File Explorer")
        XCTAssertEqual(connected.secondaryLabel, "Disconnect")

        var cState = connected.toCState()
        XCTAssertEqual(cState.is_mounted, 1)
        XCTAssertEqual(cState.is_signed_in, 1)
        let cTitle = withUnsafePointer(to: &cState.title) {
            $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
        }
        XCTAssertEqual(cTitle, "Client Footage")
    }

    func testZeroByteWorkspaceOffersFreeTrialOnSignInAndBlocksWritableMount() throws {
        let account = try seedSignedInAccount(in: stateRoot)
        let openedBox = LockedURLs()
        let controller = WinAppController(stateRoot: stateRoot, dependencies: makeDependencies { url in
            openedBox.append(url)
        })

        let (_, api) = try CloudDriveSetup.api(accountID: account.id, stateRoot: stateRoot, dependencies: makeDependencies().cloud)
        let me = try api.me()
        let drives = try api.drives()

        controller.completeSignInForTesting(
            account: account,
            stateRoot: stateRoot,
            me: me,
            drives: drives,
            issuer: issuer
        )

        let snap = controller.currentSnapshot()
        XCTAssertEqual(snap.primaryLabel, "Start 7-Day Free Trial")
        XCTAssertEqual(openedBox.urls.last?.path, "/account/plan")
        XCTAssertTrue(openedBox.urls.last?.query?.contains("workspace=\(ControllerMockCloud.shared.workspaceID)") == true)

        // Attempting to connect while unpaid opens the billing plan page instead of mounting a 0-byte drive.
        controller.connectSelectedDriveSynchronously()
        XCTAssertFalse(controller.currentSnapshot().isMounted)
        XCTAssertEqual(openedBox.urls.count, 2)
    }

    func testSlugCollisionAllocatesDistinctStateFolderAndPreservesCachedDrivesAndSignOut() throws {
        ControllerMockCloud.shared.quotaBytes = 2_199_023_255_552
        ControllerMockCloud.shared.billingStatus = "trialing"
        let account = try seedSignedInAccount(in: stateRoot)
        let controller = WinAppController(stateRoot: stateRoot, dependencies: makeDependencies())
        controller.refreshSynchronously(fetchRemoteDrives: true)

        XCTAssertEqual(controller.currentDrives.map(\.displayName), ["Archive", "Archive!"])
        // Select "Archive!" (index 1), then attach "Archive" first in stateRoot to force a slug collision ("Archive").
        _ = try CloudDriveSetup.attach(
            driveID: ControllerMockCloud.shared.driveA,
            finderName: "Archive",
            accountID: account.id,
            stateRoot: stateRoot,
            replace: true,
            dependencies: makeDependencies().cloud
        )
        controller.performActionForTesting(Int32(PARAAIR_ACTION_SELECT_DRIVE.rawValue), arg: 1)
        XCTAssertEqual(controller.currentSnapshot().title, "Archive!")

        // Offline refresh preserves cached unattached remote drives ("Archive!") and keeps selection by DriveIdentity.
        ControllerMockCloud.shared.failRemote = true
        controller.refreshSynchronously(fetchRemoteDrives: true)
        XCTAssertEqual(controller.currentDrives.map(\.displayName), ["Archive", "Archive!"])
        XCTAssertEqual(controller.currentSnapshot().title, "Archive!")

        // Connecting "Archive!" while offline after re-enabling remote attaches "Archive!" into a sibling Cloud Drives folder
        // instead of reusing stateRoot's "Archive" profile. (On macOS WinFsp is stubbed so mount throws after attach.)
        ControllerMockCloud.shared.failRemote = false
        controller.connectSelectedDriveSynchronously()
        let siblingFolders = try FileManager.default.contentsOfDirectory(at: cloudDrivesDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(siblingFolders.count, 1)
        let siblingProfiles = try ProfileStore(root: siblingFolders[0]).list()
        XCTAssertEqual(siblingProfiles.first?.cloudDriveID, ControllerMockCloud.shared.driveB)

        // Signing out signs out BOTH stateRoot and the shared sibling folder, and hides signed-out cloud profiles so
        // the panel returns cleanly to "Sign in to ParaAir Cloud".
        controller.signOutSynchronously()
        let signedOutSnap = controller.currentSnapshot()
        XCTAssertFalse(signedOutSnap.isSignedIn)
        XCTAssertTrue(signedOutSnap.driveNames.isEmpty)
        XCTAssertEqual(signedOutSnap.primaryLabel, "Sign in to ParaAir Cloud")
        XCTAssertEqual(try CloudAccountStore(root: siblingFolders[0]).load(account.id).state, .signedOut)
    }
}

private final class LockedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    func append(_ u: URL) { lock.lock(); items.append(u); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return items }
}

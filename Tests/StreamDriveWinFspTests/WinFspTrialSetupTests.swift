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
import StreamDriveCore
import StreamDriveWinFsp
import StreamDriveWinFspCLI

private final class InMemoryCloudVault: ConnectionVault, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: ConnectionSecrets] = [:]

    func load(id: String) throws -> ConnectionSecrets {
        lock.lock(); defer { lock.unlock() }
        guard let value = storage[id] else { throw DriveError(ENOENT, "Missing credentials for \(id)") }
        return value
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

private final class TrialSetupMockServer: @unchecked Sendable {
    static let shared = TrialSetupMockServer()

    let workspaceID = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC"
    let driveID = "3f0c2a7e-6b1d-4e0a-9c2f-1d2e3f4a5b6c"
    let userID = "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YD"

    private let lock = NSLock()
    var storageLimitBytes: Int64 = 0
    var billingStatus: String = "none"
    var checkoutAvailable: Bool = true
    var trialDays: Int? = 7
    var role: String = "owner"
    var disclosureVersion: String = "A-2026-11-27"
    var omitOfferSummary: Bool = false
    var offline: Bool = false
    var checkoutBodies: [[String: Any]] = []

    func reset() {
        lock.lock(); defer { lock.unlock() }
        storageLimitBytes = 0
        billingStatus = "none"
        checkoutAvailable = true
        trialDays = 7
        role = "owner"
        disclosureVersion = "A-2026-11-27"
        omitOfferSummary = false
        offline = false
        checkoutBodies = []
    }

    func handle(_ request: URLRequest) throws -> (Int, Data) {
        lock.lock(); defer { lock.unlock() }
        if offline {
            throw URLError(.notConnectedToInternet)
        }
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return json(404, ["error": ["code": "not_found", "message": "Not found"]])
        }
        let method = request.httpMethod ?? "GET"
        let path = components.path

        if method == "GET", path == "/v1/drives/\(driveID)" {
            return json(200, [
                "drive": [
                    "id": driveID,
                    "workspaceId": workspaceID,
                    "name": "ParaAir Cloud",
                    "role": role,
                    "writable": storageLimitBytes > 0,
                    "chunkSize": 4_194_304,
                    "createdAt": "2026-11-29T00:00:00.000Z"
                ],
                "capacity": [
                    "quotaBytes": storageLimitBytes,
                    "usedBytes": 0,
                    "retainedBytes": 0,
                    "reservedBytes": 0,
                    "availableBytes": storageLimitBytes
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

        if method == "GET", path == "/v1/me" {
            var billing: [String: Any] = [
                "provider": "stripe",
                "status": billingStatus,
                "plan": billingStatus == "active" ? "personal" : NSNull(),
                "interval": billingStatus == "active" ? "month" : NSNull(),
                "seats": billingStatus == "active" ? 1 : NSNull(),
                "extraStorageTb": 0,
                "currentPeriodEnd": billingStatus == "active" ? "2026-12-06T00:00:00.000Z" : NSNull(),
                "cancelAtPeriodEnd": false,
                "graceEndsAt": NSNull(),
                "readOnlyAt": NSNull(),
                "deletionAt": NSNull(),
                "checkoutAvailable": checkoutAvailable,
                "portalAvailable": billingStatus == "active",
                "trialDays": trialDays.map { $0 as Any } ?? NSNull(),
                "trialEndsAt": billingStatus == "active" ? "2026-12-06T00:00:00.000Z" : NSNull()
            ]
            if !checkoutAvailable {
                billing["trialDays"] = NSNull()
            }
            return json(200, [
                "user": [
                    "id": userID,
                    "email": "winuser@example.test",
                    "createdAt": "2026-11-29T00:00:00.000Z"
                ],
                "session": [
                    "id": "grt_01J9ZX5Q4WJ3M8K2V7N6R1T0YE",
                    "clientId": "paraair-macos",
                    "createdAt": "2026-11-29T00:00:00.000Z",
                    "expiresAt": "2027-11-29T00:00:00.000Z"
                ],
                "workspaces": [[
                    "id": workspaceID,
                    "name": "Personal",
                    "kind": "personal",
                    "role": role,
                    "status": "active",
                    "plan": [
                        "id": "personal",
                        "name": "Personal",
                        "storageLimitBytes": storageLimitBytes,
                        "transferAllowanceBytes": storageLimitBytes * 3,
                        "retentionDays": 30,
                        "retentionCapBytes": storageLimitBytes * 15 / 100,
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

        if method == "GET", path == "/v1/billing/offer" {
            let items = components.queryItems ?? []
            let interval = items.first(where: { $0.name == "interval" })?.value ?? "month"
            let amount = interval == "year" ? 10_000 : 1_000
            let period = interval == "year" ? "year" : "month"
            let priceText = interval == "year" ? "$100.00" : "$10.00"
            let days = trialDays ?? 0
            let summary = days > 0 ? [
                "Free for \(days) days, then \(priceText) per \(period) plus tax, renewing automatically every \(period) until you cancel.",
                "Cancel online before December 6, 2026 at 01:00 UTC to pay nothing: at https://cloud.parafield.ai/account.",
                "Full refund if you ask within 14 days of your first payment (once per person).",
                "If that first payment fails, the plan stops at once: your files become read-only for 30 days, then are deleted."
            ] : [
                "\(priceText) per \(period) plus tax, charged today and renewing automatically every \(period) until you cancel."
            ]
            let terms = [
                "ParaAir Cloud Personal",
                "\(priceText) per \(period) plus tax\(days > 0 ? " after a \(days)-day free trial" : ""). Renews automatically every \(period) until you cancel.",
                "- Today you pay nothing. Your free trial ends on December 6, 2026 at 01:00 UTC.",
                "- Cancel any time at https://cloud.parafield.ai/account.",
                "- Full refund within 14 days of your first payment."
            ]
            let consent = "I agree that my ParaAir Cloud Personal plan renews automatically\(days > 0 ? " after the \(days)-day free trial" : "") at \(priceText) per \(period) plus tax until I cancel. I agree to the [Terms of Service](https://paraair.parafield.ai/terms) and the [Subscription Policy](https://paraair.parafield.ai/subscription-policy)."
            let quote: [String: Any] = [
                "plan": "personal",
                "interval": interval,
                "seats": 1,
                "extraStorageTb": 0,
                "amountCents": amount,
                "currency": "USD",
                "trialDays": days > 0 ? days : NSNull(),
                "firstChargeAt": "2026-12-06T01:00:00.000Z",
                "summary": omitOfferSummary ? [] : summary,
                "terms": terms,
                "consent": consent
            ]
            return json(200, [
                "provider": "stripe",
                "merchantOfRecord": ["name": "Link", "reseller": true],
                "disclosureVersion": disclosureVersion,
                "currency": "USD",
                "prices": [
                    ["item": "personal_month", "kind": "plan", "plan": "personal", "interval": "month", "unitAmountCents": 1_000, "perMember": false],
                    ["item": "personal_year", "kind": "plan", "plan": "personal", "interval": "year", "unitAmountCents": 10_000, "perMember": false]
                ],
                "quote": quote
            ])
        }

        if method == "POST", path == "/v1/billing/checkout" {
            let bodyData = Self.readBody(request)
            let parsed = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]
            checkoutBodies.append(parsed)
            guard parsed["disclosureVersion"] as? String == disclosureVersion else {
                return json(409, ["error": ["code": "disclosure_outdated", "message": "The plan terms changed."]])
            }
            return json(200, ["url": "https://checkout.stripe.com/c/pay/cs_test_windows_trial_123"])
        }

        return json(404, ["error": ["code": "not_found", "message": "Not found"]])
    }

    private func json(_ status: Int, _ object: [String: Any]) -> (Int, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return (status, data)
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        let chunkSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buffer, maxLength: chunkSize)
            if n <= 0 { break }
            out.append(buffer, count: n)
        }
        return out
    }
}

private final class TrialSetupURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (status, data) = try TrialSetupMockServer.shared.handle(request)
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://cloud.parafield.ai")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class WinFspTrialSetupTests: XCTestCase {
    private var stateDir: URL!
    private var vault: InMemoryCloudVault!
    private var openedURLs: [URL]!
    private let urlLock = NSLock()
    private let issuer = "https://cloud.parafield.ai"

    override func setUpWithError() throws {
        TrialSetupMockServer.shared.reset()
        stateDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".runtime/tests/winfsp-trial-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        // Status prints the state directory as ProfileStore.resolveRoot spells it, which on macOS can drop a /private
        // prefix (a checkout under /tmp). Use that spelling here so the expected commands match the printed ones.
        stateDir = ProfileStore.resolveRoot(explicit: stateDir.path)
        vault = InMemoryCloudVault()
        openedURLs = []

        let account = CloudAccount(
            issuer: issuer,
            userID: TrialSetupMockServer.shared.userID,
            email: "winuser@example.test"
        )
        let tokens = OAuthTokens(
            accessToken: "pca_windows_test_access_token_1234567890",
            refreshToken: "pcr_windows_test_refresh_token_1234567890",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "drive offline_access"
        )
        try CloudAccountStore(root: stateDir).signIn(account, tokens: tokens, vault: vault)
    }

    override func tearDownWithError() throws {
        if let dir = stateDir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func makeDependencies(winfspAvailable: Bool = false) -> WinFspCLI.Dependencies {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrialSetupMockServerURLProtocolAlias.self]
        let cloud = EngineOpenDependencies(
            cloudVault: vault,
            cloudConfiguration: config,
            cloudPolicy: .init(allowsLoopbackHTTP: false)
        )
        return WinFspCLI.Dependencies(
            cloud: cloud,
            isWinFspAvailable: winfspAvailable,
            openBrowser: { [weak self] url in
                guard let self else { return }
                self.urlLock.lock()
                self.openedURLs.append(url)
                self.urlLock.unlock()
            }
        )
    }

    private typealias TrialSetupMockServerURLProtocolAlias = TrialSetupURLProtocol

    func testAttachAndMountOfferFreeTrialBeforeMountingZeroByteDrive() throws {
        let deps = makeDependencies(winfspAvailable: false)
        let server = TrialSetupMockServer.shared

        // 1. Attach on a new 0-byte workspace shows the 7-day free trial offer and terms right away.
        let attached = WinFspCLI.execute(
            ["attach", "--drive", server.driveID, "--profile", "my-cloud", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(attached.exitCode, 0, attached.stderr)
        XCTAssertTrue(attached.stdout.contains("Start your 7-day free trial to add files"), attached.stdout)
        XCTAssertTrue(attached.stdout.contains("Free for 7 days, then $10.00 per month plus tax"), attached.stdout)
        XCTAssertTrue(attached.stdout.contains("--workspace \(server.workspaceID)"), attached.stdout)
        XCTAssertTrue(attached.stdout.contains("--agree --trial-days 7 --disclosure-version A-2026-11-27"), attached.stdout)
        XCTAssertTrue(attached.stdout.contains("Once your trial or plan starts, mount the drive with:"), attached.stdout)

        // 1b. When an older service omits short summary lines, attach displays the full terms bullets.
        server.omitOfferSummary = true
        let attachedNoSummary = WinFspCLI.execute(
            ["attach", "--drive", server.driveID, "--profile", "my-cloud", "--replace", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(attachedNoSummary.exitCode, 0, attachedNoSummary.stderr)
        XCTAssertTrue(attachedNoSummary.stdout.contains("- Full refund within 14 days of your first payment."), attachedNoSummary.stdout)
        server.omitOfferSummary = false

        // 2. Status surfaces the pending trial step in both text and JSON.
        let statusText = WinFspCLI.execute(["status", "--state-dir", stateDir.path], dependencies: deps)
        XCTAssertEqual(statusText.exitCode, 0)
        XCTAssertTrue(statusText.stdout.contains("start your 7-day free trial"), statusText.stdout)
        XCTAssertTrue(statusText.stdout.contains("--state-dir \"\(stateDir.path)\""), statusText.stdout)

        let statusJSON = WinFspCLI.execute(["status", "--state-dir", stateDir.path, "--json"], dependencies: deps)
        XCTAssertEqual(statusJSON.exitCode, 0)
        XCTAssertTrue(statusJSON.stdout.contains("\"step\" : \"start_trial\""), statusJSON.stdout)
        XCTAssertTrue(statusJSON.stdout.contains("\"trialDays\" : 7"), statusJSON.stdout)

        // 3. Attempting to mount before starting the trial refuses instead of mounting a 0-byte drive.
        let blockedMount = WinFspCLI.execute(
            ["mount", "--profile", "my-cloud", "--mount-point", "P:", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(blockedMount.exitCode, 1)
        XCTAssertTrue(blockedMount.stderr.contains("Start your 7-day free trial to add files"), blockedMount.stderr)
        XCTAssertTrue(blockedMount.stderr.contains("paraair-winfsp plan --profile my-cloud"), blockedMount.stderr)

        // 4. Read-only mount and offline launch are NOT blocked by the unpaid setup step.
        let readOnlyMount = WinFspCLI.execute(
            ["mount", "--profile", "my-cloud", "--mount-point", "P:", "--read-only", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertTrue(readOnlyMount.stderr.contains("WinFsp"), "read-only passes the storage gate and reaches WinFsp host check: \(readOnlyMount.stderr)")

        server.offline = true
        let offlineMount = WinFspCLI.execute(
            ["mount", "--profile", "my-cloud", "--mount-point", "P:", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertTrue(offlineMount.stderr.contains("WinFsp"), "offline mount passes the storage gate for cached reads: \(offlineMount.stderr)")
        server.offline = false
    }

    func testPlanCommandDisplaysDisclosureRequiresExplicitAgreementAndOpensCheckout() throws {
        let deps = makeDependencies(winfspAvailable: false)
        let server = TrialSetupMockServer.shared

        _ = WinFspCLI.execute(
            ["attach", "--drive", server.driveID, "--profile", "my-cloud", "--state-dir", stateDir.path],
            dependencies: deps
        )

        // 1. Running `plan` without `--agree` displays full disclosure + consent and opens nothing.
        let shown = WinFspCLI.execute(
            ["plan", "--profile", "my-cloud", "--interval", "year", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(shown.exitCode, 0, shown.stderr)
        XCTAssertTrue(shown.stdout.contains("Free for 7 days, then $100.00 per year plus tax"), shown.stdout)
        XCTAssertTrue(shown.stdout.contains("Have a promo code?"), shown.stdout)
        XCTAssertEqual(openedURLs, [])
        XCTAssertTrue(server.checkoutBodies.isEmpty)

        // 2. Passing `--agree` without `--trial-days` or `--disclosure-version` refuses and prints the disclosure first (policy 7.1).
        let missingVersion = WinFspCLI.execute(
            ["plan", "--profile", "my-cloud", "--agree", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(missingVersion.exitCode, 2)
        XCTAssertTrue(missingVersion.stderr.contains("--trial-days 7 --disclosure-version A-2026-11-27"), missingVersion.stderr)
        XCTAssertTrue(server.checkoutBodies.isEmpty)

        // 3. Passing an outdated `--disclosure-version` or mismatched `--trial-days` refuses cleanly.
        let staleVersion = WinFspCLI.execute(
            ["plan", "--profile", "my-cloud", "--agree", "--trial-days", "7", "--disclosure-version", "A-2026-10-01", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(staleVersion.exitCode, 1)
        XCTAssertTrue(staleVersion.stderr.contains("The plan terms changed"), staleVersion.stderr)
        XCTAssertTrue(server.checkoutBodies.isEmpty)

        server.trialDays = nil
        let changedTrial = WinFspCLI.execute(
            ["plan", "--profile", "my-cloud", "--agree", "--trial-days", "7", "--disclosure-version", "A-2026-11-27", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(changedTrial.exitCode, 1)
        XCTAssertTrue(changedTrial.stderr.contains("The offered free trial changed (was 7 days, now 0 days)"), changedTrial.stderr)
        XCTAssertTrue(server.checkoutBodies.isEmpty)
        server.trialDays = 7

        // 4. Passing `--agree --trial-days 7 --disclosure-version A-2026-11-27` records consent, prints and opens Stripe Checkout.
        let started = WinFspCLI.execute(
            ["plan", "--profile", "my-cloud", "--agree", "--trial-days", "7", "--disclosure-version", "A-2026-11-27", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertEqual(started.exitCode, 0, started.stderr)
        XCTAssertTrue(started.stdout.contains("https://checkout.stripe.com/c/pay/cs_test_windows_trial_123"), started.stdout)
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://checkout.stripe.com/c/pay/cs_test_windows_trial_123"])
        XCTAssertEqual(server.checkoutBodies.count, 1)
        XCTAssertEqual(server.checkoutBodies[0]["trialDays"] as? Int, 7)
        XCTAssertEqual(server.checkoutBodies[0]["disclosureVersion"] as? String, "A-2026-11-27")

        // 5. Once the trial starts (1 TB), `mount` passes the storage gate and `plan` reports the active plan.
        server.storageLimitBytes = 1_000_000_000_000
        server.billingStatus = "active"
        server.checkoutAvailable = false
        server.trialDays = nil

        let activePlan = WinFspCLI.execute(["plan", "--profile", "my-cloud", "--state-dir", stateDir.path], dependencies: deps)
        XCTAssertEqual(activePlan.exitCode, 0)
        XCTAssertTrue(activePlan.stdout.contains("already has an active ParaAir Cloud plan (1 TB of storage)"), activePlan.stdout)

        let readyMount = WinFspCLI.execute(
            ["mount", "--profile", "my-cloud", "--mount-point", "P:", "--state-dir", stateDir.path],
            dependencies: deps
        )
        XCTAssertTrue(readyMount.stderr.contains("WinFsp"), "once the trial starts, mount passes the storage gate: \(readyMount.stderr)")
    }

    func testLegacyProfileWithoutWorkspaceIDResolvesThroughDriveIDAndOwnerUnavailableStep() throws {
        let deps = makeDependencies(winfspAvailable: false)
        let server = TrialSetupMockServer.shared
        let account = CloudAccountStore(root: stateDir).list().accounts[0]

        // Legacy profile omitting cloudWorkspaceID resolves its workspace via /v1/drives/{id}.
        let legacy = DriveProfile(
            name: "legacy-cloud",
            backend: .paraairCloud,
            blockSize: 4_194_304,
            displayName: "Legacy Cloud",
            cloudIssuer: issuer,
            cloudAccountID: account.id,
            cloudDriveID: server.driveID,
            cloudWorkspaceID: nil
        )
        try ProfileStore(root: stateDir).save(legacy, overwrite: true)

        let status = WinFspCLI.execute(["status", "--state-dir", stateDir.path, "--json"], dependencies: deps)
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.stdout.contains("\"workspaceId\" : \"\(server.workspaceID)\""), status.stdout)

        // Owner whose workspace has checkoutAvailable == false reports plan_unavailable, not ask_owner.
        server.checkoutAvailable = false
        let ownerUnavailable = WinFspCLI.execute(["status", "--state-dir", stateDir.path, "--json"], dependencies: deps)
        XCTAssertTrue(ownerUnavailable.stdout.contains("\"step\" : \"plan_unavailable\""), ownerUnavailable.stdout)
    }
}

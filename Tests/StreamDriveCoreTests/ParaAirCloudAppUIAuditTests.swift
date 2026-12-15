import XCTest
import Darwin
@testable import StreamDriveCore

/// Pre-launch audit 2026-12-15, app-ui group: sign-in waits as long as the service keeps the request (OAUTH-1), the
/// billing object's `readOnlyReason` (PAY-4, AB-5), and what a refused checkout says about switching plans (PAY-6, AB-6).
final class ParaAirCloudAppUIAuditTests: XCTestCase {
    private var fake: FakeParaAirCloud!
    private var account: FakeParaAirCloud.Account!

    override func setUpWithError() throws {
        fake = FakeParaAirCloud(); account = fake.createAccount()
    }

    private func api() throws -> ParaAirCloudAPI {
        let tokens = fake.issueTokens(for: account)
        let http = try ParaAirCloudHTTP(baseURL: fake.issuer, policy: .init(allowsLoopbackHTTP: false), configuration: fake.configuration)
        let api = ParaAirCloudAPI(http: http, tokens: StaticAccessToken(tokens.accessToken))
        api.retryDelays = [0.01, 0.01]; api.sleep = { _ in }
        return api
    }

    // MARK: OAUTH-1

    /// The service keeps a sign-in request 15 minutes and its email code 10, and the page and email promise 10. The app
    /// used `runLoopbackOAuth`'s 300 s default, so a new user who took 5 minutes over the email lost the sign-in.
    func testSignInWaitsAsLongAsTheServiceKeepsTheRequest() async throws {
        XCTAssertEqual(ParaAirCloudSignIn.browserTimeout, 900, "15 minutes, the service's AUTH_REQUEST_TTL_MS")
        XCTAssertGreaterThan(ParaAirCloudSignIn.browserTimeout, 600, "longer than the 10-minute code the page and email promise")
        // The listener accepts that value: the attempt gets as far as opening the browser.
        struct Opened: Error {}
        let oauth = try ParaAirCloudConfiguration.oauthConfiguration(issuer: URL(string: "https://cloud.example.com")!,
                                                                    policy: .init(allowsLoopbackHTTP: false))
        do {
            _ = try await runLoopbackOAuth(configuration: oauth, timeout: ParaAirCloudSignIn.browserTimeout) { _ in throw Opened() }
            XCTFail("the browser step threw")
        } catch let error as OAuthError {
            XCTAssertEqual(error, .requestFailed, "reached the browser step, not refused as a configuration")
        }
    }

    // MARK: readOnlyReason

    private static func billingJSON(reason: String?) -> Data {
        let field = reason.map { #","readOnlyReason":"# + $0 } ?? ""
        return Data(("""
        {"provider":"stripe","status":"read_only","plan":"personal","interval":"month","seats":1,"extraStorageTb":0,
         "currentPeriodEnd":"2026-10-05T00:00:00.000Z","cancelAtPeriodEnd":false,"graceEndsAt":null,
         "readOnlyAt":"2026-10-05T00:00:00.000Z","deletionAt":"2026-11-04T00:00:00.000Z","checkoutAvailable":true,"portalAvailable":true,
         "trialDays":null,"trialEndsAt":null
        """ + field + "}").utf8)
    }

    /// Every reason in the contract decodes to its constant; null, absent, an unknown string and a value of the wrong type
    /// all keep the billing object (an unknown string is kept so the app can word it generically).
    func testReadOnlyReasonDecodesEveryContractValueAndToleratesOthers() throws {
        let contract = ["first_charge_declined", "payment_failed", "dispute", "cancelled", "account_deletion"]
        XCTAssertEqual(ParaAirCloudBilling.ReadOnlyReason.known.map(\.rawValue), contract)
        for value in contract {
            let billing = try ParaAirCloudJSON.decode(ParaAirCloudBilling.self, from: Self.billingJSON(reason: "\"\(value)\""))
            XCTAssertEqual(billing.readOnlyReason?.rawValue, value)
            XCTAssertEqual(billing.readOnlyReason?.isKnown, true)
        }
        let unknown = try ParaAirCloudJSON.decode(ParaAirCloudBilling.self, from: Self.billingJSON(reason: "\"under_review\""))
        XCTAssertEqual(unknown.readOnlyReason, ParaAirCloudBilling.ReadOnlyReason(rawValue: "under_review"))
        XCTAssertEqual(unknown.readOnlyReason?.isKnown, false)
        for other in ["null", "42", "\"\"", "{}"] {
            let billing = try ParaAirCloudJSON.decode(ParaAirCloudBilling.self, from: Self.billingJSON(reason: other))
            XCTAssertNil(billing.readOnlyReason, other)
            XCTAssertEqual(billing.status, .readOnly, "\(other) keeps the billing object")
        }
        XCTAssertNil(try ParaAirCloudJSON.decode(ParaAirCloudBilling.self, from: Self.billingJSON(reason: nil)).readOnlyReason,
                     "a service from before the field")
        XCTAssertEqual(ParaAirCloudBilling.ReadOnlyReason.dispute, .init(rawValue: "dispute"))
    }

    /// The reason reaches the app through `/v1/me`, including a dispute that leaves billing active while the workspace
    /// itself is read-only (PAY-4).
    func testMeCarriesTheReadOnlyReason() throws {
        fake.billingProvider = "stripe"
        XCTAssertNil(try api().me().workspaces.first?.billing?.readOnlyReason, "null while nothing is read-only")
        fake.setBilling(workspaceID: account.workspaceID, .init(state: "read_only", readOnlyReason: "first_charge_declined"))
        fake.setStatus(workspaceID: account.workspaceID, "read_only")
        XCTAssertEqual(try api().me().workspaces.first?.billing?.readOnlyReason, .firstChargeDeclined)
        fake.setBilling(workspaceID: account.workspaceID, .init(state: "active", readOnlyReason: "dispute"))
        let disputed = try XCTUnwrap(try api().me().workspaces.first)
        XCTAssertEqual(disputed.status, "read_only")
        XCTAssertEqual(disputed.billing?.status, .active)
        XCTAssertEqual(disputed.billing?.readOnlyReason, .dispute)
    }

    // MARK: PAY-6, AB-6

    /// 409 `busy` no longer sends the buyer to Manage Plan to switch plans, which the portal can't do; it says how.
    func testBusyCheckoutSaysHowToSwitchPlans() {
        let busy = ParaAirCloudBillingCopy.busy
        XCTAssertFalse(busy.contains("or use Manage Plan"))
        XCTAssertTrue(busy.contains("cancel this plan in Manage Plan, then choose a new one when it ends"))
        XCTAssertFalse(ParaAirCloudBillingCopy.portal.lowercased().contains("switch"), "the portal line never promises a plan switch")
        XCTAssertFalse((busy + ParaAirCloudBillingCopy.portal + ParaAirCloudBillingCopy.planChange).contains("\u{2014}"))
    }
}

import XCTest
@testable import StreamDriveCore

/// The storage step setup offers before a new ParaAir Cloud drive mounts (ParaAirCloudStorageStep).
final class ParaAirCloudStorageStepTests: XCTestCase {
    private static func workspace(id: String = "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC", kind: String = "personal", role: String = "owner",
                                  storage: Int64, status: String = "none", checkout: Bool, trialDays: Int?) throws -> ParaAirCloudMe.Workspace {
        let trial = trialDays.map { ",\"trialDays\":\($0)" } ?? ""
        let json = """
        {"id":"\(id)","name":"Personal","kind":"\(kind)","role":"\(role)","status":"active",
         "plan":{"id":"personal","name":"Personal","storageLimitBytes":\(storage),"transferAllowanceBytes":0,"retentionDays":30,
                 "retentionCapBytes":0,"seats":1,"manageUrl":null},
         "billing":{"provider":"stripe","status":"\(status)","plan":null,"interval":null,"seats":null,"extraStorageTb":0,"currentPeriodEnd":null,
                    "cancelAtPeriodEnd":false,"graceEndsAt":null,"readOnlyAt":null,"deletionAt":null,"checkoutAvailable":\(checkout),
                    "portalAvailable":false\(trial)}}
        """
        return try ParaAirCloudJSON.decode(ParaAirCloudMe.Workspace.self, from: Data(json.utf8))
    }

    func testANewAccountsWorkspaceOffersItsTrialFirst() throws {
        let fresh = try Self.workspace(storage: 0, checkout: true, trialDays: 7)
        XCTAssertEqual(ParaAirCloudStorageStep.of(fresh), .startTrial(workspaceID: fresh.id, days: 7))
        XCTAssertTrue(ParaAirCloudStorageStep.of(fresh).offersCheckout)
        XCTAssertEqual(ParaAirCloudStorageStep.of(try Self.workspace(storage: 0, checkout: true, trialDays: nil)), .choosePlan(workspaceID: fresh.id))
        let member = ParaAirCloudStorageStep.of(try Self.workspace(role: "member", storage: 0, checkout: false, trialDays: nil))
        XCTAssertEqual(member, .askOwner(workspaceID: fresh.id))
        XCTAssertFalse(member.offersCheckout)
        let ownerUnavailable = ParaAirCloudStorageStep.of(try Self.workspace(kind: "team", role: "owner", storage: 0, checkout: false, trialDays: nil))
        XCTAssertEqual(ownerUnavailable, .planUnavailable(workspaceID: fresh.id, kind: "team"))
        XCTAssertFalse(ownerUnavailable.offersCheckout)
    }

    func testAWorkspaceWithStorageOrUnknownStateNeedsNothing() throws {
        XCTAssertEqual(ParaAirCloudStorageStep.of(try Self.workspace(storage: 1_000_000_000_000, status: "active", checkout: false, trialDays: nil)), .ready)
        // An invited (beta) workspace has storage without billing.
        XCTAssertEqual(ParaAirCloudStorageStep.of(try Self.workspace(storage: 3_000_000_000_000, checkout: false, trialDays: nil)), .ready)
        // A plan that ended keeps its own notices (read-only), not the setup step.
        XCTAssertEqual(ParaAirCloudStorageStep.of(try Self.workspace(storage: 0, status: "read_only", checkout: true, trialDays: nil)), .ready)
        XCTAssertEqual(ParaAirCloudStorageStep.of(nil), .ready)
    }

    func testThePlanPageAndTheCommandLineInstruction() throws {
        let issuer = URL(string: "https://cloud.parafield.ai")!
        let url = ParaAirCloudStorageStep.planPage(issuer: issuer, workspaceID: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC")
        XCTAssertEqual(url.absoluteString, "https://cloud.parafield.ai/account/plan?workspace=ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC")
        let step = ParaAirCloudStorageStep.startTrial(workspaceID: "ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC", days: 7)
        XCTAssertEqual(step.instruction(issuer: issuer), "This ParaAir Cloud workspace has no storage yet. Start your 7-day free trial to add files "
                       + "(nothing is charged before it ends): https://cloud.parafield.ai/account/plan?workspace=ws_01J9ZX5Q4WJ3M8K2V7N6R1T0YC")
        XCTAssertNil(ParaAirCloudStorageStep.ready.instruction(issuer: issuer))
        XCTAssertEqual(ParaAirCloudStorageStep.askOwner(workspaceID: "ws_x").instruction(issuer: issuer),
                       "This ParaAir Cloud workspace has no storage yet. Ask the workspace owner to choose a plan.")
        XCTAssertEqual(ParaAirCloudStorageStep.planUnavailable(workspaceID: "ws_x", kind: "team").instruction(issuer: issuer),
                       "This Team workspace has no storage yet, and Team plans aren’t available yet.")
    }
}

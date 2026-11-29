import Foundation

/// What a ParaAir Cloud workspace needs before its drive can hold files. A self-serve workspace starts with no storage
/// (no billing yet and a plan size of 0) until its free trial or a plan starts (operator decisions 2026-10-27). The
/// owner asked (2026-11-29) for the trial to be offered while setting up, so a new drive isn't mounted empty with a size
/// of 0 bytes: the Mac app opens its plan sheet and waits to mount, and the Windows tool sends the person to the
/// account page's plan screen and won't mount until the trial starts.
public enum ParaAirCloudStorageStep: Equatable, Sendable {
    /// The workspace has storage, or what it has isn't known (no summary, or a service without billing): nothing to do.
    case ready
    /// No storage yet; this person can start the workspace's free trial of `days` days (its first checkout).
    case startTrial(workspaceID: String, days: Int)
    /// No storage yet; this person can choose a plan (no trial is offered).
    case choosePlan(workspaceID: String)
    /// No storage yet, and only the workspace's owner can start a plan.
    case askOwner(workspaceID: String)
    /// No storage yet, and even for the owner the service offers no checkout for this workspace (for instance, Team
    /// plans under Stripe Managed Payments, or billing unavailable).
    case planUnavailable(workspaceID: String, kind: String)

    /// The step for one workspace, as `GET /v1/me` reports it.
    public static func of(_ workspace: ParaAirCloudMe.Workspace?) -> ParaAirCloudStorageStep {
        guard let workspace, let billing = workspace.billing, let plan = workspace.plan,
              billing.status == .none, plan.storageLimitBytes == 0 else { return .ready }
        guard billing.checkoutAvailable else {
            return workspace.role == "owner"
                ? .planUnavailable(workspaceID: workspace.id, kind: workspace.kind)
                : .askOwner(workspaceID: workspace.id)
        }
        if let days = billing.trialDays, days > 0 { return .startTrial(workspaceID: workspace.id, days: days) }
        return .choosePlan(workspaceID: workspace.id)
    }

    /// The step for the drive's workspace in `me`, or, without one, the account's personal workspace (where a new
    /// account's drive is).
    public static func of(_ me: ParaAirCloudMe, workspaceID: String?) -> ParaAirCloudStorageStep {
        if let workspaceID { return of(me.workspaces.first { $0.id == workspaceID }) }
        return of(me.workspaces.first { $0.kind == "personal" } ?? me.workspaces.first)
    }

    /// Whether this person can start the trial or a plan now (the step blocks a mount until they have).
    public var offersCheckout: Bool {
        switch self {
        case .startTrial, .choosePlan: return true
        case .ready, .askOwner, .planUnavailable: return false
        }
    }

    /// The workspace lacking storage, or nil when `.ready`.
    public var workspaceID: String? {
        switch self {
        case .ready: return nil
        case .startTrial(let id, _), .choosePlan(let id), .askOwner(let id), .planUnavailable(let id, _): return id
        }
    }

    /// The offered free trial length in days, when `.startTrial`.
    public var trialDays: Int? {
        if case .startTrial(_, let days) = self { return days }
        return nil
    }

    /// The account page's plan screen for a workspace on `issuer`: the plan, its terms and the consent box, then the
    /// processor's checkout, in the browser.
    public static func planPage(issuer: URL, workspaceID: String) -> URL {
        var components = URLComponents(url: issuer.appendingPathComponent("account/plan"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "workspace", value: workspaceID)]
        return components.url!
    }

    /// One line saying what to do, for a command-line tool: nil when nothing is needed.
    public func instruction(issuer: URL) -> String? {
        switch self {
        case .ready: return nil
        case .startTrial(let id, let days):
            return "This ParaAir Cloud workspace has no storage yet. Start your \(days)-day free trial to add files "
                + "(nothing is charged before it ends): \(Self.planPage(issuer: issuer, workspaceID: id).absoluteString)"
        case .choosePlan(let id):
            return "This ParaAir Cloud workspace has no storage yet. Choose a plan to add files: "
                + Self.planPage(issuer: issuer, workspaceID: id).absoluteString
        case .askOwner:
            return "This ParaAir Cloud workspace has no storage yet. Ask the workspace owner to choose a plan."
        case .planUnavailable(_, let kind):
            return kind == "team"
                ? "This Team workspace has no storage yet, and Team plans aren’t available yet."
                : "This ParaAir Cloud workspace has no storage yet, and plans aren’t available for it right now."
        }
    }
}

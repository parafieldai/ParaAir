import Foundation
import StreamDriveCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

/// The plan state of a ParaAir Cloud workspace for the Windows tray, from its `GET /v1/me` entry (audit 2026-12-15 AB-1).
/// The same states, reasons and actions as the Mac's Storage Settings (`macOS/App/CloudBillingPresentation.swift`), fitted
/// to the tray: the status line is one line of about 45 characters, so it leads with the problem, and the tray tooltip
/// (at most 127 bytes) carries the sentence with the deadline. Deadlines are UTC, as in the billing emails.
///
/// A workspace with no storage yet is `ParaAirCloudStorageStep`'s job, not this one's.
public struct WinBillingStatus: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// The account page's plan screen for this workspace.
        case choosePlan(workspaceID: String)
        /// The account page, where the owner reaches the billing portal to change the card.
        case updatePayment

        public var label: String {
            switch self {
            case .choosePlan: return "Choose a Plan"
            case .updatePayment: return "Update Payment"
            }
        }
    }

    /// The tray status line.
    public var status: String
    /// The tray tooltip: the status with its deadline and what to do.
    public var tooltip: String
    /// The workspace needs attention (warning tone), not just information such as a trial's end date.
    public var problem: Bool
    /// The service refuses changes to this workspace: the drive mounts read-only, and pending changes don't count as
    /// uploading.
    public var readOnly: Bool
    /// What the tray's main button offers while the drive isn't connected; nil keeps Connect.
    public var action: Action?

    public init(status: String, tooltip: String, problem: Bool, readOnly: Bool, action: Action? = nil) {
        self.status = status; self.tooltip = tooltip; self.problem = problem; self.readOnly = readOnly; self.action = action
    }

    /// Why a workspace is read-only (`billing.readOnlyReason`, contract README "Billing", added 2026-12-15). A reason this
    /// build doesn't know is shown generically.
    public enum ReadOnlyReason: Equatable, Sendable {
        case firstChargeDeclined, paymentFailed, dispute, cancelled, accountDeletion, unknown

        /// `legacyPlanEnded`: no reason from a service before the field, for billing status `read_only`, whose only cause
        /// then was a plan that ended.
        public init(_ reason: ParaAirCloudBilling.ReadOnlyReason?, legacyPlanEnded: Bool = false) {
            switch reason?.rawValue {
            case ParaAirCloudBilling.ReadOnlyReason.firstChargeDeclined.rawValue: self = .firstChargeDeclined
            case ParaAirCloudBilling.ReadOnlyReason.paymentFailed.rawValue: self = .paymentFailed
            case ParaAirCloudBilling.ReadOnlyReason.dispute.rawValue: self = .dispute
            case ParaAirCloudBilling.ReadOnlyReason.cancelled.rawValue: self = .cancelled
            case ParaAirCloudBilling.ReadOnlyReason.accountDeletion.rawValue: self = .accountDeletion
            case nil where legacyPlanEnded: self = .cancelled
            default: self = .unknown
            }
        }
    }

    /// Whether the service refuses changes to `workspace`, whatever its billing says.
    public static func refusesChanges(_ workspace: ParaAirCloudMe.Workspace?) -> Bool {
        guard let workspace else { return false }
        if workspace.status == "read_only" || workspace.status == "suspended" { return true }
        switch workspace.billing?.status {
        case .readOnly, .pendingDeletion, .deleting, .deleted: return true
        default: return false
        }
    }

    /// How long before a cancelled plan ends its end date becomes a warning; before that it is information, as a trial's
    /// end date is (a cancelled yearly plan keeps working for months).
    public static let cancelledPlanWarning: TimeInterval = 7 * 86_400

    /// Nil when there is nothing to say: no workspace, an active plan, or no storage yet (the storage step's case).
    public static func make(_ workspace: ParaAirCloudMe.Workspace?, now: Date = Date()) -> WinBillingStatus? {
        guard let workspace else { return nil }
        let owner = workspace.role == "owner"
        // Account deletion suspends the workspace (its own status `suspended`): say why, as the Mac does, before the
        // generic suspended wording.
        if let billing = workspace.billing, billing.readOnlyReason == .accountDeletion {
            return readOnly(billing, reason: .accountDeletion, owner: owner, choosePlan: nil)
        }
        if workspace.status == "suspended" {
            return .init(status: "Workspace suspended",
                         tooltip: "ParaAir - This workspace is suspended, so its files can't be changed. Open Account for details.",
                         problem: true, readOnly: true)
        }
        guard let billing = workspace.billing else {
            guard workspace.status == "read_only" else { return nil }
            return .init(status: "Read-only workspace",
                         tooltip: "ParaAir - This workspace is read-only, so changes made here won't upload. Open Account for details.",
                         problem: true, readOnly: true)
        }
        let checkout = owner && billing.checkoutAvailable
        let choosePlan: Action? = checkout ? .choosePlan(workspaceID: workspace.id) : nil
        // The workspace can be read-only while its billing says otherwise, for an open dispute or an account being
        // deleted: its own status decides, and the reason says why.
        if workspace.status == "read_only", billing.status == .none || billing.status == .active || billing.status == .pastDue {
            return readOnly(billing, reason: ReadOnlyReason(billing.readOnlyReason), owner: owner, choosePlan: choosePlan)
        }

        switch billing.status {
        case .none:
            return nil
        case .active where billing.cancelAtPeriodEnd:
            let end = billing.readOnlyAt ?? billing.currentPeriodEnd
            let what = billing.inTrial ? "Free trial" : "Plan"
            let status = end.map { "\(what) cancelled, ends \(day($0))" } ?? "\(what) cancelled"
            let ends = end.map { " ends \(deadline($0))" } ?? " is ending"
            let tooltip: String
            if checkout {
                tooltip = "ParaAir - Your \(what.lowercased()) was cancelled and\(ends). Choose a plan to keep full access."
            } else if !owner {
                tooltip = "ParaAir - This workspace's \(what.lowercased())\(ends)."
            } else if billing.inTrial {
                tooltip = "ParaAir - Your free trial\(ends), and you won't be charged. Resume it in Account to keep it."
            } else {
                tooltip = "ParaAir - Your plan\(ends). Resume it in Account to keep it."
            }
            // Information until its last week: everything keeps working until then.
            let soon = end.map { $0.timeIntervalSince(now) < cancelledPlanWarning } ?? false
            return .init(status: status, tooltip: tooltip, problem: soon, readOnly: refusesChanges(workspace), action: choosePlan)
        case .active where billing.inTrial:
            guard let end = billing.trialEndsAt else { return nil }
            return .init(status: "Free trial until \(day(end))",
                         tooltip: "ParaAir - Free trial until \(deadline(end)). Nothing is charged before then.",
                         problem: false, readOnly: refusesChanges(workspace))
        case .active:
            return nil
        case .pastDue:
            let grace = billing.graceEndsAt
            let until = grace.map { " until \(deadline($0))" } ?? " for now"
            if billing.cancelAtPeriodEnd {
                // Cancelled during the payment retries: nothing to update (audit AB-3), the plan just ends. Once the
                // processor's cancel lands a new plan is on offer, but the owner's cancel is still what happened.
                return .init(status: grace.map { "Plan cancelled, ends \(day($0))" } ?? "Plan cancelled",
                             tooltip: "ParaAir - The plan is cancelled. Everything keeps working\(until)."
                                 + (checkout ? " Choose a plan to keep full access." : ""),
                             problem: true, readOnly: refusesChanges(workspace), action: choosePlan)
            }
            if checkout {
                // The processor ended the subscription over the payment: a new plan keeps the files, a new card doesn't.
                return .init(status: "Payment failed, plan ended",
                             tooltip: "ParaAir - Payment failed and the plan ended. Everything works\(until). Choose a plan to keep it.",
                             problem: true, readOnly: refusesChanges(workspace), action: choosePlan)
            }
            guard owner else {
                return .init(status: "Last payment failed",
                             tooltip: "ParaAir - This workspace's last payment failed. Ask the workspace owner to update it\(grace.map { " by \(deadline($0))" } ?? "").",
                             problem: true, readOnly: refusesChanges(workspace))
            }
            return .init(status: grace.map { "Payment failed. Update by \(day($0))" } ?? "Payment failed. Update payment",
                         tooltip: "ParaAir - Your last payment failed. Update your payment method\(grace.map { " by \(deadline($0))" } ?? "") to keep your plan.",
                         problem: true, readOnly: refusesChanges(workspace),
                         action: billing.portalAvailable ? .updatePayment : nil)
        case .readOnly:
            return readOnly(billing, reason: ReadOnlyReason(billing.readOnlyReason, legacyPlanEnded: true), owner: owner,
                            choosePlan: choosePlan)
        case .pendingDeletion:
            let tooltip = checkout
                ? "ParaAir - The read-only period ended, so files can be deleted at any time. Choose a plan now to keep them."
                : owner
                ? "ParaAir - The read-only period ended, so files can be deleted at any time. Copy the files you need now."
                : "ParaAir - Files can be deleted at any time. Ask the workspace owner to choose a plan now."
            return .init(status: "Plan ended. Files may be deleted", tooltip: tooltip, problem: true, readOnly: true, action: choosePlan)
        case .deleting:
            return .init(status: "Files are being deleted",
                         tooltip: "ParaAir - This workspace's files are being deleted because its plan ended.",
                         problem: true, readOnly: true)
        case .deleted:
            return .init(status: "Files deleted after plan ended",
                         tooltip: "ParaAir - This workspace's files were deleted after its plan ended." + (checkout ? " Choose a plan to use it again." : ""),
                         problem: true, readOnly: true, action: choosePlan)
        }
    }

    /// A read-only workspace: why, until when (its files are deleted after `deletionAt`), and what keeps them.
    private static func readOnly(_ billing: ParaAirCloudBilling, reason: ReadOnlyReason, owner: Bool, choosePlan: Action?) -> WinBillingStatus {
        let until = billing.deletionAt.map { " until \(deadline($0))" } ?? ""
        let byThen = billing.deletionAt == nil ? "" : " by then"
        let status: String
        let why: String
        switch reason {
        case .firstChargeDeclined: status = "Read-only: first payment declined"; why = "First payment declined. "
        case .paymentFailed: status = "Read-only: payment failed"; why = "Payments failed. "
        case .dispute: status = "Read-only: payment disputed"; why = "A payment was disputed. "
        case .cancelled: status = "Read-only: plan ended"; why = "Plan ended. "
        case .accountDeletion: status = "Read-only: account being deleted"; why = "Account being deleted. "
        case .unknown: status = "Read-only workspace"; why = ""
        }
        let next: String
        switch reason {
        case .accountDeletion: next = billing.deletionAt == nil ? "Its files are then deleted." : "Files are deleted after that."
        case .dispute, .unknown: next = owner ? "Open Account for details." : "Ask the workspace owner for details."
        default:
            if !owner { next = "Ask the workspace owner to choose a plan\(byThen)." }
            else if choosePlan != nil { next = "Choose a plan\(byThen) to keep the files." }
            else { next = "Copy the files you need\(byThen)." }
        }
        // A dispute or a deletion isn't solved by buying a plan; a new plan may still be on offer, but not as the answer.
        let action = reason == .accountDeletion || reason == .dispute ? nil : choosePlan
        return .init(status: status, tooltip: "ParaAir - \(why)Read-only\(until). \(next)", problem: true, readOnly: true, action: action)
    }

    /// "Dec 6, 2026" in UTC, for the status line.
    static func day(_ date: Date) -> String { format(date, "MMM d, yyyy") }
    /// "Dec 6, 2026 14:03 UTC": a deadline the service keeps to the minute.
    static func deadline(_ date: Date) -> String { format(date, "MMM d, yyyy HH:mm") + " UTC" }

    private static func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

/// A mounted drive's changes that haven't reached storage, by why they wait (the Mac's `UploadActivity`, reduced to what
/// the tray says). Only `uploading` is still on its way; the rest wait for something the person or the plan must change.
public struct WinUploadSummary: Equatable, Sendable {
    /// No error yet, or one ParaAir retries by itself.
    public var uploading = 0
    /// Refused because the workspace is read-only (EROFS).
    public var readOnly = 0
    /// Refused because the plan's storage is full (EDQUOT).
    public var quota = 0
    /// Waiting for a new sign-in (EACCES).
    public var signIn = 0
    /// Conflicts and changes this member may not make (EPERM): they never upload by themselves.
    public var refused = 0

    public init(uploading: Int = 0, readOnly: Int = 0, quota: Int = 0, signIn: Int = 0, refused: Int = 0) {
        self.uploading = uploading; self.readOnly = readOnly; self.quota = quota; self.signIn = signIn; self.refused = refused
    }

    public init(_ uploads: [UploadRecord]) {
        for upload in uploads {
            if upload.state == "conflict" || upload.lastErrno == EPERM { refused += 1 }
            else if upload.lastErrno == EROFS { readOnly += 1 }
            else if upload.lastErrno == EDQUOT { quota += 1 }
            else if upload.lastErrno == EACCES { signIn += 1 }
            else { uploading += 1 }
        }
    }

    public var total: Int { uploading + readOnly + quota + signIn + refused }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }
    static func changes(_ count: Int) -> String { count == 1 ? "1 change" : "\(count) changes" }
}

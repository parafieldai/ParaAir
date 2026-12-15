import Foundation

/// When the app's renewal sweep (credentials of every known state folder) runs next. A sweep reads no Keychain item
/// and sends no request for a token that isn't due, but each one still wakes the app and reads every folder's records,
/// so while nothing waits on it the sweep sleeps until the earliest token comes due.
public enum RenewalSweepSchedule {
    /// While something waits on the sweep (a mount waiting for credentials, a renewal that failed for now, a
    /// folder switch): the cadence the sweep always had.
    public static let pendingInterval: TimeInterval = 30
    /// The longest idle sleep. It keeps what the sweep also does at its old pace: the plan summary is reloaded when it
    /// is 5 minutes old, and records another process wrote (a sign-in in the CLI, a new state folder) are read.
    public static let idleCeiling: TimeInterval = 300
    /// How long before expiry a token is renewed (`CloudAccountRenewal.renewDue(within:)`, ConnectionRenewal).
    public static let renewalWindow: TimeInterval = 120

    /// Seconds until the next sweep. `earliestExpiry`: the earliest expiry among cached tokens and connection
    /// credentials, nil when none is known. The sweep runs when that token comes due (its expiry less the renewal
    /// window), no later than `ceiling` and, while nothing is pending, no sooner than `pendingInterval`.
    public static func delay(now: Date, earliestExpiry: Date?, pending: Bool, window: TimeInterval = renewalWindow,
                             ceiling: TimeInterval = idleCeiling) -> TimeInterval {
        if pending { return pendingInterval }
        guard let expiry = earliestExpiry else { return ceiling }
        let untilDue = expiry.addingTimeInterval(-window).timeIntervalSince(now)
        return min(ceiling, max(pendingInterval, untilDue))
    }
}

/// Retries a background check that failed, waiting longer after each failure: `initial`, doubled each time, at most
/// `maximum`. A success starts over.
public struct BackgroundRetry: Sendable, Equatable {
    public let initial: TimeInterval
    public let maximum: TimeInterval
    public private(set) var failures = 0
    public private(set) var retryAt: Date?

    public init(initial: TimeInterval = 30, maximum: TimeInterval = 1800) {
        self.initial = max(0, initial); self.maximum = max(self.initial, maximum)
    }

    /// False while a failure's wait lasts.
    public func allows(now: Date) -> Bool { retryAt.map { now >= $0 } ?? true }

    public mutating func failed(now: Date) {
        failures += 1
        let wait = min(maximum, initial * pow(2, Double(min(failures - 1, 30))))
        retryAt = now.addingTimeInterval(wait)
    }

    public mutating func succeeded() { failures = 0; retryAt = nil }
}

/// The last answer of a background check per key (a state folder): fresh for `freshFor` after it succeeded, and after
/// a failure not asked again until its `BackgroundRetry` wait ends.
public struct BackgroundCheckCache<Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        var value: Value
        var checkedAt: Date
        var succeeded: Bool
        var retry: BackgroundRetry
    }
    public let freshFor: TimeInterval
    private let retry: BackgroundRetry
    private var entries: [String: Entry] = [:]

    public init(freshFor: TimeInterval = 600, retry: BackgroundRetry = BackgroundRetry()) {
        self.freshFor = freshFor; self.retry = retry
    }

    /// The last answer, whether or not it is still fresh.
    public func value(_ key: String) -> Value? { entries[key]?.value }

    /// True when there is no answer yet, the last success is `freshFor` old, or a failure's wait has ended.
    public func isDue(_ key: String, now: Date) -> Bool {
        guard let entry = entries[key] else { return true }
        if entry.succeeded { return now.timeIntervalSince(entry.checkedAt) >= freshFor }
        return entry.retry.allows(now: now)
    }

    /// Records an answer. A failure keeps `value` (the fallback the caller uses meanwhile) and waits longer each time.
    public mutating func record(_ key: String, value: Value, succeeded: Bool, now: Date) {
        var next = entries[key]?.retry ?? retry
        if succeeded { next.succeeded() } else { next.failed(now: now) }
        entries[key] = Entry(value: value, checkedAt: now, succeeded: succeeded, retry: next)
    }

    /// The next `isDue` is true (asked for by the user, or the folder changed).
    public mutating func invalidate(_ key: String) { entries[key] = nil }

    /// Forgets every key not in `keys`.
    public mutating func retain(_ keys: Set<String>) { entries = entries.filter { keys.contains($0.key) } }
}

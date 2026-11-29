import Foundation

/// Converts between ParaAir Unix epoch nanoseconds (`Int64`, 1970-01-01 UTC) and Windows
/// FILETIME 100-nanosecond ticks (`UInt64`, 1601-01-01 UTC).
public enum WindowsTime {
    /// 100-nanosecond intervals between 1601-01-01T00:00:00Z and 1970-01-01T00:00:00Z.
    public static let unixEpochOffsetTicks: UInt64 = 116_444_736_000_000_000

    /// Converts Unix nanoseconds to Windows FILETIME ticks. Dates prior to 1601 clamp to 0.
    public static func fromUnixNanoseconds(_ ns: Int64) -> UInt64 {
        if ns >= 0 {
            let ticks = UInt64(ns) / 100
            let (sum, overflow) = unixEpochOffsetTicks.addingReportingOverflow(ticks)
            return overflow ? UInt64.max : sum
        }
        let magnitude = UInt64(ns == Int64.min ? Int64.max : -ns) / 100
        return magnitude >= unixEpochOffsetTicks ? 0 : unixEpochOffsetTicks - magnitude
    }

    /// Converts Windows FILETIME ticks to Unix nanoseconds. Sentinel values 0 or `UInt64.max`
    /// ("do not change" in WinFsp `SetBasicInfo`) return nil.
    public static func toUnixNanoseconds(_ fileTime: UInt64) -> Int64? {
        guard fileTime != 0, fileTime != UInt64.max else { return nil }
        if fileTime >= unixEpochOffsetTicks {
            let delta = fileTime - unixEpochOffsetTicks
            let (ns, overflow) = delta.multipliedReportingOverflow(by: 100)
            guard !overflow, ns <= UInt64(Int64.max) else { return Int64.max }
            return Int64(ns)
        }
        let delta = unixEpochOffsetTicks - fileTime
        let (ns, overflow) = delta.multipliedReportingOverflow(by: 100)
        guard !overflow, ns <= UInt64(Int64.max) else { return Int64.min }
        return -Int64(ns)
    }

    public static func nowFileTime() -> UInt64 {
        fromUnixNanoseconds(Int64(Date().timeIntervalSince1970 * 1_000_000_000))
    }
}

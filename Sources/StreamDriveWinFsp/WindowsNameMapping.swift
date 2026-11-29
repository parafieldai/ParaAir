import Foundation
import StreamDriveCore

/// Reversible Windows filename mapping and per-directory case-collision disambiguation.
///
/// ParaAir Cloud drives store case-sensitive UTF-8 names that may originate from macOS or Linux,
/// including characters Windows forbids (`< > : " \ | ? *`, control characters 0x01–0x1F,
/// trailing spaces or dots), Windows reserved DOS device names (`CON`, `PRN`, `AUX`, `NUL`,
/// `COM1`–`COM9`, `LPT1`–`LPT9`, and superscript forms), or case-only sibling collisions
/// (`Readme.md` vs `README.md`).
///
/// Mapping follows Apple's SMB / Samba `vfs_fruit` Unicode Private Use Area (SFM) convention
/// with an explicit escape prefix (`U+F02A`) so literal PUA characters also round-trip losslessly:
/// - Control chars 0x01–0x1F <-> U+F001–U+F01F
/// - `"` <-> U+F020, `*` <-> U+F021, `:` <-> U+F022, `<` <-> U+F023, `>` <-> U+F024,
///   `?` <-> U+F025, `\` <-> U+F026, `|` <-> U+F027
/// - Trailing space ` ` <-> U+F028, trailing period `.` <-> U+F029
/// - Literal U+F001–U+F02A in a remote name <-> U+F02A followed by the literal scalar
///
/// Reserved device names get a visible suffix before the first dot (`<base> (reserved)<rest>`),
/// and case-only siblings get a deterministic suffix (`<stem> (Case Conflict N)<ext>`), always
/// budgeted to fit within Windows' 255-UTF-16-code-unit component limit.
public enum WindowsNameMapping {
    public static let maxComponentUTF16Units = 255

    private static let escapeMarker = UnicodeScalar(0xF02A)!
    private static let trailingSpacePUA = UnicodeScalar(0xF028)!
    private static let trailingDotPUA = UnicodeScalar(0xF029)!

    private static let illegalToPUA: [UnicodeScalar: UnicodeScalar] = [
        "\"": UnicodeScalar(0xF020)!,
        "*":  UnicodeScalar(0xF021)!,
        ":":  UnicodeScalar(0xF022)!,
        "<":  UnicodeScalar(0xF023)!,
        ">":  UnicodeScalar(0xF024)!,
        "?":  UnicodeScalar(0xF025)!,
        "\\": UnicodeScalar(0xF026)!,
        "|":  UnicodeScalar(0xF027)!
    ]
    private static let puaToIllegal: [UnicodeScalar: UnicodeScalar] = {
        var map: [UnicodeScalar: UnicodeScalar] = [:]
        for (k, v) in illegalToPUA { map[v] = k }
        map[trailingSpacePUA] = " "
        map[trailingDotPUA] = "."
        return map
    }()

    private static func isSFMReservedScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 0xF001 && scalar.value <= 0xF02A
    }

    /// Reserved Windows DOS device base names (case-insensitive, with or without extension),
    /// including superscript digits ¹²³ which Win32 also reserves.
    private static let reservedDeviceBases: Set<String> = {
        var set: Set<String> = ["con", "prn", "aux", "nul"]
        let digits = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "\u{00B9}", "\u{00B2}", "\u{00B3}"]
        for d in digits {
            set.insert("com" + d)
            set.insert("lpt" + d)
        }
        return set
    }()

    /// True when `component` is a Windows reserved DOS device name (e.g. `CON`, `nul.txt`,
    /// `CON.tar.gz`, `COM1.log`, `LPT²`).
    public static func isReservedDeviceName(_ component: String) -> Bool {
        let trimmed = component.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        let stem = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        return reservedDeviceBases.contains(stem.lowercased())
    }

    /// True when `component` is natively valid on Windows, macOS, and Linux without escaping.
    public static func isPortableComponent(_ component: String) -> Bool {
        guard !component.isEmpty, component != ".", component != "..",
              component.utf8.count <= 255, component.utf16.count <= maxComponentUTF16Units else { return false }
        if component.hasSuffix(" ") || component.hasSuffix(".") { return false }
        if isReservedDeviceName(component) { return false }
        for scalar in component.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar == "/" || illegalToPUA[scalar] != nil {
                return false
            }
        }
        return true
    }

    /// Encodes a single remote filename component into a valid Windows filename (<= 255 UTF-16 units).
    /// Legal names without literal SFM PUA scalars pass through unchanged.
    public static func encodeComponent(_ remote: String) -> String {
        guard !remote.isEmpty, remote != ".", remote != ".." else { return remote }
        let input = Array(remote.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(input.count)
        for (idx, s) in input.enumerated() {
            let isLast = idx == input.count - 1
            if isSFMReservedScalar(s) {
                out.append(escapeMarker)
                out.append(s)
            } else if s.value >= 0x01 && s.value <= 0x1F {
                out.append(UnicodeScalar(0xF000 + s.value)!)
            } else if let mapped = illegalToPUA[s] {
                out.append(mapped)
            } else if isLast && s == " " {
                out.append(trailingSpacePUA)
            } else if isLast && s == "." {
                out.append(trailingDotPUA)
            } else {
                out.append(s)
            }
        }
        let escaped = String(out)
        if isReservedDeviceName(escaped) {
            return addSuffix(to: escaped, suffix: " (reserved)", beforeFirstDot: true, maxUTF16: maxComponentUTF16Units)
        }
        return escaped
    }

    /// Reverses SFM PUA character encoding back to canonical UTF-8 storage characters.
    public static func decodeComponent(_ windows: String) -> String {
        guard !windows.isEmpty else { return windows }
        let input = Array(windows.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(input.count)
        var i = 0
        while i < input.count {
            let s = input[i]
            if s == escapeMarker, i + 1 < input.count, isSFMReservedScalar(input[i + 1]) {
                out.append(input[i + 1])
                i += 2
                continue
            }
            if s.value >= 0xF001 && s.value <= 0xF01F {
                out.append(UnicodeScalar(s.value - 0xF000)!)
            } else if let orig = puaToIllegal[s] {
                out.append(orig)
            } else {
                out.append(s)
            }
            i += 1
        }
        return String(out)
    }

    /// Splits a WinFsp path (e.g. `\` or `\Docs\Report.pdf`) into path components.
    /// Rejects traversal (`..`), NUL, and malformed components.
    public static func splitWindowsPath(_ windowsPath: String) -> [String]? {
        guard !windowsPath.contains("\0") else { return nil }
        let normalized = windowsPath.replacingOccurrences(of: "/", with: "\\")
        guard normalized.hasPrefix("\\") || normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
        for part in parts {
            if part == "." || part == ".." { return nil }
        }
        return parts
    }

    /// Converts a canonical POSIX drive path (`/Docs/a:b.txt`) to a Windows WinFsp path (`\Docs\a\u{F022}b.txt`).
    public static func drivePathToWindowsPath(_ drivePath: String) -> String {
        if drivePath == "/" || drivePath.isEmpty { return "\\" }
        let encoded = drivePath.split(separator: "/", omittingEmptySubsequences: true)
            .map { encodeComponent(String($0)) }
        return "\\" + encoded.joined(separator: "\\")
    }

    /// Inserts `suffix` before either the first dot (for reserved DOS device names like `CON.tar.gz`)
    /// or the last dot (for conflict suffixes), truncating cleanly on Unicode scalar boundaries so
    /// the resulting string never exceeds `maxUTF16` UTF-16 code units.
    static func addSuffix(to name: String,
                          suffix: String,
                          beforeFirstDot: Bool = false,
                          maxUTF16: Int = maxComponentUTF16Units) -> String {
        let splitIdx: String.Index?
        if beforeFirstDot {
            if let dot = name.firstIndex(of: "."), dot != name.startIndex { splitIdx = dot } else { splitIdx = nil }
        } else {
            if let dot = name.lastIndex(of: "."), dot != name.startIndex { splitIdx = dot } else { splitIdx = nil }
        }
        let stem: String
        let ext: String
        if let idx = splitIdx {
            stem = String(name[..<idx])
            ext = String(name[idx...])
        } else {
            stem = name
            ext = ""
        }
        let suffixUnits = suffix.utf16.count
        if stem.utf16.count + suffixUnits + ext.utf16.count <= maxUTF16 {
            return stem + suffix + ext
        }
        // Budget stem + ext within maxUTF16 - suffixUnits.
        let budget = max(0, maxUTF16 - suffixUnits)
        if beforeFirstDot {
            let trimmedStem = truncateUTF16(stem, limit: budget)
            let trimmedExt = truncateUTF16(ext, limit: max(0, budget - trimmedStem.utf16.count))
            return trimmedStem + suffix + trimmedExt
        }
        if !ext.isEmpty && ext.utf16.count < budget {
            let trimmedStem = truncateUTF16(stem, limit: budget - ext.utf16.count)
            return trimmedStem + suffix + ext
        }
        let trimmedBase = truncateUTF16(name, limit: budget)
        return trimmedBase + suffix
    }

    static func truncateUTF16(_ value: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        if value.utf16.count <= limit { return value }
        var out = String.UnicodeScalarView()
        var units = 0
        for scalar in value.unicodeScalars {
            let next = scalar.utf16.count
            if units + next > limit { break }
            out.append(scalar)
            units += next
        }
        return String(out)
    }
}

/// Bidirectional, deterministic mapping between remote canonical names in one directory
/// and Windows-visible case-insensitive names (each <= 255 UTF-16 code units).
public struct WindowsDirectoryMap: Sendable {
    public struct Item: Equatable, Sendable {
        public let windowsName: String
        public let remoteEntry: FileEntry
    }

    public let items: [Item]
    private let byFoldedWindowsName: [String: FileEntry]
    private let byRemoteName: [String: String]

    public init(entries: [FileEntry]) {
        // Deterministic ordering: lexicographically first UTF-8 name keeps the primary Windows spelling.
        let sorted = entries.sorted { $0.name < $1.name }
        var usedFolded = Set<String>()
        var result: [Item] = []
        var byFolded: [String: FileEntry] = [:]
        var byRemote: [String: String] = [:]

        for entry in sorted {
            let encoded = WindowsNameMapping.encodeComponent(entry.name)
            let base = WindowsNameMapping.truncateUTF16(encoded, limit: WindowsNameMapping.maxComponentUTF16Units)
            var candidate = base
            var folded = Self.fold(candidate)
            if usedFolded.contains(folded) {
                var n = 2
                while true {
                    candidate = WindowsNameMapping.addSuffix(
                        to: base,
                        suffix: " (Case Conflict \(n))",
                        beforeFirstDot: false,
                        maxUTF16: WindowsNameMapping.maxComponentUTF16Units
                    )
                    folded = Self.fold(candidate)
                    if !usedFolded.contains(folded) { break }
                    n += 1
                }
            }
            usedFolded.insert(folded)
            result.append(Item(windowsName: candidate, remoteEntry: entry))
            byFolded[folded] = entry
            byRemote[entry.name] = candidate
        }

        self.items = result
        self.byFoldedWindowsName = byFolded
        self.byRemoteName = byRemote
    }

    /// Resolves a Windows lookup component (case-insensitive, normalization-insensitive) to the remote entry.
    public func resolve(_ windowsComponent: String) -> FileEntry? {
        byFoldedWindowsName[Self.fold(windowsComponent)]
    }

    /// Returns the Windows-visible display name for a remote entry name.
    public func windowsName(forRemote remoteName: String) -> String? {
        byRemoteName[remoteName]
    }

    static func fold(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }
}

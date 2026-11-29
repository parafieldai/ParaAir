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
/// Mapping follows Apple's SMB / Samba `vfs_fruit` Unicode Private Use Area (SFM) convention so
/// illegal characters survive round-trips losslessly:
/// - Control chars 0x01–0x1F <-> U+F001–U+F01F
/// - `"` <-> U+F020, `*` <-> U+F021, `:` <-> U+F022, `<` <-> U+F023, `>` <-> U+F024,
///   `?` <-> U+F025, `\` <-> U+F026, `|` <-> U+F027
/// - Trailing space ` ` <-> U+F028, trailing period `.` <-> U+F029
///
/// Reserved device names get a visible suffix (`<stem> (reserved)<ext>`), and case-only siblings
/// get a deterministic suffix (`<stem> (Case Conflict N)<ext>`) so every remote file remains
/// accessible on Windows without hiding or clobbering siblings.
public enum WindowsNameMapping {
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
        map[UnicodeScalar(0xF028)!] = " "
        map[UnicodeScalar(0xF029)!] = "."
        return map
    }()

    private static let trailingSpacePUA = UnicodeScalar(0xF028)!
    private static let trailingDotPUA = UnicodeScalar(0xF029)!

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

    /// True when `component` is a Windows reserved DOS device name (e.g. `CON`, `nul.txt`, `COM1.log`, `LPT²`).
    public static func isReservedDeviceName(_ component: String) -> Bool {
        let trimmed = component.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        let stem = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        return reservedDeviceBases.contains(stem.lowercased())
    }

    /// True when `component` is natively valid on Windows, macOS, and Linux without escaping.
    public static func isPortableComponent(_ component: String) -> Bool {
        guard !component.isEmpty, component != ".", component != "..", component.utf8.count <= 255 else { return false }
        if component.hasSuffix(" ") || component.hasSuffix(".") { return false }
        if isReservedDeviceName(component) { return false }
        for scalar in component.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar == "/" || illegalToPUA[scalar] != nil {
                return false
            }
        }
        return true
    }

    /// Encodes a single remote filename component into a valid Windows filename.
    /// Legal names pass through unchanged.
    public static func encodeComponent(_ remote: String) -> String {
        guard !remote.isEmpty, remote != ".", remote != ".." else { return remote }
        var scalars = Array(remote.unicodeScalars)
        for i in scalars.indices {
            let s = scalars[i]
            if s.value >= 0x01 && s.value <= 0x1F {
                scalars[i] = UnicodeScalar(0xF000 + s.value)!
            } else if let mapped = illegalToPUA[s] {
                scalars[i] = mapped
            }
        }
        if let last = scalars.last {
            if last == " " { scalars[scalars.count - 1] = trailingSpacePUA }
            else if last == "." { scalars[scalars.count - 1] = trailingDotPUA }
        }
        let escaped = String(String.UnicodeScalarView(scalars))
        if isReservedDeviceName(escaped) {
            return addSuffix(to: escaped, suffix: " (reserved)")
        }
        return escaped
    }

    /// Reverses SFM PUA character encoding back to canonical UTF-8 storage characters.
    public static func decodeComponent(_ windows: String) -> String {
        guard !windows.isEmpty else { return windows }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(windows.unicodeScalars.count)
        for s in windows.unicodeScalars {
            if s.value >= 0xF001 && s.value <= 0xF01F {
                out.append(UnicodeScalar(s.value - 0xF000)!)
            } else if let orig = puaToIllegal[s] {
                out.append(orig)
            } else {
                out.append(s)
            }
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

    /// Inserts `suffix` before the first dot (or at the end if there is no extension),
    /// preserving extensions like `.docx` or `.tar.gz`.
    static func addSuffix(to name: String, suffix: String) -> String {
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            return String(name[..<dot]) + suffix + String(name[dot...])
        }
        return name + suffix
    }
}

/// Bidirectional, deterministic mapping between remote canonical names in one directory
/// and Windows-visible case-insensitive names.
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
            let base = WindowsNameMapping.encodeComponent(entry.name)
            var candidate = base
            var folded = Self.fold(candidate)
            if usedFolded.contains(folded) {
                var n = 2
                while true {
                    candidate = WindowsNameMapping.addSuffix(to: base, suffix: " (Case Conflict \(n))")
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

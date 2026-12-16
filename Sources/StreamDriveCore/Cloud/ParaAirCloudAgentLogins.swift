import Foundation

/// Agent logins as the app shows them: a workspace's service credentials (`ParaAirCloudAPI.credentials`) with the
/// folder rules that name them on one drive (`ParaAirCloudAPI.accessRules`). The same routes and client code as
/// `paraair credentials` and `paraair access`; this only arranges their answers and checks input before it is sent.
public enum ParaAirCloudAgentLogins {
    /// The service refuses a 21st active credential with busy (cloud README, "Service credentials").
    public static let activeLimit = 20
    /// The service's limit on a credential's name, in UTF-16 code units.
    public static let nameLimit = 100
    /// The levels a folder grant offers, least first: read, add files, full write. `none` (a rule that takes access
    /// away under a granted folder) stays in `paraair access set`.
    public static let grantLevels: [ParaAirCloudAccessLevel] = [.read, .create, .write]

    /// One folder an agent login was given.
    public struct Folder: Equatable, Sendable {
        public var path: String
        public var access: ParaAirCloudAccessLevel
        public init(path: String, access: ParaAirCloudAccessLevel) { self.path = path; self.access = access }
    }

    /// A credential and its folders on the drive the rules came from.
    public struct Login: Equatable, Sendable, Identifiable {
        public var credential: ParaAirCloudServiceCredential
        public var folders: [Folder]
        public var id: String { credential.id }
        public var isActive: Bool { credential.revokedAt == nil }
        public init(credential: ParaAirCloudServiceCredential, folders: [Folder]) {
            self.credential = credential; self.folders = folders
        }
    }

    /// The name typed for a new login, trimmed, or nil when the service would refuse it or it shouldn't be sent: empty,
    /// longer than the service keeps, holding a line break or other control character, or shaped like a token (a token
    /// pasted into the name field would otherwise be kept and shown as the name; `createCredential` refuses it too).
    public static func validName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= nameLimit,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !name.contains("pcs_") else { return nil }
        return name
    }

    /// The credentials with their folders: active logins first, newest first, then revoked ones, most recently revoked
    /// first. Rules for members, roles and credentials the list doesn't have are left out, and so are levels the app
    /// doesn't know; a revoked credential has no folders (the service deletes its rules).
    public static func logins(credentials: [ParaAirCloudServiceCredential], rules: [ParaAirCloudAccessRule]) -> [Login] {
        var folders: [String: [Folder]] = [:]
        for rule in rules {
            guard let id = rule.credential, let access = ParaAirCloudAccessLevel(rawValue: rule.access) else { continue }
            folders[id, default: []].append(Folder(path: rule.path, access: access))
        }
        func time(_ value: String?) -> Date { value.flatMap(ParaAirCloudJSON.parseDate) ?? .distantPast }
        let logins = credentials.map { credential in
            Login(credential: credential, folders: credential.revokedAt == nil
                  ? (folders[credential.id] ?? []).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } : [])
        }
        return logins.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            let (x, y) = a.isActive ? (time(a.credential.createdAt), time(b.credential.createdAt))
                : (time(a.credential.revokedAt), time(b.credential.revokedAt))
            return x != y ? x > y : a.credential.id > b.credential.id
        }
    }

    public static func activeCount(_ logins: [Login]) -> Int { logins.filter(\.isActive).count }

    /// A timestamp of a credential (`createdAt`, `lastUsedAt`, `revokedAt`) as a date.
    public static func date(_ value: String?) -> Date? { value.flatMap(ParaAirCloudJSON.parseDate) }

    /// The folders in a listing, by name as Finder sorts them. ParaAir's own `.streamdrive` folder is never offered.
    public static func subfolders(_ entries: [FileEntry]) -> [String] {
        entries.filter { $0.kind == .directory && !($0.path == "/.streamdrive" || $0.path.hasPrefix("/.streamdrive/")) }
            .map(\.path)
            .sorted { name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending }
    }

    /// The folder holding `path`, nil for the drive's top.
    public static func parent(of path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    /// A folder's own name; the drive's top is "/".
    public static func name(of path: String) -> String {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }
}

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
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

public enum CloudAccountState: String, Codable, Sendable { case signedIn, signedOut }

/// A public ParaAir Cloud account reference in `<stateRoot>/cloud-accounts/<id>.json`.
/// Tokens live only in the vault (Keychain service `dev.streamdrive.cloud`), bound to `binding`.
public struct CloudAccount: Codable, Equatable, Identifiable, Sendable {
    public var schemaVersion = 1
    /// Lowercase UUID; also the Keychain account name.
    public var id: String
    public var issuer: String
    public var userID: String
    public var email: String
    public var state: CloudAccountState
    public var updatedAt: Date
    /// sha256 hex of the JSON array `[id, issuer, userID]`.
    public var binding: String

    public init(id: String = UUID().uuidString.lowercased(), issuer: String, userID: String, email: String,
                state: CloudAccountState = .signedIn, updatedAt: Date = Date()) {
        self.id = id; self.issuer = issuer; self.userID = userID; self.email = email
        self.state = state; self.updatedAt = updatedAt
        binding = Self.binding(id: id, issuer: issuer, userID: userID)
    }

    public static func binding(id: String, issuer: String, userID: String) -> String {
        let data = try! JSONEncoder().encode([id, issuer, userID])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func validate() throws {
        try ConnectionStore.validateID(id)
        _ = try ParaAirCloudIssuer.validate(issuer)
        guard schemaVersion == 1, ParaAirCloudIDs.isUserID(userID), !email.isEmpty, email.utf8.count <= 254,
              !email.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              binding == Self.binding(id: id, issuer: issuer, userID: userID) else {
            throw DriveError(EINVAL, "Invalid saved ParaAir Cloud account")
        }
    }
}

public final class CloudAccountStore: @unchecked Sendable {
    public static let keychainService = "dev.streamdrive.cloud"
    public static var liveVault: any ConnectionVault { PlatformVault.live(service: keychainService) }
    public let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL }
    var directory: URL { root.appendingPathComponent("cloud-accounts", isDirectory: true) }
    public var lockURL: URL { directory.appendingPathComponent(".lock") }

    private func check(_ url: URL, directory: Bool) throws {
        if let info = try PlatformFS.lstatInfo(url) {
            let matches = directory ? info.isDirectory : info.isRegular
            guard matches && !info.isSymlink else {
                throw DriveError(EACCES, "Account state cannot use symbolic links or special files")
            }
            if !directory && info.size > 65536 { throw DriveError(EINVAL, "Account record exceeds the permitted size") }
        }
    }
    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }
    private func write(_ account: CloudAccount) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableIO.write(encoder.encode(account), to: file(account.id))
    }
    /// Account changes are serialized with token refreshes in every process.
    func withLock<T>(timeout: TimeInterval = 10, _ body: () throws -> T) throws -> T {
        try check(directory, directory: true); try DurableIO.directory(directory)
        return try StateLock(lockURL).withLock(timeout: timeout, body)
    }

    /// Never throws because of one bad record; unreadable ids (or file names) are reported.
    public func list() -> (accounts: [CloudAccount], unreadable: [String]) {
        do { try check(directory, directory: true) } catch { return ([], ["cloud-accounts"]) }
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return ([], []) }
        var accounts: [CloudAccount] = [], unreadable: [String] = []
        for url in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = url.deletingPathExtension().lastPathComponent
            if let account = try? load(id) { accounts.append(account) } else { unreadable.append(id) }
        }
        return (accounts, unreadable)
    }

    /// ENOENT when missing; EINVAL when invalid; EACCES for symbolic links or special files.
    public func load(_ id: String) throws -> CloudAccount {
        try ConnectionStore.validateID(id); try check(directory, directory: true)
        let url = file(id); try check(url, directory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { throw DriveError(ENOENT, "ParaAir Cloud account is not saved on this Mac") }
        guard let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(CloudAccount.self, from: data), value.id == id else {
            throw DriveError(EINVAL, "Saved ParaAir Cloud account is invalid")
        }
        try value.validate()
        return value
    }

    public func existing(issuer: String, userID: String) -> CloudAccount? {
        list().accounts.first { $0.issuer == issuer && $0.userID == userID }
    }

    /// Saves the tokens first; the record says `.signedIn` only once they are in the vault.
    public func signIn(_ account: CloudAccount, tokens: OAuthTokens, vault: any ConnectionVault) throws {
        var record = account
        record.state = .signedIn; record.updatedAt = Date()
        try record.validate()
        guard tokens.tokenType.lowercased() == "bearer", !tokens.accessToken.isEmpty, !(tokens.refreshToken ?? "").isEmpty else {
            throw DriveError(EINVAL, "ParaAir Cloud sign-in returned incomplete credentials")
        }
        try withLock {
            try check(file(record.id), directory: false)
            if FileManager.default.fileExists(atPath: file(record.id).path) {
                let previous = try load(record.id)
                guard previous.binding == record.binding else {
                    throw DriveError(EXDEV, "This saved account belongs to another ParaAir Cloud user. Sign in again to add it.")
                }
            }
            try vault.save(ConnectionSecrets(binding: record.binding, oauth: tokens), id: record.id)
            try write(record)
        }
    }

    /// Saves `account`'s public record in this folder, for one more drive of an account signed in in another folder.
    /// No token is copied: the record names the same Keychain item (its id and binding), which every folder's sessions
    /// re-read under their own lock before a refresh, and a repeated refresh gets the same successor from the service
    /// for a day (spec 3.4), so folders sharing a sign-in never invalidate each other. Signing out in one folder signs
    /// out all of them. Refused unless the vault holds tokens bound to this account.
    public func share(_ account: CloudAccount, vault: any ConnectionVault) throws {
        try account.validate()
        guard account.state == .signedIn, let secrets = try? vault.load(id: account.id), secrets.binding == account.binding,
              !(secrets.oauth?.refreshToken ?? "").isEmpty else {
            throw DriveError(EACCES, "Sign in to ParaAir Cloud")
        }
        try withLock {
            try check(file(account.id), directory: false)
            if FileManager.default.fileExists(atPath: file(account.id).path) {
                guard try load(account.id).binding == account.binding else {
                    throw DriveError(EXDEV, "This saved account belongs to another ParaAir Cloud user. Sign in again to add it.")
                }
            }
            try write(account)
        }
    }

    /// Marks the record signed out first, so no process can use it, then removes and
    /// returns the stored tokens for a best-effort revoke outside the lock.
    @discardableResult
    public func signOut(_ id: String, vault: any ConnectionVault) throws -> OAuthTokens? {
        try withLock {
            var record = try load(id)
            let captured = (try? vault.load(id: id)).flatMap { $0.binding == record.binding ? $0.oauth : nil }
            record.state = .signedOut; record.updatedAt = Date()
            try write(record)
            try vault.remove(id: id)
            return captured
        }
    }

    /// Marks this folder's copy of an account signed out after it was signed out in another folder that shares its
    /// Keychain item (`share`): that sign-out removed the tokens, so this record must stop saying `.signedIn` too, or
    /// status readers (`paraair setup-status`) keep reporting the account as signed in here. Only a record with the
    /// same id and binding changes; the vault isn't touched. Returns whether this folder held such a record that was
    /// still signed in.
    @discardableResult
    public func markSignedOut(_ id: String, binding: String) throws -> Bool {
        try ConnectionStore.validateID(id)
        // Checked before the lock too: taking it creates `cloud-accounts` and its lock file, which a folder that never
        // held this account shouldn't get.
        guard FileManager.default.fileExists(atPath: file(id).path) else { return false }
        return try withLock {
            guard FileManager.default.fileExists(atPath: file(id).path) else { return false }
            var record = try load(id)
            guard record.binding == binding, record.state == .signedIn else { return false }
            record.state = .signedOut; record.updatedAt = Date()
            try write(record)
            return true
        }
    }

    /// `.signedOut` → EACCES; tokens bound to another record → EXDEV; no refresh token → EACCES.
    public func credentials(_ id: String, vault: any ConnectionVault) throws -> (CloudAccount, OAuthTokens) {
        let record = try load(id)
        guard record.state == .signedIn else { throw DriveError(EACCES, "Sign in to ParaAir Cloud") }
        let secrets = try vault.load(id: id)
        guard secrets.binding == record.binding else { throw DriveError(EXDEV, "Saved ParaAir Cloud credentials belong to a different account") }
        guard let tokens = secrets.oauth, tokens.tokenType.lowercased() == "bearer", !tokens.accessToken.isEmpty,
              !(tokens.refreshToken ?? "").isEmpty else { throw DriveError(EACCES, "Sign in to ParaAir Cloud") }
        return (record, tokens)
    }
}

/// Copies of one sign-in in other state folders (`CloudAccountStore.share`), kept in step with the folder where the
/// person signs out or back in. They share one Keychain item, so a copy left saying `.signedIn` after a sign-out (or
/// `.signedOut` after signing in again) misreports the account there and, after signing in again, blocks its drive.
public enum CloudAccountCopies {
    public struct Outcome: Equatable, Sendable {
        /// Folders whose copy changed.
        public var changed: [URL] = []
        /// Folders whose copy couldn't be updated, after one retry (its lock held past the timeout, an unreadable record).
        public var failed: [URL] = []
        public init(changed: [URL] = [], failed: [URL] = []) { self.changed = changed; self.failed = failed }
    }

    /// Marks every copy of `account` (same id and binding) in `roots` signed out; folders without one, or whose copy
    /// already says so, are left alone.
    public static func signOut(_ account: CloudAccount, in roots: [URL], retryDelay: TimeInterval = 1) -> Outcome {
        update(roots, retryDelay: retryDelay) { try CloudAccountStore(root: $0).markSignedOut(account.id, binding: account.binding) }
    }

    /// After signing in again: every copy of `account` that a sign-out marked signed out is signed in again (the
    /// vault holds the account's tokens again; `share` checks that). Other folders are left alone.
    public static func restore(_ account: CloudAccount, in roots: [URL], vault: any ConnectionVault, retryDelay: TimeInterval = 1) -> Outcome {
        var record = account
        record.state = .signedIn
        return update(roots, retryDelay: retryDelay) { root in
            let store = CloudAccountStore(root: root)
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent("cloud-accounts/\(account.id).json").path) else { return false }
            let copy = try store.load(account.id)
            guard copy.binding == account.binding, copy.state == .signedOut else { return false }
            try store.share(record, vault: vault)
            return true
        }
    }

    private static func update(_ roots: [URL], retryDelay: TimeInterval, _ body: (URL) throws -> Bool) -> Outcome {
        var outcome = Outcome(), retry: [URL] = [], seen = Set<String>()
        for root in roots.map(\.standardizedFileURL) where seen.insert(root.path).inserted {
            do { if try body(root) { outcome.changed.append(root) } } catch { retry.append(root) }
        }
        if !retry.isEmpty && retryDelay > 0 { Thread.sleep(forTimeInterval: retryDelay) }
        for root in retry {
            do { if try body(root) { outcome.changed.append(root) } } catch { outcome.failed.append(root) }
        }
        return outcome
    }
}

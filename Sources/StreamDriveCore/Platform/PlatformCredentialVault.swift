import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if os(Windows)
import WinSDK
#endif

/// Platform-native credential vault used by `CloudAccountStore.liveVault` and `ConnectionStore`.
/// - macOS: Keychain (`KeychainConnectionVault`)
/// - Windows: Windows Credential Manager (`CredReadW`/`CredWriteW`/`CredDeleteW`) with DPAPI
///   (`CryptProtectData`/`CryptUnprotectData`) overflow storage for payloads exceeding the
///   2,560-byte Credential Manager blob limit
/// - Linux: 0600 user-private JSON file under `$XDG_DATA_HOME/ParaAir/credentials/`
public enum PlatformVault {
    public static func live(service: String) -> any ConnectionVault {
        #if canImport(Security)
        return KeychainConnectionVault(service: service)
        #elseif os(Windows)
        return WindowsCredentialVault(service: service)
        #else
        return FileConnectionVault(service: service)
        #endif
    }
}

#if os(Windows)
/// Stores `ConnectionSecrets` in the Windows Credential Manager (`CRED_TYPE_GENERIC`) for the
/// current user (`CRED_PERSIST_LOCAL_MACHINE`), or encrypted with Windows DPAPI (`CryptProtectData`
/// current-user scope) when the JSON payload exceeds Windows Credential Manager's 2,560-byte cap.
public struct WindowsCredentialVault: ConnectionVault {
    private let service: String
    private let overflowDirectory: URL
    private static let maxCredentialBlobBytes = 2560
    private static let maxSecretsBytes = 131_072

    public init(service: String = "dev.streamdrive.connections",
                overflowDirectory: URL? = nil) {
        self.service = service
        self.overflowDirectory = overflowDirectory
            ?? PlatformFS.defaultStateRoot().appendingPathComponent("credentials", isDirectory: true)
    }

    private func targetName(for id: String) -> String {
        "ParaAir:\(service):\(id)"
    }

    private func overflowFile(for id: String) -> URL {
        let digest = SHA256.hash(data: Data(targetName(for: id).utf8)).map { String(format: "%02x", $0) }.joined()
        return overflowDirectory.appendingPathComponent(digest + ".dpapi")
    }

    public func load(id: String) throws -> ConnectionSecrets {
        try ConnectionStore.validateID(id)
        if let raw = readCredentialManager(target: targetName(for: id)) {
            guard raw.count <= Self.maxSecretsBytes,
                  let value = try? JSONDecoder().decode(ConnectionSecrets.self, from: raw) else {
                throw DriveError(EACCES, "Saved Windows credentials could not be decoded.")
            }
            return value
        }
        let file = overflowFile(for: id)
        if let encrypted = try? Data(contentsOf: file),
           let decrypted = dpapiUnprotect(encrypted, entropy: Data(targetName(for: id).utf8)),
           decrypted.count <= Self.maxSecretsBytes,
           let value = try? JSONDecoder().decode(ConnectionSecrets.self, from: decrypted) {
            return value
        }
        throw DriveError(EACCES, "Saved credentials are unavailable in Windows Credential Manager.")
    }

    public func save(_ secrets: ConnectionSecrets, id: String) throws {
        try ConnectionStore.validateID(id)
        let data = try JSONEncoder().encode(secrets)
        guard data.count <= Self.maxSecretsBytes else {
            throw DriveError(EINVAL, "Connection credentials exceed the permitted size")
        }
        let target = targetName(for: id)
        let overflow = overflowFile(for: id)
        if data.count <= Self.maxCredentialBlobBytes {
            try writeCredentialManager(target: target, data: data)
            PlatformFS.unlinkFile(overflow)
        } else {
            guard let encrypted = dpapiProtect(data, entropy: Data(target.utf8)) else {
                throw DriveError(EACCES, "Cannot protect credentials with Windows DPAPI")
            }
            try PlatformFS.createDirectoryHierarchy(overflowDirectory)
            try PlatformFS.atomicWrite(encrypted, to: overflow)
            _ = deleteCredentialManager(target: target)
        }
    }

    public func remove(id: String) throws {
        try ConnectionStore.validateID(id)
        let target = targetName(for: id)
        _ = deleteCredentialManager(target: target)
        PlatformFS.unlinkFile(overflowFile(for: id))
    }

    private func readCredentialManager(target: String) -> Data? {
        var wide = Array(target.utf16) + [0]
        var credPtr: PCREDENTIALW?
        let ok = wide.withUnsafeMutableBufferPointer { buf in
            CredReadW(buf.baseAddress, DWORD(CRED_TYPE_GENERIC), 0, &credPtr)
        }
        guard ok, let cred = credPtr else { return nil }
        defer { CredFree(cred) }
        guard let blob = cred.pointee.CredentialBlob, cred.pointee.CredentialBlobSize > 0 else { return nil }
        return Data(bytes: blob, count: Int(cred.pointee.CredentialBlobSize))
    }

    private func writeCredentialManager(target: String, data: Data) throws {
        var wideTarget = Array(target.utf16) + [0]
        var wideUser = Array("ParaAir".utf16) + [0]
        var bytes = [UInt8](data)
        let ok = wideTarget.withUnsafeMutableBufferPointer { targetBuf in
            wideUser.withUnsafeMutableBufferPointer { userBuf in
                bytes.withUnsafeMutableBufferPointer { blobBuf -> Bool in
                    var cred = CREDENTIALW()
                    cred.Type = DWORD(CRED_TYPE_GENERIC)
                    cred.TargetName = targetBuf.baseAddress
                    cred.UserName = userBuf.baseAddress
                    cred.CredentialBlobSize = DWORD(blobBuf.count)
                    cred.CredentialBlob = blobBuf.baseAddress
                    cred.Persist = DWORD(CRED_PERSIST_LOCAL_MACHINE)
                    return CredWriteW(&cred, 0)
                }
            }
        }
        guard ok else {
            throw DriveError(EACCES, "Cannot save credentials in Windows Credential Manager")
        }
    }

    private func deleteCredentialManager(target: String) -> Bool {
        var wide = Array(target.utf16) + [0]
        return wide.withUnsafeMutableBufferPointer { CredDeleteW($0.baseAddress, DWORD(CRED_TYPE_GENERIC), 0) }
    }

    private func dpapiProtect(_ plaintext: Data, entropy: Data) -> Data? {
        var plainBytes = [UInt8](plaintext)
        var entropyBytes = [UInt8](entropy)
        var outBlob = DATA_BLOB()
        let ok = plainBytes.withUnsafeMutableBufferPointer { pBuf in
            entropyBytes.withUnsafeMutableBufferPointer { eBuf -> Bool in
                var inBlob = DATA_BLOB(cbData: DWORD(pBuf.count), pbData: pBuf.baseAddress)
                var entBlob = DATA_BLOB(cbData: DWORD(eBuf.count), pbData: eBuf.baseAddress)
                return CryptProtectData(&inBlob, nil, &entBlob, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &outBlob)
            }
        }
        guard ok, let ptr = outBlob.pbData else { return nil }
        defer { LocalFree(ptr) }
        return Data(bytes: ptr, count: Int(outBlob.cbData))
    }

    private func dpapiUnprotect(_ ciphertext: Data, entropy: Data) -> Data? {
        var cipherBytes = [UInt8](ciphertext)
        var entropyBytes = [UInt8](entropy)
        var outBlob = DATA_BLOB()
        let ok = cipherBytes.withUnsafeMutableBufferPointer { cBuf in
            entropyBytes.withUnsafeMutableBufferPointer { eBuf -> Bool in
                var inBlob = DATA_BLOB(cbData: DWORD(cBuf.count), pbData: cBuf.baseAddress)
                var entBlob = DATA_BLOB(cbData: DWORD(eBuf.count), pbData: eBuf.baseAddress)
                return CryptUnprotectData(&inBlob, nil, &entBlob, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &outBlob)
            }
        }
        guard ok, let ptr = outBlob.pbData else { return nil }
        defer { LocalFree(ptr) }
        return Data(bytes: ptr, count: Int(outBlob.cbData))
    }
}
#endif

/// File-backed 0600 credential vault used on headless Linux hosts (and usable in cross-platform tests).
public struct FileConnectionVault: ConnectionVault {
    private let service: String
    private let directory: URL
    private static let maxSecretsBytes = 131_072

    public init(service: String = "dev.streamdrive.connections", directory: URL? = nil) {
        self.service = service
        self.directory = directory ?? PlatformFS.defaultStateRoot().appendingPathComponent("credentials", isDirectory: true)
    }

    private func fileURL(for id: String) -> URL {
        let digest = SHA256.hash(data: Data("\(service)\0\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    public func load(id: String) throws -> ConnectionSecrets {
        try ConnectionStore.validateID(id)
        let file = fileURL(for: id)
        guard let info = try PlatformFS.lstatInfo(file), info.isRegular, info.size <= Int64(Self.maxSecretsBytes),
              let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(ConnectionSecrets.self, from: data) else {
            throw DriveError(EACCES, "Saved credentials are unavailable")
        }
        return value
    }

    public func save(_ secrets: ConnectionSecrets, id: String) throws {
        try ConnectionStore.validateID(id)
        let data = try JSONEncoder().encode(secrets)
        guard data.count <= Self.maxSecretsBytes else {
            throw DriveError(EINVAL, "Connection credentials exceed the permitted size")
        }
        try PlatformFS.createDirectoryHierarchy(directory)
        let file = fileURL(for: id)
        try PlatformFS.atomicWrite(data, to: file)
        try PlatformFS.setPrivatePermissions(file, mode: 0o600)
    }

    public func remove(id: String) throws {
        try ConnectionStore.validateID(id)
        PlatformFS.unlinkFile(fileURL(for: id))
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

public enum NodeKind: String, Codable, Sendable { case file, directory }

public struct FileEntry: Codable, Equatable, Sendable {
    public var id: UInt64
    public var path: String
    public var kind: NodeKind
    public var size: Int64
    public var modifiedNanoseconds: Int64
    /// Optional for compatibility with existing caches and older native libraries.
    public var accessedNanoseconds: Int64?
    public var version: String
    public var mode: UInt32
    public var name: String {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return "/" }
        return String(path[path.index(after: slash)...])
    }
    public init(id: UInt64, path: String, kind: NodeKind, size: Int64, modifiedNanoseconds: Int64, version: String, mode: UInt32 = 0o644, accessedNanoseconds: Int64? = nil) {
        self.id = id; self.path = path; self.kind = kind; self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds; self.version = version; self.mode = mode
        self.accessedNanoseconds = accessedNanoseconds
    }
}

public struct WriteExtent: Codable, Sendable {
    public var offset: Int64
    public var length: Int64
    public var blobURL: URL
    public init(offset: Int64, length: Int64, blobURL: URL) {
        self.offset = offset; self.length = length; self.blobURL = blobURL
    }
}

public struct FileCommit: Codable, Sendable {
    public var transactionID: String
    public var path: String
    public var expectedVersion: String?
    public var finalSize: Int64
    /// Truncate the cloned base to this size before extending to finalSize.
    /// This prevents data resurrection after truncate followed by extension.
    public var baseVisibleSize: Int64
    public var mode: UInt32
    public var extents: [WriteExtent]
    public init(transactionID: String, path: String, expectedVersion: String?, finalSize: Int64, baseVisibleSize: Int64? = nil, mode: UInt32 = 0o644, extents: [WriteExtent]) {
        self.transactionID = transactionID; self.path = path; self.expectedVersion = expectedVersion
        self.finalSize = finalSize; self.baseVisibleSize = baseVisibleSize ?? finalSize; self.mode = mode; self.extents = extents
    }
}

public struct TransferMetrics: Codable, Sendable {
    public var objectReadBytes: Int64
    public var objectGetRequests: Int64
    public init(objectReadBytes: Int64 = 0, objectGetRequests: Int64 = 0) {
        self.objectReadBytes = objectReadBytes; self.objectGetRequests = objectGetRequests
    }
}

/// Outcome of a failed commit attempt. Defaults to `.ambiguous`, the only value
/// that never permits reusing or rotating a transaction identity unsafely.
/// - attemptNotDispatched: nothing that could publish reached the storage service.
/// - transactionAbsent: the transaction is not published and never can be.
public enum CommitDisposition: String, Codable, Sendable { case ambiguous, attemptNotDispatched, transactionAbsent }

/// Answer from the backend's commit fence about one transaction identity.
public enum CommitStatus: Equatable, Sendable { case applied(FileEntry), absent, unknown }

public struct VolumeCapacity: Equatable, Sendable {
    public var totalBytes: Int64
    public var availableBytes: Int64
    public init(totalBytes: Int64, availableBytes: Int64) { self.totalBytes = totalBytes; self.availableBytes = availableBytes }
}

/// The sole transport boundary. Reads are bounded ranges; commits must stage then
/// atomically replace under a cooperative volume lock and reject stale versions.
/// transactionID identifies an acknowledged commit after a client crash.
public protocol StorageBackend: AnyObject {
    func stat(_ path: String) throws -> FileEntry
    func list(_ path: String) throws -> [FileEntry]
    func read(_ path: String, offset: Int64, length: Int) throws -> Data
    func readSnapshot(_ path: String, version: String, offset: Int64, length: Int) throws -> Data
    func commit(_ commit: FileCommit) throws -> FileEntry
    func createDirectory(_ path: String) throws -> FileEntry
    func move(_ source: String, to destination: String) throws
    /// `move`, returning the entry now at `destination` when storage gives it with its answer (ParaAir Cloud does), so
    /// nothing asks for it again; nil otherwise. Wrappers forward it.
    func moveReturningEntry(_ source: String, to destination: String) throws -> FileEntry?
    func remove(_ path: String, directory: Bool) throws
    func close() throws
    func transferMetrics() throws -> TransferMetrics?
    /// Resolves a sealed transaction under the backend's commit fence; never uploads.
    /// `.applied` when this transaction is published; `.absent` when it is not and can
    /// never be published later. Throws ESTALE when neither the receipt nor
    /// `expectedVersion` is current.
    func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus
    /// Quota-style volume size, or nil when the backend cannot report one.
    func capacity() throws -> VolumeCapacity?
    /// Uploads a backup of a file index that exists only on this Mac into the storage it
    /// describes, and returns the backup's key. Nil when the index is not local, so there
    /// is nothing to back up. `previous` is the last backup's key, for storage that cannot
    /// list its backups to rotate them.
    func backupIndex(replacing previous: String?) throws -> String?
    /// Whether another Mac owns this drive, as storage last saw it, or, with `refresh`, as
    /// its record says now. Never opens a connection. Nil when storage has no owners or
    /// isn't connected.
    func ownership(refresh: Bool) throws -> StorageOwnership?
    /// What a shared drive offers several Macs editing it (ParaAir Cloud): its change feed and conflict-copy records.
    /// Nil for storage without them.
    func collaboration() throws -> DriveCollaboration?
    /// Stops an upload of `transactionID` in flight, and refuses new attempts of it (ECANCELED, not dispatched) until
    /// called again with `cancelled: false`. For deleting a file whose change was never published: the change is dropped
    /// instead of uploaded. Never opens a connection; storage that can't stop an upload ignores it.
    func cancelCommit(transactionID: String, cancelled: Bool)
    /// Whether storage refuses this version of ParaAir until it is updated (ParaAir Cloud's 426 `client_too_old`), as
    /// it last answered. Never opens a connection.
    func updateRequired() -> Bool
}

/// Shared-editing services of a drive's storage, beyond files (cloud README: "Change feed", "Conflict copies").
public protocol DriveCollaboration: AnyObject {
    /// The drive's change feed after `since` (nil: none, and the cursor to follow from).
    func changes(since: Int64?, limit: Int) throws -> ParaAirCloudChangePage
    /// Records where a conflict copy came from, so other Macs can tell.
    func recordConflictCopy(_ record: ParaAirCloudConflictRecord) throws
    /// The record of the conflict copy at `path`, or nil when it isn't one.
    func conflictCopy(at path: String) throws -> ParaAirCloudConflictRecord?
    /// A connection that tells of each new change's cursor as it commits (ParaAirCloudChangeStream), not started yet; nil
    /// when the storage can't push.
    func changeStream(_ handler: @escaping @Sendable (ParaAirCloudChangeStream.Event) -> Void) throws -> ParaAirCloudChangeStream?
}

public extension DriveCollaboration {
    func changeStream(_ handler: @escaping @Sendable (ParaAirCloudChangeStream.Event) -> Void) throws -> ParaAirCloudChangeStream? { nil }
}

/// One Mac writes a drive at a time; a Mac that recovered the drive owns it.
public struct StorageOwnership: Sendable, Equatable {
    public var ownedElsewhere: Bool
    public var ownerName: String?
    public init(ownedElsewhere: Bool, ownerName: String? = nil) { self.ownedElsewhere = ownedElsewhere; self.ownerName = ownerName }
}

public extension StorageBackend {
    func close() throws {}
    func moveReturningEntry(_ source: String, to destination: String) throws -> FileEntry? { try move(source, to: destination); return nil }
    func transferMetrics() throws -> TransferMetrics? { nil }
    func readSnapshot(_ path: String, version: String, offset: Int64, length: Int) throws -> Data {
        guard try stat(path).version == version else { throw DriveError(ESTALE, "File changed before range read") }
        let bytes = try read(path, offset: offset, length: length)
        guard try stat(path).version == version else { throw DriveError(ESTALE, "File changed during range read") }
        return bytes
    }
    func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus { .unknown }
    func cancelCommit(transactionID: String, cancelled: Bool) {}
    func updateRequired() -> Bool { false }
    func capacity() throws -> VolumeCapacity? { nil }
    func backupIndex(replacing previous: String?) throws -> String? { nil }
    func ownership(refresh: Bool) throws -> StorageOwnership? { nil }
    func collaboration() throws -> DriveCollaboration? { nil }
}

public struct DriveError: Error, LocalizedError, Sendable {
    public let code: Int32
    public let message: String
    /// Only meaningful for errors thrown by `commit`.
    public let disposition: CommitDisposition
    /// EAGAIN because the service throttles this person (ParaAir Cloud's 429 `rate_limited`), not one busy chunk or a
    /// local condition: the engine pauses background uploads of the account (ChangeBudget).
    public let rateLimited: Bool
    /// With `rateLimited`: how long the service asked to wait (Retry-After), when it said.
    public let retryAfterSeconds: Int?
    public init(_ code: Int32, _ message: String, disposition: CommitDisposition = .ambiguous,
                rateLimited: Bool = false, retryAfterSeconds: Int? = nil) {
        self.code = code; self.message = message; self.disposition = disposition
        self.rateLimited = rateLimited; self.retryAfterSeconds = retryAfterSeconds
    }
    public func with(_ disposition: CommitDisposition) -> DriveError {
        DriveError(code, message, disposition: disposition, rateLimited: rateLimited, retryAfterSeconds: retryAfterSeconds)
    }
    public var errorDescription: String? { message }
}

/// Rejects traversal, NULs, reserved internals and alternate spellings of a path.
public func canonicalPath(_ value: String) throws -> String {
    guard value.hasPrefix("/"), !value.contains("\0") else { throw DriveError(22, "Expected an absolute drive path") }
    let parts = value.split(separator: "/", omittingEmptySubsequences: true)
    guard !parts.contains(".."), !parts.contains("."), parts.first != ".streamdrive" else {
        throw DriveError(13, "Reserved or escaping drive path")
    }
    return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
}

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

public struct UploadRecord: Codable, Sendable {
    public var transactionID: String
    public var path: String
    public var logicalSize: Int64
    public var pendingBytes: Int64
    public var state: String
    public var lastError: String?
    public var lastErrno: Int32?
    /// Failed upload attempts since the file's pending change began; reset only when it publishes.
    public var failures = 0
    /// Wall-clock nanoseconds of the first failure in the current run of failures.
    public var failingSinceNanoseconds: Int64?
    /// Wall-clock nanoseconds of the oldest change waiting in this file, and of the latest.
    public var pendingSinceNanoseconds: Int64?
    public var modifiedNanoseconds: Int64?
    public init(transactionID: String, path: String, logicalSize: Int64, pendingBytes: Int64, state: String, lastError: String?,
                lastErrno: Int32?, failures: Int = 0, failingSinceNanoseconds: Int64? = nil, pendingSinceNanoseconds: Int64? = nil,
                modifiedNanoseconds: Int64? = nil) {
        self.transactionID = transactionID; self.path = path; self.logicalSize = logicalSize; self.pendingBytes = pendingBytes
        self.state = state; self.lastError = lastError; self.lastErrno = lastErrno; self.failures = failures
        self.failingSinceNanoseconds = failingSinceNanoseconds; self.pendingSinceNanoseconds = pendingSinceNanoseconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

/// Where a conflict copy came from (Engine.conflictCopyInfo): the file it was saved beside (`original`), the version
/// this Mac's change was based on (`baseVersion`, nil for a file new on this Mac) and the version in storage it lost to
/// (`theirsVersion`, nil when unknown or deleted). `source` is "this-mac" for a copy saved here, "service" for the record
/// another Mac sent to storage, which also names its `author`.
public struct ConflictCopyInfo: Codable, Equatable, Sendable {
    public var path: String
    public var original: String
    public var baseVersion: String?
    public var theirsVersion: String?
    public var createdAt: String?
    public var author: ParaAirCloudAuthor?
    public var source: String
    public init(path: String, original: String, baseVersion: String?, theirsVersion: String?, createdAt: String?,
                author: ParaAirCloudAuthor? = nil, source: String) {
        self.path = path; self.original = original; self.baseVersion = baseVersion; self.theirsVersion = theirsVersion
        self.createdAt = createdAt; self.author = author; self.source = source
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path); try container.encode(original, forKey: .original)
        try container.encode(baseVersion, forKey: .baseVersion); try container.encode(theirsVersion, forKey: .theirsVersion)
        try container.encode(createdAt, forKey: .createdAt); try container.encodeIfPresent(author, forKey: .author)
        try container.encode(source, forKey: .source)
    }
}

/// What one pass over a drive's change feed found (Engine.followChanges): the changes, the folders whose listings
/// changed (to refresh in Finder), whether the feed was reset (everything may have changed) and the cursor reached.
public struct RemoteChangeBatch: Sendable {
    public var changes: [ParaAirCloudChange]
    public var folders: [String]
    public var reset: Bool
    public var cursor: Int64
    /// The feed had more after `cursor` than one pass reads (maxPages): follow again soon.
    public var more = false
}

/// Sequential prefetch window; `maxBlocks == 0` disables readahead.
public struct ReadaheadPolicy: Sendable, Equatable {
    public var maxBlocks: Int
    public var maxConcurrent: Int
    public init(maxBlocks: Int, maxConcurrent: Int) { self.maxBlocks = maxBlocks; self.maxConcurrent = maxConcurrent }
    public static let disabled = ReadaheadPolicy(maxBlocks: 0, maxConcurrent: 0)
    /// 16 blocks (64 MiB of 4 MiB chunks) ahead, 6 fetches at once. With 2 at once a reader far from storage got about
    /// 10 MiB/s whatever its line allowed: each chunk fetch costs a round trip to storage (docs/speed.md, 2026-12-16).
    public static let standard = ReadaheadPolicy(maxBlocks: 16, maxConcurrent: 6)
}

/// Prefetch of the next small files of a folder that an app reads file by file in name order (grep -r, cp -r, an agent
/// reading a project): each cold small file otherwise costs two round trips one after the other (its manifest, then its
/// chunk). Browsing or listing a folder fetches nothing; only reading two neighbouring files of its listing one after the
/// other, in name order, starts it. `maxFiles == 0` disables it.
public struct FolderReadaheadPolicy: Sendable, Equatable {
    /// The most files fetched ahead of the reader.
    public var maxFiles: Int
    /// Fetches at once.
    public var maxConcurrent: Int
    /// Only files at most this size (and at most one block) are fetched ahead.
    public var maxFileBytes: Int64
    public init(maxFiles: Int, maxConcurrent: Int, maxFileBytes: Int64) {
        self.maxFiles = maxFiles; self.maxConcurrent = maxConcurrent; self.maxFileBytes = maxFileBytes
    }
    public static let disabled = FolderReadaheadPolicy(maxFiles: 0, maxConcurrent: 0, maxFileBytes: 0)
    public static let standard = FolderReadaheadPolicy(maxFiles: 32, maxConcurrent: 6, maxFileBytes: 1_048_576)
}

/// Per-backend engine behaviour. `.byo` matches the engine's historical defaults.
public struct EngineTuning: Sendable, Equatable {
    public var readahead: ReadaheadPolicy
    public var metadataLifetimeNanoseconds: Int64
    /// How long a folder listing from storage answers `list` again without asking storage, and answers that a name it
    /// lacks is absent. Zero: always ask. Every change this Mac makes updates or drops the listings it touches, and every
    /// change the change feed names (applyRemoteChanges) drops saved listings at once, so this is only a safety net for
    /// changes no feed reported.
    public var listingLifetimeNanoseconds: Int64
    /// How many small changes a pass that uploads side by side (UploadPolicy.uploadsSideBySide) sends at once.
    public var uploadLanes: Int
    /// The storage changes a minute (a file's upload counts two, its reserve and its commit; a mkdir, rename or removal
    /// one) up to which such a pass starts uploads; nil: no limit. What every process on this computer sent in the last
    /// minute for the same account counts (ChangeBudget: the app, the file system extension and the command-line tool,
    /// on every drive of that account); other computers' changes can't be seen here.
    public var changesPerMinute: Int?
    /// Prefetch of the next small files of a folder read file by file.
    public var folderReadahead: FolderReadaheadPolicy
    /// Holds names made on this Mac to ParaAir Cloud's path rules (Engine.validateServicePath): a whole path of at most
    /// 1,024 bytes, and a new name that doesn't start with a combining mark. Other storage has its own rules.
    public var serviceNameRules: Bool
    /// How long a recorded absence, or a saved listing that lacks a name, answers "no such file" without asking
    /// storage while no change feed is known to be followed live (Engine.noteChangeFeedLive). Another device's new file
    /// then shows up at the next lookup after this, not after the metadata lifetime. Long enough to cover a lookup just
    /// before a create.
    public var unfollowedAbsenceLifetimeNanoseconds: Int64
    public init(readahead: ReadaheadPolicy = .disabled, metadataLifetimeNanoseconds: Int64 = 1_000_000_000,
                listingLifetimeNanoseconds: Int64 = 0, uploadLanes: Int = 1, changesPerMinute: Int? = nil,
                folderReadahead: FolderReadaheadPolicy = .disabled, serviceNameRules: Bool = false,
                unfollowedAbsenceLifetimeNanoseconds: Int64 = 2_000_000_000) {
        self.readahead = readahead; self.metadataLifetimeNanoseconds = metadataLifetimeNanoseconds
        self.listingLifetimeNanoseconds = listingLifetimeNanoseconds
        self.uploadLanes = uploadLanes; self.changesPerMinute = changesPerMinute
        self.folderReadahead = folderReadahead; self.serviceNameRules = serviceNameRules
        self.unfollowedAbsenceLifetimeNanoseconds = unfollowedAbsenceLifetimeNanoseconds
    }
    public static let byo = EngineTuning()
    /// ParaAir Cloud has a change feed the app follows (when the drive's change stream says a change committed; while the
    /// stream is down, FeedPollSchedule: every 3 s while changes arrive, up to a minute apart when quiet), and it drops
    /// what it names at once, so listings and file details are reused for 2 minutes:
    /// a folder an app keeps re-reading costs storage a request every 2 minutes, not every few seconds. The lifetime
    /// only bounds how stale a listing can get if the feed stops (the app quit, the network is down). Absences are
    /// trusted that long only while the app's change stream is up (noteChangeFeedLive); otherwise for 2 s, so a file
    /// another device made is found at the next lookup and a create here doesn't land in a conflict. Both lifetimes
    /// match: a reused listing doesn't refresh its files' details, and a shorter detail lifetime would send every stat
    /// of a walk to storage.
    ///
    /// Background uploads of small files go four at a time: one at a time, a file's reserve, chunk and commit requests
    /// left about 0.4 files a second end to end (2026-11-28). ParaAir Cloud takes 600 changes a minute from each person,
    /// across their devices (429 `rate_limited` past it). Background passes of every drive and process of one account
    /// on this Mac share one budget of 480 (ChangeBudget), leaving the rest for what someone does at once and for the
    /// person's other devices, which this Mac can't count.
    ///
    /// A folder read file by file fetches up to 32 small files ahead, 6 at a time (2 of the client's 8 connections per host
    /// stay free for the reader): one at a time, 300 files of 4 KiB took
    /// 266 s on a second Mac (two requests each, 2026-12-01), against 160 s for FlashDrive.
    public static let paraairCloud = EngineTuning(readahead: .standard, metadataLifetimeNanoseconds: 120_000_000_000,
                                                  listingLifetimeNanoseconds: 120_000_000_000, uploadLanes: 4, changesPerMinute: 480,
                                                  folderReadahead: .standard, serviceNameRules: true)
}

/// Which pending files one flush may publish. `.background` uploads only files that
/// are closed and idle, or every file once the journal is under pressure, and
/// honours each file's retry backoff. `.immediate` publishes everything now.
/// `.sync` publishes every file now except one whose last upload failed and whose retry isn't due.
public struct UploadPolicy: Sendable, Equatable {
    public var closedIdleNanoseconds: Int64
    public var openIdleNanoseconds: Int64
    /// Journal use, as a fraction of its limit, at which recent and open files upload too.
    public var pressureFraction: Double
    public var respectsBackoff: Bool
    /// While storage looks unreachable, upload nothing until a probe (at most every 15 s) reaches it. Defaults to
    /// `respectsBackoff`.
    public var waitsWhileOffline: Bool
    /// Small changes upload side by side (EngineTuning.uploadLanes at once), within the drive's change budget
    /// (EngineTuning.changesPerMinute), unless the journal is under pressure. Explicit `.immediate` flushes still go
    /// one file at a time without waiting on backoff or the per-minute budget.
    public var uploadsSideBySide: Bool
    /// When `uploadsSideBySide` reaches `EngineTuning.changesPerMinute`, wait for older changes to leave the budget
    /// window so a single call drains all eligible files instead of stopping early for a later timer pass.
    public var waitsForChangeBudget: Bool
    public init(closedIdleNanoseconds: Int64, openIdleNanoseconds: Int64, pressureFraction: Double, respectsBackoff: Bool,
                waitsWhileOffline: Bool? = nil, uploadsSideBySide: Bool = false, waitsForChangeBudget: Bool = false) {
        self.closedIdleNanoseconds = closedIdleNanoseconds; self.openIdleNanoseconds = openIdleNanoseconds
        self.pressureFraction = pressureFraction; self.respectsBackoff = respectsBackoff
        self.waitsWhileOffline = waitsWhileOffline ?? respectsBackoff
        self.uploadsSideBySide = uploadsSideBySide
        self.waitsForChangeBudget = waitsForChangeBudget
    }
    public static let immediate = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 0, respectsBackoff: false)
    public static let background = UploadPolicy(closedIdleNanoseconds: 2_000_000_000, openIdleNanoseconds: 30_000_000_000,
                                               pressureFraction: 0.5, respectsBackoff: true, uploadsSideBySide: true)
    /// For a volume sync (FSKit `synchronize`), which macOS also sends on its own every so often: a file whose uploads keep
    /// failing waits for its retry instead of being sent again on every sync. Everything else uploads now, side by side
    /// when not under journal pressure, pacing within the drive's change budget until drained.
    public static let sync = UploadPolicy(closedIdleNanoseconds: 0, openIdleNanoseconds: 0, pressureFraction: 0.5, respectsBackoff: true,
                                          waitsWhileOffline: false, uploadsSideBySide: true, waitsForChangeBudget: true)
}

/// When a drive whose index lives only on this Mac backs that index up into its own
/// storage: once changes have been quiet for a while, or soon after the first change
/// when they keep coming, and never sooner than `minIntervalNanoseconds` after the last
/// backup. The hour matches JuiceFS's default, which its rotation (every dump of the
/// last two days is kept) assumes. Failures retry after `retryNanoseconds`, doubling to
/// an hour; an index too large for its storage (EFBIG) retries after a day.
public struct IndexBackupPolicy: Sendable, Equatable {
    public var quietNanoseconds: Int64
    public var maxDelayNanoseconds: Int64
    public var minIntervalNanoseconds: Int64
    public var retryNanoseconds: Int64
    public init(quietNanoseconds: Int64, maxDelayNanoseconds: Int64, minIntervalNanoseconds: Int64, retryNanoseconds: Int64) {
        self.quietNanoseconds = quietNanoseconds; self.maxDelayNanoseconds = maxDelayNanoseconds
        self.minIntervalNanoseconds = minIntervalNanoseconds; self.retryNanoseconds = retryNanoseconds
    }
    public static let standard = IndexBackupPolicy(quietNanoseconds: 120_000_000_000, maxDelayNanoseconds: 900_000_000_000,
                                                   minIntervalNanoseconds: 3_600_000_000_000, retryNanoseconds: 300_000_000_000)
    public static let immediate = IndexBackupPolicy(quietNanoseconds: 0, maxDelayNanoseconds: 0, minIntervalNanoseconds: 0, retryNanoseconds: 0)
}

/// Another Mac recovered this drive and owns it now: this Mac reads it but refuses new
/// changes, because they could never upload.
public struct OwnedElsewhere: Codable, Sendable, Equatable {
    public var ownerName: String?
    /// Wall-clock nanoseconds when this Mac learned it.
    public var seenNanoseconds: Int64
}

/// The last index backup of a drive whose index lives only on this Mac.
public struct IndexBackupStatus: Codable, Sendable, Equatable {
    /// Wall-clock nanoseconds of the last successful backup.
    public var lastBackupNanoseconds: Int64?
    /// Set while changes that reached storage are not in a backup yet.
    public var pendingSinceNanoseconds: Int64?
    public var lastError: String?
    public var lastErrno: Int32?
    public init(lastBackupNanoseconds: Int64? = nil, pendingSinceNanoseconds: Int64? = nil, lastError: String? = nil, lastErrno: Int32? = nil) {
        self.lastBackupNanoseconds = lastBackupNanoseconds; self.pendingSinceNanoseconds = pendingSinceNanoseconds
        self.lastError = lastError; self.lastErrno = lastErrno
    }
}

public struct PinStatus: Codable, Sendable {
    public var path: String
    public var complete: Bool
    public var fileCount: Int
    public var lastError: String?
}

public struct DriveStatus: Codable, Sendable {
    public var cacheBytes: Int64
    public var pinnedBytes: Int64
    public var pendingWriteBytes: Int64
    public var stateBytes: Int64
    public var totalAllocatedBytes: Int64
    public var cacheLimitBytes: Int64
    public var maxJournalBytes: Int64
    public var minFreeBytes: Int64
    public var availableBytes: Int64
    public var pendingUploads: Int
    public var conflictedUploads: Int
    public var pins: [PinStatus]
    public var offline: Bool
    /// Cumulative object payload bytes/GETs observed by this client state.
    /// Excludes metadata traffic and transport overhead; not a NIC counter.
    public var objectReadBytes: Int64
    public var objectGetRequests: Int64
    /// Nil for drives whose index is not on this Mac (ParaAir Cloud, local folders).
    public var indexBackup: IndexBackupStatus? = nil
    /// Set once another Mac owns the drive.
    public var ownedElsewhere: OwnedElsewhere? = nil
    /// Files whose uploads keep failing (UploadFailurePolicy.standard).
    public var failingUploads: UploadFailureSummary? = nil
}

private struct Segment: Codable { var offset: Int64; var length: Int64; var blob: String }
private struct Journal: Codable {
    var transactionID: String
    var path: String
    var base: FileEntry?
    var size: Int64
    var baseVisibleSize: Int64
    var modified: Int64
    var id: UInt64
    var mode: UInt32
    var segments: [Segment]
    var accessed: Int64? = nil
    // Once a transaction has reached the backend, its identity and contents
    // must stay fixed until its outcome is reconciled after an ambiguous error.
    var sealed: Bool = false
    var state: String = "pending"
    var lastError: String?
    var lastErrno: Int32?
    // Optional so older binaries' journals decode; they drop these on re-encode,
    // and nil reads as the safe value. nil means "may have applied".
    var mayHaveApplied: Bool? = nil
    var failures: Int? = nil
    /// Wall-clock nanoseconds before which background flushes skip this file.
    var nextAttemptAt: Int64? = nil
    /// Wall-clock nanoseconds of the first change, and of the first failure in the current
    /// run of failed uploads. Nil in journals written before they were recorded.
    var createdAt: Int64? = nil
    var failingSince: Int64? = nil
    /// Changes written while the sealed contents upload, so writers never wait for an upload: they sit on top of the
    /// sealed view, of which the first `visible` bytes stay. Once the upload settles they become the next journal
    /// (published) or fold back in (not in flight any more). Nil without any; older binaries decode it as nil.
    var tail: Tail? = nil
    var allSegments: [Segment] { segments + (tail?.segments ?? []) }
    var pendingLength: Int64 { allSegments.reduce(0) { $0 + $1.length } }
    /// What reads, listings and stat see: the sealed view with the tail on top.
    var effective: Journal { var view = self; view.foldTail(); return view }
    mutating func foldTail() {
        guard let tail else { return }
        segments = Self.clip(segments, to: tail.visible) + tail.segments
        size = tail.size; baseVisibleSize = min(baseVisibleSize, tail.visible); modified = tail.modified
        self.tail = nil
    }
    /// The tail as a journal a writer can change like any other: its segments over the whole sealed view.
    var tailView: Journal {
        var view = self
        view.segments = tail?.segments ?? []; view.size = tail?.size ?? effective.size
        view.baseVisibleSize = tail?.visible ?? size; view.modified = tail?.modified ?? modified; view.tail = nil
        return view
    }
    static func clip(_ segments: [Segment], to size: Int64) -> [Segment] {
        segments.compactMap { segment in
            guard segment.offset < size else { return nil }
            var clipped = segment; clipped.length = min(clipped.length, size - segment.offset); return clipped
        }
    }
    var entry: FileEntry {
        FileEntry(id: id, path: path, kind: .file, size: size, modifiedNanoseconds: modified,
                  version: "local:" + transactionID + ":" + String(modified), mode: mode,
                  accessedNanoseconds: accessed ?? base?.accessedNanoseconds ?? base?.modifiedNanoseconds ?? modified)
    }
}
private struct Tail: Codable {
    var segments: [Segment]
    var size: Int64
    var visible: Int64
    var modified: Int64
}
private struct Block: Codable {
    var key: String
    var path: String
    var version: String
    var offset: Int64
    var length: Int
    var accessed: Int64
}
private struct Metadata: Codable {
    var entry: FileEntry; var verified: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case entry, verified, seq }
    init(entry: FileEntry, verified: Int64, seq: UInt64 = 0) { self.entry = entry; self.verified = verified; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entry = try c.decode(FileEntry.self, forKey: .entry)
        verified = try c.decode(Int64.self, forKey: .verified)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// Monotonic cross-process sequence counter for namespace and feed invalidations, stored as ("feed", "seq").
private struct NamespaceSequence: Codable { var seq: UInt64 }
/// A path storage doesn't have, stored as ("absent", path): when that was confirmed (wall-clock nanoseconds), by a stat
/// storage answered ENOENT (the start of that request) or by this Mac's own delete or rename away. For the metadata
/// lifetime it answers ENOENT without storage, until this Mac creates or moves something there or the change feed names it.
private struct Absence: Codable {
    var verified: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case verified, seq }
    init(verified: Int64, seq: UInt64 = 0) { self.verified = verified; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        verified = try c.decode(Int64.self, forKey: .verified)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// When this Mac last changed the namespace at a path (created, published, renamed to or from, removed), stored as
/// ("nschange", path), and when it last changed a folder's listing, stored as ("lschange", folder): wall-clock
/// nanoseconds for pruning plus monotonic `seq` for exact ordering across clock skew. Kept 10 minutes.
private struct NamespaceChange: Codable {
    var path: String; var at: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case path, at, seq }
    init(path: String, at: Int64, seq: UInt64 = 0) { self.path = path; self.at = at; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        at = try c.decode(Int64.self, forKey: .at)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// A rename, removal or mkdir in flight in storage, stored as ("nsbusy", id) while its request runs outside the state
/// lock: the paths it changes (with everything beneath them) and the process running it. Until it ends, a write, create
/// or namespace change there waits, in every process on the drive's state, as each of them waited for the state lock
/// before; everything else goes on. A fence whose process is gone, or older than 10 minutes, no longer counts.
private struct NamespaceFence: Codable { var id: String; var paths: [String]; var pid: Int32; var at: Int64 }
/// Thrown under the state lock when a fence covers the path; the caller waits outside the lock and tries again (unfenced).
/// `paths` are what to watch meanwhile (with whether anything beneath counts): the caller retries once no fence covers
/// them, checking only the state database, never storage. Empty: retry at once.
private struct Fenced: Error {
    var paths: [(path: String, beneath: Bool)] = []
    init(_ paths: [(path: String, beneath: Bool)] = []) { self.paths = paths }
    init(_ path: String, beneath: Bool = false) { paths = [(path, beneath)] }
}
/// When a saved folder listing ("listing") was fetched: the start of the request that returned it.
private struct ListingStamp: Codable {
    var verified: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case verified, seq }
    init(verified: Int64, seq: UInt64 = 0) { self.verified = verified; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        verified = try c.decode(Int64.self, forKey: .verified)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// A file or folder the change feed (or a change made outside the mount) named, kept until the mounted drive's
/// extension takes it (takeRemoteChanges) and drops the kernel's caches for it. Older than 10 minutes, it is pruned.
private struct RemoteChangedPath: Codable { var path: String; var at: Int64 }
/// A folder gone from storage that the kernel may still show on this Mac: the app records it, then removes it through
/// the mount, and the drive's extension answers that removal without touching storage (purgeRequested).
private struct PurgeRequest: Codable { var path: String; var at: Int64 }
/// A conflict copy this Mac saved (keepMine), stored as ("conflictcopy", copy path): the file it was saved beside, the
/// version this Mac's change was based on and the version in storage it lost to. Once the copy is uploaded it is sent
/// to storage that keeps such records (`settled` then), so other Macs can answer conflictCopyInfo too.
private struct ConflictCopyRecord: Codable {
    var path: String
    var original: String
    var baseVersion: String?
    var theirsVersion: String?
    /// Wall-clock nanoseconds.
    var createdAt: Int64
    var settled: Bool
    var attempts: Int
    var nextAttemptAt: Int64?
}
/// Where a follower of the change feed stopped, stored as ("feed", consumer).
private struct FeedCursor: Codable { var cursor: Int64 }
/// A follower of the change feed hears of changes within about a second (its change stream is up and its last read of
/// the feed succeeded), stored as ("feed", "live") from `at` (wall-clock nanoseconds) for `lifetime`, renewed while it
/// stays so (Engine.noteChangeFeedLive). Shared by every process on the drive's state.
private struct FeedLease: Codable { var at: Int64; var lifetime: Int64 }
/// When changes made elsewhere were last applied (applyRemoteChanges), stored as ("feed", "invalidated"): wall-clock
/// nanoseconds. It is shared by every process on the drive's state (the app follows the feed, the extension serves
/// the mount), so a stat or listing any of them began earlier doesn't record what it fetched.
private struct RemoteInvalidation: Codable {
    var at: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case at, seq }
    init(at: Int64, seq: UInt64 = 0) { self.at = at; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Int64.self, forKey: .at)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// When saved listings were last dropped (invalidateListings), stored as ("feed", "listings"): wall-clock nanoseconds,
/// shared like RemoteInvalidation. A listing a request began earlier, in any process on the drive's state, may predate
/// the change that dropped them, so it isn't saved.
private struct ListingsDropped: Codable {
    var at: Int64; var seq: UInt64 = 0
    enum CodingKeys: String, CodingKey { case at, seq }
    init(at: Int64, seq: UInt64 = 0) { self.at = at; self.seq = seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Int64.self, forKey: .at)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }
}
/// When the mounted drive's extension last dropped the kernel's caches for a folder's changes, stored as
/// ("refreshed", folder): wall-clock nanoseconds (noteFolderRefreshed).
private struct FolderRefresh: Codable { var at: Int64 }
/// Stored as record ("index", "backup"). `notNeeded` once storage reports that the
/// index is not local, so no further changes are tracked.
private struct IndexBackupState: Codable {
    var changedAt: Int64?
    var firstChangeAt: Int64?
    var lastBackupAt: Int64?
    var lastAttemptAt: Int64?
    var lastKey: String?
    var lastError: String?
    var lastErrno: Int32?
    var failures = 0
    var notNeeded = false
}

/// One in-progress block fetch. Readers of the same block wait for it instead of
/// fetching again. It stays registered until the fetched block is published, so
/// a reader arriving later finds the block in the cache.
private final class BlockFlight: @unchecked Sendable {
    let isPrefetch: Bool
    private let group = DispatchGroup()
    private var outcome: Result<Data, Error>?
    init(isPrefetch: Bool) { self.isPrefetch = isPrefetch; group.enter() }
    func finish(_ result: Result<Data, Error>) { outcome = result; group.leave() }
    func wait() -> Result<Data, Error> { group.wait(); return outcome! }
}

/// Sequential-read detection for one path.
private struct ReadStream {
    /// Offset just past the previous read; the next read continues the stream if it starts here.
    var next: Int64
    /// Readahead window in blocks; zero until the stream is known to be sequential.
    var window = 0
    /// Prefetches are queued up to this offset (exclusive).
    var scheduled: Int64 = 0
    /// Queued prefetches of an older generation skip their fetch.
    var generation: UInt64
    var lastUse: UInt64
    /// Prefetches of this stream being fetched, by block offset; a seek cancels the ones it no longer needs.
    var inFlight: [Int64: ParaAirCloudCancellation] = [:]
}

/// File-by-file reading of one folder, in name order.
private struct FolderStream {
    /// The name of the file last read from its start, and the one before it.
    var last: String
    var previous: String?
    /// Files fetched ahead of the reader; zero until two neighbouring files are read in name order.
    var window = 0
    /// Fetches are queued up to this name (inclusive).
    var scheduled: String
    /// Queued fetches of an older generation skip their fetch.
    var generation: UInt64
    var lastUse: UInt64
    /// The folder's file names in name order, loaded once from its saved listing, and that listing's stamp.
    var names: [String]? = nil
    var listingVerified: Int64 = 0
    /// After a failed fetch, nothing is fetched ahead in this folder until then (uptime).
    var pausedUntil: UInt64 = 0
}

/// What one read needs after the state lock is released: the overlay is already
/// filled in; `fetches` lists base blocks to copy from, cached or not.
private struct ReadPlan {
    struct Fetch { var offset: Int64; var key: String; var cachedLength: Int?; var ranges: [Range<Int64>] }
    var base: FileEntry?
    var result: Data
    var fetches: [Fetch]
    var hasJournal: Bool
    var end: Int64
}

/// The same durable state is shared by the CLI and FSKit process. A process
/// lock covers database changes and filesystem publication; WAL + FULL sync
/// acknowledges writes only after the immutable payload and journal are durable.
///
/// Lock order: legacyUploadLock (shared) -> per-path upload lock -> state lock -> memory.
/// Network calls never run under `memory`; uploads never run under the state lock, and neither do renames, removals
/// and mkdirs, which hold a fence (NamespaceFence) on their paths instead.
public final class Engine {
    /// Called after each upload publishes, outside the state lock, with the entry storage now has: the version this
    /// Mac's own change produced. The mounted drive's extension records it, so its own upload never reads as a
    /// change made elsewhere. Set it before uploads start.
    public var onPublished: ((FileEntry) -> Void)?
    private let backend: StorageBackend
    private let publisher: StorageBackend
    private let root: URL
    private let cache: URL
    private let journal: URL
    private let db: Database
    private let lock: StateLock
    /// `upload.lock`, taken shared by every upload-lock holder. Older binaries take
    /// it exclusively, which keeps mixed versions mutually exclusive.
    private let legacyUploadLock: SharedStateLock
    private let uploadLocks: URL
    /// Guards the in-memory maps below; never held across I/O.
    private let memory = NSLock()
    private var pathLocks: [String: StateLock] = [:]
    /// Uptime of each path's last local write, for idle detection without wall-clock jumps.
    private var lastWrite: [String: UInt64] = [:]
    private var lastProbe: UInt64?
    /// The free bytes storage last reported to `makeFullUploadsDue`: only more than that makes refused files due early.
    private var lastFullRoom: Int64?
    private var indexBackupRunning = false
    /// The last ownership answer and its uptime, for 10 s.
    private var ownershipChecked: (uptime: UInt64, value: OwnedElsewhere?)?
    private let cacheLimit: Int64
    private let reserve: Int64
    private let blockSize: Int
    private let journalLimit: Int64
    private var offline = false
    /// Namespace changes noted since the last pruning of old notes (noteNamespaceChange). Under the state lock.
    private var changesSincePrune = 0
    /// The changes sent in the last minute and any pause storage asked for, shared with every process and drive of
    /// the same account on this computer (Engine.open) or, until then, of this drive's state. Guarded by `memory`.
    private var sharedBudget: ChangeBudget?
    /// Sliding window for `tuning.changesPerMinute`; shortened in unit tests.
    var changeBudgetWindowNanoseconds: UInt64 = 60_000_000_000
    /// Wall-clock nanoseconds for stamps shared with other processes (`now()`); replaced in unit tests to step the clock.
    /// In-process intervals use uptime (`DispatchTime`), which wall-clock steps don't move.
    var wallClock: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }
    /// Where small changes upload side by side (uploadSideBySide).
    private let uploadLaneQueue = DispatchQueue(label: "dev.streamdrive.engine.uploads", qos: .utility, attributes: .concurrent)
    /// A change up to this size uploads beside others in a background pass: one chunk of ParaAir Cloud's.
    static let smallUploadBytes: Int64 = 4 << 20
    /// The longest retry backoff of a failing upload (uploadOnce).
    static let longestUploadBackoff: Int64 = 900_000_000_000
    /// The longest for one storage refused as full: space freed elsewhere or an upgrade shows within this long even when
    /// nothing asks for the drive's capacity (makeFullUploadsDue).
    static let longestFullBackoff: Int64 = 120_000_000_000
    /// The wait before the next upload of a file that failed `failures` times in a row, after a failure with `code`:
    /// doubling from 2 s, and up to a quarter shorter at random, so files that failed together (one pass on a full
    /// drive, a dropped network) don't keep coming due in the same pass.
    static func uploadBackoff(failures: Int, code: Int32) -> Int64 {
        let doubled = min(longestUploadBackoff, Int64(2_000_000_000) << Int64(min(max(failures, 1) - 1, 9)))
        let delay = code == EDQUOT ? min(doubled, longestFullBackoff) : doubled
        return delay - Int64.random(in: 0...(delay / 4))
    }
    private let tuning: EngineTuning
    private var metadataLifetime: Int64 { tuning.metadataLifetimeNanoseconds }
    // Guarded by `memory`.
    private var flights: [String: BlockFlight] = [:]
    private var trafficSeen: [ObjectIdentifier: TransferMetrics] = [:]
    private var unrecordedTraffic = TransferMetrics()
    private var streams: [String: ReadStream] = [:]
    private var streamGenerations: UInt64 = 0
    /// Folder readahead by folder path; guarded by `memory`.
    private var folderStreams: [String: FolderStream] = [:]
    private var folderGenerations: UInt64 = 0
    /// Conflicts whose automatic copy failed: when to try again (uptime) and how many attempts failed. Guarded by `memory`.
    private var copyRetries: [String: (at: UInt64, failures: Int)] = [:]
    /// Files whose never-published change a delete is dropping (discardNewFile): no upload of them starts. Guarded by `memory`.
    private var removing = Set<String>()
    /// Bumped for each change discardNewFile drops, with the generation of each path's latest drop (the newest kept), so
    /// an upload that began waiting before the drop learns of it after the delete ends too. Guarded by `memory`.
    private var dropGeneration: UInt64 = 0
    private var droppedAt: [String: UInt64] = [:]
    /// Set by `close`: uploads stop, and an upload it stopped isn't counted as a failure. Guarded by `memory`.
    private var closed = false
    /// A change that loses to another device's is saved beside the file as a conflict copy (saveConflictCopy) and
    /// uploads, instead of waiting for a decision. Off by default; a drive's profile turns it on.
    public let conflictCopies: Bool
    /// Sequential readahead; idle unless `tuning.readahead.maxBlocks > 0`.
    private let prefetchQueue = OperationQueue()
    /// Folder readahead; idle unless `tuning.folderReadahead.maxFiles > 0`.
    private let folderPrefetchQueue = OperationQueue()

    public init(backend: StorageBackend, stateDirectory: URL,
                cacheLimitBytes: Int64 = 1_073_741_824, minFreeBytes: Int64 = 5_368_709_120,
                blockSize: Int = 1_048_576, maxJournalBytes: Int64 = 4_294_967_296,
                publishingBackend: StorageBackend? = nil, tuning: EngineTuning = .byo, conflictCopies: Bool = false) throws {
        guard stateDirectory.isFileURL, cacheLimitBytes >= 0, minFreeBytes >= 0,
              blockSize >= 4096, blockSize <= 8 * 1024 * 1024,
              maxJournalBytes >= 0 else { throw DriveError(EINVAL, "Invalid drive cache or journal configuration") }
        guard tuning.metadataLifetimeNanoseconds >= 0, tuning.readahead.maxBlocks >= 0,
              tuning.readahead.maxConcurrent >= 0, tuning.folderReadahead.maxFiles >= 0, tuning.folderReadahead.maxConcurrent >= 0,
              tuning.folderReadahead.maxFileBytes >= 0 else { throw DriveError(EINVAL, "Invalid drive engine tuning") }
        self.backend = backend; publisher = publishingBackend ?? backend; root = stateDirectory; self.tuning = tuning
        self.conflictCopies = conflictCopies
        prefetchQueue.name = "dev.streamdrive.engine.readahead"
        prefetchQueue.qualityOfService = .utility
        prefetchQueue.maxConcurrentOperationCount = max(1, tuning.readahead.maxConcurrent)
        folderPrefetchQueue.name = "dev.streamdrive.engine.folder-readahead"
        folderPrefetchQueue.qualityOfService = .utility
        folderPrefetchQueue.maxConcurrentOperationCount = max(1, tuning.folderReadahead.maxConcurrent)
        cache = root.appendingPathComponent("cache", isDirectory: true)
        journal = root.appendingPathComponent("journal", isDirectory: true)
        cacheLimit = cacheLimitBytes; reserve = minFreeBytes; self.blockSize = blockSize; journalLimit = maxJournalBytes
        try DurableIO.directory(root)
        lock = try StateLock(root.appendingPathComponent("state.lock"))
        legacyUploadLock = try SharedStateLock(root.appendingPathComponent("upload.lock"))
        uploadLocks = root.appendingPathComponent("uploads", isDirectory: true)
        db = try lock.withLock { [cache, journal, uploadLocks, root] in
            try DurableIO.directory(cache); try DurableIO.directory(journal); try DurableIO.directory(uploadLocks)
            return try Database(root.appendingPathComponent("state.sqlite3"))
        }
        try lock.withLock { try reconcileBlockSize(); try recoverOrphans(); try trimCache(to: cacheLimit) }
        reclaimIdleWindowsUploadLocks()
    }
    deinit { prefetchQueue.cancelAllOperations(); folderPrefetchQueue.cancelAllOperations() }

    /// The change budget this engine draws from (ChangeBudget): the one set by useChangeBudget, else one kept in this
    /// drive's state folder, shared by every process on the drive.
    var changeBudget: ChangeBudget {
        if let set = memory.withLock({ sharedBudget }) { return set }
        // Made (a folder and a lock file) outside `memory`, which is never held across I/O.
        let made = ChangeBudget.shared(directory: root.appendingPathComponent("budget", isDirectory: true), key: "changes")
        return memory.withLock {
            if let set = sharedBudget { return set }
            sharedBudget = made
            return made
        }
    }
    /// Draws changes from `budget` (an account's, shared with its other drives). Set before uploads start.
    func useChangeBudget(_ budget: ChangeBudget) { memory.withLock { sharedBudget = budget } }

    /// For a drive being unmounted: stops what is in flight in storage and refuses later storage calls. An upload stops
    /// where it is and keeps its change here, uncounted as a failure; the state on disk stays as it is for the next mount.
    public func close() {
        memory.withLock { closed = true }
        prefetchQueue.cancelAllOperations()
        folderPrefetchQueue.cancelAllOperations()
        try? publisher.close()
        if publisher !== backend { try? backend.close() }
    }
    private var isClosed: Bool { memory.withLock { closed } }

    /// Cached blocks and offline pin snapshots are cut at one block size. When a
    /// profile's size changes, release both and record the new size.
    private func reconcileBlockSize() throws {
        let marker = root.appendingPathComponent("block.size"), wanted = String(blockSize)
        if let info = try PlatformFS.lstatInfo(marker) {
            if info.isRegular, info.size <= 32,
               let stored = try? String(contentsOf: marker, encoding: .utf8),
               stored.trimmingCharacters(in: .whitespacesAndNewlines) == wanted { return }
            try db.transaction {
                try db.clear("block")
                let pins: [PinStatus] = try db.all("pin")
                for var pin in pins {
                    pin.complete = false; pin.lastError = "Block size changed; pin again to refresh the offline snapshot"
                    try db.put("pin", pin.path, pin)
                }
            }
            // recoverOrphans, run next, deletes the cache files these rows owned.
        }
        try DurableIO.write(Data(wanted.utf8), to: marker)
    }

    /// The wall clock, as every process on this Mac reads it. No per-process floor: one stuck ahead after the clock
    /// stepped forward and back made caches never expire, backoff never elapse and other processes' fresh fences and
    /// change marks look old. Stamps compared with it go through `isFresh` and `isDue`, which allow for steps.
    private func now() -> Int64 { wallClock() }
    /// Whether a wall-clock `stamp` is younger than `lifetime` at `clock`. A stamp in the future means the clock went back
    /// since it was taken: its age is unknown, so it counts as expired and the next lookup asks storage again.
    private func isFresh(_ stamp: Int64, within lifetime: Int64, at clock: Int64) -> Bool {
        stamp <= clock && clock - stamp < lifetime
    }
    /// Whether a persisted retry time `next`, set at most `longest` after the attempt, has come at `clock`. One further
    /// away than `longest` was set before the clock went back, so it counts as come rather than waiting out the step.
    private func isDue(_ next: Int64, longest: Int64, at clock: Int64) -> Bool {
        clock >= next || next - clock > longest
    }
    private func currentSeq() throws -> UInt64 {
        (try db.get("feed", "seq") as NamespaceSequence?)?.seq ?? 0
    }
    private func advanceSeq() throws -> UInt64 {
        let next = try currentSeq() &+ 1
        try db.put("feed", "seq", NamespaceSequence(seq: next))
        return next
    }
    private func contains(_ parent: String, _ path: String) -> Bool {
        parent == "/" || path == parent || path.hasPrefix(parent + "/")
    }
    private func parent(_ path: String) -> String {
        guard path != "/", let slash = path.lastIndex(of: "/"), slash > path.startIndex else { return "/" }
        return String(path[..<slash])
    }
    /// Storage can't be asked now: the network, or storage refusing this version of ParaAir until it is updated
    /// (ParaAir Cloud's 426 `client_too_old`). Either way what this Mac already has answers: cached metadata,
    /// listings and blocks read as when offline, and pending changes wait. New changes are refused while storage
    /// refuses this version (refuseIfReadOnly).
    private func isOfflineError(_ error: Error) -> Bool {
        guard let code = (error as? DriveError)?.code else { return false }
        if code == ENOTSUP { return ParaAirCloudOutcome.of(error) == .updateRequired }
        return [EIO, ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNRESET, ECONNREFUSED, ETIMEDOUT, ENOTCONN].contains(code)
    }
    /// Whether a failed upload shows the uploads after it would fail the same way: this Mac couldn't connect to storage,
    /// or storage refuses this version of ParaAir. Ends a side-by-side pass (uploadSideBySide). Not EIO or a timeout: one
    /// file's 5xx, short read or slow request says nothing about the next file. Nor a full drive: a smaller file may still
    /// fit (audit DE-1), and storage answers the ones that can't at once, or ParaAir Cloud refuses them here.
    private func stopsUploadPass(_ error: Error) -> Bool {
        guard let failure = error as? DriveError else { return false }
        if failure.code == ENOTSUP { return ParaAirCloudOutcome.of(error) == .updateRequired }
        return failure.disposition == .attemptNotDispatched && Self.couldNotConnect(failure.code)
    }
    /// A connection to storage couldn't be made: no request of the call reached it.
    private static func couldNotConnect(_ code: Int32) -> Bool {
        [ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNREFUSED].contains(code)
    }
    /// Records metadata learned from a publication or namespace change.
    private func record(_ entry: FileEntry) throws {
        if let previous: Metadata = try db.get("metadata", entry.path), previous.entry.version != entry.version {
            try invalidatePins(under: entry.path)
        }
        try db.put("metadata", entry.path, Metadata(entry: entry, verified: now(), seq: try advanceSeq()))
        try db.delete("absent", entry.path)
    }
    /// Records metadata fetched by a request that started at `startSeq`, unless
    /// newer metadata was recorded meanwhile or the path has a journal, whose base
    /// must not move. A pin refreshing its own files passes itself as `exceptPin`.
    private func recordFetched(_ entry: FileEntry, started: Int64, startSeq: UInt64,
                               assignedSeq: UInt64? = nil, exceptPin: String? = nil) throws {
        if try fenced(entry.path) { return }
        if let _: Journal = try db.get("journal", entry.path) { return }
        if try invalidatedSince(startSeq, started: started) { return }
        if let absence: Absence = try db.get("absent", entry.path),
           absence.seq > startSeq || (absence.seq == 0 && absence.verified > started) {
            return
        }
        if let previous: Metadata = try db.get("metadata", entry.path) {
            if previous.seq > startSeq || (previous.seq == 0 && previous.verified > started) { return }
            if previous.entry.version != entry.version { try invalidatePins(under: entry.path, except: exceptPin) }
        }
        let seq = try assignedSeq ?? advanceSeq()
        try db.put("metadata", entry.path, Metadata(entry: entry, verified: now(), seq: seq))
        try db.delete("absent", entry.path)
    }
    /// Under the state lock: whether storage is known not to have `path`, within the metadata lifetime, so a stat can
    /// answer ENOENT without asking it: a recorded absence (absent), or a fresh saved listing of its folder that
    /// doesn't name it. The caller has already found no journal or metadata for the path.
    /// `fully`: within the whole metadata lifetime, for when storage can't be asked (offline).
    private func knownAbsent(_ path: String, fully: Bool = false) throws -> Bool {
        guard path != "/" else { return false }
        let clock = now()
        // Without a live change feed nothing would tell this Mac of a file another device makes: trust an absence
        // only briefly. Offline, storage can't be asked anyway: what was found absent stays so (a create needs ENOENT).
        let trusted = try fully || offline || changeFeedLive(at: clock) ? metadataLifetime
            : min(metadataLifetime, tuning.unfollowedAbsenceLifetimeNanoseconds)
        if let absence: Absence = try db.get("absent", path) {
            if isFresh(absence.verified, within: trusted, at: clock) { return true }
            // Kept for the metadata lifetime: it still answers when storage turns out to be unreachable.
            if !isFresh(absence.verified, within: metadataLifetime, at: clock) { try db.delete("absent", path) }
        }
        let folder = parent(path), lifetime = min(tuning.listingLifetimeNanoseconds, trusted)
        guard lifetime > 0, let stamp: ListingStamp = try db.get("listingat", folder), isFresh(stamp.verified, within: lifetime, at: clock),
              try !invalidatedSince(stamp.seq, started: stamp.verified),
              try !listingsDroppedSince(stamp.seq, started: stamp.verified),
              let saved: [FileEntry] = try db.get("listing", folder) else { return false }
        return !saved.contains { $0.path == path }
    }
    /// Under the state lock, after storage answered ENOENT for `path` to a request that began at `startSeq`: records the
    /// absence, unless something may have created it meanwhile: a change this Mac made there or above it (any process on
    /// the drive's state), a drop of every saved listing, a change the feed named, or a journal or metadata recorded since.
    /// Under the state lock, after `backend.list(path)` succeeded for a request started at `(started, startSeq)`:
    /// `path` and every ancestor directory existed at `startSeq`, so drop any older cached absence or older parent
    /// listing that still omits them while preserving newer concurrent results.
    private func clearOlderAncestorAbsences(from path: String, started: Int64, startSeq: UInt64) throws {
        var current = path
        while true {
            if try !changedLocallySince(startSeq, at: current) {
                if let absence: Absence = try db.get("absent", current),
                   absence.seq <= startSeq && (absence.seq > 0 || absence.verified <= started) {
                    try db.delete("absent", current)
                }
                if current != "/" {
                    let up = parent(current)
                    if let pStamp: ListingStamp = try db.get("listingat", up),
                       pStamp.seq <= startSeq && (pStamp.seq > 0 || pStamp.verified <= started),
                       let pSaved: [FileEntry] = try db.get("listing", up),
                       !pSaved.contains(where: { $0.path == current }) {
                        try dropSavedListing(up)
                    }
                }
            }
            guard current != "/" else { break }
            current = parent(current)
        }
    }
    private func recordAbsence(_ path: String, started: Int64, startSeq: UInt64) throws {
        guard path != "/", !(try fenced(path)),
              try !changedLocallySince(startSeq, at: path),
              try !invalidatedSince(startSeq, started: started),
              try !listingsDroppedSince(startSeq, started: started),
              (try db.get("journal", path) as Journal?) == nil, (try db.get("metadata", path) as Metadata?) == nil else { return }
        try db.put("absent", path, Absence(verified: started, seq: try advanceSeq()))
    }
    /// Under the state lock: whether changes made elsewhere were applied after `startSeq`, by this or another process
    /// (applyRemoteChanges), so what a request begun then fetched may predate them.
    private func invalidatedSince(_ startSeq: UInt64, started: Int64? = nil) throws -> Bool {
        guard let mark: RemoteInvalidation = try db.get("feed", "invalidated") else { return false }
        if mark.seq == 0, let started { return mark.at >= started }
        return mark.seq > startSeq
    }
    /// Under the state lock: whether a single-entry refresh that began at `startSeq` may record what it found: this Mac
    /// changed nothing at the path or above it meanwhile (a rename or removal of a folder above it moves or removes it
    /// too). Changes made elsewhere are checked by recordFetched.
    private func unchanged(_ path: String, since startSeq: UInt64) throws -> Bool {
        try !changedLocallySince(startSeq, at: path)
    }
    /// Refreshes `path`'s metadata when it is older than the metadata lifetime, with
    /// the network call outside the state lock. Returns the entry it fetched; nil when
    /// a journal or fresh metadata answers, or when offline with metadata to fall back on.
    @discardableResult
    private func refreshMetadataIfNeeded(_ path: String, force: Bool = false, exceptPin: String? = nil) throws -> FileEntry? {
        // Housekeeping files exist only in the local journal; storage is never asked.
        if Housekeeping.staysLocal(path) {
            guard try lock.withLock(timeout: 10, { (try db.get("journal", path) as Journal?) != nil }) else {
                throw DriveError(ENOENT, "No such file")
            }
            return nil
        }
        let (needed, hasCache, startSeq) = try lock.withLock(timeout: 10) { () -> (Bool, Bool, UInt64) in
            let seq = try currentSeq()
            if let _: Journal = try db.get("journal", path) { return (false, true, seq) }
            let cached: Metadata? = try db.get("metadata", path)
            if !force, let cached, isFresh(cached.verified, within: metadataLifetime, at: now()) { return (false, true, seq) }
            // Storage was found not to have it a moment ago (a lookup just before a create asks twice).
            if !force, cached == nil, try knownAbsent(path) { throw DriveError(ENOENT, "No such file") }
            return (true, cached != nil, seq)
        }
        guard needed else { return nil }
        let started = now()
        do {
            let entry = try backend.stat(path)
            try lock.withLock(timeout: 10) {
                offline = false
                if try unchanged(path, since: startSeq) { try recordFetched(entry, started: started, startSeq: startSeq, exceptPin: exceptPin) }
            }
            return entry
        } catch {
            if isOfflineError(error), hasCache { try lock.withLock(timeout: 10) { offline = true }; return nil }
            // Unreachable, and found absent within the metadata lifetime (asked again only because no live feed vouched
            // for it): still absent, as before the absence was trusted briefly. A create offline needs this ENOENT.
            if isOfflineError(error), !force, try lock.withLock(timeout: 10, { () -> Bool in
                guard (try db.get("journal", path) as Journal?) == nil, (try db.get("metadata", path) as Metadata?) == nil,
                      try knownAbsent(path, fully: true) else { return false }
                offline = true
                return true
            }) { throw DriveError(ENOENT, "No such file") }
            if (error as? DriveError)?.code == ENOENT {
                try lock.withLock(timeout: 10) {
                    guard !(try fenced(path)), try unchanged(path, since: startSeq), (try db.get("journal", path) as Journal?) == nil else { return }
                    if let stored: Metadata = try db.get("metadata", path), stored.seq > startSeq || (stored.seq == 0 && stored.verified > started) { return }
                    try db.delete("metadata", path); try invalidatePins(under: path, except: exceptPin)
                    try recordAbsence(path, started: started, startSeq: startSeq)
                }
            }
            throw error
        }
    }
    /// The current entry, refreshed outside the lock and answered under it.
    private func currentEntry(_ path: String) throws -> FileEntry {
        for attempt in 0..<3 {
            let fetched = try refreshMetadataIfNeeded(path, force: attempt > 0)
            let answer: FileEntry? = try lock.withLock(timeout: 10) {
                if let pending: Journal = try db.get("journal", path) { return pending.effective.entry }
                if let cached: Metadata = try db.get("metadata", path) { return cached.entry }
                return fetched
            }
            if let answer { return answer }
        }
        throw DriveError(EBUSY, "The drive namespace is changing; retry")
    }
    public func stat(_ value: String) throws -> FileEntry {
        try currentEntry(canonicalPath(value))
    }
    /// The entry as storage has it now, never from cached metadata (a pending local change still answers first).
    /// ENOENT when storage no longer has it.
    public func statFromStorage(_ value: String) throws -> FileEntry {
        let path = try canonicalPath(value)
        _ = try refreshMetadataIfNeeded(path, force: true)
        return try currentEntry(path)
    }
    public func list(_ value: String) throws -> [FileEntry] {
        try list(canonicalPath(value), exceptPin: nil)
    }
    /// Lists outside the state lock and records the result under it, unless the
    /// namespace changed meanwhile.
    private func list(_ path: String, exceptPin: String?) throws -> [FileEntry] {
        if Housekeeping.staysLocal(path) {
            _ = try currentEntry(path) // ENOENT when absent
            throw DriveError(ENOTDIR, "Not a directory")
        }
        let (started, startSeq, fresh) = try lock.withLock(timeout: 10) { () -> (Int64, UInt64, [FileEntry]?) in
            let clock = now(), seq = try currentSeq()
            // A listing fetched within the listing lifetime, and not dropped since by a change, answers without storage.
            // A pin always enumerates storage, so it never completes on a listing older than what storage holds.
            guard exceptPin == nil, tuning.listingLifetimeNanoseconds > 0, let stamp: ListingStamp = try db.get("listingat", path),
                  isFresh(stamp.verified, within: tuning.listingLifetimeNanoseconds, at: clock),
                  try !invalidatedSince(stamp.seq, started: stamp.verified),
                  try !listingsDroppedSince(stamp.seq, started: stamp.verified),
                  let saved: [FileEntry] = try db.get("listing", path) else { return (clock, seq, nil) }
            return (clock, seq, saved)
        }
        var entries: [FileEntry]
        if let fresh {
            entries = fresh.filter { !Housekeeping.hides($0) }
        } else { do {
            entries = try backend.list(path).filter { !Housekeeping.hides($0) }
            try lock.withLock(timeout: 10) {
                offline = false
                try clearOlderAncestorAbsences(from: path, started: started, startSeq: startSeq)
                guard !(try fenced(path, beneath: true)),
                      try !listingChangedSince(startSeq, folder: path),
                      try !invalidatedSince(startSeq, started: started),
                      try !listingsDroppedSince(startSeq, started: started) else {
                    for entry in entries where try !changedLocallySince(startSeq, at: entry.path) {
                        if let absence: Absence = try db.get("absent", entry.path),
                           absence.seq <= startSeq && (absence.seq > 0 || absence.verified <= started) {
                            try db.delete("absent", entry.path)
                        }
                    }
                    return
                }
                try db.transaction {
                    let batchSeq = try advanceSeq()
                    for entry in entries {
                        try recordFetched(entry, started: started, startSeq: startSeq, assignedSeq: batchSeq, exceptPin: exceptPin)
                    }
                    if let existingStamp: ListingStamp = try db.get("listingat", path),
                       existingStamp.seq > startSeq || (existingStamp.seq == 0 && existingStamp.verified > started) {
                        return
                    }
                    if let previous: [FileEntry] = try db.get("listing", path), Set(previous.map(\.path)) != Set(entries.map(\.path)) {
                        try invalidatePins(under: path, except: exceptPin)
                    }
                    try db.put("listing", path, entries)
                    try db.put("listingat", path, ListingStamp(verified: started, seq: batchSeq))
                }
            }
        } catch {
            guard isOfflineError(error), let saved: [FileEntry] = try lock.withLock(timeout: 10, { try db.get("listing", path) }) else { throw error }
            try lock.withLock(timeout: 10) { offline = true }
            // Listings saved by earlier versions may still name housekeeping files.
            entries = saved.filter { !Housekeeping.hides($0) }
        } }
        return try lock.withLock(timeout: 10) {
            let pending: [Journal] = try db.all("journal")
            var byPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { _, last in last })
            for item in pending where parent(item.path) == path { byPath[item.path] = item.effective.entry }
            return byPath.values.sorted { $0.name < $1.name }
        }
    }

    /// Reads plan under the state lock with local I/O only, fetch base blocks
    /// outside it, and retry from fresh metadata when the remote file changes.
    public func read(_ value: String, offset: Int64, length: Int) throws -> Data {
        let path = try canonicalPath(value)
        guard offset >= 0, length >= 0, length <= 64 * 1024 * 1024,
              offset <= Int64.max - Int64(length) else { throw DriveError(EINVAL, "Invalid read range (maximum 64 MiB per call)") }
        var attempt = 0
        while true {
            attempt += 1
            let fetched = try refreshMetadataIfNeeded(path, force: attempt > 1)
            guard let plan = try lock.withLock(timeout: 10, { try planRead(path, offset: offset, length: length, fetched: fetched) }) else {
                // The metadata vanished between the refresh and the plan.
                if attempt < 3 { continue }
                throw DriveError(EBUSY, "The drive namespace is changing; retry")
            }
            if let base = plan.base {
                readahead(path, entry: base, offset: offset, end: plan.end, hasJournal: plan.hasJournal)
                if offset == 0 { folderReadahead(path) }
            }
            do { return try assemble(plan, offset: offset) }
            catch where (error as? DriveError)?.code == ESTALE && attempt < 3 {}
        }
    }
    /// Under the state lock. Fills in journal bytes now, because publication deletes
    /// their blobs, and lists the base blocks to copy. Nil when no metadata is known.
    private func planRead(_ path: String, offset: Int64, length: Int, fetched: FileEntry?) throws -> ReadPlan? {
        let pending = (try db.get("journal", path) as Journal?)?.effective
        let stored: Metadata? = pending == nil ? try db.get("metadata", path) : nil
        guard let entry = pending?.entry ?? stored?.entry ?? fetched else { return nil }
        guard entry.kind == .file else { throw DriveError(EISDIR, "Cannot read a directory") }
        if offset >= entry.size || length == 0 { return ReadPlan(base: nil, result: Data(), fetches: [], hasJournal: pending != nil, end: offset) }
        let count = Int(min(Int64(length), entry.size - offset))
        var result = Data(count: count)
        let end = offset + Int64(count)
        let visible = pending?.baseVisibleSize ?? entry.size
        let base = pending?.base ?? (pending == nil ? entry : nil)
        // Only fetch base regions not fully covered by local writes. This
        // allows new files and complete overwrites to be read while offline.
        let visibleEnd = min(end, visible)
        var uncovered: [Range<Int64>] = visibleEnd > offset ? [offset..<visibleEnd] : []
        if let pending {
            for segment in pending.segments {
                let covered = segment.offset..<(segment.offset + segment.length)
                uncovered = uncovered.flatMap { range -> [Range<Int64>] in
                    if !range.overlaps(covered) { return [range] }
                    var pieces: [Range<Int64>] = []
                    if range.lowerBound < covered.lowerBound { pieces.append(range.lowerBound..<covered.lowerBound) }
                    if range.upperBound > covered.upperBound { pieces.append(covered.upperBound..<range.upperBound) }
                    return pieces
                }
            }
        }
        var fetches: [ReadPlan.Fetch] = []
        if let base {
            let size = Int64(blockSize), clock = now()
            for range in uncovered {
                var at = range.lowerBound
                while at < range.upperBound {
                    let blockOffset = at / size * size, stop = min(range.upperBound, blockOffset + size)
                    if fetches.last?.offset == blockOffset { fetches[fetches.count - 1].ranges.append(at..<stop) }
                    else {
                        let key = blockKey(base, offset: blockOffset)
                        var cachedLength: Int?
                        if var row: Block = try db.get("block", key) {
                            cachedLength = row.length
                            // Recency for eviction; at most one update per block per second.
                            if !isFresh(row.accessed, within: 1_000_000_000, at: clock) { row.accessed = clock; try db.put("block", key, row) }
                        }
                        fetches.append(.init(offset: blockOffset, key: key, cachedLength: cachedLength, ranges: [at..<stop]))
                    }
                    at = stop
                }
            }
        }
        if let pending {
            for segment in pending.segments {
                let start = max(offset, segment.offset), stop = min(end, segment.offset + segment.length)
                if start < stop {
                    let bytes = try readLocal(journal.appendingPathComponent(segment.blob), offset: start - segment.offset, length: Int(stop - start))
                    result.replaceSubrange(Int(start - offset)..<Int(stop - offset), with: bytes)
                }
            }
        }
        return ReadPlan(base: base, result: result, fetches: fetches, hasJournal: pending != nil, end: end)
    }
    /// Outside the state lock: copies each planned base block into the result.
    /// Base ranges never overlap journal segments, so the order does not matter.
    private func assemble(_ plan: ReadPlan, offset: Int64) throws -> Data {
        var result = plan.result
        guard let base = plan.base else { return result }
        for fetch in plan.fetches {
            let bytes = try block(base, offset: fetch.offset, key: fetch.key, cachedLength: fetch.cachedLength)
            for range in fetch.ranges {
                let inside = Int(range.lowerBound - fetch.offset), take = Int(range.upperBound - range.lowerBound)
                guard inside + take <= bytes.count else { throw DriveError(EIO, "Backend returned a short file range") }
                let start = bytes.startIndex + inside
                result.replaceSubrange(Int(range.lowerBound - offset)..<Int(range.upperBound - offset), with: bytes[start..<(start + take)])
            }
        }
        return result
    }
    private func blockKey(_ entry: FileEntry, offset: Int64) -> String {
        let identity = entry.path + "\0" + entry.version + "\0" + String(offset) + "\0" + String(blockSize)
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    /// A cache file is immutable for its key, so it may be read without the state lock.
    private func cachedBlock(_ key: String, length: Int) -> Data? {
        try? readLocal(cache.appendingPathComponent(key), offset: 0, length: length)
    }
    /// One base block: from the cache when present, otherwise fetched once for all
    /// concurrent readers and published. Never called under the state lock.
    private func block(_ entry: FileEntry, offset: Int64, key: String, cachedLength: Int?,
                       mustPersist: Bool = false, isPrefetch: Bool = false) throws -> Data {
        let count = Int(min(Int64(blockSize), entry.size - offset))
        guard count > 0 else { return Data() }
        if let bytes = cachedBlock(key, length: cachedLength ?? count) { return bytes }
        return try singleFlight(key, isPrefetch: isPrefetch) {
            // A flight that finished after the plan may have published this block.
            if let bytes = cachedBlock(key, length: count) { return bytes }
            let source = backend
            baselineTraffic(source)
            let bytes: Data
            do { bytes = try source.readSnapshot(entry.path, version: entry.version, offset: offset, length: count) }
            catch {
                recordTraffic(on: source)
                if !isPrefetch, isOfflineError(error) { try? lock.withLock(timeout: 10) { offline = true } }
                throw error
            }
            recordTraffic(on: source)
            guard bytes.count == count else { throw DriveError(EIO, "Backend returned a short file range") }
            try lock.withLock(timeout: 10) { try publish(entry, offset: offset, key: key, bytes: bytes, mustPersist: mustPersist) }
            return bytes
        }
    }
    private func singleFlight(_ key: String, isPrefetch: Bool, _ fetch: () throws -> Data) throws -> Data {
        while true {
            let (flight, leads) = memory.withLock { () -> (BlockFlight, Bool) in
                if let existing = flights[key] { return (existing, false) }
                let made = BlockFlight(isPrefetch: isPrefetch); flights[key] = made
                return (made, true)
            }
            if leads {
                let result = Result { try fetch() }
                memory.withLock { flights[key] = nil }
                flight.finish(result)
                return try result.get()
            }
            switch flight.wait() {
            case .success(let bytes): return bytes
            case .failure(let error):
                // A failed prefetch never fails the reader that joined it.
                guard flight.isPrefetch, !isPrefetch else { throw error }
            }
        }
    }
    /// Under the state lock: caches a fetched block, but never puts a superseded
    /// version into pinned space.
    private func publish(_ entry: FileEntry, offset: Int64, key: String, bytes: Data, mustPersist: Bool) throws {
        offline = false
        try persistTraffic()
        if let row: Block = try db.get("block", key) {
            // A row whose cache file was deleted outside the engine is cached again.
            if cachedBlock(key, length: row.length) != nil { return }
            try db.delete("block", key)
        }
        let pinned = try pinPaths().contains { contains($0, entry.path) }
        if pinned, let current: Metadata = try db.get("metadata", entry.path), current.entry.version != entry.version {
            if mustPersist { throw DriveError(ESTALE, "File changed while pinning") }
            return
        }
        let estimate = (Int64(bytes.count) + 4095) / 4096 * 4096
        if !pinned { try trimCache(to: max(0, cacheLimit - estimate)) }
        let free = try DurableIO.freeBytes(root)
        let canCache = (pinned || estimate <= cacheLimit) && free - estimate - 65_536 >= reserve
        if canCache {
            try DurableIO.write(bytes, to: cache.appendingPathComponent(key))
            try db.put("block", key, Block(key: key, path: entry.path, version: entry.version, offset: offset, length: bytes.count, accessed: now()))
            if !pinned { try trimCache(to: cacheLimit) }
        } else if mustPersist { throw DriveError(ENOSPC, "Pin would exceed the local free-space reserve") }
    }

    @discardableResult public func write(_ value: String, offset: Int64, data: Data) throws -> Int {
        let path = try canonicalPath(value)
        try refuseIfReadOnly(path)
        let wrote: Int = try withWritableJournal(path) { pending in
            guard offset >= 0, data.count <= 64 * 1024 * 1024, offset <= Int64.max - Int64(data.count) else {
                throw DriveError(EINVAL, "Invalid write range (maximum 64 MiB per call)")
            }
            if data.isEmpty { return 0 }
            try ensureJournalSpace(Int64(data.count), drainable: true)
            // A write that continues the previous one extends its payload, so a sequential copy keeps a few large
            // segments: one per write made every later write re-save all earlier ones and slowed big copies down.
            if let last = pending.segments.last, last.offset + last.length == offset, last.length + Int64(data.count) <= Self.maxPayloadBytes,
               try DurableIO.append(data, to: journal.appendingPathComponent(last.blob), expectedSize: last.length) {
                pending.segments[pending.segments.count - 1].length += Int64(data.count)
            } else {
                let blob = UUID().uuidString + ".data"
                try DurableIO.write(data, to: journal.appendingPathComponent(blob))
                pending.segments.append(Segment(offset: offset, length: Int64(data.count), blob: blob))
            }
            pending.size = max(pending.size, offset + Int64(data.count))
            // Never earlier than before, even after the clock went back: a write after a background pass chose the file
            // must move `modified` past the pass's cutoff (flushUploads).
            pending.modified = max(now(), pending.modified &+ 1)
            return data.count
        }
        touched(path)
        return wrote
    }
    /// Checks a name about to be made at `canonical` (a new file or folder, a rename target, a kept copy): each component
    /// at most 255 UTF-8 bytes on every backend, and on ParaAir Cloud (`tuning.serviceNameRules`) the service's rules
    /// too (validateServicePath). A file that stays on this Mac (Housekeeping) never reaches storage, so only the first.
    private func validateNewName(_ canonical: String) throws {
        for part in canonical.unicodeScalars.split(separator: "/")
        where String(String.UnicodeScalarView(part)).utf8.count > 255 {
            throw DriveError(ENAMETOOLONG, "File name exceeds 255 bytes")
        }
        guard tuning.serviceNameRules, !Housekeeping.staysLocal(canonical) else { return }
        try Self.validateServicePath(canonical)
    }
    /// ParaAir Cloud's rules for a name it is sent (`contract/paraair-cloud-v1/README.md`, `paths.json`): the whole path at
    /// most 1,024 bytes (ENAMETOOLONG), and the new name, the last component, not starting with a combining mark (EINVAL);
    /// folders above it already exist, whatever their names. Checked where a name is made, because storage refusing it
    /// only at upload leaves a file that can never upload and a `synchronize` that keeps failing. The last component
    /// starts after the last `/` scalar: `canonicalPath` splits by grapheme cluster, where `/` and a combining mark after
    /// it are one character.
    static func validateServicePath(_ canonical: String) throws {
        guard canonical.utf8.count <= 1024 else { throw DriveError(ENAMETOOLONG, "File path exceeds 1,024 bytes") }
        guard let last = canonical.unicodeScalars.split(separator: "/").last, let first = last.first else { return }
        switch first.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: throw DriveError(EINVAL, "File name starts with a combining mark")
        default: break
        }
    }
    public func create(_ value: String, directory: Bool) throws -> FileEntry {
        let path = try canonicalPath(value)
        try validateNewName(path)
        try refuseIfReadOnly(path)
        if Housekeeping.isRefused(path) || (directory && Housekeeping.isLocalOnly(path)) {
            throw DriveError(EACCES, "macOS system folders are not stored on this drive")
        }
        enum Prepared { case file(FileEntry), directory(fence: String, started: Int64) }
        // A rename or removal in storage covering the path is waited for (Fenced), then the checks run again.
        let prepared: Prepared = try unfenced {
        let startSeq = try lock.withLock { try currentSeq() }
        // Existence checks may refresh metadata, so they run before the state lock. Storage refusing this version
        // on the way makes the drive read-only (refuseIfUpdateRequired), not a failed lookup.
        try readOnlyIfRefused(path) {
            do { _ = try stat(path); throw DriveError(EEXIST, "Path already exists") }
            catch let error as DriveError where error.code == ENOENT {} // Only a confirmed missing path permits creation.
            if !directory { guard try stat(parent(path)).kind == .directory else { throw DriveError(ENOTDIR, "Parent is not a directory") } }
        }
        return try lock.withLock { () -> Prepared in
            try refuseIfUpdateRequired(path)
            if let _: Journal = try db.get("journal", path) { throw DriveError(EEXIST, "Path already exists") }
            // Made since the check above, by another create here or in another process.
            if let made: Metadata = try db.get("metadata", path), isFresh(made.verified, within: metadataLifetime, at: now()) {
                throw DriveError(EEXIST, "Path already exists")
            }
            // A rename or removal here or above is in storage now, or ended since the checks (in another process, before
            // its fence showed): wait, then check again.
            if try fenced(path, beneath: directory) { throw Fenced(path, beneath: directory) }
            if try changedLocallySince(startSeq, at: path) { throw Fenced() }
            if directory { return .directory(fence: try beginFence([path]), started: now()) }
            return .file(try createJournal(path))
        }
        }
        switch prepared {
        case .file(let entry):
            touched(path)
            return entry
        case .directory(let fence, let started):
            defer { endFence(fence) }
            noteStorageChanges(1)
            let entry: FileEntry
            do { entry = try backend.createDirectory(path) }
            catch {
                // EEXIST: another device has it, so what this Mac remembered as absent there (a record, or its folder's
                // listing) is wrong. Another failure may have made it all the same (a reply lost on the way).
                forgetAfterFailedChange([path], after: error, releasingFence: fence); throw error
            }
            try lock.withLock {
                try releaseFenceInLock(fence)
                noteIndexChange()
                try db.transaction {
                    try noteNamespaceChange(path); try record(entry); try updateSavedListing(with: entry)
                    // A folder storage just made is empty: names looked up in it are absent without asking (knownAbsent).
                    try db.put("listing", path, [FileEntry]()); try db.put("listingat", path, ListingStamp(verified: started, seq: try currentSeq()))
                }
            }
            return entry
        }
    }
    /// Under the state lock: the journal of a new file at `path`.
    private func createJournal(_ path: String) throws -> FileEntry {
            try ensureJournalSpace(0)
            let timestamp = now()
            let pending = Journal(transactionID: UUID().uuidString, path: path, base: nil, size: 0,
                                  baseVisibleSize: 0, modified: timestamp, id: UInt64.random(in: (1 << 62)..<UInt64.max),
                                  mode: 0o644, segments: [], accessed: timestamp, mayHaveApplied: false, createdAt: timestamp)
            try db.transaction {
                try db.put("journal", path, pending); try db.delete("absent", path); try noteNamespaceChange(path, listing: false)
                try invalidatePins(under: path)
            }
            return pending.entry
    }
    public func truncate(_ value: String, size: Int64) throws {
        let path = try canonicalPath(value)
        try refuseIfReadOnly(path)
        try withWritableJournal(path, cleansUp: true) { pending in
            guard size >= 0 else { throw DriveError(EINVAL, "Negative file size") }
            try ensureJournalSpace(0, drainable: true)
            pending.size = size; pending.baseVisibleSize = min(pending.baseVisibleSize, size); pending.modified = max(now(), pending.modified &+ 1)
            pending.segments = Journal.clip(pending.segments, to: size)
        }
        touched(path)
    }
    private enum JournalAccess<T> { case done(T), sealed, metadataMissing }
    /// Runs `body` on the journal a change of `path` goes into and saves it: the file's journal, a new one, or, while
    /// the journal's sealed contents upload, its tail, so the writer never waits for an upload. `cleansUp` drops
    /// payloads the change left unused.
    private func withWritableJournal<T>(_ path: String, cleansUp: Bool = false, _ body: (inout Journal) throws -> T) throws -> T {
        var drains = 0, missing = 0, copies = 0
        var fencedSince: DispatchTime?
        while true {
            // A new journal's base comes from metadata refreshed outside the state lock. That refresh, or an upload
            // or commit check below, may be what learns that storage refuses this version: checked again under the
            // lock on every pass, before the journal changes.
            let startSeq = try lock.withLock { try currentSeq() }
            let fetched = try readOnlyIfRefused(path) { try refreshMetadataIfNeeded(path, force: missing > 0) }
            let access: JournalAccess<T>
            do {
                access = try lock.withLock {
                    try refuseIfUpdateRequired(path)
                    // A rename or removal of the file or a folder above it is in storage now: wait for it (unfenced).
                    if try fenced(path) { throw Fenced(path) }
                    let save = { (journal: Journal) in
                        try self.db.transaction { try self.db.put("journal", path, journal); try self.invalidatePins(under: path) }
                        if cleansUp { try self.recoverOrphans() }
                    }
                    if var existing: Journal = try db.get("journal", path) {
                        // A conflict waits for a decision (resolveSealed refuses with ESTALE).
                        if existing.sealed && existing.state == "conflict" { return .sealed }
                        if existing.sealed {
                            var view = existing.tailView
                            let result = try body(&view)
                            existing.tail = Tail(segments: view.segments, size: view.size, visible: view.baseVisibleSize, modified: view.modified)
                            try save(existing)
                            return .done(result)
                        }
                        let result = try body(&existing)
                        try save(existing)
                        return .done(result)
                    }
                    let stored: Metadata? = try db.get("metadata", path)
                    // What was fetched predates a rename or removal this Mac made here or above since (in another
                    // process, before its fence showed): ask storage again rather than start a journal on it.
                    if stored == nil, try changedLocallySince(startSeq, at: path) { return .metadataMissing }
                    guard let base = stored?.entry ?? fetched else { return .metadataMissing }
                    guard base.kind == .file else { throw DriveError(EISDIR, "Cannot modify a directory") }
                    let timestamp = now()
                    var fresh = Journal(transactionID: UUID().uuidString, path: path, base: base, size: base.size, baseVisibleSize: base.size,
                                        modified: timestamp, id: base.id, mode: base.mode, segments: [], mayHaveApplied: false, createdAt: timestamp)
                    let result = try body(&fresh)
                    try save(fresh)
                    return .done(result)
                }
            } catch let fence as Fenced {
                // Wait for the rename or removal to end without asking storage meanwhile; then once more from the top.
                fencedSince = fencedSince ?? DispatchTime.now()
                try waitOut(fence, deadline: fencedSince! + 120)
                continue
            } catch is JournalFull {
                // Publishing other files can make room. No state lock is held here.
                // Offline, nothing can drain, so fail at once.
                guard drains < 2, try !lock.withLock({ offline }) else {
                    throw DriveError(ENOSPC, "Pending-write journal limit reached; upload before writing more")
                }
                drains += 1
                try drainOnePart()
                continue
            }
            switch access {
            case .done(let result): return result
            case .metadataMissing:
                missing += 1
                guard missing < 3 else { throw DriveError(EBUSY, "The drive namespace is changing; retry") }
            case .sealed:
                // The writer never uploads. It waits only for an in-flight upload of
                // this file, then settles a sealed journal through the commit fence.
                do { try resolveSealed(path) }
                catch let error as DriveError where error.code == ESTALE && conflictCopies && copies < 2 {
                    // Saved beside the file, the change that lost no longer blocks writing: this one starts on the
                    // version in storage.
                    copies += 1
                    guard (try? saveConflictCopy(path)) != nil else { throw error }
                }
            }
        }
    }

    /// Settles a sealed journal left by an earlier upload attempt, under this
    /// path's upload lock and outside the state lock. Never uploads.
    private func resolveSealed(_ path: String) throws {
        try legacyUploadLock.withShared {
            let pathLock = try uploadLock(for: path)
            try pathLock.withLock {
                guard let item: Journal = try lock.withLock({ try db.get("journal", path) }) else { return }
                if item.state == "conflict" { throw DriveError(ESTALE, Self.conflictMessage) }
                guard item.sealed else { return }
                let status: CommitStatus
                do {
                    status = try publisher.commitStatus(transactionID: item.transactionID, path: path, expectedVersion: item.base?.version)
                } catch let error as DriveError where error.code == ESTALE {
                    try lock.withLock {
                        guard var current: Journal = try db.get("journal", path), current.transactionID == item.transactionID else { return }
                        current.state = "conflict"; current.lastErrno = ESTALE
                        current.lastError = "Remote file changed; local data is retained"
                        current.foldTail()
                        try db.put("journal", path, current)
                    }
                    throw error
                } catch {
                    if isOfflineError(error) { try lock.withLock { offline = true } }
                    status = .unknown
                }
                switch status {
                case .applied(let entry):
                    try lock.withLock {
                        guard let current: Journal = try db.get("journal", path), current.transactionID == item.transactionID else { return }
                        try db.transaction { try settlePublished(path, as: entry); try recordPublished(entry) }
                        offline = false; noteIndexChange(); try recoverOrphans()
                    }
                    published(path, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds)
                case .absent:
                    try rotate(path, transactionID: item.transactionID)
                case .unknown:
                    guard item.mayHaveApplied == false else {
                        throw DriveError(EIO, "The previous upload of this file has an unknown outcome. Your changes are kept and will upload when the connection returns.")
                    }
                    try rotate(path, transactionID: item.transactionID)
                }
            }
        }
    }
    /// Under journal pressure, changes past `uploadPartBytes` upload in parts: the journal keeps the first segments, at least one, and the rest
    /// become its tail, which uploads next on top of the part just published. So the journal drains steadily while a
    /// large file is still being written, and a writer waiting for room waits for one part, never the whole file.
    private func splitForUpload(_ item: inout Journal) {
        var total: Int64 = 0, count = 0
        for segment in item.segments {
            if count > 0 && total + segment.length > Self.uploadPartBytes { break }
            total += segment.length; count += 1
        }
        guard count < item.segments.count else { return }
        // The part ends where its data does, so a version stored between parts is a shorter copy, never one with
        // zero-filled holes where later parts go (an index backup or a recovery could catch it).
        let parts = Array(item.segments[..<count])
        let end = min(item.size, max(min(item.baseVisibleSize, item.size), parts.map { $0.offset + $0.length }.max() ?? 0))
        item.tail = Tail(segments: Array(item.segments[count...]), size: item.size, visible: end, modified: item.modified)
        item.segments = parts; item.size = end
    }
    /// Inside the publication's transaction: the published journal goes, and a tail written meanwhile becomes the next
    /// journal, on top of the version just published.
    private func settlePublished(_ path: String, as entry: FileEntry) throws {
        guard let current: Journal = try db.get("journal", path), let tail = current.tail else { try db.delete("journal", path); return }
        let next = Journal(transactionID: UUID().uuidString, path: path, base: entry, size: tail.size, baseVisibleSize: min(entry.size, tail.visible),
                           modified: tail.modified, id: entry.id, mode: current.mode, segments: tail.segments, accessed: current.accessed,
                           mayHaveApplied: false, createdAt: tail.modified)
        try db.put("journal", path, next)
    }
    /// Gives an unpublished journal a fresh identity so writers can append again.
    private func rotate(_ path: String, transactionID: String) throws {
        try lock.withLock {
            guard var current: Journal = try db.get("journal", path), current.transactionID == transactionID else { return }
            rotate(&current)
            current.foldTail()
            try db.put("journal", path, current)
        }
    }
    private func rotate(_ item: inout Journal) {
        item.sealed = false; item.transactionID = UUID().uuidString; item.mayHaveApplied = false
    }

    public func fsync(_ value: String) throws {
        let path = try canonicalPath(value)
        do { try syncOne(path) }
        catch let error as DriveError where error.code == ESTALE && conflictCopies {
            // The change lost to another device's: it is saved beside the file and uploads. The caller still learns
            // that its file didn't.
            if let copy = try? saveConflictCopy(path) { try? syncOne(copy.path) }
            throw error
        }
    }
    /// Returns remaining uploads, including conflicts; successful publications
    /// disappear from this list. Failures never discard acknowledged local data.
    /// `isOpenForWriting` is never called while the state lock is held.
    public func flushUploads(policy: UploadPolicy = .immediate, isOpenForWriting: (String) -> Bool = { _ in false }) throws -> [UploadRecord] {
        assert(!lock.isHeldByCurrentThread, "Uploads must not run under the drive state lock")
        if policy.waitsWhileOffline, try !reachableForBackgroundUpload() { return try uploads() }
        if policy.respectsBackoff { makeFullUploadsDue() }
        let (pending, used): ([Journal], Int64) = try lock.withLock { (try db.all("journal"), try directoryAllocation(journal)) }
        let pressure = Double(used) >= policy.pressureFraction * Double(journalLimit)
        // An explicit flush takes every file, but in age order like the others unless the journal is really filling
        // up, where the largest goes first to make room (a large old file no longer goes before small new ones only
        // because the flush is explicit).
        let largestFirst = pressure && Double(used) >= UploadPolicy.background.pressureFraction * Double(journalLimit)
        let clock = now(), uptime = DispatchTime.now().uptimeNanoseconds
        let writes = memory.withLock { lastWrite }
        var eligible: [(item: Journal, cutoff: Int64)] = []
        for item in pending where item.state != "conflict" && !Housekeeping.staysLocal(item.path) {
            if policy.respectsBackoff, let next = item.nextAttemptAt, !isDue(next, longest: Self.longestUploadBackoff, at: clock) { continue }
            if item.sealed || pressure { eligible.append((item, .max)); continue }
            // After a restart only the persisted wall-clock modification time is known.
            let idle = writes[item.path].map { uptime > $0 ? Int64(clamping: uptime - $0) : 0 } ?? (clock >= item.modified ? clock - item.modified : .max)
            let threshold = isOpenForWriting(item.path) ? policy.openIdleNanoseconds : policy.closedIdleNanoseconds
            // A write after this check moves `modified` past the cutoff and skips the file when an idle delay applies.
            if idle >= threshold { eligible.append((item, threshold == 0 ? .max : item.modified)) }
        }
        if largestFirst { eligible.sort { $0.item.pendingLength > $1.item.pendingLength } }
        else { eligible.sort { $0.item.modified < $1.item.modified } }
        // The service throttled this account a moment ago (pauseForSlowDown): a background or `.sync` pass starts no
        // upload until the pause ends and returns at once, as a pass that met the 429 itself did (a `synchronize` never
        // waits out the pause); an explicit flush goes ahead.
        if policy.respectsBackoff, !eligible.isEmpty, uploadsPausedFor != nil { eligible = [] }
        if policy.uploadsSideBySide, !pressure, tuning.uploadLanes > 1 || tuning.changesPerMinute != nil {
            uploadSideBySide(eligible.map {
                ($0.item.path, $0.cutoff, max($0.item.size, $0.item.tail?.size ?? 0, $0.item.pendingLength))
            }, waitsForChangeBudget: policy.waitsForChangeBudget, respectsBackoff: policy.respectsBackoff)
        } else {
            for candidate in eligible {
                if isClosed { break }
                do { try syncOne(candidate.item.path, modifiedNoLaterThan: candidate.cutoff) }
                catch let error as DriveError where error.code == EAGAIN && policy.respectsBackoff { break }
                catch {}
            }
        }
        if conflictCopies { saveConflictCopies(respectingBackoff: policy.respectsBackoff) }
        try? shareConflictRecords()
        reclaimIdleWindowsUploadLocks()
        let remaining = try uploads()
        // Storage refused uploads as read-only: learn whether another Mac took the drive.
        if remaining.contains(where: { $0.lastErrno == EROFS }) { _ = try? ownedElsewhere(refresh: true) }
        return remaining
    }
    /// Uploads a pass's changes side by side: changes up to `smallUploadBytes` upload up to `tuning.uploadLanes` at a
    /// time, oldest first; a larger one goes alone once those before it are done. Background passes stop starting uploads
    /// when this Mac's change budget for the minute is spent; `.sync` passes (`waitsForChangeBudget`) pace across the
    /// window so all non-backoff files drain without hitting 429s. Both stop when storage asks to slow down (EAGAIN:
    /// `rate_limited`, `too_many_uploads`), and when an upload fails offline or as too old (stopsUploadPass); a file
    /// refused on a full drive doesn't stop the others. Each file keeps its own retry backoff, as before.
    private func uploadSideBySide(_ eligible: [(path: String, cutoff: Int64, length: Int64)],
                                  waitsForChangeBudget: Bool = false, respectsBackoff: Bool = true) {
        final class SlowDown: @unchecked Sendable {
            private let lock = NSLock(); private var asked = false
            func ask() { lock.withLock { asked = true } }
            var wasAsked: Bool { lock.withLock { asked } }
        }
        let lanes = DispatchSemaphore(value: max(1, tuning.uploadLanes)), running = DispatchGroup(), slowDown = SlowDown()
        func upload(_ path: String, _ cutoff: Int64, reservation: UUID) {
            do {
                try syncOne(path, modifiedNoLaterThan: cutoff, budgeted: true,
                            waitsForChangeBudget: waitsForChangeBudget, shouldStopWaiting: { slowDown.wasAsked },
                            budgetReservation: reservation)
            } catch let error as DriveError where error.code == EAGAIN && respectsBackoff {
                slowDown.ask()
            } catch where stopsUploadPass(error) {
                // Offline, or refused as too old: every upload after this one would fail the same way.
                slowDown.ask()
            } catch {}
        }
        for candidate in eligible {
            let small = candidate.length <= Self.smallUploadBytes
            if small { lanes.wait() } else { running.wait() }
            guard !isClosed, !slowDown.wasAsked,
                  let reservation = reserveChangeBudget(2, wait: waitsForChangeBudget, shouldStop: { slowDown.wasAsked }) else {
                if small { lanes.signal() }
                break
            }
            guard small else { upload(candidate.path, candidate.cutoff, reservation: reservation); continue }
            running.enter()
            uploadLaneQueue.async {
                defer { lanes.signal(); running.leave() }
                upload(candidate.path, candidate.cutoff, reservation: reservation)
            }
        }
        running.wait()
    }
    /// Counts `count` changes sent to storage now against `tuning.changesPerMinute`, in the shared budget (ChangeBudget).
    /// `inFlight`: an upload about to start, counted until it finishes (finishChangeBudgetReservation).
    @discardableResult
    private func noteStorageChanges(_ count: Int, inFlight: Bool = false) -> UUID {
        guard tuning.changesPerMinute != nil else { return UUID() }
        let window = changeBudgetWindowNanoseconds
        if !inFlight { changeBudget.note(count, window: window); return UUID() }
        return changeBudget.begin(count, window: window)
    }
    /// Atomically checks and reserves `count` changes in this minute's budget (`tuning.changesPerMinute`), shared with
    /// every process and drive of the account (ChangeBudget), under a unique token, so concurrent upload lanes and
    /// processes cannot overshoot the cap and an unused reservation refunds only itself. In-flight reservations stay
    /// until completed (`finishChangeBudgetReservation`) or refunded, or their process is gone. Nil while storage asked
    /// to slow down (pauseForSlowDown) or the budget is spent, unless `wait`: then it paces until older changes leave the
    /// window or the pause ends, unless the engine closes or `shouldStop` fires.
    private func reserveChangeBudget(_ count: Int, wait: Bool = false, shouldStop: () -> Bool = { false }) -> UUID? {
        let limit = tuning.changesPerMinute
        if let limit, count > limit { return nil }
        let window = changeBudgetWindowNanoseconds
        while !isClosed && !shouldStop() {
            // Without a limit only a pause holds uploads back, and nothing is counted.
            let answer = limit.map { changeBudget.reserve(count, limit: $0, window: window) }
                ?? (changeBudget.pausedFor(window: window).map { .paused($0) } ?? .reserved(UUID()))
            switch answer {
            case .reserved(let id): return id
            // Throttled meanwhile: stop, waiting or not (the pass ends as on a 429 of its own).
            case .paused: return nil
            case .wait(let remaining):
                guard wait else { return nil }
                Thread.sleep(forTimeInterval: Double(min(max(remaining, 1_000_000), 50_000_000)) / 1_000_000_000)
            }
        }
        return nil
    }
    private func refundChangeBudget(_ reservation: UUID) {
        changeBudget.refund(reservation, window: changeBudgetWindowNanoseconds)
    }
    private func finishChangeBudgetReservation(_ reservation: UUID, count: Int = 2) {
        guard tuning.changesPerMinute != nil else { changeBudget.refund(reservation, window: changeBudgetWindowNanoseconds); return }
        changeBudget.finish(reservation, count: count, window: changeBudgetWindowNanoseconds)
    }
    /// The service throttles this person (429 `rate_limited`, DriveError.rateLimited): no background upload starts, in
    /// any process on the account, for as long as it said (Retry-After), or 15 s when it didn't. Other EAGAINs (one busy
    /// chunk, a locked keychain, a drive of another storage) end the pass as before but pause nothing.
    private func pauseForSlowDown(_ error: Error) {
        guard let failure = error as? DriveError, failure.code == EAGAIN, failure.rateLimited else { return }
        let wait = failure.retryAfterSeconds.map { UInt64(max(1, $0)) * 1_000_000_000 } ?? ChangeBudget.defaultPause
        changeBudget.pause(wait, window: changeBudgetWindowNanoseconds)
    }
    /// How long background uploads stay paused after storage asked to slow down; nil when they aren't.
    var uploadsPausedFor: TimeInterval? {
        changeBudget.pausedFor(window: changeBudgetWindowNanoseconds).map { Double($0) / 1_000_000_000 }
    }
    /// Makes room in a full journal by uploading one part of the largest change (waiting first for an upload of it in
    /// flight), so a writer waits for about one part's upload rather than everything pending.
    private func drainOnePart() throws {
        let pending: [Journal] = try lock.withLock { try db.all("journal") }
        // Largest first; one that can't upload (refused, failing) leaves room to the next.
        let candidates = pending.filter { $0.state != "conflict" && !Housekeeping.staysLocal($0.path) && $0.lastErrno != EROFS && $0.lastErrno != EPERM }
            .sorted { $0.pendingLength > $1.pendingLength }
        for candidate in candidates.prefix(8) {
            do { _ = try uploadOnce(candidate.path, modifiedNoLaterThan: .max); return } catch {}
        }
    }
    /// Files storage refused as full wait for their retry, which can be up to `longestFullBackoff`. Once storage has room
    /// for one (an upgrade, space freed on another device), it is due at once: with `available`, the free bytes storage
    /// just reported (Engine.capacity); without, it asks the backend, whose answer is cached (ParaAir Cloud: a minute),
    /// only when such a file waits. Only free space that grew since the last look counts: storage also answers "full"
    /// for reasons its free bytes don't show (too many files, its own physical check), and a capacity that stays the
    /// same must not cut every backoff short, pass after pass. Never throws: a failure leaves the retries as they were.
    private func makeFullUploadsDue(available: Int64? = nil) {
        func growth(_ item: Journal) -> Int64 { item.effective.size - (item.base?.size ?? 0) }
        let clock = now()
        guard let waiting = try? lock.withLock({ () -> [Journal] in
            let all: [Journal] = try db.all("journal")
            return all.filter { item in
                item.lastErrno == EDQUOT && item.state != "conflict" && item.nextAttemptAt.map { !isDue($0, longest: Self.longestUploadBackoff, at: clock) } == true
            }
        }) else { return }
        guard !waiting.isEmpty else {
            // Free, as the volume asks anyway: the next refusal is then measured against a recent answer.
            if let available { memory.withLock { lastFullRoom = available } }
            return
        }
        guard let room = available ?? (try? backend.capacity())?.availableBytes else { return }
        let grew = memory.withLock { () -> Bool in
            defer { lastFullRoom = room }
            return room > (lastFullRoom ?? -1)
        }
        guard grew else { return }
        let fits = waiting.filter { growth($0) <= room }
        guard !fits.isEmpty else { return }
        try? lock.withLock {
            for candidate in fits {
                guard var item: Journal = try db.get("journal", candidate.path), item.transactionID == candidate.transactionID,
                      item.lastErrno == EDQUOT, item.nextAttemptAt != nil else { continue }
                item.nextAttemptAt = nil
                try db.put("journal", item.path, item)
            }
        }
    }
    /// Background passes do nothing while offline, probing at most every 15 s.
    /// BYO metadata is local, so its probe always succeeds and backoff applies instead.
    private func reachableForBackgroundUpload() throws -> Bool {
        guard try lock.withLock({ offline }) else { return true }
        let uptime = DispatchTime.now().uptimeNanoseconds
        let due = memory.withLock { () -> Bool in
            if let last = lastProbe, uptime &- last < 15_000_000_000 { return false }
            lastProbe = uptime; return true
        }
        guard due else { return false }
        do { _ = try backend.stat("/") }
        catch { return !isOfflineError(error) }
        try lock.withLock { offline = false }
        return true
    }
    private func syncOne(_ path: String, modifiedNoLaterThan cutoff: Int64 = .max,
                         budgeted: Bool = false, waitsForChangeBudget: Bool = false,
                         shouldStopWaiting: () -> Bool = { false }, budgetReservation: UUID? = nil) throws {
        assert(!lock.isHeldByCurrentThread, "Uploads must not run under the drive state lock")
        guard !Housekeeping.staysLocal(path) else {
            if let budgetReservation { refundChangeBudget(budgetReservation) }
            return
        }
        // Large changes upload in parts, and a tail written meanwhile becomes the next journal: keep going while what
        // remains was written before this call (fsync means everything written so far). Changes made since stay for
        // a later pass, so a file that keeps changing never holds this call. "Since" is uptime (touched), not the wall
        // clock: after the clock went back, data written before this call can carry a later `modified`.
        let started = DispatchTime.now().uptimeNanoseconds
        var reservation = budgetReservation
        while try uploadOnce(path, modifiedNoLaterThan: cutoff, budgetReservation: reservation) {
            reservation = nil
            let writtenSince = memory.withLock { lastWrite[path].map { $0 > started } ?? false }
            let hasEligibleTail = try lock.withLock {
                guard let next: Journal = try db.get("journal", path) else { return false }
                return next.state != "conflict" && (next.sealed || (!writtenSince && next.modified <= cutoff))
            }
            guard hasEligibleTail else { break }
            if budgeted {
                guard let nextToken = reserveChangeBudget(2, wait: waitsForChangeBudget, shouldStop: shouldStopWaiting) else { break }
                reservation = nextToken
            }
        }
    }
    /// One upload of `path`'s journal. True when it published and a tail left a newer journal behind.
    private func uploadOnce(_ path: String, modifiedNoLaterThan cutoff: Int64, budgetReservation: UUID? = nil) throws -> Bool {
        var continues = false
        var unspentReservation = budgetReservation
        var spentReservation: UUID?
        defer {
            if let unspentReservation { refundChangeBudget(unspentReservation) }
            if let spentReservation { finishChangeBudgetReservation(spentReservation) }
        }
        let begun = memory.withLock { dropGeneration }
        try legacyUploadLock.withShared {
        let pathLock = try uploadLock(for: path)
        try pathLock.withLock {
        // Whether an earlier attempt of this identity may already have published.
        var prior = true
        // A delete is dropping, or dropped while this waited for the lock, this file's change instead of uploading it
        // (discardNewFile): a caller waiting for it to publish learns it didn't.
        if memory.withLock({ removing.contains(path) || (droppedAt[path] ?? 0) > begun }) {
            throw DriveError(ECANCELED, "The file was deleted before it uploaded")
        }
        guard var pending: Journal = try lock.withLock({
            guard var item: Journal = try db.get("journal", path) else { return nil }
            if item.state == "conflict" { throw DriveError(ESTALE, Self.conflictMessage) }
            if !item.sealed && item.modified > cutoff { return nil }
            // Parts only while the journal is under pressure, where draining and short waits matter; otherwise a file
            // uploads in one commit, so a finished copy doesn't become hundreds of stored versions.
            if !item.sealed, Double(try directoryAllocation(journal)) >= UploadPolicy.background.pressureFraction * Double(journalLimit) {
                splitForUpload(&item)
            }
            prior = item.mayHaveApplied ?? true
            item.sealed = true; item.mayHaveApplied = true
            try db.put("journal", path, item); return item
        }) else { return }
        let sealedAt = DispatchTime.now().uptimeNanoseconds
        let commit = FileCommit(transactionID: pending.transactionID, path: path, expectedVersion: pending.base?.version,
                                finalSize: pending.size, baseVisibleSize: pending.baseVisibleSize, mode: pending.mode,
                                extents: pending.segments.map { WriteExtent(offset: $0.offset, length: $0.length, blobURL: journal.appendingPathComponent($0.blob)) })
        baselineTraffic(publisher)
        // A reserve and a commit.
        if let reserved = unspentReservation {
            unspentReservation = nil
            spentReservation = reserved
        } else {
            spentReservation = noteStorageChanges(2, inFlight: true)
        }
        do {
            let published: FileEntry
            do { published = try publisher.commit(commit); recordTraffic(on: publisher) }
            catch { recordTraffic(on: publisher); throw error }
            try lock.withLock {
                try db.transaction { try settlePublished(path, as: published); try recordPublished(published) }
                // Published: a failed cleanup is not a failed upload. Later passes reclaim the payloads.
                offline = false; noteIndexChange(); try? persistTraffic(); try? recoverOrphans()
                continues = (try db.get("journal", path) as Journal?) != nil
            }
            self.published(path, lock: pathLock, sealedAt: sealedAt)
            onPublished?(published)
        } catch {
            pauseForSlowDown(error)
            // This Mac couldn't connect, so the commit wasn't sent: the reservation goes back, so a pass of such failures
            // doesn't spend the minute's budget and then wait for it. (`.attemptNotDispatched` alone isn't enough: chunk
            // requests before the commit report it too. A connection lost after earlier requests of this upload went
            // still refunds, which leaves the budget at most one change high.) A full drive and the other failures keep
            // the reservation: something may have reached storage.
            if let failure = error as? DriveError, failure.disposition == .attemptNotDispatched, Self.couldNotConnect(failure.code),
               let unsent = spentReservation {
                spentReservation = nil
                refundChangeBudget(unsent)
            }
            // A namespace errno from the publishing step is ambiguous. Once the commit
            // fence reports this transaction absent, it is a namespace rejection.
            var disposition = (error as? DriveError)?.disposition ?? .ambiguous
            if disposition == .ambiguous, let code = (error as? DriveError)?.code, [ENOENT, ENOTDIR, EISDIR].contains(code),
               (try? publisher.commitStatus(transactionID: commit.transactionID, path: path, expectedVersion: commit.expectedVersion)) == .absent {
                disposition = .transactionAbsent
            }
            try lock.withLock {
            let failure = error as? DriveError
            let code = failure?.code ?? EIO
            // An upload stopped on purpose (an unmount, or a delete dropping the change) didn't fail.
            let (closing, stopped) = memory.withLock { (closed, closed || removing.contains(path)) }
            switch (code, disposition) {
            case (ESTALE, _), (EEXIST, _):
                pending.state = "conflict"
            case (ENOENT, .transactionAbsent), (ENOTDIR, .transactionAbsent), (EISDIR, .transactionAbsent):
                // The namespace changed under the file; the journal is kept as a conflict.
                pending.state = "conflict"
            case (_, .transactionAbsent):
                rotate(&pending)
            case (_, .attemptNotDispatched) where !prior && !closing:
                rotate(&pending)
            default:
                // Ambiguous, or not dispatched after an attempt that may have applied: keep this identity so a replay
                // hits its receipt. Stopped by an unmount: keep it too, so the next mount resumes the upload storage may
                // still hold open (and its reservation) instead of opening another.
                pending.mayHaveApplied = true
            }
            if !stopped {
                let failures = (pending.failures ?? 0) + 1, clock = now()
                pending.failures = failures
                if pending.failingSince == nil { pending.failingSince = clock }
                pending.nextAttemptAt = clock + Self.uploadBackoff(failures: failures, code: code)
                pending.lastErrno = code
                pending.lastError = "Remote commit failed (errno \(code)); local data is retained"
            }
            if !stopped, isOfflineError(error) { offline = true }
            try? persistTraffic()
            // Write back only over the transaction this attempt sealed (before any rotation
            // above). Once it is gone, a writer may have started a new one, which must stay.
            if let current: Journal = try db.get("journal", path), current.transactionID == commit.transactionID {
                // Contents no longer in flight take the tail back; a sealed identity awaiting its outcome keeps it apart.
                var next = pending
                next.tail = current.tail
                if !next.sealed || next.state == "conflict" { next.foldTail() }
                try db.put("journal", path, next)
            }
            }
            throw error
        }
        }
        }
        return continues
    }
    /// The per-path upload lock: `<state>/uploads/<sha256(path)>.lock`. At most
    /// 1,024 are cached; the cache drops paths that no longer have journals.
    private func uploadLock(for path: String) throws -> StateLock {
        if let cached = memory.withLock({ pathLocks[path] }) { return cached }
        let live: Set<String>? = memory.withLock({ pathLocks.count >= 1024 })
            ? Set(try lock.withLock { () -> [Journal] in try db.all("journal") }.map(\.path)) : nil
        let name = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined() + ".lock"
        let made = try StateLock(uploadLocks.appendingPathComponent(name), replaceable: true)
        return memory.withLock {
            if let cached = pathLocks[path] { return cached }
            if let live { pathLocks = pathLocks.filter { live.contains($0.key) } }
            if pathLocks.count < 1024 { pathLocks[path] = made }
            return made
        }
    }
    /// After a publication, while still holding the path lock: drop its lock file
    /// and idle record unless a newer write arrived.
    private func published(_ path: String, lock pathLock: StateLock, sealedAt: UInt64) {
        let pending = (try? lock.withLock { () -> Journal? in try db.get("journal", path) }) ?? nil
        guard pending == nil else { return }
        pathLock.removeFileWhileHeld()
        memory.withLock {
            pathLocks[path] = nil
            if let written = lastWrite[path], written <= sealedAt { lastWrite[path] = nil }
        }
    }
    /// On Windows (`removeFileWhileHeld` skips unlinking open handles to avoid NTFS delete-pending `EACCES`),
    /// reclaims unreferenced `.lock` files under an exclusive `upload.lock` using `dwShareMode = 0` +
    /// `FILE_FLAG_DELETE_ON_CLOSE` so only files with zero open handles across all processes are removed.
    private func reclaimIdleWindowsUploadLocks() {
        #if os(Windows)
        legacyUploadLock.tryWithExclusive {
            let liveNames: Set<String> = {
                guard let journals: [Journal] = try? lock.withLock(timeout: 0.2, { try db.all("journal") }) else { return [] }
                let livePaths = Set(journals.map(\.path))
                memory.withLock { pathLocks = pathLocks.filter { livePaths.contains($0.key) } }
                return Set(livePaths.map { p in
                    SHA256.hash(data: Data(p.utf8)).map { String(format: "%02x", $0) }.joined() + ".lock"
                })
            }()
            guard let entries = try? FileManager.default.contentsOfDirectory(at: uploadLocks, includingPropertiesForKeys: nil) else { return }
            for entry in entries where entry.pathExtension == "lock" && !liveNames.contains(entry.lastPathComponent) {
                PlatformFS.unlinkIfUnopened(entry)
            }
        }
        #endif
    }
    private func touched(_ path: String) {
        let uptime = DispatchTime.now().uptimeNanoseconds
        memory.withLock { lastWrite[path] = uptime }
    }
    public func uploads() throws -> [UploadRecord] {
        try lock.withLock {
            let pending: [Journal] = try db.all("journal")
            return pending.filter { !Housekeeping.staysLocal($0.path) }.map { item in
                UploadRecord(transactionID: item.transactionID, path: item.path, logicalSize: item.effective.size,
                             pendingBytes: item.allSegments.reduce(0) { $0 + DurableIO.allocatedBytes(journal.appendingPathComponent($1.blob)) },
                             state: item.state, lastError: item.lastError, lastErrno: item.lastErrno, failures: item.failures ?? 0,
                             failingSinceNanoseconds: item.failingSince, pendingSinceNanoseconds: item.createdAt ?? item.modified,
                             modifiedNanoseconds: item.modified)
            }
        }
    }
    /// Backend volume size, or nil when the backend reports none. Available space
    /// excludes the local journal, which still has to upload.
    public func capacity() throws -> VolumeCapacity? {
        guard var value = try backend.capacity() else { return nil }
        makeFullUploadsDue(available: value.availableBytes)
        let pending = try lock.withLock { try uploadableJournalAllocation() }
        value.availableBytes = max(0, value.availableBytes - pending)
        return value
    }
    public func move(_ source: String, to destination: String) throws {
        let from = try canonicalPath(source), to = try canonicalPath(destination)
        try validateNewName(to)
        try refuseIfReadOnly(from)
        if Housekeeping.isRefused(from) { throw DriveError(ENOENT, "No such file") }
        if Housekeeping.isRefused(to) { throw DriveError(EACCES, "macOS system folders are not stored on this drive") }
        let localFrom = Housekeeping.isLocalOnly(from), localTo = Housekeeping.isLocalOnly(to)
        if localFrom || localTo {
            // AppleDouble companions follow their file's renames, so both ends stay on this Mac.
            guard localFrom && localTo else { throw DriveError(EACCES, "macOS housekeeping files stay on this Mac") }
            return try moveLocal(from, to: to)
        }
        if from == to, from != "/" { _ = try stat(from); return }
        guard from != "/", to != "/", !contains(from, to) else { throw DriveError(EINVAL, "Invalid rename") }
        do { try settleChanges(under: [from, to]) }
        catch where isRefusedForNow(error) { return try moveWithWaitingChanges(from, to: to, refusal: error) }
        try moveInStorage(from, to: to)
    }
    /// The rename in storage, once every change at either name and beneath has uploaded, except the waiting changes in
    /// `carrying` (by transaction), which follow the rename here (moveWithWaitingChanges).
    private func moveInStorage(_ from: String, to: String, carrying: Set<String> = []) throws {
        let fence = try unfenced { try lock.withLock { () -> String in
            // Namespace changes require connectivity. Flush affected files first
            // so rename cannot orphan a journal or erase an acknowledged save.
            let pending: [Journal] = try db.all("journal")
            guard !pending.contains(where: { !Housekeeping.staysLocal($0.path) && (contains(from, $0.path) || contains(to, $0.path))
                                              && !(carrying.contains($0.transactionID) && contains(from, $0.path)) }) else {
                throw DriveError(EBUSY, "File changed during rename preparation; retry after saving")
            }
            // Until the rename ends, no journal starts at either name or beneath (writers wait for the fence).
            if try fenced(from, beneath: true) || fenced(to, beneath: true) { throw Fenced([(from, true), (to, true)]) }
            return try beginFence([from, to])
        } }
        defer { endFence(fence) }
        noteStorageChanges(1)
        let moved: FileEntry?
        do { moved = try backend.moveReturningEntry(from, to: to) }
        catch { forgetAfterFailedChange([from, to], after: error, releasingFence: fence); throw error }
        try lock.withLock {
            try releaseFenceInLock(fence)
            noteIndexChange()
            // The rename is in storage: record it first, right after the fence's release under the same lock, before
            // anything that may fail. Recorded later, a failure in between left the destination "absent" and the source
            // showing, and a lookup in another process could record what it fetched before the rename.
            try db.transaction {
                // Only what the rename touched: both names and everything beneath them, and the two folders' listings.
                try noteNamespaceChange(from); try noteNamespaceChange(to)
                try forgetSubtree(from); try forgetSubtree(to); try removeFromSavedListing(from)
                // What this Mac remembered as absent at the destination is there now; the source is gone.
                try db.deleteSubtree("absent", to); try db.put("absent", from, Absence(verified: now(), seq: try advanceSeq()))
                if let moved, moved.path == to { try record(moved); try updateSavedListing(with: moved) } else { try dropSavedListing(parent(to)) }
                // Cached content remains evictable; pin snapshots must be recreated.
                try invalidatePins(under: from); try invalidatePins(under: to)
                // The waiting changes follow: storage moved the versions they change, so each uploads under its new name.
                let pending: [Journal] = try db.all("journal")
                for var item in pending where carrying.contains(item.transactionID) && !Housekeeping.staysLocal(item.path) && contains(from, item.path) {
                    try db.delete("journal", item.path)
                    item.path = to + item.path.dropFirst(from.count)
                    item.base?.path = item.path
                    try db.put("journal", item.path, item)
                }
            }
            // Housekeeping files written meanwhile follow too.
            let pending: [Journal] = try db.all("journal")
            try rekeyLocalFiles(pending, from: from, to: to)
            try rekeyConflictRecords(from: from, to: to)
        }
    }
    /// Storage refuses a change for now (the drive is full, or the workspace read-only: `isRefusedForNow`) but still
    /// takes renames and deletes (policies 12.6 and 16.1).
    private func isRefusedForNow(_ error: Error) -> Bool {
        guard let code = (error as? DriveError)?.code else { return false }
        return code == EDQUOT || code == EROFS
    }
    /// Whether a waiting change can follow a rename, or go with a delete, without uploading first: nothing of it can
    /// have reached storage (never sent, or the service fenced it), so no upload of it lands later at the old name.
    private func canSetAside(_ item: Journal) -> Bool {
        item.state != "conflict" && !item.sealed && item.mayHaveApplied == false
    }
    /// Runs `body` holding the upload locks of `paths`, taken in order so two callers never wait on each other. No upload
    /// of those paths starts or runs meanwhile.
    private func withUploadLocks<T>(_ paths: [String], _ body: ([String: StateLock]) throws -> T) throws -> T {
        let ordered = Array(Set(paths)).sorted()
        return try legacyUploadLock.withShared {
            var held: [String: StateLock] = [:]
            func take(_ index: Int) throws -> T {
                guard index < ordered.count else { return try body(held) }
                let pathLock = try uploadLock(for: ordered[index])
                return try pathLock.withLock { held[ordered[index]] = pathLock; return try take(index + 1) }
            }
            return try take(0)
        }
    }
    /// A rename whose files have changes storage refuses for now (audit NEW-1, DE-4). Each change must be one that never
    /// reached storage (canSetAside), and nothing may wait at the destination, or the refusal stands. A file that
    /// exists only on this Mac is renamed here, if storage has nothing at the new name; anything else is renamed in
    /// storage and its waiting changes follow, to upload under the new names once storage takes them.
    private func moveWithWaitingChanges(_ from: String, to: String, refusal: Error) throws {
        func waiting() throws -> [Journal] {
            let pending: [Journal] = try lock.withLock { try db.all("journal") }
            return pending.filter { !Housekeeping.staysLocal($0.path) && (contains(from, $0.path) || contains(to, $0.path)) }
        }
        let before = try waiting()
        guard !before.isEmpty, before.allSatisfy({ contains(from, $0.path) && !contains(to, $0.path) && canSetAside($0) }) else { throw refusal }
        if before.count == 1, before[0].path == from, before[0].base == nil {
            // Only on this Mac: storage must have nothing at the new name, which the upload would otherwise replace.
            _ = try stat(parent(to))
            do { _ = try backend.stat(to); throw refusal } catch let error as DriveError where error.code == ENOENT {}
            return try withUploadLocks([from]) { locks in
                try unfenced { try lock.withLock {
                    if try fenced(from, beneath: true) || fenced(to, beneath: true) { throw Fenced([(from, true), (to, true)]) }
                    guard var item: Journal = try db.get("journal", from), item.base == nil, canSetAside(item),
                          try !db.all("journal").contains(where: { (other: Journal) in contains(to, other.path) }) else { throw refusal }
                    try db.transaction {
                        try noteNamespaceChange(from); try noteNamespaceChange(to)
                        try db.delete("journal", from); try forgetSubtree(from); try forgetSubtree(to)
                        try dropSavedListing(parent(from)); try dropSavedListing(parent(to)); try db.deleteSubtree("absent", to)
                        item.path = to
                        try db.put("journal", to, item)
                        try invalidatePins(under: from); try invalidatePins(under: to)
                    }
                } }
                memory.withLock { lastWrite[to] = lastWrite.removeValue(forKey: from) ?? lastWrite[to] }
                if let pathLock = locks[from] { published(from, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds) }
            }
        }
        try withUploadLocks(before.map(\.path)) { locks in
            // Under the locks no upload of them runs: the changes are as they were, or the refusal stands.
            let now = try waiting()
            guard Set(now.map(\.transactionID)) == Set(before.map(\.transactionID)), now.allSatisfy(canSetAside) else { throw refusal }
            try moveInStorage(from, to: to, carrying: Set(now.map(\.transactionID)))
            let uptime = DispatchTime.now().uptimeNanoseconds
            memory.withLock {
                for item in now { if let written = lastWrite.removeValue(forKey: item.path) { lastWrite[to + item.path.dropFirst(from.count)] = written } }
            }
            for (path, pathLock) in locks { published(path, lock: pathLock, sealedAt: uptime) }
        }
    }
    public func remove(_ value: String, directory: Bool) throws {
        let path = try canonicalPath(value)
        try refuseIfReadOnly(path)
        guard path != "/" else { throw DriveError(EBUSY, "Cannot remove the drive root") }
        if Housekeeping.staysLocal(path) {
            try lock.withLock {
                guard (try db.get("journal", path) as Journal?) != nil else { throw DriveError(ENOENT, "No such file") }
                try noteNamespaceChange(path, listing: false)
                try db.delete("journal", path); try recoverOrphans()
            }
            return
        }
        // A file that never reached storage is gone once its change is: nothing to upload first, nothing to remove there.
        if !directory, try discardNewFile(path) { return }
        do { try settleChanges(under: [path]) }
        catch where !directory && isRefusedForNow(error) { return try removeWithWaitingChange(path, refusal: error) }
        try removeInStorage(path, directory: directory)
    }
    /// Deleting a stored file whose change storage refuses for now (audit NEW-1): over the limit, the edit that pushed
    /// the drive over can't upload, and deleting the file is how to make room. The file is removed in storage first;
    /// only then does its change go. The change must be one that never reached storage (canSetAside), or the refusal
    /// stands. A removal that fails keeps the change.
    private func removeWithWaitingChange(_ path: String, refusal: Error) throws {
        try withUploadLocks([path]) { locks in
            guard let item: Journal = try lock.withLock({ try db.get("journal", path) }), item.base != nil, canSetAside(item) else { throw refusal }
            try removeInStorage(path, directory: false, dropping: [item.transactionID])
            memory.withLock {
                dropGeneration &+= 1; droppedAt[path] = dropGeneration
                if droppedAt.count > 1024 { let recent = dropGeneration &- 512; droppedAt = droppedAt.filter { $0.value > recent } }
            }
            if let pathLock = locks[path] { published(path, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds) }
        }
    }
    /// The removal in storage, once every change at the path and beneath has uploaded, except the changes in `dropping`
    /// (by transaction), which go with the file once storage removed it.
    private func removeInStorage(_ path: String, directory: Bool, dropping: Set<String> = []) throws {
        let fence = try unfenced { try lock.withLock { () -> String in
            let pending: [Journal] = try db.all("journal")
            guard !pending.contains(where: { !Housekeeping.staysLocal($0.path) && contains(path, $0.path) && !dropping.contains($0.transactionID) }) else {
                throw DriveError(EBUSY, "File changed during removal preparation; retry after saving")
            }
            if try fenced(path, beneath: true) { throw Fenced(path, beneath: true) }
            return try beginFence([path])
        } }
        defer { endFence(fence) }
        noteStorageChanges(1)
        // Set once something beneath was removed: a later failure leaves storage changed all the same.
        var removedLeftovers = false
        do {
            do { try backend.remove(path, directory: directory) }
            catch let error as DriveError where directory && error.code == ENOTEMPTY {
                // Earlier versions stored housekeeping files. They are hidden now, but
                // storage still counts them, so a folder holding only those is emptied.
                let leftovers = try backend.list(path)
                guard !leftovers.isEmpty, leftovers.allSatisfy(Housekeeping.hides) else { throw error }
                for entry in leftovers { try backend.remove(entry.path, directory: entry.kind == .directory); removedLeftovers = true }
                try backend.remove(path, directory: true)
            }
        } catch {
            forgetAfterFailedChange([path], after: removedLeftovers ? DriveError(EIO, "Removal partly done") : error, releasingFence: fence)
            throw error
        }
        try lock.withLock {
            try releaseFenceInLock(fence)
            let pending: [Journal] = try db.all("journal")
            noteIndexChange()
            // The removal is in storage: record it in one transaction, before the payload cleanup, which may fail
            // (recoverOrphans) and is not a failed removal. Later passes reclaim what it leaves.
            try db.transaction {
                for item in pending where contains(path, item.path) && (Housekeeping.staysLocal(item.path) || dropping.contains(item.transactionID)) {
                    try db.delete("journal", item.path)
                }
                let records: [ConflictCopyRecord] = try db.all("conflictcopy")
                for record in records where contains(path, record.path) { try db.delete("conflictcopy", record.path) }
                // Only what the removal touched: the path and everything beneath it, and its folder's listing.
                try noteNamespaceChange(path); try forgetSubtree(path); try removeFromSavedListing(path)
                try db.put("absent", path, Absence(verified: now(), seq: try advanceSeq()))
                try invalidatePins(under: path)
            }
            try? recoverOrphans()
        }
    }
    /// Renames a local-only file. The destination folder must exist; an existing
    /// local-only destination is replaced, as rename(2) does.
    private func moveLocal(_ from: String, to: String) throws {
        _ = try stat(parent(to))
        try unfenced { try lock.withLock {
            if try fenced(from) || fenced(to) { throw Fenced([(from, false), (to, false)]) }
            guard var item: Journal = try db.get("journal", from) else { throw DriveError(ENOENT, "No such file") }
            guard from != to else { return }
            try noteNamespaceChange(from, listing: false); try noteNamespaceChange(to, listing: false)
            item.path = to
            try db.transaction { try db.delete("journal", from); try db.put("journal", to, item) }
            try recoverOrphans()
        } }
        touched(to)
    }
    /// After a rename in storage, local-only files inside `from` follow it, and those
    /// inside a replaced `to` go with it.
    private func rekeyLocalFiles(_ pending: [Journal], from: String, to: String) throws {
        let local = pending.filter { Housekeeping.staysLocal($0.path) }
        guard !local.isEmpty else { return }
        try db.transaction {
            for item in local where contains(to, item.path) { try db.delete("journal", item.path) }
            for var item in local where item.path != from && contains(from, item.path) {
                try db.delete("journal", item.path)
                item.path = to + item.path.dropFirst(from.count)
                try db.put("journal", item.path, item)
            }
        }
        // Payloads of replaced files; a failed cleanup is not a failed rename. Later passes reclaim them.
        try? recoverOrphans()
    }
    /// Records of conflict copies follow a rename; those of copies a rename replaced go.
    private func rekeyConflictRecords(from: String, to: String) throws {
        let records: [ConflictCopyRecord] = try db.all("conflictcopy")
        guard records.contains(where: { contains(from, $0.path) || contains(to, $0.path) }) else { return }
        try db.transaction {
            for record in records where contains(to, record.path) && !contains(from, record.path) { try db.delete("conflictcopy", record.path) }
            for var record in records where contains(from, record.path) {
                try db.delete("conflictcopy", record.path)
                record.path = to + record.path.dropFirst(from.count)
                try db.put("conflictcopy", record.path, record)
            }
        }
    }
    /// Deleting a file that was never published (a new file whose upload hasn't landed) drops its change here, so an
    /// upload that keeps failing never blocks the delete and nothing is sent for a file about to go. An upload of it in
    /// flight is stopped first. A change an earlier attempt may have published asks storage's commit fence, which also
    /// stops a late arrival: absent, it is dropped; published or unknown, it is kept and the delete goes on as for any
    /// stored file (upload, then remove). True when the change was dropped.
    private func discardNewFile(_ path: String) throws -> Bool {
        // First, so no upload of it starts; one in flight keeps the transaction read below until it ends.
        memory.withLock { _ = removing.insert(path) }
        var cancelled: String?, dropped = false
        defer {
            memory.withLock { _ = removing.remove(path) }
            if let cancelled, !dropped { publisher.cancelCommit(transactionID: cancelled, cancelled: false) }
        }
        guard let item: Journal = try lock.withLock({ try db.get("journal", path) }), item.base == nil, item.state != "conflict" else { return false }
        publisher.cancelCommit(transactionID: item.transactionID, cancelled: true)
        cancelled = item.transactionID
        try legacyUploadLock.withShared {
            let pathLock = try uploadLock(for: path)
            try pathLock.withLock {
                guard let item: Journal = try lock.withLock({ try db.get("journal", path) }), item.base == nil, item.state != "conflict" else { return }
                if item.mayHaveApplied != false {
                    guard (try? publisher.commitStatus(transactionID: item.transactionID, path: path, expectedVersion: nil)) == .absent else { return }
                }
                try lock.withLock {
                    guard let current: Journal = try db.get("journal", path), current.transactionID == item.transactionID else { return }
                    try db.transaction {
                        try db.delete("journal", path); try db.delete("metadata", path)
                        // A conflict copy deleted before it uploaded takes its record along, as remove does.
                        try db.delete("conflictcopy", path)
                        // Storage never had it; its folder's listing goes anyway, as it showed the file from the journal.
                        try noteNamespaceChange(path); try dropSavedListing(parent(path)); try invalidatePins(under: path)
                    }
                    dropped = true
                    memory.withLock {
                        dropGeneration &+= 1; droppedAt[path] = dropGeneration
                        if droppedAt.count > 1024 { let recent = dropGeneration &- 512; droppedAt = droppedAt.filter { $0.value > recent } }
                    }
                    // Dropped: a failed cleanup is not a failed delete. Later passes reclaim the payloads.
                    try? recoverOrphans()
                }
                if dropped { published(path, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds) }
            }
        }
        return dropped
    }
    private func settleChanges(under paths: [String]) throws {
        let pending: [Journal] = try lock.withLock { try db.all("journal") }
        for item in pending where paths.contains(where: { contains($0, item.path) }) { try syncOne(item.path) }
    }
    /// Drops every saved listing and records when, so a listing another request or process began earlier isn't saved
    /// over the change (listingsDroppedSince).
    private func invalidateListings() throws {
        try db.clear("listing"); try db.clear("listingat")
        let seq = try advanceSeq()
        try db.put("feed", "listings", ListingsDropped(at: now(), seq: seq))
    }
    /// Under the state lock: whether saved listings were dropped after `startSeq`, by this or another process.
    private func listingsDroppedSince(_ startSeq: UInt64, started: Int64? = nil) throws -> Bool {
        guard let mark: ListingsDropped = try db.get("feed", "listings") else { return false }
        if mark.seq == 0, let started { return mark.at >= started }
        return mark.seq > startSeq
    }
    /// Under the state lock: notes a namespace change this Mac makes at `path`, and in its folder's listing unless
    /// `listing` is false (a journal only: listings show pending files from the journal), so requests in flight since
    /// before don't record what they found (changedLocallySince, listingChangedSince).
    private func noteNamespaceChange(_ path: String, listing: Bool = true) throws {
        let clock = now(), seq = try advanceSeq()
        try db.put("nschange", path, NamespaceChange(path: path, at: clock, seq: seq))
        if listing, path != "/" { try db.put("lschange", parent(path), NamespaceChange(path: parent(path), at: clock, seq: seq)) }
        changesSincePrune += 1
        guard changesSincePrune >= 256 else { return }
        changesSincePrune = 0
        // Only marks stamped more than 10 minutes ago go. One stamped in the future (the clock went back since) stays: it
        // may be another process's fresh change, and a kept mark costs only a row (marks order by `seq`, not time).
        let stale = clock - 600_000_000_000
        for kind in ["nschange", "lschange"] {
            for old in try db.all(kind, as: NamespaceChange.self) where old.at < stale { try db.delete(kind, old.path) }
        }
    }
    /// Under the state lock: whether this Mac changed the namespace at `path`, or at a folder above it, after
    /// `startSeq` (noteNamespaceChange), in any process on the drive's state.
    private func changedLocallySince(_ startSeq: UInt64, at path: String) throws -> Bool {
        var current = path
        while true {
            if let mark: NamespaceChange = try db.get("nschange", current), mark.seq > startSeq { return true }
            guard current != "/" else { return false }
            current = parent(current)
        }
    }
    /// Under the state lock: whether `folder`'s listing may have changed here after `startSeq`: a change in it,
    /// or to it or a folder above it.
    private func listingChangedSince(_ startSeq: UInt64, folder: String) throws -> Bool {
        if let mark: NamespaceChange = try db.get("lschange", folder), mark.seq > startSeq { return true }
        return try changedLocallySince(startSeq, at: folder)
    }
    /// Under the state lock: records an entry this Mac just published, and puts it into its folder's saved listing
    /// (storage answered for that one name), noting the change.
    private func recordPublished(_ entry: FileEntry) throws {
        try noteNamespaceChange(entry.path); try record(entry); try updateSavedListing(with: entry)
    }
    /// Under the state lock: puts `entry`, which this Mac just made, published or renamed in storage, into its folder's
    /// saved listing if one is saved, instead of dropping the listing.
    private func updateSavedListing(with entry: FileEntry) throws {
        guard entry.path != "/", var saved: [FileEntry] = try db.get("listing", parent(entry.path)) else { return }
        saved.removeAll { $0.path == entry.path }
        if !Housekeeping.hides(entry) { saved.append(entry) }
        try db.put("listing", parent(entry.path), saved)
    }
    /// Under the state lock: takes `path` out of its folder's saved listing, if one is saved.
    private func removeFromSavedListing(_ path: String) throws {
        guard path != "/", var saved: [FileEntry] = try db.get("listing", parent(path)) else { return }
        saved.removeAll { $0.path == path }
        try db.put("listing", parent(path), saved)
    }
    private func dropSavedListing(_ folder: String) throws {
        try db.delete("listing", folder); try db.delete("listingat", folder)
    }
    /// Under the state lock: forgets the metadata and saved listings of `path` and everything beneath it.
    private func forgetSubtree(_ path: String) throws {
        try db.deleteSubtree("metadata", path); try db.deleteSubtree("listing", path); try db.deleteSubtree("listingat", path)
    }
    /// Whether a mkdir, rename or removal that failed with `error` may have changed storage, or showed that what this
    /// Mac remembers there is wrong. Neither when it never reached storage (offline, signed out, storage refusing this
    /// version) or storage refused it outright (no permission, read-only, full, an invalid name): `.attemptNotDispatched`,
    /// which ParaAir Cloud reports for transport failures and 4xx answers, and only when no earlier attempt of the call
    /// may have applied. A refusal that contradicts this Mac's view (EEXIST, ENOENT, ...) or an unknown outcome
    /// (a lost reply, a 5xx, a backend that doesn't say) may have.
    private func failedChangeMayHaveAltered(_ error: Error) -> Bool {
        guard let failure = error as? DriveError else { return true }
        if [EEXIST, ENOENT, ENOTDIR, EISDIR, ENOTEMPTY, ESTALE].contains(failure.code) { return true }
        return failure.disposition != .attemptNotDispatched
    }
    /// After a mkdir, rename or removal at `paths` failed in storage, or its answer was lost (it may have happened all
    /// the same): forgets what this Mac remembers there and beneath (metadata, absences, listings) and the folders'
    /// listings, and notes the change, so the next lookups ask storage. A failure that changed nothing and contradicts
    /// nothing (failedChangeMayHaveAltered) keeps it all, so a pinned folder stays readable offline. Takes the state
    /// lock; never throws, so the storage error is what the caller reports.
    private func forgetAfterFailedChange(_ paths: [String], after error: Error, releasingFence fence: String? = nil) {
        guard failedChangeMayHaveAltered(error) else {
            if let fence { endFence(fence) }
            return
        }
        try? lock.withLock {
            if let fence { try? releaseFenceInLock(fence) }
            try db.transaction {
                for path in paths {
                    try noteNamespaceChange(path); try forgetSubtree(path); try db.deleteSubtree("absent", path)
                    if path != "/" { try dropSavedListing(parent(path)) }
                }
            }
        }
    }

    /// Fences this process holds (shared by its engines, which may share a drive's state). Guarded by `fenceLock`.
    private static var heldFences = Set<String>()
    private static let fenceLock = NSLock()
    /// Under the state lock: whether a namespace change in flight (NamespaceFence) covers `path`, at it or a folder above
    /// it, or with `beneath` anything under it too. Fences of processes that are gone are dropped.
    private func fenced(_ path: String, beneath: Bool = false) throws -> Bool {
        let fences: [NamespaceFence] = try db.all("nsbusy")
        guard !fences.isEmpty else { return false }
        let clock = now(), me = PlatformFS.currentProcessID()
        var covered = false
        for fence in fences {
            // Older than 10 minutes is a leftover. A fence stamped in the future (the clock went back since it began) is
            // not: whether it is live is the holder's to say.
            let live = fence.at > clock - 600_000_000_000
                && (fence.pid == me ? Self.fenceLock.withLock { Self.heldFences.contains(fence.id) } : PlatformFS.isProcessAlive(fence.pid))
            guard live else { try db.delete("nsbusy", fence.id); continue }
            if fence.paths.contains(where: { contains($0, path) || (beneath && contains(path, $0)) }) { covered = true }
        }
        return covered
    }
    /// Under the state lock: fences `paths` for a namespace change about to go to storage; returns its id.
    private func beginFence(_ paths: [String]) throws -> String {
        let id = UUID().uuidString
        try db.put("nsbusy", id, NamespaceFence(id: id, paths: paths, pid: PlatformFS.currentProcessID(), at: now()))
        _ = Self.fenceLock.withLock { Self.heldFences.insert(id) }
        return id
    }
    /// Under the state lock: drops `id` before committing post-change journal/metadata mutations.
    private func releaseFenceInLock(_ id: String) throws {
        try db.delete("nsbusy", id)
        _ = Self.fenceLock.withLock { Self.heldFences.remove(id) }
    }
    /// Ends a fence, whatever happened to its request. Takes the state lock if still held.
    private func endFence(_ id: String) {
        guard Self.fenceLock.withLock({ Self.heldFences.contains(id) }) else { return }
        try? lock.withLock { try db.delete("nsbusy", id) }
        _ = Self.fenceLock.withLock { Self.heldFences.remove(id) }
    }
    /// Runs `body`, which takes the state lock and throws Fenced while a namespace change in flight covers its path,
    /// until it doesn't, waiting outside the lock: in-process and cross-process changes alike end within one storage
    /// request. EBUSY after two minutes.
    private func unfenced<T>(_ body: () throws -> T) throws -> T {
        let deadline = DispatchTime.now() + 120
        while true {
            do { return try body() } catch let fence as Fenced { try waitOut(fence, deadline: deadline) }
        }
    }
    /// The waits between checks of a fence: short at first, since most end within one storage request, then longer.
    static let fenceWaits: [TimeInterval] = [0.002, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2]
    /// Waits until no fence covers what `fence` names, checking the state database only (no storage request, which
    /// the caller's retry makes once), backing off from 2 ms to 200 ms. EBUSY at `deadline`.
    private func waitOut(_ fence: Fenced, deadline: DispatchTime) throws {
        var attempt = 0
        repeat {
            guard DispatchTime.now() < deadline else { throw DriveError(EBUSY, "A rename or deletion is in progress here; retry") }
            // Nothing fenced (a change here since the checks): a short breath, then the checks again.
            guard !fence.paths.isEmpty else { Thread.sleep(forTimeInterval: Self.fenceWaits[0]); return }
            Thread.sleep(forTimeInterval: Self.fenceWaits[min(attempt, Self.fenceWaits.count - 1)])
            attempt += 1
        } while try lock.withLock(timeout: 10, { try fence.paths.contains { try fenced($0.path, beneath: $0.beneath) } })
    }
    /// Marks pins covering `path` incomplete. A pin in progress learns of it at completion.
    private func invalidatePins(under path: String, except pinning: String? = nil) throws {
        // Finder rewriting .DS_Store in a pinned folder changes nothing a pin holds.
        guard !Housekeeping.staysLocal(path) else { return }
        let pins: [PinStatus] = try db.all("pin")
        for var pin in pins where pin.path != pinning && (contains(path, pin.path) || contains(pin.path, path)) {
            pin.complete = false; pin.lastError = "Content or namespace changed; pin again to refresh the offline snapshot"
            try db.put("pin", pin.path, pin)
        }
    }

    /// Pins incrementally: bookkeeping takes the state lock per file and fetches run
    /// outside it, so reads and edits continue. Completion, under one lock
    /// acquisition, fails with EBUSY if an edit is pending and ESTALE if the
    /// content changed during the pin.
    public func pin(_ value: String) throws {
        let path = try canonicalPath(value)
        try lock.withLock { try db.put("pin", path, PinStatus(path: path, complete: false, fileCount: 0, lastError: nil)) }
        var fileCount = 0
        do {
            var stack = [path]
            var pinnedFiles = Set<String>()
            while let next = stack.popLast() {
                guard let entry = try pinnedEntry(next, pin: path) else { throw DriveError(EBUSY, "Upload pending edits before pinning") }
                if entry.kind == .directory {
                    stack.append(contentsOf: try list(next, exceptPin: path).map(\.path).filter { !Housekeeping.staysLocal($0) }); continue
                }
                var offset: Int64 = 0
                while offset < entry.size {
                    _ = try block(entry, offset: offset, key: blockKey(entry, offset: offset), cachedLength: nil, mustPersist: true)
                    offset += Int64(blockSize)
                }
                // Do not report a completed snapshot if content changed while downloading.
                // An edit made meanwhile fails the pin at completion instead.
                if let latest = try pinnedEntry(next, pin: path), latest.version != entry.version {
                    throw DriveError(ESTALE, "File changed while pinning")
                }
                try lock.withLock { try removeObsoleteBlocks(for: entry) }
                pinnedFiles.insert(next)
                fileCount += 1
            }
            try lock.withLock {
                let pending: [Journal] = try db.all("journal")
                if pending.contains(where: { !Housekeeping.staysLocal($0.path) && contains(path, $0.path) }) {
                    throw DriveError(EBUSY, "Files changed while pinning; pin again after they upload")
                }
                // invalidatePins records a change on the pin's row; an unpin removes it.
                guard let current: PinStatus = try db.get("pin", path), current.lastError == nil else {
                    throw DriveError(ESTALE, "Content changed while pinning")
                }
                try removeMissingPinnedBlocks(under: path, keeping: pinnedFiles)
                try db.put("pin", path, PinStatus(path: path, complete: true, fileCount: fileCount, lastError: nil))
            }
        } catch {
            try lock.withLock {
                // An unpin during the pin stays unpinned.
                guard var pin: PinStatus = try db.get("pin", path) else { return }
                pin.complete = false; pin.fileCount = fileCount
                pin.lastError = "Pin incomplete (errno \((error as? DriveError)?.code ?? EIO)); downloaded blocks are retained"
                try db.put("pin", path, pin)
            }
            throw error
        }
    }
    /// The remote entry a pin snapshots: fetched now, or the recorded metadata
    /// while offline. Nil while an edit of `path` is pending.
    private func pinnedEntry(_ path: String, pin: String) throws -> FileEntry? {
        let fetched = try refreshMetadataIfNeeded(path, force: true, exceptPin: pin)
        return try lock.withLock(timeout: 10) {
            if let _: Journal = try db.get("journal", path) { return nil }
            if let fetched { return fetched }
            guard let stored: Metadata = try db.get("metadata", path) else {
                throw DriveError(EBUSY, "The drive namespace is changing; retry")
            }
            return stored.entry
        }
    }
    public func unpin(_ value: String) throws {
        try lock.withLock { try db.delete("pin", canonicalPath(value)); try trimCache(to: cacheLimit) }
    }
    @discardableResult public func evictCache() throws -> Int64 {
        try lock.withLock {
            let before = try allocatedCache().evictable
            try trimCache(to: 0)
            return before - (try allocatedCache().evictable)
        }
    }
    public func allocatedLocalBytes(_ value: String) throws -> Int64 {
        try lock.withLock(timeout: 10) {
            let path = try canonicalPath(value)
            let blocks: [Block] = try db.all("block")
            let pending: [Journal] = try db.all("journal")
            let cached = blocks.filter { contains(path, $0.path) }.reduce(Int64(0)) { $0 + DurableIO.allocatedBytes(cache.appendingPathComponent($1.key)) }
            let dirty = pending.filter { contains(path, $0.path) }.flatMap(\.allSegments).reduce(Int64(0)) { $0 + DurableIO.allocatedBytes(journal.appendingPathComponent($1.blob)) }
            return cached + dirty
        }
    }
    public func status() throws -> DriveStatus {
        try lock.withLock {
            try persistTraffic()
            let sizes = try allocatedCache(), uploads = try uploads()
            let pending = try uploadableJournalAllocation()
            let total = try directoryAllocation(root)
            let traffic: TransferMetrics = try db.get("metrics", "traffic") ?? TransferMetrics()
            return DriveStatus(cacheBytes: sizes.evictable, pinnedBytes: sizes.pinned, pendingWriteBytes: pending,
                               stateBytes: max(0, total - sizes.evictable - sizes.pinned - pending), totalAllocatedBytes: total,
                               cacheLimitBytes: cacheLimit, maxJournalBytes: journalLimit, minFreeBytes: reserve,
                               availableBytes: try DurableIO.freeBytes(root), pendingUploads: uploads.count,
                               conflictedUploads: uploads.filter { $0.state == "conflict" }.count,
                               pins: try db.all("pin"), offline: offline, objectReadBytes: traffic.objectReadBytes,
                               objectGetRequests: traffic.objectGetRequests, indexBackup: try indexBackupStatus(),
                               ownedElsewhere: try db.get("index", "owner"),
                               failingUploads: UploadFailureSummary.make(uploads, now: now()))
        }
    }
    private func pinPaths() throws -> [String] { let pins: [PinStatus] = try db.all("pin"); return pins.map(\.path) }
    private func removeObsoleteBlocks(for entry: FileEntry) throws {
        let blocks: [Block] = try db.all("block")
        for block in blocks where block.path == entry.path && block.version != entry.version {
            try db.delete("block", block.key)
            let file = cache.appendingPathComponent(block.key)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
    private func removeMissingPinnedBlocks(under path: String, keeping paths: Set<String>) throws {
        let blocks: [Block] = try db.all("block"), pending: [Journal] = try db.all("journal")
        let separatePins = try pinPaths().filter { $0 != path }
        for block in blocks where contains(path, block.path) && !paths.contains(block.path) {
            if separatePins.contains(where: { contains($0, block.path) }) || pending.contains(where: { $0.path == block.path }) { continue }
            try db.delete("block", block.key)
            let file = cache.appendingPathComponent(block.key)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
    private func allocatedCache() throws -> (evictable: Int64, pinned: Int64) {
        let pins = try pinPaths(), blocks: [Block] = try db.all("block")
        var evictable: Int64 = 0, pinned: Int64 = 0
        for block in blocks {
            let bytes = DurableIO.allocatedBytes(cache.appendingPathComponent(block.key))
            if pins.contains(where: { contains($0, block.path) }) { pinned += bytes } else { evictable += bytes }
        }
        return (evictable, pinned)
    }
    private func trimCache(to limit: Int64) throws {
        let pins = try pinPaths(), blocks: [Block] = try db.all("block")
        let evictable = blocks.filter { block in !pins.contains { contains($0, block.path) } }.sorted { $0.accessed < $1.accessed }
        var bytes = evictable.reduce(Int64(0)) { $0 + DurableIO.allocatedBytes(cache.appendingPathComponent($1.key)) }
        for block in evictable where bytes > limit {
            let file = cache.appendingPathComponent(block.key), size = DurableIO.allocatedBytes(file)
            try db.delete("block", block.key)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            bytes -= size
        }
    }
    /// Before the first fetch or commit through `source`, remembers its counters, so
    /// traffic from before this engine used it is not counted.
    private func baselineTraffic(_ source: StorageBackend) {
        let id = ObjectIdentifier(source)
        guard memory.withLock({ trafficSeen[id] == nil }), let sample = try? source.transferMetrics() else { return }
        memory.withLock { if trafficSeen[id] == nil { trafficSeen[id] = sample } }
    }
    /// One sample after each fetch or commit. The counters' growth since the last
    /// sample is this engine's traffic, so concurrent fetches are counted once and a
    /// counter that dips (a rotated connection) only delays the count.
    private func recordTraffic(on source: StorageBackend) {
        // Counters are observability, never a reason to fail an otherwise
        // durable operation. A process killed mid-read can undercount.
        guard let sample = try? source.transferMetrics() else { return }
        let id = ObjectIdentifier(source)
        memory.withLock {
            guard var seen = trafficSeen[id] else { trafficSeen[id] = sample; return }
            unrecordedTraffic.objectReadBytes += max(0, sample.objectReadBytes - seen.objectReadBytes)
            unrecordedTraffic.objectGetRequests += max(0, sample.objectGetRequests - seen.objectGetRequests)
            seen.objectReadBytes = max(seen.objectReadBytes, sample.objectReadBytes)
            seen.objectGetRequests = max(seen.objectGetRequests, sample.objectGetRequests)
            trafficSeen[id] = seen
        }
    }
    /// Under the state lock: adds traffic recorded since the last call to the persisted total.
    private func persistTraffic() throws {
        let delta = memory.withLock { () -> TransferMetrics in defer { unrecordedTraffic = TransferMetrics() }; return unrecordedTraffic }
        guard delta.objectReadBytes > 0 || delta.objectGetRequests > 0 else { return }
        var total = (try? db.get("metrics", "traffic", as: TransferMetrics.self)) ?? TransferMetrics()
        total.objectReadBytes += delta.objectReadBytes; total.objectGetRequests += delta.objectGetRequests
        try? db.put("metrics", "traffic", total)
    }

    // MARK: Changes that need a decision

    /// The largest journal payload a run of sequential writes grows to before the next one starts.
    static let maxPayloadBytes: Int64 = 64 << 20
    /// How much of one file's changes an upload carries; more uploads in parts (splitForUpload).
    static let uploadPartBytes: Int64 = 64 << 20
    static let conflictMessage = "This file changed elsewhere. Your copy is kept on this Mac until you choose which to keep."
    /// The file system type ParaAir volumes report (FSShortName in the extension's Info.plist).
    static let fileSystemName = "streamdrive"

    /// Pending changes that never upload by themselves: conflicts, and changes storage refuses from this Mac (EROFS)
    /// or to this member (EPERM). Each waits for keepMine, exportChange or keepTheirs.
    public func changesNeedingDecision() throws -> [UploadRecord] { try uploads().filter(\.needsDecision) }

    /// A name for this Mac's copy of `path` that nothing in its folder uses yet:
    /// "Report (conflict 2026-10-23).docx", then "Report (conflict 2026-10-23 2).docx".
    public func suggestedCopyName(for value: String, date: Date = Date()) throws -> String {
        let path = try canonicalPath(value), folder = parent(path)
        let taken = Set(try list(folder).map(\.name))
        return Self.copyName((path as NSString).lastPathComponent, date: date) { taken.contains($0) }
    }
    /// The same naming without a listing; `taken` says which names are in use.
    public static func copyName(_ name: String, date: Date, taken: (String) -> Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        let stem = (name as NSString).deletingPathExtension, suffix = (name as NSString).pathExtension
        var attempt = 1
        while true {
            let label = "conflict " + formatter.string(from: date) + (attempt > 1 ? " \(attempt)" : "")
            let candidate = "\(stem) (\(label))" + (suffix.isEmpty ? "" : "." + suffix)
            if !taken(candidate) { return candidate }
            attempt += 1
        }
    }

    /// Keeps this Mac's copy of a conflicted file as a new file named `name` in the same
    /// folder, which uploads like any new file; `path` then shows the version in storage.
    /// Parts of the copy still shared with the version it was based on are read first, from
    /// the cache or storage. When storage no longer has that version (ESTALE), nothing changes.
    @discardableResult
    public func keepMine(_ value: String, as name: String) throws -> FileEntry {
        let path = try canonicalPath(value)
        // By scalar: a `/` followed by a combining mark is one character to Swift, so `contains("/")` misses it.
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\0") else {
            throw DriveError(EINVAL, "Choose a name without slashes, up to 255 bytes")
        }
        guard name.utf8.count <= 255 else {
            throw DriveError(ENAMETOOLONG, "Choose a name of at most 255 bytes")
        }
        let target = try canonicalPath((parent(path) == "/" ? "" : parent(path)) + "/" + name)
        try validateNewName(target)
        guard target != path, !Housekeeping.staysLocal(target) else { throw DriveError(EINVAL, "Choose another name for your copy") }
        try refuseIfReadOnly(target)
        do { _ = try stat(target); throw DriveError(EEXIST, "Something named “\(name)” is already in this folder") }
        catch let error as DriveError where error.code == ENOENT {}
        do { guard try stat(parent(target)).kind == .directory else { throw DriveError(ENOTDIR, "The file’s folder is gone") } }
        catch let error as DriveError where error.code == ENOENT {
            throw DriveError(ENOENT, "The file’s folder no longer exists in storage. Export your copy instead.")
        }
        return try withDecision(path) { item in
            // A change storage refused to this member (EPERM) may still be welcome as a new file, as in a folder where
            // they may only create.
            guard item.state == "conflict" || item.lastErrno == EPERM else {
                throw DriveError(EROFS, "This drive doesn’t accept new files from this Mac. Export your copy instead.")
            }
            try fillFromBase(path, item)
            // The version in storage the change lost to, recorded with the copy before its base is cleared.
            let theirs = (try? backend.stat(path)).flatMap { $0.kind == .file ? $0.version : nil }
            return try lock.withLock {
                try refuseIfUpdateRequired(target)
                if try fenced(path) || fenced(target) { throw DriveError(EBUSY, "A rename or deletion is in progress here. Try again.") }
                guard let current: Journal = try db.get("journal", path), unchanged(current, since: item) else {
                    throw DriveError(EBUSY, "The file changed meanwhile, and its newer change is kept. Try again.")
                }
                guard (try db.get("journal", target) as Journal?) == nil else { throw DriveError(EEXIST, "Something named “\(name)” is already in this folder") }
                // A new file from now on: no base, a fresh identity and no history of failures.
                var copy = current
                copy.path = target; copy.base = nil; copy.baseVisibleSize = 0
                copy.transactionID = UUID().uuidString; copy.id = UInt64.random(in: (1 << 62)..<UInt64.max)
                copy.foldTail()
                copy.sealed = false; copy.state = "pending"; copy.mayHaveApplied = false
                copy.lastError = nil; copy.lastErrno = nil; copy.failures = nil; copy.failingSince = nil; copy.nextAttemptAt = nil
                let record = ConflictCopyRecord(path: target, original: path, baseVersion: current.base?.version, theirsVersion: theirs,
                                                createdAt: now(), settled: false, attempts: 0, nextAttemptAt: nil)
                try db.transaction {
                    try noteNamespaceChange(path, listing: false); try noteNamespaceChange(target, listing: false)
                    try db.delete("journal", path); try db.put("journal", target, copy); try db.put("conflictcopy", target, record)
                    try db.delete("metadata", path); try db.delete("absent", target); try invalidateListings()
                    try invalidatePins(under: path); try invalidatePins(under: target)
                }
                return copy.entry
            }
        }
    }

    /// Writes this Mac's copy of a file that needs a decision to `destination`, outside the
    /// drive, then drops it from the drive as keepTheirs does. For drives that refuse new
    /// files from this Mac, and copies whose folder is gone. An existing `destination` is
    /// replaced only with `replacing`.
    public func exportChange(_ value: String, to destination: URL, replacing: Bool = false) throws {
        let path = try canonicalPath(value)
        guard destination.isFileURL else { throw DriveError(EINVAL, "Choose a file on this Mac") }
        // Exporting into a ParaAir drive would write back through the drive's own extension.
        if PlatformFS.isInsideParaAirFilesystem(destination.deletingLastPathComponent(), fileSystemName: Self.fileSystemName) {
            throw DriveError(EINVAL, "Choose a folder outside your ParaAir drives")
        }
        try withDecision(path) { item in
            try PlatformFS.exportStagedFile(to: destination, size: item.size, modifiedNanoseconds: item.modified,
                                            replacing: replacing) { offset, length in
                try readForDecision(path, offset: offset, length: length)
            }
            do { try discard(path, item) }
            catch let error as DriveError where error.code == EBUSY {
                throw DriveError(EBUSY, "Your copy is saved at \(destination.path), but the file changed meanwhile, so its newer change "
                                 + "stays on the drive. Review it again to decide about that change.")
            }
        }
    }

    /// Drops this Mac's copy of a file that needs a decision, so the version in storage
    /// shows (or nothing, if storage has none). Any other pending change still uploads.
    public func keepTheirs(_ value: String) throws {
        let path = try canonicalPath(value)
        try withDecision(path) { try discard(path, $0) }
    }

    /// Saves this Mac's copy of a conflicted file (or of a change storage refused to this member, EPERM) beside it as
    /// "<stem> (conflict YYYY-MM-DD[ n]).<ext>", as keepMine does: the copy uploads like any new file, the path shows
    /// the version in storage, and conflictCopyInfo tells where the copy came from. No merging, whatever the file type.
    @discardableResult
    public func saveConflictCopy(_ value: String, date: Date = Date()) throws -> FileEntry {
        let path = try canonicalPath(value)
        var attempt = 0
        while true {
            attempt += 1
            // Another copy may take the suggested name meanwhile; the next suggestion skips it.
            do { return try keepMine(path, as: try suggestedCopyName(for: path, date: date)) }
            catch let error as DriveError where error.code == EEXIST && attempt < 3 { continue }
        }
    }

    /// With conflict copies on: every conflict is saved beside its file (saveConflictCopy) and the copy uploads at once.
    /// A failed attempt waits 2 s, doubling up to 15 minutes, unless `respectingBackoff` is false.
    private func saveConflictCopies(respectingBackoff: Bool) {
        guard let pending = try? lock.withLock({ () -> [Journal] in try db.all("journal") }) else { return }
        for item in pending where item.state == "conflict" && !Housekeeping.staysLocal(item.path) {
            let uptime = DispatchTime.now().uptimeNanoseconds
            if respectingBackoff, let retry = memory.withLock({ copyRetries[item.path] }), uptime < retry.at { continue }
            do {
                let copy = try saveConflictCopy(item.path)
                memory.withLock { copyRetries[item.path] = nil }
                try? syncOne(copy.path)
            } catch {
                memory.withLock {
                    let failures = (copyRetries[item.path]?.failures ?? 0) + 1
                    copyRetries[item.path] = (uptime + UInt64(min(900, 2 << min(failures - 1, 9))) * 1_000_000_000, failures)
                }
            }
        }
    }

    /// Sends the records of conflict copies saved on this Mac to storage once the copy has uploaded. Storage without
    /// such records settles them at once; so does a refusal that won't change (the copy is gone, or the service has no
    /// such route). Other failures wait 30 s, doubling up to an hour. Settled records go after 90 days.
    private func shareConflictRecords() throws {
        let clock = now()
        let (records, pending): ([ConflictCopyRecord], Set<String>) = try lock.withLock {
            (try db.all("conflictcopy"), Set((try db.all("journal") as [Journal]).map(\.path)))
        }
        let expired = records.filter { $0.settled && clock - $0.createdAt > 90 * 86_400_000_000_000 }
        let due = records.filter { !$0.settled && !pending.contains($0.path) && isDue($0.nextAttemptAt ?? 0, longest: 3_600_000_000_000, at: clock) }
        if !expired.isEmpty {
            try lock.withLock { for record in expired { try db.delete("conflictcopy", record.path) } }
        }
        guard !due.isEmpty else { return }
        let collaboration = try backend.collaboration()
        for var record in due {
            var settled = true
            if let collaboration {
                do {
                    try collaboration.recordConflictCopy(ParaAirCloudConflictRecord(path: record.path, original: record.original,
                                                                                     baseVersion: record.baseVersion, theirsVersion: record.theirsVersion))
                } catch let error as DriveError where [ENOENT, ENOTDIR, EISDIR, EINVAL, EPROTO, EPERM, ENOTSUP].contains(error.code) {
                } catch {
                    settled = false
                }
            }
            record.settled = settled
            if !settled {
                record.attempts += 1
                record.nextAttemptAt = now() + min(3_600_000_000_000, Int64(30_000_000_000) << Int64(min(record.attempts - 1, 7)))
            }
            try lock.withLock {
                guard let current: ConflictCopyRecord = try db.get("conflictcopy", record.path), current.createdAt == record.createdAt else { return }
                try db.put("conflictcopy", record.path, record)
            }
        }
    }

    /// Where the conflict copy at `path` came from: this Mac's own record when it saved the copy, otherwise the record
    /// storage keeps (another Mac saved it). Nil when the file isn't a known conflict copy.
    public func conflictCopyInfo(_ value: String) throws -> ConflictCopyInfo? {
        let path = try canonicalPath(value)
        if let record: ConflictCopyRecord = try lock.withLock(timeout: 10, { try db.get("conflictcopy", path) }) {
            let created = Date(timeIntervalSince1970: TimeInterval(record.createdAt) / 1_000_000_000)
            return ConflictCopyInfo(path: path, original: record.original, baseVersion: record.baseVersion, theirsVersion: record.theirsVersion,
                                    createdAt: ParaAirCloudJSON.formatDate(created), source: "this-mac")
        }
        guard let collaboration = try backend.collaboration(), let record = try collaboration.conflictCopy(at: path) else { return nil }
        return ConflictCopyInfo(path: record.path, original: record.original, baseVersion: record.baseVersion, theirsVersion: record.theirsVersion,
                                createdAt: record.createdAt, author: record.author, source: "service")
    }

    // MARK: Changes made on other devices

    /// Drops what this Mac remembers about the paths a change feed names: their metadata (a folder's whole subtree
    /// when it moved, was purged or must be rescanned), listings and pin completion, so the next stat or listing asks
    /// storage instead of waiting out the metadata lifetime. `reset` forgets every path. Returns the folders whose
    /// listings changed, parents first as they appear, for Finder to refresh.
    @discardableResult
    public func applyRemoteChanges(_ changes: [ParaAirCloudChange], reset: Bool = false) throws -> [String] {
        var folders: [String] = [], seen = Set<String>()
        func note(_ folder: String) { if !Housekeeping.staysLocal(folder), seen.insert(folder).inserted { folders.append(folder) } }
        try lock.withLock(timeout: 10) {
            try db.transaction {
                let seq = try advanceSeq()
                try db.put("feed", "invalidated", RemoteInvalidation(at: now(), seq: seq))
                if reset { try db.clear("metadata"); try db.clear("absent"); try invalidatePins(under: "/"); note("/") }
                let stale = now() - 600_000_000_000
                for old in try db.all("remotechanged", as: RemoteChangedPath.self) where old.at < stale { try db.delete("remotechanged", old.path) }
                for change in changes {
                    for value in [change.path, change.fromPath].compactMap({ $0 }) {
                        guard let path = try? canonicalPath(value), !Housekeeping.staysLocal(path) else { continue }
                        if path != "/" { try db.put("remotechanged", path, RemoteChangedPath(path: path, at: now())) }
                        if change.kind == "directory" || change.rescan == true { try db.deleteSubtree("metadata", path) }
                        else { try db.delete("metadata", path) }
                        // Whatever this Mac remembered as absent there or beneath (a restored or moved-in folder) may exist now,
                        // and for a created/written item its parent folders exist too.
                        try db.deleteSubtree("absent", path)
                        if value == change.path, change.change != "delete", change.change != "purge" {
                            var ancestor = parent(path)
                            while ancestor != "/" {
                                try db.delete("absent", ancestor)
                                ancestor = parent(ancestor)
                            }
                        }
                        try invalidatePins(under: path)
                        if path != "/" { note(parent(path)) }
                        if change.kind == "directory", change.change != "delete", change.change != "purge", value == change.path { note(path) }
                    }
                }
                try invalidateListings()
            }
        }
        return folders
    }

    /// One page of the drive's change feed after `since` (nil: none, and the cursor to follow from), with what it names
    /// dropped from this Mac's caches (applyRemoteChanges). ENOTSUP for storage without a feed.
    public func readChanges(since: Int64?, limit: Int = 500) throws -> ParaAirCloudChangePage {
        try pullChanges(since: since, limit: limit).page
    }
    /// readChanges, with the folders whose listings the page changed (parents first), for a caller that refreshes them
    /// through the mount before it reports the page (`paraair changes --follow` on a mounted drive).
    public func readChangesAndFolders(since: Int64?, limit: Int = 500) throws -> (page: ParaAirCloudChangePage, folders: [String]) {
        try pullChanges(since: since, limit: limit)
    }
    /// Called by the mounted drive's extension once it has dropped the kernel's caches for what changed in `folder`
    /// (after the refresh marker appeared there). Shared through the state database with every process on the drive.
    public func noteFolderRefreshed(_ folder: String) throws {
        let folder = try canonicalPath(folder)
        try lock.withLock(timeout: 10) { try db.put("refreshed", folder, FolderRefresh(at: now())) }
    }
    /// Whether the extension finished refreshing `folder` at or after `since` (noteFolderRefreshed).
    public func folderRefreshed(_ folder: String, since: Date) throws -> Bool {
        let folder = try canonicalPath(folder), start = Int64(since.timeIntervalSince1970 * 1_000_000_000)
        return try lock.withLock(timeout: 10) { (try db.get("refreshed", folder) as FolderRefresh?).map { $0.at >= start } ?? false }
    }
    private func pullChanges(since: Int64?, limit: Int) throws -> (page: ParaAirCloudChangePage, folders: [String]) {
        guard let feed = try backend.collaboration() else {
            throw DriveError(ENOTSUP, "Only ParaAir Cloud drives have a change feed")
        }
        let page = try feed.changes(since: since, limit: limit)
        guard since != nil, page.reset || !page.changes.isEmpty else { return (page, []) }
        return (page, try applyRemoteChanges(page.changes, reset: page.reset))
    }

    /// Follows the change feed for `consumer` from where it stopped last (the first time, from now on), up to
    /// `maxPages` pages, and applies what it found. Nil for storage without a feed.
    public func followChanges(consumer: String, maxPages: Int = 10) throws -> RemoteChangeBatch? {
        guard try backend.collaboration() != nil else { return nil }
        let saved: FeedCursor? = try lock.withLock(timeout: 10) { try db.get("feed", consumer) }
        var cursor: Int64, changes: [ParaAirCloudChange] = [], folders: [String] = [], reset = false, more = false
        if let start = saved?.cursor {
            cursor = start
            for _ in 0..<max(1, maxPages) {
                let (page, named) = try pullChanges(since: cursor, limit: 500)
                cursor = page.cursor
                more = page.more
                if page.reset { reset = true; more = false; changes = []; folders = named; break }
                changes += page.changes
                for folder in named where !folders.contains(folder) { folders.append(folder) }
                if !page.more { break }
            }
        } else {
            cursor = try pullChanges(since: nil, limit: 1).page.cursor
            // Nothing cached before establishing the baseline cursor (including negative lookups) may mask changes behind it.
            folders = try applyRemoteChanges([], reset: true)
            reset = true
        }
        let reached = cursor
        try lock.withLock(timeout: 10) { try db.put("feed", consumer, FeedCursor(cursor: reached)) }
        return RemoteChangeBatch(changes: changes, folders: folders, reset: reset, cursor: reached, more: more)
    }

    /// Says that a follower of this drive's change feed hears of changes within about a second for the next `lifetime`
    /// (its change stream is up and its last read of the feed succeeded): until then a recorded absence answers
    /// "no such file" for the whole metadata lifetime, in every process on the drive (knownAbsent). Renew it before it
    /// runs out; noteChangeFeedDown ends it at once.
    public func noteChangeFeedLive(for lifetime: TimeInterval) throws {
        let nanoseconds = Int64(max(0, min(lifetime, 600)) * 1_000_000_000)
        try lock.withLock(timeout: 10) { try db.put("feed", "live", FeedLease(at: now(), lifetime: nanoseconds)) }
    }
    /// The follower stopped hearing of changes (its stream closed, the Mac is going to sleep, a read of the feed failed).
    public func noteChangeFeedDown() throws {
        try lock.withLock(timeout: 10) { try db.delete("feed", "live") }
    }
    /// Under the state lock: whether a follower's lease (noteChangeFeedLive) covers `clock`.
    private func changeFeedLive(at clock: Int64) throws -> Bool {
        guard let lease: FeedLease = try db.get("feed", "live") else { return false }
        return clock >= lease.at && clock - lease.at < lease.lifetime
    }

    /// The drive's change stream (ParaAirCloudChangeStream), not started: `handler` hears the newest cursor the service
    /// knows of, then each committed change's cursor, then `.closed` once. A cursor beyond the one `followChanges` last
    /// reached means there is something to follow. Nil for storage that can't push.
    public func changeStream(_ handler: @escaping @Sendable (ParaAirCloudChangeStream.Event) -> Void) throws -> ParaAirCloudChangeStream? {
        try backend.collaboration()?.changeStream(handler)
    }

    /// Forgets what this Mac remembers about `path` after a change made in storage directly, such as a restored
    /// version, so the next stat and read get the new contents.
    public func noteStorageChanged(_ value: String) throws {
        let path = try canonicalPath(value)
        try applyRemoteChanges([ParaAirCloudChange(cursor: 1, change: "write", kind: "file", path: path, at: "", author: ParaAirCloudAuthor())])
    }

    /// After a change made outside the mounted drive (the CLI's restore-version, a conflict decision): forgets what
    /// this Mac remembers about `path` and, when the drive is mounted at `mountPoint`, creates the refresh marker in its
    /// folder, so the drive's extension drops the kernel's cached size and contents at once (takeRemoteChanges).
    public func changedOutsideMount(_ value: String, mountPoint: String?) {
        guard let path = try? canonicalPath(value) else { return }
        try? noteStorageChanged(path)
        if let mountPoint, Housekeeping.isParaAirMount(mountPoint) {
            _ = Housekeeping.touchRefreshMarker(in: parent(path), mountPoint: mountPoint)
        }
    }

    /// Folders the feed reports deleted, or moved away, in `changes`: the kernel may keep showing them, and FSKit can't
    /// drop a folder's cached entry the way it drops a file's.
    public static func foldersGone(_ changes: [ParaAirCloudChange]) -> [String] {
        changes.compactMap { change -> String? in
            guard change.kind == "directory" else { return nil }
            if let from = change.fromPath { return from }
            return change.change == "delete" || change.change == "purge" ? change.path : nil
        }.filter { !Housekeeping.staysLocal($0) && $0 != "/" }
    }
    /// Asks the mounted drive to forget `path`, a folder gone from storage, when it is next removed through the mount.
    public func requestPurge(_ value: String) throws {
        let path = try canonicalPath(value)
        try lock.withLock(timeout: 10) { try db.put("purge", path, PurgeRequest(path: path, at: now())) }
    }
    /// Whether a purge of `path` was asked for in the last 30 seconds. Not used up by a removal: while it stands, every
    /// removal of the folder through the mount is answered without storage (refused if storage still has it), so the
    /// app's own removal can never reach storage, even if another removal of the same path came first.
    public func purgeRequested(_ value: String) throws -> Bool {
        let path = try canonicalPath(value)
        return try lock.withLock(timeout: 10) {
            guard let request: PurgeRequest = try db.get("purge", path) else { return false }
            // A request stamped in the future (the clock went back) still stands: until the app clears it, a removal
            // answered here is safer than one reaching storage.
            return now() - request.at < 30_000_000_000
        }
    }
    /// Ends a purge request once the app's removal returned.
    public func clearPurgeRequest(_ value: String) throws {
        let path = try canonicalPath(value)
        try lock.withLock(timeout: 10) { try db.delete("purge", path) }
    }

    /// The direct children of `folder` that the change feed, or a change made outside the mount, named since the last
    /// call, taken off the list. The mounted drive's extension drops the kernel's caches for them even when a listing
    /// doesn't show the change yet.
    public func takeRemoteChanges(in folder: String) throws -> [String] {
        let folder = try canonicalPath(folder)
        return try lock.withLock(timeout: 10) {
            let taken = try db.all("remotechanged", as: RemoteChangedPath.self).filter { parent($0.path) == folder }.map(\.path)
            if !taken.isEmpty { try db.transaction { for path in taken { try db.delete("remotechanged", path) } } }
            return taken
        }
    }

    /// A range of one stored version of a file (ParaAir Cloud `pv:` versions, from the version history), read from
    /// storage without the cache.
    public func readVersion(_ value: String, version: String, offset: Int64, length: Int) throws -> Data {
        try backend.readSnapshot(canonicalPath(value), version: version, offset: offset, length: length)
    }

    /// Runs `body` with `path`'s journal while holding its upload lock, so no upload or
    /// settling runs meanwhile. Only changes that need a decision qualify.
    private func withDecision<T>(_ path: String, _ body: (Journal) throws -> T) throws -> T {
        assert(!lock.isHeldByCurrentThread, "Decisions read storage and must not run under the drive state lock")
        return try legacyUploadLock.withShared {
            let pathLock = try uploadLock(for: path)
            return try pathLock.withLock {
                guard let item: Journal = try lock.withLock({ try db.get("journal", path) }), !Housekeeping.staysLocal(path),
                      item.state == "conflict" || item.lastErrno == EROFS || item.lastErrno == EPERM else {
                    throw DriveError(ENOENT, "This file has no change waiting for a decision")
                }
                try settleBeforeDecision(path, item, lock: pathLock)
                let result = try body(item)
                published(path, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds)
                return result
            }
        }
    }
    /// A refused change (EROFS, EPERM) whose earlier upload may have reached storage keeps that transaction's identity
    /// until its outcome is known. Before anything drops it, ask storage's commit fence, which also stops a late
    /// arrival from applying: published means there is nothing to decide (EALREADY, and the file shows the published
    /// version); absent means the change never arrived, so a decision may go on; no answer refuses the decision for now.
    /// A conflict needs no check: storage refused it because the version moved, and a replay of an applied
    /// transaction would have answered with its receipt instead.
    private func settleBeforeDecision(_ path: String, _ item: Journal, lock pathLock: StateLock) throws {
        guard item.state != "conflict", item.sealed, item.mayHaveApplied != false else { return }
        let status: CommitStatus
        do { status = try publisher.commitStatus(transactionID: item.transactionID, path: path, expectedVersion: item.base?.version) }
        catch let error as DriveError where error.code == ESTALE { return }
        catch {
            throw DriveError(EIO, "Whether this change already reached storage isn’t known yet, so it is kept. Try again when storage can be reached.")
        }
        switch status {
        case .applied(let entry):
            try lock.withLock {
                guard let current: Journal = try db.get("journal", path), current.transactionID == item.transactionID else { return }
                try db.transaction { try settlePublished(path, as: entry); try recordPublished(entry) }
                offline = false; noteIndexChange(); try recoverOrphans()
            }
            published(path, lock: pathLock, sealedAt: DispatchTime.now().uptimeNanoseconds)
            throw DriveError(EALREADY, "This change already reached storage, so nothing waits for a decision.")
        case .absent, .unknown:
            // .unknown: storage has no commit fence; nothing more can be learned, so the decision goes on as before.
            return
        }
    }
    /// Whether `current` is still the change `item` was read as. A refused change whose
    /// identity rotated stays writable, and a write keeps its identity but moves its
    /// modification time, so both are compared.
    private func unchanged(_ current: Journal?, since item: Journal) -> Bool {
        guard let current else { return false }
        return current.transactionID == item.transactionID && current.modified == item.modified && current.size == item.size
    }
    /// Under the path's upload lock: deletes the journal `item` names, unless it moved on.
    private func discard(_ path: String, _ item: Journal) throws {
        try lock.withLock {
            guard let current: Journal = try db.get("journal", path), unchanged(current, since: item) else {
                throw DriveError(EBUSY, "The file changed meanwhile, and its newer change is kept. Try again.")
            }
            try db.transaction {
                try noteNamespaceChange(path, listing: false); try db.delete("journal", path); try db.delete("metadata", path)
                try invalidateListings(); try invalidatePins(under: path)
            }
            try recoverOrphans()
        }
    }
    /// The local view of a range, which may need the version the change was based on.
    /// Storage that no longer has that version answers ESTALE.
    private func readForDecision(_ path: String, offset: Int64, length: Int) throws -> Data {
        do { return try read(path, offset: offset, length: length) }
        catch let error as DriveError where error.code == ESTALE {
            throw DriveError(ESTALE, "Part of your copy is still the earlier version of the file, and storage no longer has it. "
                             + "Only the version in storage can be kept.")
        }
    }
    /// Copies into the journal every byte the change still takes from its base, so it no
    /// longer needs the base. The copies hold what reads already show, so a crash midway
    /// leaves the same file. Called with the path's upload lock held.
    private func fillFromBase(_ path: String, _ item: Journal) throws {
        var uncovered: [Range<Int64>] = item.baseVisibleSize > 0 ? [0..<item.baseVisibleSize] : []
        for segment in item.segments {
            let covered = segment.offset..<(segment.offset + segment.length)
            uncovered = uncovered.flatMap { range -> [Range<Int64>] in
                guard range.overlaps(covered) else { return [range] }
                return [range.lowerBound..<max(range.lowerBound, covered.lowerBound), min(range.upperBound, covered.upperBound)..<range.upperBound]
                    .filter { !$0.isEmpty }
            }
        }
        // The whole copy must fit in the pending-write journal; say so before copying anything.
        let needed = uncovered.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
        do { try lock.withLock { try ensureJournalSpace(needed) } }
        catch let error as DriveError where error.code == ENOSPC {
            throw DriveError(ENOSPC, "Your copy is too large to keep on the drive from this Mac: it would need "
                             + "\(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more of this Mac’s space for waiting changes. "
                             + "Export your copy instead.")
        }
        for range in uncovered {
            var offset = range.lowerBound
            while offset < range.upperBound {
                let bytes = try readForDecision(path, offset: offset, length: Int(min(range.upperBound - offset, 8 << 20)))
                guard !bytes.isEmpty else { throw DriveError(EIO, "Your copy is shorter than expected") }
                // Written and flushed before taking the state lock, which every drive operation waits on.
                let blob = UUID().uuidString + ".data", url = journal.appendingPathComponent(blob)
                try lock.withLock { try ensureJournalSpace(Int64(bytes.count)) }
                try DurableIO.write(bytes, to: url)
                do {
                    try lock.withLock {
                        if try fenced(path) { throw DriveError(EBUSY, "A rename or deletion is in progress here; retry") }
                        guard var current: Journal = try db.get("journal", path), unchanged(current, since: item) else {
                            throw DriveError(EBUSY, "The file changed meanwhile, and its newer change is kept. Try again.")
                        }
                        // Beneath the local writes, which never overlap these ranges anyway.
                        current.segments.insert(Segment(offset: offset, length: Int64(bytes.count), blob: blob), at: 0)
                        try db.put("journal", path, current)
                    }
                } catch {
                    PlatformFS.unlinkFile(url)
                    throw error
                }
                offset += Int64(bytes.count)
            }
        }
    }

    // MARK: Sequential readahead (cloud tuning only)

    /// The readahead windows of active streams, in blocks. For tests.
    func readaheadWindows() -> [String: Int] { memory.withLock { streams.compactMapValues { $0.window > 0 ? $0.window : nil } } }
    /// Waits until queued prefetches finish. For tests.
    func waitForReadahead() { prefetchQueue.waitUntilAllOperationsAreFinished() }
    /// Detects sequential reads of `path` and queues prefetches of the blocks after
    /// `end`. The window starts at two blocks on the second sequential read and
    /// doubles up to min(maxBlocks, cacheLimit / blockSize / 4); all windows together
    /// stay within half the cache. A seek restarts detection, drops queued work and
    /// cancels prefetches in flight, except those of blocks the reader now reads or is
    /// about to read (within the old window from the new position), so the reader
    /// doesn't share the connection with downloads it no longer needs.
    private func readahead(_ path: String, entry: FileEntry, offset: Int64, end: Int64, hasJournal: Bool) {
        guard tuning.readahead.maxBlocks > 0 else { return }
        let size = Int64(blockSize), cap = min(tuning.readahead.maxBlocks, Int(cacheLimit / size / 4))
        let budget = Int(cacheLimit / 2 / size), uptime = DispatchTime.now().uptimeNanoseconds
        var abandoned: [ParaAirCloudCancellation] = []
        defer { abandoned.forEach { $0.cancel() } }
        let queued = memory.withLock { () -> (generation: UInt64, offsets: [Int64])? in
            streams = streams.filter { uptime &- $0.value.lastUse < 30_000_000_000 }
            guard var stream = streams[path], stream.next == offset, !hasJournal, cap > 0 else {
                if let old = streams[path], old.next != offset {
                    let from = offset / size * size, to = max(end, from + Int64(max(old.window, 1)) * size)
                    abandoned = old.inFlight.filter { $0.key < from || $0.key >= to }.map(\.value)
                }
                streamGenerations &+= 1
                streams[path] = ReadStream(next: end, generation: streamGenerations, lastUse: uptime)
                if streams.count > 64, let oldest = streams.min(by: { $0.value.lastUse < $1.value.lastUse })?.key { streams[oldest] = nil }
                return nil
            }
            stream.next = end; stream.lastUse = uptime
            defer { streams[path] = stream }
            let start = (end + size - 1) / size * size
            guard start < entry.size else { stream.window = 0; return nil }
            let others = streams.reduce(0) { $0 + ($1.key == path ? 0 : $1.value.window) }
            stream.window = min(max(2, stream.window * 2), cap, max(0, budget - others))
            let limit = min(entry.size, start + Int64(stream.window) * size)
            var offsets: [Int64] = [], at = max(start, stream.scheduled)
            while at < limit { offsets.append(at); at += size }
            stream.scheduled = max(stream.scheduled, limit)
            return offsets.isEmpty ? nil : (stream.generation, offsets)
        }
        guard let queued else { return }
        for blockOffset in queued.offsets {
            prefetchQueue.addOperation { [weak self] in
                self?.prefetch(path, entry: entry, offset: blockOffset, generation: queued.generation)
            }
        }
    }
    /// One queued prefetch. Skips a superseded stream, a block already cached or in
    /// flight, and files with local edits. Any failure, such as ESTALE when the
    /// file changed, stops the stream's readahead. Never sets `mustPersist`.
    private func prefetch(_ path: String, entry: FileEntry, offset: Int64, generation: UInt64) {
        let key = blockKey(entry, offset: offset)
        let current = memory.withLock { streams[path]?.generation == generation && flights[key] == nil }
        guard current, cachedBlock(key, length: Int(min(Int64(blockSize), entry.size - offset))) == nil,
              let eligible = try? lock.withLock(timeout: 10, { () -> Bool in
                  let pending: Journal? = try db.get("journal", path), row: Block? = try db.get("block", key)
                  return pending == nil && row == nil
              }), eligible else { return }
        let stop = ParaAirCloudCancellation()
        guard memory.withLock({ () -> Bool in
            guard streams[path]?.generation == generation else { return false }
            streams[path]?.inFlight[offset] = stop
            return true
        }) else { return }
        defer { memory.withLock { if streams[path]?.generation == generation { streams[path]?.inFlight[offset] = nil } } }
        do { _ = try ParaAirCloudCancellation.withScope(stop) { try block(entry, offset: offset, key: key, cachedLength: nil, isPrefetch: true) } }
        catch {
            // A prefetch a seek cancelled says nothing about the file.
            guard !stop.isCancelled else { return }
            memory.withLock { if streams[path]?.generation == generation { streams[path] = nil } }
        }
    }

    // MARK: Folder readahead (cloud tuning only)

    /// The folder readahead windows of active folders, in files. For tests.
    func folderReadaheadWindows() -> [String: Int] { memory.withLock { folderStreams.compactMapValues { $0.window > 0 ? $0.window : nil } } }
    /// Waits until queued folder prefetches finish. For tests.
    func waitForFolderReadahead() { folderPrefetchQueue.waitUntilAllOperationsAreFinished() }
    /// Called when `path` is read from its start. A read of a file further along in name order than the folder's last one
    /// may continue the folder's stream; planning (`planFolderPrefetch`) then checks that the two files are neighbours in
    /// the folder's listing, so unrelated files opened in rising name order fetch nothing. The window starts at four files
    /// and doubles up to `maxFiles`; all folders' windows together stay within a quarter of the cache. Rereading the last
    /// file changes nothing; a read further back restarts detection and drops queued fetches.
    private func folderReadahead(_ path: String) {
        let policy = tuning.folderReadahead
        let fileBytes = min(policy.maxFileBytes, Int64(blockSize))
        guard policy.maxFiles > 0, fileBytes > 0, path != "/" else { return }
        let budget = Int(cacheLimit / 4 / fileBytes), cap = min(policy.maxFiles, budget)
        let folder = parent(path), name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
        let uptime = DispatchTime.now().uptimeNanoseconds
        let queued = memory.withLock { () -> FolderPlan? in
            folderStreams = folderStreams.filter { uptime &- $0.value.lastUse < 30_000_000_000 }
            if var stream = folderStreams[folder], stream.last == name {
                stream.lastUse = uptime; folderStreams[folder] = stream; return nil
            }
            guard var stream = folderStreams[folder], name > stream.last, cap > 0 else {
                folderGenerations &+= 1
                folderStreams[folder] = FolderStream(last: name, scheduled: name, generation: folderGenerations, lastUse: uptime)
                if folderStreams.count > 64, let oldest = folderStreams.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
                    folderStreams[oldest] = nil
                }
                return nil
            }
            let previous = stream.last
            stream.previous = previous; stream.last = name; stream.lastUse = uptime
            defer { folderStreams[folder] = stream }
            guard uptime >= stream.pausedUntil else { stream.window = 0; return nil }
            let others = folderStreams.reduce(0) { $0 + ($1.key == folder ? 0 : $1.value.window) }
            stream.window = min(max(4, stream.window * 2), cap, max(0, budget - others))
            guard stream.window > 0 else { return nil }
            return FolderPlan(generation: stream.generation, window: stream.window, previous: previous, name: name,
                              after: max(name, stream.scheduled), names: stream.names, listingVerified: stream.listingVerified)
        }
        guard let queued else { return }
        folderPrefetchQueue.addOperation { [weak self] in self?.planFolderPrefetch(folder, queued, fileBytes: fileBytes) }
    }
    private struct FolderPlan {
        var generation: UInt64, window: Int, previous: String, name: String, after: String
        var names: [String]?, listingVerified: Int64
    }
    /// The first index in `names` (sorted) whose name is not below `name`.
    private static func lowerBound(_ names: [String], _ name: String) -> Int {
        var low = 0, high = names.count
        while low < high { let mid = (low + high) / 2; if names[mid] < name { low = mid + 1 } else { high = mid } }
        return low
    }
    /// Under the state lock, cheaply: loads the folder's file names once per saved listing, checks that the reader moved
    /// to a neighbouring file (at most one file skipped), then looks at only the next files: those of at most
    /// `fileBytes` at a fresh version, with no local edits and not cached, after `after`, are queued. Nothing while offline.
    private func planFolderPrefetch(_ folder: String, _ plan: FolderPlan, fileBytes: Int64) {
        guard memory.withLock({ folderStreams[folder]?.generation == plan.generation }) else { return }
        typealias Outcome = (names: [String], verified: Int64, adjacent: Bool, files: [(entry: FileEntry, key: String)])
        let outcome = try? lock.withLock(timeout: 10) { () -> Outcome? in
            guard !offline, let stamp: ListingStamp = try db.get("listingat", folder) else { return nil }
            var names = plan.names ?? []
            if plan.names == nil || stamp.verified != plan.listingVerified {
                guard let saved: [FileEntry] = try db.get("listing", folder) else { return nil }
                names = saved.filter { $0.kind == .file }.map(\.name).sorted()
            }
            let at = Self.lowerBound(names, plan.name), before = Self.lowerBound(names, plan.previous)
            guard at < names.count, names[at] == plan.name, before < names.count, names[before] == plan.previous,
                  at > before, at - before <= 2 else { return (names, stamp.verified, false, []) }
            let clock = now(), prefix = folder == "/" ? "/" : folder + "/"
            var files: [(entry: FileEntry, key: String)] = [], counted = 0, index = at + 1
            let scanLimit = min(names.count, at + 1 + plan.window * 4 + 16)
            while index < scanLimit && counted < plan.window {
                let name = names[index], path = prefix + name; index += 1
                guard !Housekeeping.staysLocal(path), let stored: Metadata = try db.get("metadata", path),
                      stored.entry.kind == .file, stored.entry.size > 0, stored.entry.size <= fileBytes else { continue }
                counted += 1
                guard name > plan.after, isFresh(stored.verified, within: metadataLifetime, at: clock),
                      (try db.get("journal", path) as Journal?) == nil else { continue }
                let key = blockKey(stored.entry, offset: 0)
                if (try db.get("block", key) as Block?) != nil { continue }
                files.append((stored.entry, key))
            }
            return (names, stamp.verified, true, files)
        }
        guard let found = outcome ?? nil else { return }
        let proceed = memory.withLock { () -> Bool in
            guard var stream = folderStreams[folder], stream.generation == plan.generation else { return false }
            defer { folderStreams[folder] = stream }
            stream.names = found.names; stream.listingVerified = found.verified
            guard found.adjacent else { stream.window = 0; return false }
            if let furthest = found.files.last?.entry.name { stream.scheduled = max(stream.scheduled, furthest) }
            return true
        }
        guard proceed else { return }
        for (entry, key) in found.files {
            folderPrefetchQueue.addOperation { [weak self] in
                self?.folderPrefetch(folder, entry: entry, key: key, generation: plan.generation)
            }
        }
    }
    /// One queued fetch of a small file. Skips a superseded stream, a file already cached or in flight, and a file with
    /// local edits. A failure pauses the folder's readahead for 30 s and drops its queued fetches; the reader fetches the
    /// file itself.
    private func folderPrefetch(_ folder: String, entry: FileEntry, key: String, generation: UInt64) {
        let current = memory.withLock { folderStreams[folder]?.generation == generation && flights[key] == nil }
        guard current, cachedBlock(key, length: Int(entry.size)) == nil,
              let eligible = try? lock.withLock(timeout: 10, { () -> Bool in
                  let pending: Journal? = try db.get("journal", entry.path), row: Block? = try db.get("block", key)
                  return pending == nil && row == nil && !offline
              }), eligible else { return }
        do { _ = try block(entry, offset: 0, key: key, cachedLength: nil, isPrefetch: true) }
        catch {
            let uptime = DispatchTime.now().uptimeNanoseconds
            memory.withLock {
                guard var stream = folderStreams[folder], stream.generation == generation else { return }
                folderGenerations &+= 1
                stream.generation = folderGenerations; stream.window = 0; stream.pausedUntil = uptime &+ 30_000_000_000
                folderStreams[folder] = stream
            }
        }
    }
    /// Thrown from a writer under the state lock when the journal is full but the
    /// write would fit once other files publish. Caught where no lock is held.
    private struct JournalFull: Error {}
    private func ensureJournalSpace(_ additional: Int64, drainable: Bool = false) throws {
        let used = try directoryAllocation(journal)
        let estimated = (additional + 4095) / 4096 * 4096
        guard used <= journalLimit, estimated <= journalLimit - used else {
            if drainable && estimated <= journalLimit { throw JournalFull() }
            throw DriveError(ENOSPC, "Pending-write journal limit reached; upload before writing more")
        }
        let free = try DurableIO.freeBytes(root)
        if free - estimated - 65_536 < reserve { try trimCache(to: 0) }
        guard try DurableIO.freeBytes(root) - estimated - 65_536 >= reserve else { throw DriveError(ENOSPC, "Write would exceed the local free-space reserve") }
    }
    private func readLocal(_ url: URL, offset: Int64, length: Int) throws -> Data {
        try PlatformFS.readRange(from: url, offset: offset, length: length,
                                 unavailableMessage: "Local cached data is unavailable",
                                 readErrorMessage: "Cannot read local data",
                                 shortMessage: "Local data is incomplete")
    }

    /// Resolves `value` against the drive when Unicode normalization (NFC vs NFD) or, optionally,
    /// case differs from the stored spelling. Returns the stored canonical path when found, or nil.
    public func resolveExistingPath(_ value: String, caseInsensitive: Bool = false) throws -> String? {
        let path = try canonicalPath(value)
        if path == "/" { return "/" }
        // Walk component by component from root so the returned path always carries the stored
        // spelling even when the underlying fixture filesystem (APFS/NTFS) is case-insensitive
        // or normalization-insensitive.
        let components = path.split(separator: "/").map(String.init)
        var current = "/"
        for component in components {
            let entries: [FileEntry]
            do { entries = try list(current) }
            catch let listError as DriveError where listError.code == ENOENT || listError.code == ENOTDIR { return nil }
            if let exact = entries.first(where: { $0.name == component }) {
                current = exact.path
                continue
            }
            let targetNFC = component.precomposedStringWithCanonicalMapping
            if let nfcMatch = entries.first(where: { $0.name.precomposedStringWithCanonicalMapping == targetNFC }) {
                current = nfcMatch.path
                continue
            }
            if caseInsensitive {
                let folded = targetNFC.lowercased()
                // Deterministic choice when case-only siblings exist: lexicographically smallest UTF-8 name.
                let matches = entries
                    .filter { $0.name.precomposedStringWithCanonicalMapping.lowercased() == folded }
                    .sorted { $0.name < $1.name }
                if let first = matches.first {
                    current = first.path
                    continue
                }
            }
            return nil
        }
        return current
    }
    private func directoryAllocation(_ url: URL) throws -> Int64 {
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return 0 }
        var count: Int64 = 0
        while let file = files.nextObject() as? URL { count += DurableIO.allocatedBytes(file) }
        return count
    }
    private func indexBackupStatus() throws -> IndexBackupStatus? {
        // Whether a drive's index is local is learned on its first attempt; until then, nothing to report.
        guard let state: IndexBackupState = try db.get("index", "backup"), !state.notNeeded,
              state.lastBackupAt != nil || state.lastError != nil else { return nil }
        return IndexBackupStatus(lastBackupNanoseconds: state.lastBackupAt, pendingSinceNanoseconds: state.firstChangeAt,
                                 lastError: state.lastError, lastErrno: state.lastErrno)
    }
    /// Refuses a change while storage refuses this version of ParaAir (it couldn't upload, and the person should
    /// update rather than pile up changes only this Mac has), and once another Mac owns the drive. Housekeeping stays
    /// local, so it is never refused.
    private func refuseIfReadOnly(_ path: String) throws {
        guard !Housekeeping.staysLocal(path) else { return }
        try refuseIfUpdateRequired(path)
        guard let owner = try ownedElsewhere(refresh: false) else { return }
        throw DriveError(EROFS, "This drive is now used on \(owner.ownerName ?? "another Mac"). It’s read-only on this Mac.")
    }
    /// EROFS while storage refuses this version of ParaAir. Without I/O, so it can run under the state lock: a change
    /// checks again there, right before the journal changes, because a metadata refresh, an upload or a commit check
    /// on the way may be what learned of the refusal (the cached fallback then hides it from the caller).
    private func refuseIfUpdateRequired(_ path: String) throws {
        guard !Housekeeping.staysLocal(path), backend.updateRequired() else { return }
        throw DriveError(EROFS, Self.updateRequiredMessage)
    }
    /// Runs a lookup a change depends on; storage refusing this version there (ENOTSUP, nothing cached to fall back
    /// on) refuses the change as read-only, like refuseIfUpdateRequired.
    private func readOnlyIfRefused<T>(_ path: String, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as DriveError where error.code == ENOTSUP && !Housekeeping.staysLocal(path)
                                          && ParaAirCloudOutcome.of(error) == .updateRequired {
            throw DriveError(EROFS, Self.updateRequiredMessage)
        }
    }
    /// Starts with the service's own message, so ParaAirCloudOutcome reads it as `.updateRequired`.
    static let updateRequiredMessage = ParaAirCloudErrorCode.clientTooOld.message + ". Until then, this drive is read-only on this Mac."
    /// Whether another Mac owns this drive. After 10 s, asks storage, which answers from its
    /// last check without the network; with `refresh`, storage reads the owner record now.
    /// Offline or unconnected, the saved answer stands. Changes are saved for other
    /// processes (the app, the CLI).
    @discardableResult
    public func ownedElsewhere(refresh: Bool = false) throws -> OwnedElsewhere? {
        let uptime = DispatchTime.now().uptimeNanoseconds
        if !refresh, let cached = memory.withLock({ ownershipChecked }), uptime &- cached.uptime < 10_000_000_000 { return cached.value }
        let (saved, isOffline): (OwnedElsewhere?, Bool) = try lock.withLock(timeout: 10) { (try db.get("index", "owner"), offline) }
        var value = saved
        if !isOffline, let answer = try? backend.ownership(refresh: refresh) {
            if answer.ownedElsewhere {
                if value?.ownerName != answer.ownerName || value == nil { value = OwnedElsewhere(ownerName: answer.ownerName, seenNanoseconds: now()) }
            } else { value = nil }
            // Written only when it changes, so the write path rarely touches the database.
            if value != saved {
                try lock.withLock(timeout: 10) {
                    if let value { try db.put("index", "owner", value) } else {
                        try db.delete("index", "owner")
                        // This Mac owns the drive again: changes storage refused upload on the next pass.
                        let refused: [Journal] = try db.all("journal")
                        for var item in refused where item.lastErrno == EROFS && item.state != "conflict" {
                            if (try? fenced(item.path)) == true { continue }
                            item.lastErrno = nil; item.lastError = nil; item.nextAttemptAt = nil
                            try db.put("journal", item.path, item)
                        }
                    }
                }
            }
        }
        memory.withLock { ownershipChecked = (uptime, value) }
        return value
    }
    /// The saved notices, without storage or the cache walk `status()` does: for polling.
    public func notices() throws -> (indexBackup: IndexBackupStatus?, ownedElsewhere: OwnedElsewhere?) {
        try lock.withLock(timeout: 10) { (try indexBackupStatus(), try db.get("index", "owner")) }
    }
    /// Records, under the state lock, that a change reached storage since the last index
    /// backup. Best effort: the change itself already succeeded, so a failed note must not
    /// turn it into an error; the next change records it again.
    private func noteIndexChange() {
        do {
            var state: IndexBackupState = try db.get("index", "backup") ?? IndexBackupState()
            guard !state.notNeeded else { return }
            let clock = now()
            state.changedAt = clock
            if state.firstChangeAt == nil { state.firstChangeAt = clock }
            try db.put("index", "backup", state)
        } catch {}
    }
    /// Backs up the drive's index into its storage when changes are waiting and the policy
    /// says it is time. Returns whether a backup was made. One runs at a time per engine;
    /// never call it under the state lock. A failure is recorded and rethrown.
    @discardableResult
    public func backupIndexIfDue(policy: IndexBackupPolicy = .standard) throws -> Bool {
        assert(!lock.isHeldByCurrentThread, "Index backups must not run under the drive state lock")
        let (due, previous, changedBefore) = try lock.withLock(timeout: 10) { () -> (Bool, String?, Int64?) in
            guard let state: IndexBackupState = try db.get("index", "backup"), !state.notNeeded,
                  let changed = state.changedAt, let first = state.firstChangeAt else { return (false, nil, nil) }
            // Times are wall clock, persisted across restarts. One in the future means the
            // clock went back; treat that span as elapsed rather than wait for it again.
            let clock = now()
            func elapsed(since time: Int64) -> Int64 { clock >= time ? clock - time : .max }
            if state.failures > 0, let attempt = state.lastAttemptAt {
                let retry = state.lastErrno == EFBIG ? 86_400_000_000_000
                    : min(policy.retryNanoseconds << Int64(min(state.failures - 1, 4)), 3_600_000_000_000)
                if elapsed(since: attempt) < retry { return (false, nil, nil) }
            }
            if let last = state.lastBackupAt, elapsed(since: last) < policy.minIntervalNanoseconds { return (false, nil, nil) }
            return (elapsed(since: changed) >= policy.quietNanoseconds || elapsed(since: first) >= policy.maxDelayNanoseconds,
                    state.lastKey, changed)
        }
        guard due, memory.withLock({ () -> Bool in
            if indexBackupRunning { return false }
            indexBackupRunning = true; return true
        }) else { return false }
        defer { memory.withLock { indexBackupRunning = false } }
        let started = now()
        let key: String?
        do { key = try backend.backupIndex(replacing: previous) }
        catch {
            try lock.withLock(timeout: 10) {
                var state: IndexBackupState = try db.get("index", "backup") ?? IndexBackupState()
                state.lastAttemptAt = now(); state.failures += 1
                state.lastError = (error as? DriveError)?.message ?? error.localizedDescription
                state.lastErrno = (error as? DriveError)?.code
                try db.put("index", "backup", state)
            }
            throw error
        }
        // The backup exists now; failing to record it is a state error, not a failed backup.
        try lock.withLock(timeout: 10) {
            var state: IndexBackupState = try db.get("index", "backup") ?? IndexBackupState()
            if let key {
                state.lastBackupAt = started; state.lastAttemptAt = started; state.lastKey = key
                state.lastError = nil; state.lastErrno = nil; state.failures = 0
                // A change made while the dump ran may be missing from it: one noted since the check above
                // (noteIndexChange stamps each change anew), told apart without comparing times, which a clock
                // step reorders. It happened after `started`, so measuring the delay from there keeps the bound.
                if let changed = state.changedAt, changed != changedBefore { state.firstChangeAt = started }
                else { state.changedAt = nil; state.firstChangeAt = nil }
            } else {
                state = IndexBackupState(notNeeded: true)
            }
            try db.put("index", "backup", state)
        }
        return key != nil
    }
    /// Journal bytes that still have to upload: everything but local-only files.
    private func uploadableJournalAllocation() throws -> Int64 {
        let pending: [Journal] = try db.all("journal")
        let local = pending.filter { Housekeeping.staysLocal($0.path) }.flatMap(\.allSegments)
            .reduce(Int64(0)) { $0 + DurableIO.allocatedBytes(journal.appendingPathComponent($1.blob)) }
        return max(0, try directoryAllocation(journal) - local)
    }
    private func recoverOrphans() throws {
        let pending: [Journal] = try db.all("journal"), blocks: [Block] = try db.all("block")
        let liveJournal = Set(pending.flatMap(\.allSegments).map(\.blob)), liveCache = Set(blocks.map(\.key))
        for (directory, live) in [(journal, liveJournal), (cache, liveCache)] {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where !live.contains(url.lastPathComponent) {
                // Only generated payload names are owned by recovery (a payload only grows, while its journal names it).
                let name = url.lastPathComponent
                if name.hasPrefix(".tmp-") || (directory == journal && name.hasSuffix(".data") && UUID(uuidString: String(name.dropLast(5))) != nil) || (directory == cache && name.count == 64 && name.allSatisfy(\.isHexDigit)) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }
}

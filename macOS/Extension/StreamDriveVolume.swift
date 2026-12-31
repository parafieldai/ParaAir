import Foundation
import FSKit
import StreamDriveCore
import Darwin
import OSLog

final class DriveItem: FSItem {
    var path: String
    var deleted = false
    /// The storage version of the attributes last given to the kernel (files only). Another device's change shows up
    /// as a listing with a different version, and the kernel's cached attributes and data for this item are dropped.
    var reportedVersion: String?
    /// A folder some listing has shown: if a later listing of its parent no longer has it (renamed or deleted on
    /// another device), the kernel's item for it is dropped.
    var listedDirectory = false
    /// Changed on another device while open here: dropped from the kernel's caches once fully closed.
    var revokeWhenClosed = false
    /// Uptime of the last read-time version check (checkReportedVersion).
    var versionCheckedAt: UInt64 = 0
    let identifier: FSItem.Identifier
    init(path: String, identifier: FSItem.Identifier) {
        self.path = path; self.identifier = identifier
        super.init()
    }
}

/// Where read bytes go: FSKit's buffer, or memory in the callback harness.
protocol ReadDestination: AnyObject {
    func withBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) throws -> R
}
extension FSMutableFileDataBuffer: ReadDestination {
    func withBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) throws -> R { try withUnsafeMutableBytes(body) }
}

/// Where a listing's entries go: FSKit's packer, or a list in the callback harness. `next` is the position after this
/// entry; false when there is no room for it.
protocol EntryDestination: AnyObject {
    func pack(name: String, type: FSItem.ItemType, id: FSItem.Identifier, next: UInt64, attributes: FSItem.Attributes?) -> Bool
}
extension FSDirectoryEntryPacker: EntryDestination {
    func pack(name: String, type: FSItem.ItemType, id: FSItem.Identifier, next: UInt64, attributes: FSItem.Attributes?) -> Bool {
        packEntry(name: FSFileName(string: name), itemType: type, itemID: id, nextCookie: FSDirectoryCookie(rawValue: next),
                  attributes: attributes)
    }
}

/// `operations` runs lookups, creates, renames, removals, writes and listings several at a time, in order only among
/// those on related paths (PathOrderedQueue), so a request one of them makes to storage doesn't hold up the others:
/// FSItem identity, directory cookies and path changes stay in step with journal operations for each path. The storage
/// engine fetches bounded ranges only. Uploads run on `uploadQueue`, never on `operations`. Reads and attribute
/// requests run concurrently on `reads`, and fall back to `operations` when a rename or removal touches their path
/// (only theirs: one elsewhere on the drive finishing meanwhile doesn't retry them).
final class StreamDriveVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations,
                               FSVolume.OpenCloseOperations {
    typealias EngineOpener = (DriveProfile, URL) throws -> Engine
    private let operations = PathOrderedQueue(label: "dev.streamdrive.filesystem.io", width: 8)
    private let uploadQueue = DispatchQueue(label: "dev.streamdrive.filesystem.upload", qos: .utility)
    /// Index backups (a metadata dump and its upload) run here, never delaying uploads.
    private let indexQueue = DispatchQueue(label: "dev.streamdrive.filesystem.index", qos: .utility)
    private let reads: OperationQueue = {
        let reads = OperationQueue()
        reads.name = "dev.streamdrive.filesystem.read"
        reads.maxConcurrentOperationCount = 8
        reads.qualityOfService = .userInitiated
        return reads
    }()
    /// Guards the mutable state below and `DriveItem.path`/`.deleted`, which operations, the
    /// uploader and concurrent reads use from several threads. No engine call runs
    /// while it is held, and nothing is queued on `operations` while it is held.
    private let stateLock = NSRecursiveLock()
    private let stateRoot: URL
    private let setActive: (Bool) -> Void
    private let openEngine: EngineOpener
    private var profileName: String?
    private var readOnly: Bool
    private var engine: Engine?
    private var uploader: DispatchSourceTimer?
    /// Renames and removals between their storage call and their node bookkeeping.
    private var inFlightChanges: [UUID: (from: String, to: String?)] = [:]
    /// Bumped only in the node bookkeeping of rename and remove, which records the paths it moved or removed in
    /// `namespaceChanges`. A concurrent read is accepted unless one of them touched its path while it ran.
    private var namespaceGeneration: UInt64 = 0
    /// The latest renames and removals: the generation each made and the paths it moved or removed (with everything
    /// beneath them). The oldest go once there are more than `namespaceChangesKept`; a read older than all of them
    /// can't tell what changed meanwhile and is tried again.
    private var namespaceChanges: [(generation: UInt64, paths: [String])] = []
    static let namespaceChangesKept = 64
    /// The current namespace generation; for the callback harness.
    var namespaceGenerationForTesting: UInt64 { locked { namespaceGeneration } }
    /// Under `stateLock`: a rename or removal of `paths` finished its node bookkeeping.
    func noteNamespaceChange(_ paths: [String]) {
        namespaceGeneration &+= 1
        namespaceChanges.append((namespaceGeneration, paths))
        if namespaceChanges.count > Self.namespaceChangesKept { namespaceChanges.removeFirst(namespaceChanges.count - Self.namespaceChangesKept) }
    }
    /// Under `stateLock`: whether a rename or removal finished since `generation` that moved or removed `path`, a
    /// folder above it or anything beneath it.
    func namespaceChanged(since generation: UInt64, touching path: String) -> Bool {
        guard generation != namespaceGeneration else { return false }
        guard let oldest = namespaceChanges.first?.generation, oldest <= generation &+ 1 else { return true }
        return namespaceChanges.contains { $0.generation > generation && $0.paths.contains { related($0, path) } }
    }
    /// Quota-style capacity, for backends that report one (ParaAir Cloud).
    private var reportsCapacity = false
    /// The capacity call failed at activation (offline): retried until the backend answers.
    private var capacityUnknown = false
    private var capacity: VolumeCapacity?
    private var ioSize: Int
    /// Resource-derived identity from load time. Kept separately from `volumeID` because macOS 15's
    /// `fskitd` can reassign `volumeID` on rapid unmount→remount while the previous instance finishes unloading.
    private let resourceIdentifier: UUID
    /// Uptime of the last capacity refresh; uploadQueue only.
    private var capacityRefreshedAt: UInt64 = 0
    /// How often capacity is refreshed or retried; tests shorten it.
    var capacityRefreshNanoseconds: UInt64 = 60_000_000_000
    /// Uptime of the last index backup check; uploadQueue only.
    private var indexCheckedAt: UInt64 = 0
    /// How often the engine is asked whether an index backup is due, and its policy;
    /// the callback harness shortens both.
    var indexCheckNanoseconds: UInt64 = 30_000_000_000
    var indexBackupPolicy = IndexBackupPolicy.standard
    /// Uptime of the last ownership recheck; uploadQueue only.
    private var ownerCheckedAt: UInt64 = 0
    /// How often an idle drive rechecks whether another Mac took it over.
    var ownerCheckNanoseconds: UInt64 = 300_000_000_000
    private var nodes: [String: DriveItem] = [:]
    private var nextID: UInt64 = 3
    private var listings = DirectoryListings()
    /// Modes each open path keeps, so the uploader can leave files being written alone.
    private var openModes: [String: FSVolume.OpenModes] = [:]
    // Read and written only on uploadQueue.
    private struct UploadCounts: Equatable { var published = 0, remaining = 0, blocked = 0, conflicts = 0 }
    private var uploadPaths = Set<String>()
    private var uploadCounts: UploadCounts?
    private static let uploadLog = Logger(subsystem: "dev.streamdrive.app.filesystem", category: "upload")
    private static let indexLog = Logger(subsystem: "dev.streamdrive.app.filesystem", category: "index")
    private static let cacheLog = Logger(subsystem: "dev.streamdrive.app.filesystem", category: "cache")
    /// BSD flags of the volume root: hidden, so Finder doesn't put the drive on the desktop. Every other item reports 0.
    static let rootFlags = UInt32(UF_HIDDEN)
    /// Kernel cache changes for items another device changed. Never on `operations` and never under `stateLock`:
    /// the kernel may call back into the volume while it applies one.
    private let invalidationQueue = DispatchQueue(label: "dev.streamdrive.filesystem.invalidate", qos: .utility)
    var isOpenCloseInhibited = false

    init(stateRoot: URL, mountResource: FinderMountResource, readOnly: Bool, engine: Engine? = nil,
         openEngine: @escaping EngineOpener = { try Engine.open(profile: $0, stateRoot: $1) }, setActive: @escaping (Bool) -> Void) {
        self.engine = engine
        self.setActive = setActive; self.openEngine = openEngine
        self.stateRoot = stateRoot; self.profileName = mountResource.profile.name; self.readOnly = readOnly
        self.resourceIdentifier = mountResource.identifier
        ioSize = mountResource.profile.blockSize
        super.init(volumeID: FSVolume.Identifier(uuid: mountResource.identifier), volumeName: FSFileName(string: mountResource.profile.finderName))
        nodes["/"] = DriveItem(path: "/", identifier: .rootDirectory)
    }

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var maximumXattrSize: Int { 0 }
    var maximumFileSizeInBits: Int { 64 }
    var enableOpenUnlinkEmulation: Bool { true }

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let c = FSVolume.SupportedCapabilities()
        c.caseFormat = .sensitive
        c.supports64BitObjectIDs = true
        c.supports2TBFiles = true
        c.supportsHiddenFiles = true
        c.supportsSparseFiles = true
        // The backend exposes modification time, but no root creation time.
        c.doesNotSupportRootTimes = true
        c.doesNotSupportSettingFilePermissions = true
        c.doesNotSupportImmutableFiles = true
        // An S3 bucket has no trustworthy fixed capacity; only a quota-style backend reports one.
        c.doesNotSupportVolumeSizes = !locked { reportsCapacity }
        // The local journal is durable; it isn't a remote filesystem journal.
        c.supportsJournal = false
        return c
    }
    var volumeStatistics: FSStatFSResult {
        let s = FSStatFSResult(fileSystemTypeName: "streamdrive")
        let (capacity, ioSize) = locked { (capacity, ioSize) }
        s.blockSize = 4096; s.ioSize = ioSize
        // Without a reported capacity, do not invent one.
        guard let capacity else { return s }
        let total = UInt64(max(0, capacity.totalBytes)), available = UInt64(max(0, min(capacity.availableBytes, capacity.totalBytes)))
        s.totalBytes = total; s.availableBytes = available; s.freeBytes = available; s.usedBytes = total - available
        s.totalBlocks = total / 4096; s.availableBlocks = available / 4096; s.freeBlocks = available / 4096
        s.usedBlocks = s.totalBlocks - s.freeBlocks
        return s
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock(); defer { stateLock.unlock() }
        return try body()
    }
    private func storage() throws -> Engine {
        guard let engine = locked({ engine }) else { throw POSIXError(.ENOTCONN) }
        return engine
    }
    private func path(_ item: FSItem) throws -> String {
        guard let node = item as? DriveItem else { throw POSIXError(.EINVAL) }
        return try locked {
            guard !node.deleted else { throw POSIXError(.ESTALE) }
            return node.path
        }
    }
    /// True while some open of `path` keeps write access. Safe from any queue.
    func isOpenForWriting(_ path: String) -> Bool {
        locked { openModes[path]?.contains(.write) ?? false }
    }
    /// Moves or drops open-mode records for a renamed or removed subtree.
    private func moveOpenModes(from source: String, to destination: String?) {
        let affected = openModes.filter { $0.key == source || $0.key.hasPrefix(source + "/") }
        for key in affected.keys { openModes.removeValue(forKey: key) }
        guard let destination else { return }
        for (old, modes) in affected { openModes[destination + old.dropFirst(source.count)] = modes }
    }
    /// Registers a rename or removal before its storage call; the node bookkeeping ends it.
    private func beginChange(from source: String, to destination: String?) -> UUID {
        let id = UUID()
        locked { inFlightChanges[id] = (source, destination) }
        return id
    }
    private func abandonChange(_ id: UUID) { locked { inFlightChanges[id] = nil } }
    /// Whether two paths are equal or one contains the other.
    private func related(_ a: String, _ b: String) -> Bool { PathOrderedQueue.related(a, b) }
    /// What an operation on `item` claims on `operations`: its path, or nothing once it is gone (the operation then
    /// fails at once with ESTALE).
    private func claim(_ item: FSItem) -> [String] { (try? path(item)).map { [$0] } ?? [] }
    /// What an operation on `name` in `directory` claims: the child's path; "." the folder's, ".." its parent's.
    private func claim(_ name: FSFileName, in directory: FSItem) -> [String] {
        guard let folder = try? path(directory) else { return [] }
        switch name.string {
        case ".": return [folder]
        case "..": return [folder == "/" ? "/" : (folder as NSString).deletingLastPathComponent]
        default: return (try? child(name, in: directory)).map { [$0] } ?? [folder]
        }
    }
    /// Runs `body` on `operations` once nothing queued earlier on a related path is in the way.
    private func ordered(_ access: PathOrderedQueue.Access, _ paths: @escaping () -> [String], _ body: @escaping () -> Void) {
        operations.async(access, paths: paths, body)
    }
    /// For a concurrent read: the item's path, the namespace generation and the
    /// engine, or nil when an in-flight rename or removal touches the path.
    private func concurrentSnapshot(_ item: FSItem) throws -> (path: String, generation: UInt64, engine: Engine)? {
        guard let node = item as? DriveItem else { throw POSIXError(.EINVAL) }
        return try locked {
            guard !node.deleted else { throw POSIXError(.ESTALE) }
            guard let engine else { throw POSIXError(.ENOTCONN) }
            let path = node.path
            if inFlightChanges.values.contains(where: { related($0.from, path) || $0.to.map { related($0, path) } == true }) { return nil }
            return (path, namespaceGeneration, engine)
        }
    }
    /// Runs `body` on `reads` from a namespace snapshot. A result stands only if no
    /// rename or removal finished meanwhile; an ENOENT during an in-flight change is
    /// retried. After three tries, or when a change touches the path, `serial`
    /// answers on `operations` instead, in order with what touches the path.
    private func concurrently<T>(_ item: FSItem, _ body: @escaping (String, Engine) throws -> T,
                                 reply: @escaping (Result<T, Error>) -> Void, serial: @escaping () -> Void) {
        reads.addOperation { [self] in
            for _ in 0..<3 {
                let snapshot: (path: String, generation: UInt64, engine: Engine)
                do {
                    guard let value = try concurrentSnapshot(item) else { break }
                    snapshot = value
                } catch { reply(.failure(error)); return }
                let result = Result { try body(snapshot.path, snapshot.engine) }
                let (unchanged, changing) = locked {
                    (!namespaceChanged(since: snapshot.generation, touching: snapshot.path), !inFlightChanges.isEmpty)
                }
                guard unchanged else { continue }
                if case .failure(let error) = result, (error as? DriveError)?.code == ENOENT, changing { continue }
                reply(result); return
            }
            ordered(.read, { self.claim(item) }, serial)
        }
    }
    private func child(_ name: FSFileName, in directory: FSItem) throws -> String {
        guard let name = name.string, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\0") else {
            throw POSIXError(.EINVAL)
        }
        guard name.utf8.count <= 255 else {
            throw POSIXError(.ENAMETOOLONG)
        }
        let parent = try path(directory)
        return try canonicalPath((parent == "/" ? "" : parent) + "/" + name)
    }
    private func node(_ path: String) -> DriveItem {
        locked {
            if let item = nodes[path] { return item }
            let item = DriveItem(path: path, identifier: FSItem.Identifier(rawValue: nextID)!)
            nextID += 1; nodes[path] = item
            return item
        }
    }
    private func writable() throws { if locked({ readOnly }) { throw POSIXError(.EROFS) } }

    // MARK: Changes made on another device

    /// Files the kernel already knows whose storage version differs in `entries` (a fresh listing of `directory`),
    /// plus known files and folders of `directory` the listing no longer has (renamed or deleted elsewhere). Records the new versions, so each change is
    /// handled once.
    /// The callback harness registers items the way lookups would.
    func adoptForTesting(_ items: [DriveItem]) { locked { for item in items { nodes[item.path] = item } } }
    func changedElsewhere(_ entries: [FileEntry], in directory: String) -> [DriveItem] {
        locked {
            var changed: [DriveItem] = []
            var listed = Set<String>()
            for entry in entries {
                listed.insert(entry.path)
                if entry.kind == .directory { nodes[entry.path]?.listedDirectory = true; continue }
                guard let item = nodes[entry.path], let old = item.reportedVersion, old != entry.version else { continue }
                item.reportedVersion = entry.version
                changed.append(item)
            }
            let prefix = directory == "/" ? "/" : directory + "/"
            for (path, item) in nodes where path != "/" && path.hasPrefix(prefix) && !path.dropFirst(prefix.count).contains("/")
                && !listed.contains(path) && !Housekeeping.staysLocal(path) && (item.reportedVersion != nil || item.listedDirectory) {
                item.reportedVersion = nil; item.listedDirectory = false
                changed.append(item)
            }
            return changed
        }
    }
    /// `items` with every known item inside the folders among them, deepest first: a folder's vnode can't be dropped
    /// while the kernel still holds items inside it (a folder renamed elsewhere kept its old name on 2026-11-24).
    func withContents(_ items: [DriveItem]) -> [DriveItem] {
        locked {
            var seen = Set<ObjectIdentifier>(), result: [DriveItem] = []
            func add(_ item: DriveItem) { if seen.insert(ObjectIdentifier(item)).inserted { result.append(item) } }
            for item in items {
                let prefix = item.path == "/" ? "/" : item.path + "/"
                for (path, inner) in nodes where path != item.path && path.hasPrefix(prefix) { add(inner) }
                add(item)
            }
            return result.sorted { $0.path.split(separator: "/").count > $1.path.split(separator: "/").count }
        }
    }
    /// Drops what the kernel caches for items changed on another device (macOS 27 and later): an item no app has open
    /// is revoked, so its next use looks it up again and reads fresh attributes and data; an open one is revoked once
    /// fully closed. Items inside a changed folder go first. A folder the kernel refuses is tried once more a second
    /// later, after its contents are gone. Earlier macOS versions have no way to do this.
    private func dropKernelCaches(_ items: [DriveItem], retry: Bool = true) {
        guard !items.isEmpty else { return }
        guard #available(macOS 27.0, *) else { return }
        let ordered = withContents(items)
        invalidationQueue.async { [weak self] in
            guard let self else { return }
            var refused: [DriveItem] = []
            for item in ordered {
                let (open, folder) = self.locked { () -> (Bool, Bool) in
                    let isOpen = self.openModes[item.path] != nil
                    item.revokeWhenClosed = isOpen
                    let prefix = item.path + "/"
                    return (isOpen, item.listedDirectory || self.nodes.keys.contains { $0.hasPrefix(prefix) })
                }
                if open { continue }
                let error = self.setCacheState(for: item, cacheMode: .none, coherencyType: .noCache, action: .revoke)
                if let error {
                    // Usually nothing to drop: the kernel holds no vnode for the item right now.
                    Self.cacheLog.notice("revoke refused id=\(item.identifier.rawValue, privacy: .public) folder=\(folder) error=\(String(describing: error), privacy: .public)")
                    if folder { refused.append(item) }
                } else {
                    Self.cacheLog.notice("revoked changed item id=\(item.identifier.rawValue, privacy: .public) folder=\(folder)")
                }
            }
            if retry, !refused.isEmpty {
                self.invalidationQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.dropKernelCaches(refused, retry: false) }
            }
        }
    }
    /// The app asked the drive to forget this folder (Engine.requestPurge) and removed it through the mount. Answers
    /// that removal here, never in storage: true (forgotten) only when storage no longer has the folder; EBUSY when it
    /// does, so nothing is deleted. Without a request it returns false and the removal is an ordinary one.
    private func forgetFolderGoneFromStorage(_ item: FSItem) throws -> Bool {
        let path = try path(item)
        let engine = try storage()
        guard path != "/", try engine.purgeRequested(path) else { return false }
        do {
            _ = try engine.statFromStorage(path)
            throw POSIXError(.EBUSY)
        } catch let error as DriveError where error.code == ENOENT {
            locked {
                let removed = nodes.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
                for (key, stale) in removed { stale.deleted = true; nodes.removeValue(forKey: key) }
                moveOpenModes(from: path, to: nil)
                listings.removed(path)
                noteNamespaceChange([path])
            }
            Self.cacheLog.notice("forgot folder gone from storage id=\(((item as? DriveItem)?.identifier.rawValue) ?? 0, privacy: .public)")
            return true
        }
    }
    /// After the app's refresh marker appears in `directory` (it does so for every folder the change feed names), lists
    /// the folder again and drops the kernel's caches for what changed.
    private func recheck(_ directory: String) {
        invalidationQueue.async { [weak self] in
            guard let self, let engine = self.locked({ self.engine }) else { return }
            // What the feed (or a change outside the mount) named is dropped even if the listing doesn't show it yet.
            let named = (try? engine.takeRemoteChanges(in: directory)) ?? []
            let listed: [FileEntry]?
            do { listed = try engine.list(directory) } catch {
                listed = nil
                Self.cacheLog.error("recheck listing failed error=\(String(describing: error), privacy: .public)")
            }
            var items = listed.map { self.changedElsewhere($0, in: directory) } ?? []
            let extra = self.locked { () -> [DriveItem] in
                named.compactMap { path in
                    guard let item = self.nodes[path], !items.contains(where: { $0 === item }) else { return nil }
                    item.reportedVersion = nil
                    return item
                }
            }
            items += extra
            Self.cacheLog.notice("recheck entries=\(listed?.count ?? -1) named=\(named.count) changed=\(items.count)")
            self.dropKernelCaches(items)
            // A process waiting to report these changes (paraair changes --follow) may read the folder now.
            try? engine.noteFolderRefreshed(directory)
        }
    }
    /// After a read: if storage now has a different version than the kernel's cached size belongs to, that size is
    /// stale (a read could stop short). The item is dropped from the kernel's caches once closed. At most every 2 s per item.
    private func checkReportedVersion(_ item: FSItem) {
        guard let node = item as? DriveItem else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let due = locked { () -> Bool in
            guard node.reportedVersion != nil, now &- node.versionCheckedAt > 2_000_000_000 else { return false }
            node.versionCheckedAt = now
            return true
        }
        guard due else { return }
        invalidationQueue.async { [weak self] in
            guard let self, let engine = self.locked({ self.engine }), let path = try? self.path(node),
                  let entry = try? engine.stat(path), entry.kind == .file else { return }
            let stale = self.locked { () -> Bool in
                guard let reported = node.reportedVersion, reported != entry.version else { return false }
                node.reportedVersion = entry.version
                return true
            }
            if stale {
                Self.cacheLog.notice("stale size noticed on read id=\(node.identifier.rawValue, privacy: .public)")
                self.dropKernelCaches([node])
            }
        }
    }
    private func attributes(_ entry: FileEntry, wanted: FSItem.GetAttributesRequest? = nil, engine: Engine? = nil) throws -> FSItem.Attributes {
        let result = FSItem.Attributes()
        result.type = entry.kind == .directory ? .directory : .file
        result.mode = entry.mode; result.uid = getuid(); result.gid = getgid()
        result.linkCount = 1
        // BSD flags aren't stored by this adapter; an unset property means
        // "missing", whereas zero explicitly reports no flags to FSKit.
        // The volume root alone reports UF_HIDDEN: Finder then leaves the drive
        // off the desktop, like a cloud drive, while it keeps its sidebar entry
        // under Locations and opens normally (tested on macOS 26.6.2).
        result.flags = entry.path == "/" ? Self.rootFlags : 0
        result.size = UInt64(max(0, entry.size))
        if wanted == nil || wanted!.isAttributeWanted(.allocSize) {
            result.allocSize = UInt64(max(0, try (engine ?? storage()).allocatedLocalBytes(entry.path)))
        }
        let item = node(entry.path)
        result.fileID = item.identifier
        locked { if entry.kind == .file { item.reportedVersion = entry.version } else { item.listedDirectory = true } }
        let parent = entry.path == "/" ? "/" : (entry.path as NSString).deletingLastPathComponent
        result.parentID = entry.path == "/" ? .parentOfRoot : node(parent.isEmpty ? "/" : parent).identifier
        let seconds = entry.modifiedNanoseconds / 1_000_000_000
        let nanos = entry.modifiedNanoseconds % 1_000_000_000
        result.modifyTime = timespec(tv_sec: Int(seconds), tv_nsec: Int(max(0, nanos)))
        result.changeTime = result.modifyTime
        // The backend's recorded atime is preserved on this noatime mount.
        // Legacy cache/native responses may lack it; only those use mtime as
        // an explicit compatibility fallback for FSKit's mandatory attribute.
        let accessed = entry.accessedNanoseconds ?? entry.modifiedNanoseconds
        var accessSeconds = accessed / 1_000_000_000
        var accessNanos = accessed % 1_000_000_000
        if accessNanos < 0 { accessSeconds -= 1; accessNanos += 1_000_000_000 }
        result.accessTime = timespec(tv_sec: Int(accessSeconds), tv_nsec: Int(accessNanos))
        return result
    }

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, Error?) -> Void) {
        activate(taskOptions: options.taskOptions, replyHandler: replyHandler)
    }

    // Keep the exact activation path testable without inventing FSTaskOptions,
    // whose initializer is unavailable outside FSKit.
    func activate(taskOptions: [String], replyHandler: @escaping (FSItem?, Error?) -> Void) {
        ordered(.change, { ["/"] }) { [self] in
            do {
                let mount = try FinderMountResource(stateRoot: self.stateRoot, requestedProfile: selectedProfile(taskOptions) ?? self.locked({ self.profileName }))
                guard mount.identifier == self.resourceIdentifier else {
                    throw DriveError(EINVAL, "The Finder profile changed after loading. Unload this resource and mount the intended profile again.")
                }
                let selected = mount.profile.name
                let previous = self.locked { () -> DispatchSourceTimer? in
                    defer { self.uploader = nil; self.profileName = selected }
                    return self.uploader
                }
                previous?.cancel()
                let opened = try self.openEngine(mount.profile, self.stateRoot)
                // This Mac's own upload gives its file a new storage version; the kernel already has those contents.
                opened.onPublished = { [weak self] entry in
                    guard let self, entry.kind == .file else { return }
                    self.locked { self.nodes[entry.path]?.reportedVersion = entry.version }
                }
                _ = try opened.stat("/")
                let capacity: VolumeCapacity?, capacityUnknown: Bool
                do { capacity = try opened.capacity(); capacityUnknown = false } catch { capacity = nil; capacityUnknown = true }
                let readOnly = self.locked { () -> Bool in
                    self.engine = opened
                    self.reportsCapacity = capacity != nil; self.capacity = capacity; self.capacityUnknown = capacityUnknown
                    self.ioSize = mount.profile.blockSize
                    if self.nodes["/"] == nil {
                        self.nextID = 3
                        self.nodes["/"] = DriveItem(path: "/", identifier: .rootDirectory)
                    }
                    self.readOnly = self.readOnly || taskOptions.contains("--rdonly")
                    return self.readOnly
                }
                self.name = FSFileName(string: mount.profile.finderName)
                self.uploadQueue.async { self.capacityRefreshedAt = DispatchTime.now().uptimeNanoseconds }
                let timer = DispatchSource.makeTimerSource(queue: self.uploadQueue)
                timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
                timer.setEventHandler { [weak self, opened] in
                    // The captured engine outlives any in-flight publication. Only
                    // closed files idle for 2 s (open ones after 30 s) upload, unless
                    // the journal is half full.
                    if !readOnly {
                        let records = try? opened.flushUploads(policy: .background) { self?.isOpenForWriting($0) ?? false }
                        self?.logUploads(records)
                    }
                    self?.refreshCapacityIfDue(opened)
                    if !readOnly { self?.backupIndexIfDue(opened) }
                    self?.recheckOwnerIfDue(opened)
                }
                self.locked { self.uploader = timer }
                timer.resume()
                self.setActive(true)
                replyHandler(self.locked { self.nodes["/"] }, nil)
            } catch { replyHandler(nil, filesystemError(error)) }
        }
    }
    func deactivate(options: FSDeactivateOptions, replyHandler: @escaping (Error?) -> Void) {
        ordered(.change, { ["/"] }) {
            let (timer, opened) = self.locked { () -> (DispatchSourceTimer?, Engine?) in
                defer {
                    self.uploader = nil; self.engine = nil
                    self.listings.removeAll(); self.nodes.removeAll(); self.openModes.removeAll()
                    self.reportsCapacity = false; self.capacity = nil; self.capacityUnknown = false
                }
                return (self.uploader, self.engine)
            }
            timer?.cancel()
            // An upload in flight holds the engine past this point; closing it stops the upload (its change stays in the
            // journal for the next mount), so an unmounted drive's extension doesn't keep uploading.
            opened?.close()
            self.setActive(false)
            replyHandler(nil)
        }
    }
    /// Runs on uploadQueue: refreshes a reported capacity every 60 s, and retries one that failed at
    /// activation until the backend answers. A backend that answers nil reports no capacity.
    private func refreshCapacityIfDue(_ opened: Engine) {
        let uptime = DispatchTime.now().uptimeNanoseconds
        guard locked({ reportsCapacity || capacityUnknown }), uptime &- capacityRefreshedAt >= capacityRefreshNanoseconds else { return }
        capacityRefreshedAt = uptime
        let value: VolumeCapacity?
        do { value = try opened.capacity() } catch { return }
        locked {
            capacityUnknown = false
            if let value { capacity = value; reportsCapacity = true }
        }
    }
    /// Runs on uploadQueue: every 30 s asks the engine whether the drive's index needs backing
    /// up into its storage, and does it on indexQueue. Only drives whose index lives on this
    /// Mac ever back up; the engine stops asking storage for the others.
    private func backupIndexIfDue(_ opened: Engine) {
        let uptime = DispatchTime.now().uptimeNanoseconds
        guard uptime &- indexCheckedAt >= indexCheckNanoseconds else { return }
        indexCheckedAt = uptime
        let policy = indexBackupPolicy
        indexQueue.async {
            do { if try opened.backupIndexIfDue(policy: policy) { Self.indexLog.notice("Index backed up") } }
            catch { Self.indexLog.error("Index backup failed errno=\((error as? DriveError)?.code ?? EIO)") }
        }
    }
    /// Runs on uploadQueue: every 5 minutes reads the drive's owner record, so a takeover by
    /// another Mac shows in ParaAir (read-only on this Mac) before anyone tries to save.
    private func recheckOwnerIfDue(_ opened: Engine) {
        let uptime = DispatchTime.now().uptimeNanoseconds
        guard uptime &- ownerCheckedAt >= ownerCheckNanoseconds else { return }
        ownerCheckedAt = uptime
        indexQueue.async { _ = try? opened.ownedElsewhere(refresh: true) }
    }
    /// Runs on uploadQueue. Logs only when a count changes, without paths.
    private func logUploads(_ records: [UploadRecord]?) {
        guard let records else { return }
        let paths = Set(records.map(\.path))
        let published = uploadPaths.subtracting(paths)
        let counts = UploadCounts(published: published.count, remaining: records.count,
                                  blocked: records.filter { $0.state != "conflict" && $0.lastErrno != nil }.count,
                                  conflicts: records.filter { $0.state == "conflict" }.count)
        uploadPaths = paths
        guard counts != uploadCounts else { return }
        uploadCounts = counts
        Self.uploadLog.notice("Uploads published=\(counts.published) remaining=\(counts.remaining) blocked=\(counts.blocked) conflicts=\(counts.conflicts)")
    }
    func mount(options: FSTaskOptions, replyHandler: @escaping (Error?) -> Void) { replyHandler(nil) }
    func unmount(replyHandler: @escaping () -> Void) { replyHandler() }
    func synchronize(flags: FSSyncFlags, replyHandler: @escaping (Error?) -> Void) {
        // A barrier on `operations`, so writes queued before this sync are
        // journaled first. The upload runs on uploadQueue: lookups, reads and other
        // writes keep flowing while it is in flight.
        ordered(.change, { ["/"] }) {
            let opened: Engine
            do {
                if self.locked({ self.readOnly }) { replyHandler(nil); return }
                opened = try self.storage()
            } catch { replyHandler(filesystemError(error)); return }
            if flags == .noWait {
                // Starts the regular pass early; files still being written keep waiting.
                self.uploadQueue.async {
                    let records = try? opened.flushUploads(policy: .background) { self.isOpenForWriting($0) }
                    self.logUploads(records)
                }
                replyHandler(nil)
                return
            }
            self.uploadQueue.async {
                do {
                    // macOS sends these on its own every so often: a file whose uploads keep failing waits for its retry.
                    let pending = try opened.flushUploads(policy: .sync)
                    self.logUploads(pending)
                    guard pending.isEmpty else { throw DriveError(EIO, "Pending uploads remain; inspect paraair uploads") }
                    replyHandler(nil)
                } catch { replyHandler(filesystemError(error)) }
            }
        }
    }
    func reclaimItem(_ item: FSItem, replyHandler: @escaping (Error?) -> Void) {
        // Keep only lightweight identity until unmount; a later lookup must return
        // the same identifier as enumeration. No file contents live in FSItem.
        replyHandler(nil)
    }
    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        ordered(.read, { self.claim(name, in: directory) }) {
            do {
                let path: String
                if name.string == "." { path = try self.path(directory) }
                else if name.string == ".." {
                    let current = try self.path(directory)
                    path = current == "/" ? "/" : (current as NSString).deletingLastPathComponent
                } else { path = try self.child(name, in: directory) }
                let entry = try self.storage().stat(path)
                replyHandler(self.node(path), FSFileName(string: entry.name), nil)
            } catch { replyHandler(nil, nil, filesystemError(error)) }
        }
    }
    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem,
                    attributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        ordered(.changeItem, { self.claim(name, in: directory) }) {
            do {
                try self.writable()
                guard type == .file || type == .directory else { throw POSIXError(.ENOTSUP) }
                if type == .file, attributes.isValid(.size), attributes.size > UInt64(Int64.max) {
                    throw POSIXError(.EFBIG)
                }
                let path = try self.child(name, in: directory)
                let entry = try self.storage().create(path, directory: type == .directory)
                if type == .file, attributes.isValid(.size) {
                    try self.storage().truncate(path, size: Int64(attributes.size))
                    attributes.consumedAttributes.insert(.size)
                }
                self.locked { self.listings.changed(path) }
                replyHandler(self.node(path), FSFileName(string: entry.name), nil)
                if type == .file, name.string == Housekeeping.refreshName {
                    self.recheck((path as NSString).deletingLastPathComponent)
                }
            } catch { replyHandler(nil, nil, filesystemError(error)) }
        }
    }
    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes: FSItem.SetAttributesRequest, linkContents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        replyHandler(nil, nil, POSIXError(.ENOTSUP))
    }
    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.ENOTSUP))
    }
    func readSymbolicLink(_ item: FSItem, replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.ENOTSUP))
    }
    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem,
                    overItem: FSItem?, replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        ordered(.change, { self.claim(item) + self.claim(destinationName, in: destinationDirectory) }) {
            do {
                try self.writable()
                let source = try self.path(item), destination = try self.child(destinationName, in: destinationDirectory)
                let change = self.beginChange(from: source, to: destination)
                do { try self.storage().move(source, to: destination) } catch { self.abandonChange(change); throw error }
                if source == destination { self.abandonChange(change); replyHandler(destinationName, nil); return }
                self.locked {
                    // References to the overwritten destination must never access the
                    // replacement. FSKit can still hold them until reclaimItem.
                    (overItem as? DriveItem)?.deleted = true
                    let replaced = self.nodes.filter { $0.key == destination || $0.key.hasPrefix(destination + "/") }
                    for (key, stale) in replaced {
                        stale.deleted = true
                        self.nodes.removeValue(forKey: key)
                    }
                    // The backend rename is atomic. Move live descendants' identities too.
                    let moved = self.nodes.filter { $0.key == source || $0.key.hasPrefix(source + "/") }
                    for key in moved.keys { self.nodes.removeValue(forKey: key) }
                    for (old, node) in moved {
                        let new = destination + old.dropFirst(source.count)
                        node.path = new; self.nodes[new] = node
                    }
                    self.moveOpenModes(from: destination, to: nil)
                    self.moveOpenModes(from: source, to: destination)
                    self.listings.moved(source, to: destination)
                    self.noteNamespaceChange([source, destination]); self.inFlightChanges[change] = nil
                }
                replyHandler(destinationName, nil)
            } catch { replyHandler(nil, filesystemError(error)) }
        }
    }
    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping (Error?) -> Void) {
        ordered(.change, { self.claim(item) }) {
            do {
                if try self.forgetFolderGoneFromStorage(item) { replyHandler(nil); return }
                try self.writable()
                let path = try self.path(item), entry = try self.storage().stat(path)
                let change = self.beginChange(from: path, to: nil)
                do { try self.storage().remove(path, directory: entry.kind == .directory) } catch { self.abandonChange(change); throw error }
                self.locked {
                    (item as? DriveItem)?.deleted = true
                    let removed = self.nodes.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
                    for (key, stale) in removed { stale.deleted = true; self.nodes.removeValue(forKey: key) }
                    self.moveOpenModes(from: path, to: nil)
                    self.listings.removed(path)
                    self.noteNamespaceChange([path]); self.inFlightChanges[change] = nil
                }
                replyHandler(nil)
            } catch { replyHandler(filesystemError(error)) }
        }
    }
    func getAttributes(_ desired: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, Error?) -> Void) {
        concurrently(item, { path, engine in try self.attributes(engine.stat(path), wanted: desired, engine: engine) }, reply: { result in
            switch result {
            case .success(let attributes): replyHandler(attributes, nil)
            case .failure(let error): replyHandler(nil, filesystemError(error))
            }
        }, serial: {
            do { replyHandler(try self.attributes(self.storage().stat(self.path(item)), wanted: desired), nil) }
            catch { replyHandler(nil, filesystemError(error)) }
        })
    }
    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, Error?) -> Void) {
        ordered(.changeItem, { self.claim(item) }) {
            do {
                try self.writable()
                let path = try self.path(item)
                if newAttributes.isValid(.size), try self.storage().stat(path).kind == .file {
                    guard newAttributes.size <= UInt64(Int64.max) else { throw POSIXError(.EFBIG) }
                    try self.storage().truncate(path, size: Int64(newAttributes.size))
                    newAttributes.consumedAttributes.insert(.size)
                    self.locked { self.listings.changed(path) }
                }
                // Unsupported metadata remains unconsumed, as required by FSKit.
                replyHandler(try self.attributes(self.storage().stat(path)), nil)
            } catch { replyHandler(nil, filesystemError(error)) }
        }
    }
    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier, attributes requested: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, Error?) -> Void) {
        enumerateDirectory(directory, startingAt: cookie, verifier: verifier, attributes: requested, into: packer,
                           replyHandler: replyHandler)
    }
    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier, attributes requested: FSItem.GetAttributesRequest?,
                            into destination: EntryDestination,
                            replyHandler: @escaping (FSDirectoryVerifier, Error?) -> Void) {
        ordered(.read, { self.claim(directory) }) {
            do {
                let path = try self.path(directory)
                var changed: [DriveItem] = []
                let listing: DirectoryListings.Listing, start: Int
                if cookie.rawValue == 0 {
                    let listed = try self.storage().list(path)
                    changed = self.changedElsewhere(listed, in: path)
                    var entries = listed.map { DirectoryListings.Entry(name: $0.name, file: $0) }
                    if requested == nil {
                        // "." and ".." need only a kind and an identity when no attributes are asked for: asking
                        // storage for them cost two requests per listing on ParaAir Cloud.
                        let parent = path == "/" ? "/" : (path as NSString).deletingLastPathComponent
                        func folder(_ name: String, _ at: String) -> DirectoryListings.Entry {
                            .init(name: name, file: FileEntry(id: 0, path: at, kind: .directory, size: 0, modifiedNanoseconds: 0, version: ""))
                        }
                        entries.insert(contentsOf: [folder(".", path), folder("..", parent)], at: 0)
                    }
                    listing = self.locked { self.listings.start(path, withAttributes: requested != nil, entries: entries) }
                    start = 0
                } else {
                    switch self.locked({ self.listings.resume(at: cookie.rawValue, in: path) }) {
                    case .entries(let resumed, let index): (listing, start) = (resumed, index)
                    case .end: replyHandler(verifier, nil); return
                    case nil: throw NSError(domain: NSPOSIXErrorDomain, code: Int(FSError.Code.invalidDirectoryCookie.rawValue))
                    }
                }
                var index = start
                while index < listing.entries.count {
                    let name = listing.entries[index].name
                    var entry = listing.entries[index].file
                    if listing.hasChanged(index) {
                        // Changed on this Mac since the listing was made: given as it is now, or not at all once gone.
                        do { entry = try self.storage().stat(entry.path) }
                        catch let error as DriveError where error.code == ENOENT { index += 1; continue }
                    }
                    guard destination.pack(name: name, type: entry.kind == .directory ? .directory : .file,
                                           id: self.node(entry.path).identifier, next: listing.position(after: index),
                                           attributes: requested == nil ? nil : try self.attributes(entry, wanted: requested)) else { break }
                    index += 1
                }
                if index == listing.entries.count { self.locked { self.listings.finish(listing.id) } }
                // The kernel keeps one verifier for all readers of the folder, so a later page leaves it as it is.
                replyHandler(cookie.rawValue == 0 ? FSDirectoryVerifier(rawValue: listing.id) : verifier, nil)
                self.dropKernelCaches(changed)
            } catch { replyHandler(verifier, filesystemError(error)) }
        }
    }
    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping (Error?) -> Void) {
        ordered(.read, { self.claim(item) }) {
            do {
                let path = try self.path(item)
                _ = try self.storage().stat(path)
                self.locked { self.openModes[path, default: []].formUnion(modes) }
                replyHandler(nil)
            } catch { replyHandler(filesystemError(error)) }
        }
    }
    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping (Error?) -> Void) {
        // FSKit passes the modes still open after this close. Every write already has
        // a durable journal record; the uploader publishes the file once it is closed
        // and idle. fsync/synchronize are the explicit remote durability boundary. Closing a folder changes nothing
        // beneath it, so it waits only for what touches the folder itself or the names directly in it.
        ordered(.changeItem, { self.claim(item) }) {
            var revoke = false
            if let path = try? self.path(item) {
                self.locked {
                    self.openModes[path] = modes.isEmpty ? nil : modes
                    if modes.isEmpty, let node = item as? DriveItem, node.revokeWhenClosed { node.revokeWhenClosed = false; revoke = true }
                }
            }
            replyHandler(nil)
            if revoke, let node = item as? DriveItem { self.dropKernelCaches([node]) }
        }
    }
    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, Error?) -> Void) {
        read(from: item, at: offset, length: length, into: buffer as ReadDestination, replyHandler: replyHandler)
    }
    func read(from item: FSItem, at offset: off_t, length: Int, into destination: ReadDestination,
              replyHandler: @escaping (Int, Error?) -> Void) {
        guard offset >= 0, length >= 0, offset <= Int64.max - Int64(length) else { replyHandler(0, POSIXError(.EINVAL)); return }
        // A partial copy is reported with its byte count, as a short read.
        var copied = 0
        concurrently(item, { path, engine in try self.copy(path, engine: engine, offset: offset, length: length, into: destination, copied: &copied) },
                     reply: { result in
            switch result {
            case .success(let count): replyHandler(count, nil); self.checkReportedVersion(item)
            case .failure(let error): replyHandler(copied, filesystemError(error))
            }
        }, serial: {
            var completed = 0
            do {
                let path = try self.path(item)
                replyHandler(try self.copy(path, engine: self.storage(), offset: offset, length: length, into: destination, copied: &completed), nil)
            } catch { replyHandler(completed, filesystemError(error)) }
        })
    }
    /// Copies up to `length` bytes in 8 MiB engine reads; `copied` tracks progress for errors.
    private func copy(_ path: String, engine: Engine, offset: Int64, length: Int, into destination: ReadDestination, copied: inout Int) throws -> Int {
        copied = 0
        var completed = 0
        defer { copied = completed }
        try destination.withBytes { output in
            guard length <= output.count else { throw POSIXError(.EINVAL) }
            while completed < length {
                let requested = min(length - completed, 8 * 1024 * 1024)
                let data = try engine.read(path, offset: offset + Int64(completed), length: requested)
                guard data.count <= requested else { throw POSIXError(.EIO) }
                let target = UnsafeMutableRawBufferPointer(rebasing: output[completed..<(completed + data.count)])
                _ = data.copyBytes(to: target.bindMemory(to: UInt8.self))
                completed += data.count
                if data.count < requested { break }
            }
        }
        return completed
    }
    func write(contents: Data, to item: FSItem, at offset: off_t,
               replyHandler: @escaping (Int, Error?) -> Void) {
        ordered(.changeItem, { self.claim(item) }) {
            var completed = 0
            var written: String?
            defer { if completed > 0, let written { self.locked { self.listings.changed(written) } } }
            do {
                try self.writable()
                guard offset >= 0, offset <= Int64.max - Int64(contents.count) else { throw POSIXError(.EINVAL) }
                let path = try self.path(item)
                written = path
                while completed < contents.count {
                    let length = min(contents.count - completed, 8 * 1024 * 1024)
                    let data = contents.subdata(in: completed..<(completed + length))
                    let wrote = try self.storage().write(path, offset: offset + Int64(completed), data: data)
                    guard wrote > 0, wrote <= length else { throw POSIXError(.EIO) }
                    completed += wrote
                }
                replyHandler(completed, nil)
            } catch { replyHandler(completed, filesystemError(error)) }
        }
    }
}

/// The kernel caches no file data for ParaAir drives (macOS 27 and later): every read comes to the engine, which keeps
/// its own block cache keyed by storage version, so a file another device changed reads as the new version. Without
/// this conformance the kernel caches pages as it sees fit and never learns of changes made elsewhere.
/// Write access isn't cached either; writes reach the journal as before.
@available(macOS 27.0, *)
extension StreamDriveVolume: FSVolume.DataCacheHandler {
    func open(_ item: FSItem, modes: FSVolume.OpenModes, cacheMode: FSVolume.DataCacheMode, context: FSContext,
              replyHandler: @escaping (FSOpenItemResult?, Error?) -> Void) {
        openItem(item, modes: modes) { error in
            replyHandler(error == nil ? FSOpenItemResult(grantedCoherency: .noCache) : nil, error)
        }
    }
    func close(_ item: FSItem, context: FSContext, replyHandler: @escaping () -> Void) {
        closeItem(item, modes: []) { _ in replyHandler() }
    }
    func upgrade(_ item: FSItem, cacheMode: FSVolume.DataCacheMode, context: FSContext,
                 replyHandler: @escaping (FSUpgradeItemResult?, Error?) -> Void) {
        replyHandler(FSUpgradeItemResult(grantedCoherency: .noCache), nil)
    }
}

import Foundation
import StreamDriveCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

/// Windows file attribute flags returned in `FSP_FSCTL_FILE_INFO.FileAttributes`.
public struct WinFspFileAttributes: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let readOnly  = WinFspFileAttributes(rawValue: 0x0000_0001)
    public static let hidden    = WinFspFileAttributes(rawValue: 0x0000_0002)
    public static let system    = WinFspFileAttributes(rawValue: 0x0000_0004)
    public static let directory = WinFspFileAttributes(rawValue: 0x0000_0010)
    public static let archive   = WinFspFileAttributes(rawValue: 0x0000_0020)
    public static let normal    = WinFspFileAttributes(rawValue: 0x0000_0080)
}

/// NtCreateFile / WinFsp create options subset relevant to a streaming cloud drive.
public struct WinFspCreateOptions: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let directoryFile    = WinFspCreateOptions(rawValue: 0x0000_0001)
    public static let nonDirectoryFile = WinFspCreateOptions(rawValue: 0x0000_0040)
    public static let deleteOnClose    = WinFspCreateOptions(rawValue: 0x0000_1000)
}

/// WinFsp `Cleanup` flags (`FspCleanup*` in `winfsp.h`).
public struct WinFspCleanupFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let delete            = WinFspCleanupFlags(rawValue: 0x01)
    public static let setAllocationSize = WinFspCleanupFlags(rawValue: 0x02)
    public static let setArchiveBit     = WinFspCleanupFlags(rawValue: 0x10)
    public static let setLastAccessTime = WinFspCleanupFlags(rawValue: 0x20)
    public static let setLastWriteTime  = WinFspCleanupFlags(rawValue: 0x40)
    public static let setChangeTime     = WinFspCleanupFlags(rawValue: 0x80)
}

/// Access-mask bits indicating a handle may mutate file content.
public enum WinFspAccessMask {
    public static let fileWriteData: UInt32   = 0x0000_0002
    public static let fileAppendData: UInt32  = 0x0000_0004
    public static let genericWrite: UInt32    = 0x4000_0000
    public static let genericAll: UInt32      = 0x1000_0000
    public static func requestsWrite(_ mask: UInt32) -> Bool {
        (mask & (fileWriteData | fileAppendData | genericWrite | genericAll)) != 0
    }
}

public struct WinFspVolumeInfo: Equatable, Sendable {
    public var totalBytes: UInt64
    public var freeBytes: UInt64
    public var volumeLabel: String
    public init(totalBytes: UInt64, freeBytes: UInt64, volumeLabel: String) {
        self.totalBytes = totalBytes; self.freeBytes = freeBytes; self.volumeLabel = volumeLabel
    }
}

public struct WinFspFileInfo: Equatable, Sendable {
    public var fileAttributes: UInt32
    public var reparseTag: UInt32
    public var allocationSize: UInt64
    public var fileSize: UInt64
    public var creationTime: UInt64
    public var lastAccessTime: UInt64
    public var lastWriteTime: UInt64
    public var changeTime: UInt64
    public var indexNumber: UInt64

    public init(fileAttributes: UInt32, reparseTag: UInt32 = 0, allocationSize: UInt64,
                fileSize: UInt64, creationTime: UInt64, lastAccessTime: UInt64,
                lastWriteTime: UInt64, changeTime: UInt64, indexNumber: UInt64) {
        self.fileAttributes = fileAttributes; self.reparseTag = reparseTag
        self.allocationSize = allocationSize; self.fileSize = fileSize
        self.creationTime = creationTime; self.lastAccessTime = lastAccessTime
        self.lastWriteTime = lastWriteTime; self.changeTime = changeTime
        self.indexNumber = indexNumber
    }
}

public struct WinFspDirEntry: Equatable, Sendable {
    public var name: String
    public var fileInfo: WinFspFileInfo
    public init(name: String, fileInfo: WinFspFileInfo) {
        self.name = name; self.fileInfo = fileInfo
    }
}

public enum WinFspResult<T: Sendable>: Sendable {
    case success(T)
    case failure(UInt32)

    public var status: UInt32 {
        switch self {
        case .success: return NTStatus.success
        case .failure(let code): return code
        }
    }
}

/// Request-level Windows WinFsp filesystem shell over `StreamDriveCore.Engine`.
///
/// Mirrors `macOS/Extension/StreamDriveVolume.swift` while implementing Windows filesystem
/// semantics: case-insensitive + NFC-normalized lookups, reversible SFM PUA character mapping,
/// case-conflict disambiguation, three-phase delete (`CanDelete`/`SetDelete`/`Cleanup`),
/// constrained paging writes, `SetAllocationSize` vs `SetEndOfFile`, and bounded byte-range
/// reads that never hydrate whole files on open or metadata inspection.
public final class WinFspVolume: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var volumeLabel: String
        public var readOnly: Bool
        public var allocationUnit: UInt64
        /// Fallback reported volume size when a backend does not report quota capacity.
        public var fallbackTotalBytes: UInt64
        public var fallbackFreeBytes: UInt64
        /// Upload flush interval in seconds while mounted.
        public var uploadInterval: TimeInterval
        /// Remote change-feed poll interval in seconds when WebSocket push is unavailable.
        public var changePollInterval: TimeInterval

        public init(volumeLabel: String = "ParaAir Cloud",
                    readOnly: Bool = false,
                    allocationUnit: UInt64 = 4096,
                    fallbackTotalBytes: UInt64 = 1_099_511_627_776, // 1 TiB virtual
                    fallbackFreeBytes: UInt64 = 549_755_813_888,
                    uploadInterval: TimeInterval = 1.0,
                    changePollInterval: TimeInterval = 10.0) {
            self.volumeLabel = volumeLabel
            self.readOnly = readOnly
            self.allocationUnit = max(512, allocationUnit)
            self.fallbackTotalBytes = fallbackTotalBytes
            self.fallbackFreeBytes = fallbackFreeBytes
            self.uploadInterval = uploadInterval
            self.changePollInterval = changePollInterval
        }
    }

    private final class OpenHandle {
        let id: UInt64
        var canonicalPath: String
        var isDirectory: Bool
        var openForWrite: Bool
        var dirty: Bool = false
        /// Set once WinFsp sent `Cleanup` for this handle (the user closed it); `Close` may come later.
        var cleanedUp: Bool = false
        var deleteOnClose: Bool
        var cachedEntries: [WinFspDirEntry]?
        /// Client-requested timestamps preserved across handle lifetime until server supports client mtime.
        var overrideCreationTime: UInt64?
        var overrideAccessTime: UInt64?
        var overrideWriteTime: UInt64?

        init(id: UInt64, canonicalPath: String, isDirectory: Bool, openForWrite: Bool, deleteOnClose: Bool) {
            self.id = id
            self.canonicalPath = canonicalPath
            self.isDirectory = isDirectory
            self.openForWrite = openForWrite
            self.deleteOnClose = deleteOnClose
        }
    }

    public let engine: Engine
    public let configuration: Configuration
    /// Optional hook notified when remote changes land so `WinFspHost` can send `FspFileSystemNotify`.
    public var onRemoteChange: (@Sendable (_ windowsPath: String, _ isDirectory: Bool) -> Void)?

    private let lock = NSRecursiveLock()
    private let pathGate = NSCondition()
    private var activeRenamePrefixes: [(id: UUID, paths: [String])] = []
    private var inFlightHandleOps: [String: Int] = [:]
    private var nextHandleID: UInt64 = 1
    private var handles: [UInt64: OpenHandle] = [:]
    private var writeOpenCounts: [String: Int] = [:]
    /// Canonical paths marked for deletion (`SetDelete`, `FILE_DELETE_ON_CLOSE` or the cleanup delete flag). Like NTFS's
    /// delete-pending state this belongs to the file, not to one handle: the file goes when its last handle is cleaned up.
    private var deletePending: Set<String> = []
    private var uploadTimer: DispatchSourceTimer?
    private var changeTimer: DispatchSourceTimer?
    private let uploadQueue = DispatchQueue(label: "dev.streamdrive.winfsp.upload", qos: .utility)
    private let changeQueue = DispatchQueue(label: "dev.streamdrive.winfsp.changes", qos: .utility)

    public init(engine: Engine, configuration: Configuration = .init()) {
        self.engine = engine
        self.configuration = configuration
    }

    deinit {
        stopBackgroundTasks()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    private static func pathsOverlap(_ a: String, _ b: String) -> Bool {
        a == "/" || b == "/" || a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    /// Snapshots an open handle's canonical path while coordinating with in-flight renames: waits if an active rename
    /// covers the handle's path (re-reading `canonicalPath` after `updateHandlesAfterMove` finishes) and holds an
    /// in-flight count until `body` returns so no overlapping rename can move the path mid-operation.
    private func withHandlePath<T>(_ handle: UInt64, _ body: (_ open: OpenHandle, _ path: String) throws -> T) rethrows -> T? {
        let resolvedOpen: OpenHandle
        let resolvedPath: String
        pathGate.lock()
        while true {
            guard let candidate = locked({ handles[handle] }) else {
                pathGate.unlock()
                return nil
            }
            let current = locked { candidate.canonicalPath }
            let blocked = activeRenamePrefixes.contains { entry in
                entry.paths.contains { Self.pathsOverlap($0, current) }
            }
            if blocked {
                pathGate.wait()
                continue
            }
            inFlightHandleOps[current, default: 0] += 1
            resolvedOpen = candidate
            resolvedPath = current
            pathGate.unlock()
            break
        }
        defer {
            pathGate.lock()
            let rem = (inFlightHandleOps[resolvedPath] ?? 1) - 1
            if rem <= 0 { inFlightHandleOps.removeValue(forKey: resolvedPath) }
            else { inFlightHandleOps[resolvedPath] = rem }
            pathGate.broadcast()
            pathGate.unlock()
        }
        return try body(resolvedOpen, resolvedPath)
    }

    private func withRenameBarrier<T>(_ resolvePaths: () -> [String], _ body: (_ claimedPaths: [String]) throws -> T) rethrows -> T {
        let id = UUID()
        var claimedPaths: [String] = []
        pathGate.lock()
        while true {
            let candidatePaths = resolvePaths()
            if activeRenamePrefixes.contains(where: { existing in
                existing.paths.contains { a in candidatePaths.contains { b in Self.pathsOverlap(a, b) } }
            }) {
                pathGate.wait()
                continue
            }
            claimedPaths = candidatePaths
            activeRenamePrefixes.append((id, claimedPaths))
            break
        }
        while inFlightHandleOps.keys.contains(where: { opPath in
            claimedPaths.contains { Self.pathsOverlap($0, opPath) }
        }) {
            pathGate.wait()
        }
        pathGate.unlock()
        defer {
            pathGate.lock()
            activeRenamePrefixes.removeAll { $0.id == id }
            pathGate.broadcast()
            pathGate.unlock()
        }
        return try body(claimedPaths)
    }

    // MARK: - Background uploads & remote change polling

    public func startBackgroundTasks() {
        locked {
            if uploadTimer == nil && !configuration.readOnly {
                let timer = DispatchSource.makeTimerSource(queue: uploadQueue)
                let intervalMs = max(100, Int(configuration.uploadInterval * 1000))
                timer.schedule(deadline: .now() + .milliseconds(intervalMs),
                               repeating: .milliseconds(intervalMs),
                               leeway: .milliseconds(250))
                timer.setEventHandler { [weak self] in self?.flushPendingUploads() }
                timer.resume()
                uploadTimer = timer
            }
            if changeTimer == nil && configuration.changePollInterval > 0 {
                changeQueue.async { [weak self] in self?.pollRemoteChanges() }
                let timer = DispatchSource.makeTimerSource(queue: changeQueue)
                let intervalMs = max(500, Int(configuration.changePollInterval * 1000))
                timer.schedule(deadline: .now() + .milliseconds(intervalMs),
                               repeating: .milliseconds(intervalMs),
                               leeway: .seconds(1))
                timer.setEventHandler { [weak self] in self?.pollRemoteChanges() }
                timer.resume()
                changeTimer = timer
            }
        }
    }

    public func stopBackgroundTasks() {
        let (u, c) = locked { () -> (DispatchSourceTimer?, DispatchSourceTimer?) in
            let pair = (uploadTimer, changeTimer)
            uploadTimer = nil; changeTimer = nil
            return pair
        }
        u?.cancel()
        c?.cancel()
    }

    /// Triggers one upload pass for files that do not currently have an open write handle.
    public func flushPendingUploads(immediate: Bool = false) {
        guard !configuration.readOnly else { return }
        _ = try? engine.flushUploads(policy: immediate ? .immediate : .background,
                                     isOpenForWriting: { [weak self] path in self?.isOpenForWriting(path) ?? false })
    }

    public func isOpenForWriting(_ canonicalPath: String) -> Bool {
        locked { (writeOpenCounts[canonicalPath] ?? 0) > 0 }
    }

    private func pollRemoteChanges() {
        guard let batch = try? engine.followChanges(consumer: "winfsp") else { return }
        if batch.reset {
            onRemoteChange?("\\", true)
            return
        }
        guard !batch.changes.isEmpty else { return }
        if let notify = onRemoteChange {
            for change in batch.changes {
                let isDir = change.kind == "directory"
                if let from = change.fromPath {
                    notify(WindowsNameMapping.drivePathToWindowsPath(from), isDir)
                }
                notify(WindowsNameMapping.drivePathToWindowsPath(change.path), isDir)
            }
        }
    }

    // MARK: - Path resolution

    /// Resolves an existing Windows path (`\dir\file.txt`) to its stored canonical drive path and entry,
    /// handling SFM PUA decoding, reserved names, case-insensitive matching, NFC normalization,
    /// and case-conflict disambiguated aliases (`file (Case Conflict 2).txt`).
    public func resolveExisting(_ windowsPath: String) throws -> FileEntry {
        guard let components = WindowsNameMapping.splitWindowsPath(windowsPath) else {
            throw DriveError(EINVAL, "Invalid Windows path")
        }
        if components.isEmpty {
            return try engine.stat("/")
        }
        // Walk component-by-component using WindowsDirectoryMap so case-insensitive lookups,
        // NFC normalization, reserved device names, SFM PUA characters, and case-conflict
        // disambiguation always resolve to the exact stored canonical path.
        var currentPath = "/"
        var currentEntry: FileEntry?
        for component in components {
            let children = try engine.list(currentPath)
            let dirMap = WindowsDirectoryMap(entries: children)
            if let match = dirMap.resolve(component) {
                currentPath = match.path
                currentEntry = match
                continue
            }
            // Fallback: try decoded component matched case-insensitively/NFC directly against remote names.
            let decoded = WindowsNameMapping.decodeComponent(component)
            let folded = WindowsDirectoryMap.fold(decoded)
            if let fallback = children
                .filter({ WindowsDirectoryMap.fold($0.name) == folded })
                .sorted(by: { $0.name < $1.name })
                .first {
                currentPath = fallback.path
                currentEntry = fallback
                continue
            }
            throw DriveError(ENOENT, "Object not found")
        }
        if let currentEntry { return currentEntry }
        return try engine.stat(currentPath)
    }

    /// Resolves the parent directory of a new path being created or renamed-to, returning the
    /// parent's canonical path and the decoded canonical child name.
    private func resolveCreationTarget(_ windowsPath: String) throws -> (parentPath: String, childName: String, canonicalPath: String) {
        guard let components = WindowsNameMapping.splitWindowsPath(windowsPath), !components.isEmpty else {
            throw DriveError(EINVAL, "Invalid Windows target path")
        }
        let parentComponents = Array(components.dropLast())
        let rawLeaf = components.last!
        let parentWinPath = parentComponents.isEmpty ? "\\" : "\\" + parentComponents.joined(separator: "\\")
        let parentEntry = try resolveExisting(parentWinPath)
        guard parentEntry.kind == .directory else {
            throw DriveError(ENOTDIR, "Parent path is not a directory")
        }
        let decodedLeaf = WindowsNameMapping.decodeComponent(rawLeaf)
        guard !decodedLeaf.isEmpty, decodedLeaf.utf8.count <= 255,
              !decodedLeaf.contains("/"), !decodedLeaf.contains("\0") else {
            throw DriveError(ENAMETOOLONG, "File name is invalid or too long")
        }
        let full = try canonicalPath((parentEntry.path == "/" ? "" : parentEntry.path) + "/" + decodedLeaf)
        return (parentEntry.path, decodedLeaf, full)
    }

    // MARK: - WinFsp FileInfo construction

    public func fileInfo(for entry: FileEntry, handle: UInt64? = nil) -> WinFspFileInfo {
        var attrs: WinFspFileAttributes = entry.kind == .directory ? [.directory] : [.archive]
        if configuration.readOnly { attrs.insert(.readOnly) }
        if entry.path != "/" && entry.name.hasPrefix(".") { attrs.insert(.hidden) }
        let fileSize: UInt64 = entry.kind == .directory ? 0 : UInt64(max(0, entry.size))
        let unit = configuration.allocationUnit
        let allocSize: UInt64 = fileSize == 0 ? 0 : ((fileSize + unit - 1) / unit) * unit
        let mtime = WindowsTime.fromUnixNanoseconds(entry.modifiedNanoseconds)
        let atime = entry.accessedNanoseconds.map(WindowsTime.fromUnixNanoseconds) ?? mtime
        var ctime = mtime
        var finalAtime = atime
        var finalMtime = mtime
        if let handle, let open = locked({ handles[handle] }) {
            if let oc = open.overrideCreationTime { ctime = oc }
            if let oa = open.overrideAccessTime { finalAtime = oa }
            if let om = open.overrideWriteTime { finalMtime = om }
        }
        return WinFspFileInfo(
            fileAttributes: attrs.rawValue,
            reparseTag: 0,
            allocationSize: allocSize,
            fileSize: fileSize,
            creationTime: ctime,
            lastAccessTime: finalAtime,
            lastWriteTime: finalMtime,
            changeTime: finalMtime,
            indexNumber: entry.id
        )
    }

    // MARK: - WinFsp Operations

    public func getVolumeInfo() -> WinFspResult<WinFspVolumeInfo> {
        var total = configuration.fallbackTotalBytes
        var free = configuration.fallbackFreeBytes
        if let capacity = try? engine.capacity() {
            total = UInt64(max(0, capacity.totalBytes))
            free = UInt64(max(0, min(capacity.availableBytes, capacity.totalBytes)))
        }
        return .success(WinFspVolumeInfo(totalBytes: total, freeBytes: free, volumeLabel: configuration.volumeLabel))
    }

    public func getSecurityByName(_ windowsPath: String) -> WinFspResult<UInt32> {
        do {
            let entry = try resolveExisting(windowsPath)
            return .success(fileInfo(for: entry).fileAttributes)
        } catch {
            return .failure(WindowsErrorMap.ntStatus(for: error))
        }
    }

    public func create(_ windowsPath: String,
                       createOptions: WinFspCreateOptions,
                       grantedAccess: UInt32,
                       fileAttributes: UInt32,
                       allocationSize: UInt64) -> WinFspResult<(handle: UInt64, info: WinFspFileInfo)> {
        _ = fileAttributes
        guard !configuration.readOnly else { return .failure(NTStatus.mediaWriteProtected) }
        do {
            let target = try resolveCreationTarget(windowsPath)
            // Case-insensitive collision check within parent directory.
            let siblings = try engine.list(target.parentPath)
            let dirMap = WindowsDirectoryMap(entries: siblings)
            if dirMap.resolve(WindowsNameMapping.encodeComponent(target.childName)) != nil {
                return .failure(NTStatus.objectNameCollision)
            }
            let isDirectory = createOptions.contains(.directoryFile)
            var entry = try engine.create(target.canonicalPath, directory: isDirectory)
            if !isDirectory && allocationSize > 0 {
                // Note: NtCreateFile AllocationSize pre-allocates space without setting EndOfFile to allocationSize.
                // We keep EOF at 0 matching NTFS create semantics.
                entry = try engine.stat(target.canonicalPath)
            }
            let wantsWrite = !isDirectory && (WinFspAccessMask.requestsWrite(grantedAccess) || true)
            let handleID = registerHandle(path: entry.path, isDirectory: isDirectory,
                                          openForWrite: wantsWrite,
                                          deleteOnClose: createOptions.contains(.deleteOnClose))
            return .success((handleID, fileInfo(for: entry, handle: handleID)))
        } catch {
            return .failure(WindowsErrorMap.ntStatus(for: error))
        }
    }

    public func open(_ windowsPath: String,
                     createOptions: WinFspCreateOptions,
                     grantedAccess: UInt32) -> WinFspResult<(handle: UInt64, info: WinFspFileInfo)> {
        do {
            let entry = try resolveExisting(windowsPath)
            if createOptions.contains(.directoryFile) && entry.kind != .directory {
                return .failure(NTStatus.notADirectory)
            }
            if createOptions.contains(.nonDirectoryFile) && entry.kind == .directory {
                return .failure(NTStatus.fileIsADirectory)
            }
            let wantsWrite = entry.kind == .file && WinFspAccessMask.requestsWrite(grantedAccess)
            if wantsWrite && configuration.readOnly {
                return .failure(NTStatus.mediaWriteProtected)
            }
            let handleID = registerHandle(path: entry.path, isDirectory: entry.kind == .directory,
                                          openForWrite: wantsWrite,
                                          deleteOnClose: createOptions.contains(.deleteOnClose))
            return .success((handleID, fileInfo(for: entry, handle: handleID)))
        } catch {
            return .failure(WindowsErrorMap.ntStatus(for: error))
        }
    }

    public func overwrite(handle: UInt64,
                          fileAttributes: UInt32,
                          replaceAttributes: Bool,
                          allocationSize: UInt64) -> WinFspResult<WinFspFileInfo> {
        _ = fileAttributes; _ = replaceAttributes; _ = allocationSize
        guard !configuration.readOnly else { return .failure(NTStatus.mediaWriteProtected) }
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<WinFspFileInfo> in
            guard !open.isDirectory else { return .failure(NTStatus.fileIsADirectory) }
            do {
                try engine.truncate(path, size: 0)
                let entry = try engine.stat(path)
                locked { open.dirty = true }
                return .success(fileInfo(for: entry, handle: handle))
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    public func read(handle: UInt64, offset: UInt64, length: UInt32) -> WinFspResult<Data> {
        guard offset <= UInt64(Int64.max) else { return .failure(NTStatus.endOfFile) }
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<Data> in
            guard !open.isDirectory else { return .failure(NTStatus.fileIsADirectory) }
            if length == 0 { return .success(Data()) }
            do {
                let data = try engine.read(path, offset: Int64(offset), length: Int(length))
                if data.isEmpty {
                    return .failure(NTStatus.endOfFile)
                }
                return .success(data)
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    public func write(handle: UInt64,
                      data: Data,
                      offset: UInt64,
                      writeToEndOfFile: Bool,
                      constrainedIo: Bool) -> WinFspResult<(bytesTransferred: UInt32, info: WinFspFileInfo)> {
        guard !configuration.readOnly else { return .failure(NTStatus.mediaWriteProtected) }
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<(bytesTransferred: UInt32, info: WinFspFileInfo)> in
            guard !open.isDirectory else { return .failure(NTStatus.fileIsADirectory) }
            do {
                let current = try engine.stat(path)
                let writeOffset: Int64
                let payload: Data
                if constrainedIo {
                    guard offset < UInt64(max(0, current.size)) else {
                        return .success((0, fileInfo(for: current, handle: handle)))
                    }
                    writeOffset = Int64(offset)
                    let maxWritable = Int(min(Int64(data.count), current.size - writeOffset))
                    payload = maxWritable == data.count ? data : data.prefix(maxWritable)
                } else if writeToEndOfFile {
                    writeOffset = current.size
                    payload = data
                } else {
                    guard offset <= UInt64(Int64.max) else { return .failure(NTStatus.fileTooLarge) }
                    writeOffset = Int64(offset)
                    payload = data
                }
                if payload.isEmpty {
                    return .success((0, fileInfo(for: current, handle: handle)))
                }
                let written = try engine.write(path, offset: writeOffset, data: payload)
                let updated = try engine.stat(path)
                locked { open.dirty = true }
                return .success((UInt32(written), fileInfo(for: updated, handle: handle)))
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    public func flush(handle: UInt64?) -> WinFspResult<WinFspFileInfo?> {
        guard let handle, handle != 0 else {
            // Volume-wide flush.
            flushPendingUploads(immediate: false)
            return .success(nil)
        }
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<WinFspFileInfo?> in
            do {
                if !open.isDirectory && !configuration.readOnly {
                    try engine.fsync(path)
                }
                let entry = try engine.stat(path)
                return .success(fileInfo(for: entry, handle: handle))
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    public func getFileInfo(handle: UInt64) -> WinFspResult<WinFspFileInfo> {
        guard let result = withHandlePath(handle, { _, path -> WinFspResult<WinFspFileInfo> in
            do {
                let entry = try engine.stat(path)
                return .success(fileInfo(for: entry, handle: handle))
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    public func setBasicInfo(handle: UInt64,
                             fileAttributes: UInt32,
                             creationTime: UInt64,
                             lastAccessTime: UInt64,
                             lastWriteTime: UInt64,
                             changeTime: UInt64) -> WinFspResult<WinFspFileInfo> {
        _ = fileAttributes; _ = changeTime
        guard !configuration.readOnly else { return .failure(NTStatus.mediaWriteProtected) }
        guard let open = locked({ handles[handle] }) else { return .failure(NTStatus.invalidHandle) }
        locked {
            if creationTime != 0 && creationTime != UInt64.max { open.overrideCreationTime = creationTime }
            if lastAccessTime != 0 && lastAccessTime != UInt64.max { open.overrideAccessTime = lastAccessTime }
            if lastWriteTime != 0 && lastWriteTime != UInt64.max { open.overrideWriteTime = lastWriteTime }
        }
        return getFileInfo(handle: handle)
    }

    public func setFileSize(handle: UInt64,
                            newSize: UInt64,
                            setAllocationSize: Bool) -> WinFspResult<WinFspFileInfo> {
        guard !configuration.readOnly else { return .failure(NTStatus.mediaWriteProtected) }
        guard newSize <= UInt64(Int64.max) else { return .failure(NTStatus.fileTooLarge) }
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<WinFspFileInfo> in
            guard !open.isDirectory else { return .failure(NTStatus.fileIsADirectory) }
            do {
                let current = try engine.stat(path)
                if setAllocationSize {
                    // NTFS rule: shrinking allocation size truncates EOF; growing allocation size does NOT move EOF.
                    if Int64(newSize) < current.size {
                        try engine.truncate(path, size: Int64(newSize))
                        let updated = try engine.stat(path)
                        locked { open.dirty = true }
                        return .success(fileInfo(for: updated, handle: handle))
                    }
                    return .success(fileInfo(for: current, handle: handle))
                } else {
                    try engine.truncate(path, size: Int64(newSize))
                    let updated = try engine.stat(path)
                    locked { open.dirty = true }
                    return .success(fileInfo(for: updated, handle: handle))
                }
            } catch {
                return .failure(WindowsErrorMap.ntStatus(for: error))
            }
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    private func checkCanDelete(open: OpenHandle, path: String) -> UInt32 {
        guard path != "/" else { return NTStatus.accessDenied }
        if open.isDirectory {
            do {
                let children = try engine.list(path)
                if !children.isEmpty { return NTStatus.directoryNotEmpty }
            } catch {
                return WindowsErrorMap.ntStatus(for: error)
            }
        }
        return NTStatus.success
    }

    public func canDelete(handle: UInt64, windowsPath: String) -> UInt32 {
        _ = windowsPath
        guard !configuration.readOnly else { return NTStatus.mediaWriteProtected }
        guard let status = withHandlePath(handle, { open, path in
            checkCanDelete(open: open, path: path)
        }) else {
            return NTStatus.invalidHandle
        }
        return status
    }

    public func setDelete(handle: UInt64, windowsPath: String, deleteFile: Bool) -> UInt32 {
        _ = windowsPath
        if !deleteFile {
            guard withHandlePath(handle, { _, path in locked { _ = deletePending.remove(path) } }) != nil else {
                return NTStatus.invalidHandle
            }
            return NTStatus.success
        }
        guard !configuration.readOnly else { return NTStatus.mediaWriteProtected }
        guard let status = withHandlePath(handle, { open, path -> UInt32 in
            let st = checkCanDelete(open: open, path: path)
            if st == NTStatus.success {
                locked { _ = deletePending.insert(path) }
            }
            return st
        }) else {
            return NTStatus.invalidHandle
        }
        return status
    }

    /// WinFsp `Cleanup`: the user closed a handle. A file marked for deletion is removed only when its last open handle
    /// is cleaned up, as on NTFS; until then other handles keep working on it. Returns the removal's status so a failure
    /// (a folder that gained children, storage offline) is not reported as done; on failure Explorer is told to look
    /// again so the item shows up instead of vanishing until the next refresh.
    @discardableResult
    public func cleanup(handle: UInt64, windowsPath: String?, flags: WinFspCleanupFlags) -> UInt32 {
        _ = windowsPath
        guard let status = withHandlePath(handle, { open, path -> UInt32 in
            let (isDir, shouldDelete) = locked { () -> (Bool, Bool) in
                open.cleanedUp = true
                if flags.contains(.delete) || open.deleteOnClose { deletePending.insert(path) }
                let stillOpen = handles.values.contains { $0 !== open && !$0.cleanedUp && $0.canonicalPath == path }
                guard !stillOpen, deletePending.remove(path) != nil else { return (open.isDirectory, false) }
                return (open.isDirectory, true)
            }
            guard shouldDelete else { return NTStatus.success }
            guard !configuration.readOnly else { return NTStatus.mediaWriteProtected }
            guard path != "/" else { return NTStatus.accessDenied }
            do {
                try engine.remove(path, directory: isDir)
                return NTStatus.success
            } catch {
                onRemoteChange?(WindowsNameMapping.drivePathToWindowsPath(path), isDir)
                return WindowsErrorMap.ntStatus(for: error)
            }
        }) else {
            return NTStatus.invalidHandle
        }
        return status
    }

    public func close(handle: UInt64) {
        let shouldWakeUploader = locked { () -> Bool in
            guard let open = handles.removeValue(forKey: handle) else { return false }
            // A mark nobody can act on any more must not delete a later file created under the same name.
            if !handles.values.contains(where: { $0.canonicalPath == open.canonicalPath }) {
                deletePending.remove(open.canonicalPath)
            }
            if open.openForWrite {
                let remaining = max(0, (writeOpenCounts[open.canonicalPath] ?? 1) - 1)
                if remaining == 0 { writeOpenCounts.removeValue(forKey: open.canonicalPath) }
                else { writeOpenCounts[open.canonicalPath] = remaining }
            }
            return open.dirty
        }
        if shouldWakeUploader && !configuration.readOnly {
            uploadQueue.async { [weak self] in self?.flushPendingUploads() }
        }
    }

    public func rename(handle: UInt64,
                       fromWindowsPath: String,
                       toWindowsPath: String,
                       replaceIfExists: Bool) -> UInt32 {
        _ = fromWindowsPath
        guard !configuration.readOnly else { return NTStatus.mediaWriteProtected }
        guard let open = locked({ handles[handle] }) else { return NTStatus.invalidHandle }
        guard locked({ open.canonicalPath }) != "/" else { return NTStatus.accessDenied }
        do {
            let target = try resolveCreationTarget(toWindowsPath)
            // The entry already at the target name may be stored in another spelling ("report.txt" for a typed
            // "Report.txt"). The barrier compares paths case-sensitively, so it must claim that spelling too, or a
            // handle open on it could read or write while it is replaced. It is looked up before the barrier (no
            // storage calls under the gate) and checked again inside; if it changed meanwhile, the rename starts over.
            var claimedExisting = try existingEntry(named: target)?.path
            for _ in 0..<3 {
                let claim = [locked { open.canonicalPath }, target.canonicalPath] + (claimedExisting.map { [$0] } ?? [])
                let status = try withRenameBarrier({ claim }) { claimed -> UInt32? in
                    let currentSource = locked { open.canonicalPath }
                    guard claimed.contains(currentSource) else { return nil }
                    guard currentSource != "/" else { return NTStatus.accessDenied }
                    if currentSource == target.canonicalPath { return NTStatus.success }

                    let sourceParent: String = {
                        guard let slash = currentSource.lastIndex(of: "/"), slash > currentSource.startIndex else { return "/" }
                        return String(currentSource[..<slash])
                    }()
                    let sourceName: String = {
                        guard let slash = currentSource.lastIndex(of: "/") else { return currentSource }
                        return String(currentSource[currentSource.index(after: slash)...])
                    }()
                    let isCaseOnlyRename = (sourceParent == target.parentPath)
                        && (WindowsDirectoryMap.fold(sourceName) == WindowsDirectoryMap.fold(target.childName))

                    if !isCaseOnlyRename, let existing = try existingEntry(named: target) {
                        guard claimed.contains(existing.path) else {
                            claimedExisting = existing.path
                            return nil
                        }
                        guard replaceIfExists else { return NTStatus.objectNameCollision }
                        if existing.kind == .directory { return NTStatus.accessDenied }
                        if existing.path != target.canonicalPath {
                            return replaceCaseVariant(source: currentSource, existing: existing, target: target)
                        }
                    }

                    try engine.move(currentSource, to: target.canonicalPath)
                    updateHandlesAfterMove(from: currentSource, to: target.canonicalPath)
                    return NTStatus.success
                }
                if let status { return status }
            }
            return NTStatus.sharingViolation
        } catch {
            return WindowsErrorMap.ntStatus(for: error)
        }
    }

    /// The entry a rename to `target` would replace, matched the way Windows sees names (case-insensitive, NFC, aliases).
    private func existingEntry(named target: (parentPath: String, childName: String, canonicalPath: String)) throws -> FileEntry? {
        let siblings = try engine.list(target.parentPath)
        return WindowsDirectoryMap(entries: siblings).resolve(WindowsNameMapping.encodeComponent(target.childName))
    }

    /// Replaces a file stored under another spelling of the target name without ever leaving the name empty: the
    /// source first moves onto the stored spelling, which storage replaces in one step (the old file goes to the trash),
    /// and only then takes the typed spelling. If the first move fails nothing has changed and the error is returned.
    /// If only the respelling fails, the replace has happened and the file answers to the typed name (Windows names
    /// are case-insensitive), so the rename is reported done rather than failed.
    private func replaceCaseVariant(source: String,
                                    existing: FileEntry,
                                    target: (parentPath: String, childName: String, canonicalPath: String)) -> UInt32 {
        do {
            try engine.move(source, to: existing.path)
        } catch {
            return WindowsErrorMap.ntStatus(for: error)
        }
        updateHandlesAfterMove(from: source, to: existing.path)
        // Only respell a case or normalization variant; an alias such as "name (Case Conflict 2).txt" stays as stored.
        guard WindowsDirectoryMap.fold(existing.name) == WindowsDirectoryMap.fold(target.childName) else {
            return NTStatus.success
        }
        if (try? engine.move(existing.path, to: target.canonicalPath)) != nil {
            updateHandlesAfterMove(from: existing.path, to: target.canonicalPath)
        }
        return NTStatus.success
    }

    public func readDirectory(handle: UInt64,
                              pattern: String?,
                              marker: String?) -> WinFspResult<[WinFspDirEntry]> {
        guard let result = withHandlePath(handle, { open, path -> WinFspResult<[WinFspDirEntry]> in
            guard open.isDirectory else { return .failure(NTStatus.notADirectory) }

            let allEntries: [WinFspDirEntry]
            if marker != nil, let cached = locked({ open.cachedEntries }) {
                allEntries = cached
            } else {
                do {
                    let dirEntry = try engine.stat(path)
                    let parentPath = path == "/" ? "/" : {
                        let p = (path as NSString).deletingLastPathComponent
                        return p.isEmpty ? "/" : p
                    }()
                    let parentEntry = (try? engine.stat(parentPath)) ?? dirEntry
                    let children = try engine.list(path)
                    let dirMap = WindowsDirectoryMap(entries: children)

                    var snapshot: [WinFspDirEntry] = []
                    snapshot.reserveCapacity(dirMap.items.count + 2)
                    if path != "/" {
                        snapshot.append(WinFspDirEntry(name: ".", fileInfo: fileInfo(for: dirEntry)))
                        snapshot.append(WinFspDirEntry(name: "..", fileInfo: fileInfo(for: parentEntry)))
                    }
                    for item in dirMap.items {
                        snapshot.append(WinFspDirEntry(name: item.windowsName, fileInfo: fileInfo(for: item.remoteEntry)))
                    }
                    locked { open.cachedEntries = snapshot }
                    allEntries = snapshot
                } catch {
                    return .failure(WindowsErrorMap.ntStatus(for: error))
                }
            }

            // Advance strictly past `marker` when paginating.
            var startIndex = 0
            if let marker, !marker.isEmpty {
                if let idx = allEntries.firstIndex(where: { $0.name == marker }) {
                    startIndex = idx + 1
                } else {
                    // Marker no longer in snapshot -> finished.
                    return .success([])
                }
            }
            let slice = allEntries[startIndex...]
            guard let pattern, !pattern.isEmpty, pattern != "*", pattern != "*.*" else {
                return .success(Array(slice))
            }
            return .success(slice.filter { Self.matchesWindowsPattern($0.name, pattern: pattern) })
        }) else {
            return .failure(NTStatus.invalidHandle)
        }
        return result
    }

    // MARK: - Handle & wildcard helpers

    private func registerHandle(path: String, isDirectory: Bool, openForWrite: Bool, deleteOnClose: Bool) -> UInt64 {
        locked {
            let id = nextHandleID
            nextHandleID &+= 1
            if nextHandleID == 0 { nextHandleID = 1 }
            let h = OpenHandle(id: id, canonicalPath: path, isDirectory: isDirectory,
                               openForWrite: openForWrite, deleteOnClose: deleteOnClose)
            handles[id] = h
            if openForWrite { writeOpenCounts[path, default: 0] += 1 }
            return id
        }
    }

    private func updateHandlesAfterMove(from source: String, to destination: String) {
        locked {
            let prefix = source + "/"
            for (_, handle) in handles {
                let old = handle.canonicalPath
                if old == source {
                    handle.canonicalPath = destination
                    handle.cachedEntries = nil
                } else if old.hasPrefix(prefix) {
                    handle.canonicalPath = destination + old.dropFirst(source.count)
                    handle.cachedEntries = nil
                }
            }
            var updatedWrites: [String: Int] = [:]
            for (path, count) in writeOpenCounts {
                if path == source { updatedWrites[destination, default: 0] += count }
                else if path.hasPrefix(prefix) { updatedWrites[destination + path.dropFirst(source.count), default: 0] += count }
                else { updatedWrites[path, default: 0] += count }
            }
            writeOpenCounts = updatedWrites
            deletePending = Set(deletePending.map { path -> String in
                if path == source { return destination }
                if path.hasPrefix(prefix) { return destination + path.dropFirst(source.count) }
                return path
            })
        }
    }

    /// Case-insensitive Windows wildcard matcher supporting `*` and `?` (plus DOS `*.*` matching extensionless names).
    public static func matchesWindowsPattern(_ name: String, pattern: String) -> Bool {
        if pattern == "*" || pattern == "*.*" { return true }
        let s = Array(name.lowercased())
        let p = Array(pattern.lowercased())
        var si = 0, pi = 0, starIdx = -1, matchIdx = 0
        while si < s.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
                si += 1; pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi; matchIdx = si; pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1; matchIdx += 1; si = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

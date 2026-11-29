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
import WinSDK
import ucrt
#endif

/// Explicit fixture backend for local testing. Production managed storage uses
/// ParaAirCloudBackend or JuiceFSBackend; this class is never selected as an implicit fallback.
public final class LocalDirectoryBackend: StorageBackend {
    private let root: URL
    private let internalRoot: URL
    private let lock: StateLock
    private let marker = "dev.streamdrive.transaction"
    public init(root: URL) throws {
        self.root = root.standardizedFileURL
        try DurableIO.directory(self.root)
        internalRoot = self.root.appendingPathComponent(".streamdrive")
        try DurableIO.directory(internalRoot)
        lock = try StateLock(internalRoot.appendingPathComponent("lock"))
    }
    private func location(_ value: String) throws -> URL {
        let path = try canonicalPath(value)
        var url = root
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component))
            if let info = try PlatformFS.lstatInfo(url) {
                guard !info.isSymlink else { throw DriveError(ELOOP, "Fixture backend does not follow symlinks") }
            }
        }
        return url
    }
    private func inspect(_ value: String) throws -> FileEntry {
        let path = try canonicalPath(value), url = try location(path)
        guard let info = try PlatformFS.lstatInfo(url) else { throw DriveError(ENOENT, "Fixture path is unavailable") }
        guard info.isRegular || info.isDirectory else { throw DriveError(ENOTSUP, "Only regular files and directories are supported") }
        let modified = info.modifiedSeconds * 1_000_000_000 + info.modifiedNanoseconds
        let changed = info.changedSeconds * 1_000_000_000 + info.changedNanoseconds
        let accessed = info.accessedSeconds * 1_000_000_000 + info.accessedNanoseconds
        return FileEntry(id: info.inode, path: path, kind: info.isDirectory ? .directory : .file,
                         size: info.isDirectory ? 0 : info.size, modifiedNanoseconds: modified,
                         version: "\(info.inode):\(info.size):\(modified):\(changed)", mode: info.mode,
                         accessedNanoseconds: accessed)
    }
    public func stat(_ path: String) throws -> FileEntry { try lock.withLock { try inspect(path) } }
    public func list(_ value: String) throws -> [FileEntry] {
        try lock.withLock {
            let path = try canonicalPath(value)
            guard try inspect(path).kind == .directory else { throw DriveError(ENOTDIR, "Path is not a directory") }
            return try FileManager.default.contentsOfDirectory(atPath: location(path).path)
                .filter { !(path == "/" && $0 == ".streamdrive") }
                .map { try inspect((path == "/" ? "" : path) + "/" + $0) }.sorted { $0.name < $1.name }
        }
    }
    public func read(_ path: String, offset: Int64, length: Int) throws -> Data {
        try lock.withLock {
            guard offset >= 0, length >= 0 else { throw DriveError(EINVAL, "Invalid fixture read range") }
            let entry = try inspect(path)
            guard entry.kind == .file else { throw DriveError(EISDIR, "Cannot read a directory") }
            if offset >= entry.size { return Data() }
            let count = Int(min(Int64(length), entry.size - offset))
            return try PlatformFS.readRange(from: try location(path), offset: offset, length: count,
                                            unavailableMessage: "Cannot open fixture file",
                                            readErrorMessage: "Fixture read failed",
                                            shortMessage: "Fixture changed during read")
        }
    }
    public func readSnapshot(_ path: String, version: String, offset: Int64, length: Int) throws -> Data {
        try lock.withLock {
            guard try inspect(path).version == version else { throw DriveError(ESTALE, "Fixture version changed") }
            let result = try read(path, offset: offset, length: length)
            guard try inspect(path).version == version else { throw DriveError(ESTALE, "Fixture changed during read") }
            return result
        }
    }
    #if !canImport(Darwin)
    private struct SidecarReceipt: Codable {
        var transactionID: String
        var version: String
    }
    private func receiptFile(for path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return internalRoot.appendingPathComponent("receipts", isDirectory: true).appendingPathComponent(digest)
    }
    private func saveReceipt(transactionID: String, entry: FileEntry) throws {
        try DurableIO.directory(internalRoot.appendingPathComponent("receipts", isDirectory: true))
        let record = SidecarReceipt(transactionID: transactionID, version: entry.version)
        try DurableIO.write(try JSONEncoder().encode(record), to: receiptFile(for: entry.path))
    }
    #endif
    private func receipt(_ url: URL, path: String) -> String? {
        #if canImport(Darwin)
        _ = path
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(url.path, marker, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        return count > 0 ? String(bytes: bytes.prefix(count), encoding: .utf8) : nil
        #else
        guard let current = try? inspect(path), current.kind == .file,
              let data = try? Data(contentsOf: receiptFile(for: path)),
              let record = try? JSONDecoder().decode(SidecarReceipt.self, from: data),
              record.version == current.version else { return nil }
        return record.transactionID
        #endif
    }
    /// Dispositions: failures before the receipt check never reached publication;
    /// failures after it and before the publishing rename leave this transaction
    /// unpublished for good; the rename and anything after it are ambiguous.
    public func commit(_ commit: FileCommit) throws -> FileEntry {
        enum Phase { case checking, staging, publishing }
        var phase = Phase.checking
        do {
            return try lock.withLock {
                let destination = try location(commit.path)
                guard commit.path != "/", commit.finalSize >= 0, commit.baseVisibleSize >= 0,
                      commit.baseVisibleSize <= commit.finalSize, UUID(uuidString: commit.transactionID) != nil else { throw DriveError(EINVAL, "Invalid fixture commit") }
                if receipt(destination, path: commit.path) == commit.transactionID { phase = .publishing; return try inspect(commit.path) }
                phase = .staging
                let stage = internalRoot.appendingPathComponent("stage-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: stage) }
                try prepare(commit, destination: destination, stage: stage)
                phase = .publishing
                #if os(Windows)
                let src = PlatformFS.windowsWidePath(stage.path), dst = PlatformFS.windowsWidePath(destination.path)
                let moved = src.withUnsafeBufferPointer { s in
                    dst.withUnsafeBufferPointer { d in
                        MoveFileExW(s.baseAddress, d.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH))
                    }
                }
                guard moved else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot publish fixture commit") }
                let published = try inspect(commit.path)
                try saveReceipt(transactionID: commit.transactionID, entry: published)
                return published
                #else
                guard rename(stage.path, destination.path) == 0 else { throw DriveError(errno, "Cannot publish fixture commit") }
                try DurableIO.syncDirectory(destination.deletingLastPathComponent())
                let published = try inspect(commit.path)
                #if !canImport(Darwin)
                try saveReceipt(transactionID: commit.transactionID, entry: published)
                #endif
                return published
                #endif
            }
        } catch {
            let failure = error as? DriveError ?? DriveError(EIO, "Fixture commit failed")
            switch phase {
            case .checking: throw failure.with(.attemptNotDispatched)
            case .staging: throw failure.with(.transactionAbsent)
            case .publishing: throw failure
            }
        }
    }
    /// Checks the expected version and writes the complete, marked stage file.
    private func prepare(_ commit: FileCommit, destination: URL, stage: URL) throws {
        let current: FileEntry?
        do { current = try inspect(commit.path) }
        catch let error as DriveError where error.code == ENOENT { current = nil }
        guard current?.version == commit.expectedVersion else { throw DriveError(ESTALE, "Remote file changed; local writes were retained") }
        if let current, current.kind != .file { throw DriveError(EISDIR, "Cannot replace a directory") }
        if current != nil { try FileManager.default.copyItem(at: destination, to: stage) }
        #if os(Windows)
        let handle = try PlatformFS.openWindowsFileNoFollow(stage.path, access: DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                                                            share: 0, creation: DWORD(OPEN_ALWAYS),
                                                            errorMessage: "Cannot stage fixture commit")
        defer { CloseHandle(handle) }
        func setWinSize(_ size: Int64) throws {
            var li = LARGE_INTEGER()
            li.QuadPart = size
            guard SetFilePointerEx(handle, li, nil, DWORD(FILE_BEGIN)), SetEndOfFile(handle) else {
                throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot set fixture size")
            }
        }
        try setWinSize(commit.baseVisibleSize)
        try setWinSize(commit.finalSize)
        for extent in commit.extents {
            guard extent.offset >= 0, extent.length >= 0, extent.length <= commit.finalSize,
                  extent.offset <= commit.finalSize - extent.length else { throw DriveError(EINVAL, "Invalid fixture write extent") }
            var at: Int64 = 0
            while at < extent.length {
                let count = Int(min(Int64(1024 * 1024), extent.length - at))
                let chunk = try PlatformFS.readRange(from: extent.blobURL, offset: at, length: count,
                                                     unavailableMessage: "Journal payload unavailable",
                                                     readErrorMessage: "Cannot read journal payload",
                                                     shortMessage: "Journal payload is short")
                try PlatformFS.writeAllWindows(handle, data: chunk, offset: extent.offset + at, errorMessage: "Cannot write fixture stage")
                at += Int64(chunk.count)
            }
        }
        guard FlushFileBuffers(handle) else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot persist fixture commit") }
        #else
        #if canImport(Darwin)
        let closeFD: (Int32) -> Void = { _ = Darwin.close($0) }
        #elseif canImport(Glibc)
        let closeFD: (Int32) -> Void = { _ = Glibc.close($0) }
        #elseif canImport(Musl)
        let closeFD: (Int32) -> Void = { _ = Musl.close($0) }
        #endif
        let fd = open(stage.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(commit.mode))
        guard fd >= 0 else { throw DriveError(errno, "Cannot stage fixture commit") }; defer { closeFD(fd) }
        guard ftruncate(fd, off_t(commit.baseVisibleSize)) == 0, ftruncate(fd, off_t(commit.finalSize)) == 0 else { throw DriveError(errno, "Cannot set fixture size") }
        for extent in commit.extents {
            guard extent.offset >= 0, extent.length >= 0, extent.length <= commit.finalSize,
                  extent.offset <= commit.finalSize - extent.length else { throw DriveError(EINVAL, "Invalid fixture write extent") }
            let source = open(extent.blobURL.path, O_RDONLY | O_NOFOLLOW)
            guard source >= 0 else { throw DriveError(errno, "Journal payload unavailable") }; defer { closeFD(source) }
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            var at: Int64 = 0
            while at < extent.length {
                let count = Int(min(Int64(buffer.count), extent.length - at))
                let n = pread(source, &buffer, count, off_t(at))
                if n < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Cannot read journal payload") }
                guard n > 0 else { throw DriveError(EIO, "Journal payload is short") }
                try buffer.withUnsafeBytes { bytes in
                    var done = 0
                    while done < n {
                        let wrote = pwrite(fd, bytes.baseAddress!.advanced(by: done), n - done, off_t(extent.offset + at + Int64(done)))
                        if wrote < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Cannot write fixture stage") }
                        guard wrote > 0 else { throw DriveError(EIO, "Fixture write made no progress") }; done += wrote
                    }
                }
                at += Int64(n)
            }
        }
        #if canImport(Darwin)
        let token = Data(commit.transactionID.utf8)
        let marked = token.withUnsafeBytes { fsetxattr(fd, marker, $0.baseAddress, token.count, 0, 0) }
        guard marked == 0, fsync(fd) == 0 else { throw DriveError(errno, "Cannot persist fixture commit") }
        #else
        guard fsync(fd) == 0 else { throw DriveError(errno, "Cannot persist fixture commit") }
        #endif
        #endif
    }
    /// The receipt check under the commit lock: never uploads.
    public func commitStatus(transactionID: String, path: String, expectedVersion: String?) throws -> CommitStatus {
        try lock.withLock {
            let destination = try location(path)
            if receipt(destination, path: path) == transactionID { return .applied(try inspect(path)) }
            let current: FileEntry?
            do { current = try inspect(path) }
            catch let error as DriveError where error.code == ENOENT { current = nil }
            // Commits run only under this lock, so an unpublished transaction can't land later.
            if let current, current.kind == .file, current.version == expectedVersion { return .absent }
            if current == nil, expectedVersion == nil { return .absent }
            throw DriveError(ESTALE, "Remote file changed; local writes were retained")
        }
    }
    public func createDirectory(_ path: String) throws -> FileEntry {
        try lock.withLock {
            let url = try location(path)
            #if os(Windows)
            let wide = PlatformFS.windowsWidePath(url.path)
            guard wide.withUnsafeBufferPointer({ CreateDirectoryW($0.baseAddress, nil) }) else {
                throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot create directory")
            }
            #else
            guard mkdir(url.path, 0o755) == 0 else { throw DriveError(errno, "Cannot create directory") }
            #endif
            try DurableIO.syncDirectory(url.deletingLastPathComponent()); return try inspect(path)
        }
    }
    public func move(_ source: String, to destination: String) throws {
        try lock.withLock {
            guard source != "/", destination != "/" else { throw DriveError(EBUSY, "Cannot rename root") }
            let from = try location(source), to = try location(destination)
            #if os(Windows)
            let src = PlatformFS.windowsWidePath(from.path), dst = PlatformFS.windowsWidePath(to.path)
            let moved = src.withUnsafeBufferPointer { s in
                dst.withUnsafeBufferPointer { d in
                    MoveFileExW(s.baseAddress, d.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH))
                }
            }
            guard moved else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot rename fixture path") }
            #else
            guard rename(from.path, to.path) == 0 else { throw DriveError(errno, "Cannot rename fixture path") }
            #endif
            #if !canImport(Darwin)
            PlatformFS.unlinkFile(receiptFile(for: source))
            PlatformFS.unlinkFile(receiptFile(for: destination))
            #endif
            try DurableIO.syncDirectory(from.deletingLastPathComponent()); try DurableIO.syncDirectory(to.deletingLastPathComponent())
        }
    }
    public func remove(_ path: String, directory: Bool) throws {
        try lock.withLock {
            guard path != "/" else { throw DriveError(EBUSY, "Cannot delete root") }
            let url = try location(path)
            #if os(Windows)
            let wide = PlatformFS.windowsWidePath(url.path)
            let ok = directory
                ? wide.withUnsafeBufferPointer { RemoveDirectoryW($0.baseAddress) }
                : wide.withUnsafeBufferPointer { DeleteFileW($0.baseAddress) }
            guard ok else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot remove fixture path") }
            #else
            let code = directory ? rmdir(url.path) : unlink(url.path)
            guard code == 0 else { throw DriveError(errno, "Cannot remove fixture path") }
            #endif
            #if !canImport(Darwin)
            PlatformFS.unlinkFile(receiptFile(for: path))
            #endif
            try DurableIO.syncDirectory(url.deletingLastPathComponent())
        }
    }
}

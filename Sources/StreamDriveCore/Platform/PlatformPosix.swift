import Foundation

#if canImport(Darwin)
import Darwin
import SystemConfiguration
import Security
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import WinSDK
import ucrt
#endif

// MARK: - Portable POSIX errno constants
// Windows UCRT <errno.h> already defines ELOOP, ENOTSUP, ETIMEDOUT, EWOULDBLOCK, EPROTO,
// ECANCELED, ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNREFUSED, ECONNRESET, and ENOTCONN,
// but omits BSD/NFS codes ESTALE and EDQUOT. Define only the missing ones so modules that
// import both StreamDriveCore and ucrt never hit ambiguous errno symbols.
#if os(Windows)
public let ESTALE: Int32 = 151
public let EDQUOT: Int32 = 152
#endif

/// Cross-platform low-level filesystem, identity, randomness and OS primitives used by StreamDriveCore.
enum PlatformFS {
    struct FileMetadata: Equatable, Sendable {
        var isDirectory: Bool
        var isRegular: Bool
        var isSymlink: Bool
        var size: Int64
        var device: UInt64
        var inode: UInt64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64
        var accessedSeconds: Int64
        var accessedNanoseconds: Int64
        var mode: UInt32
        var blocksAllocatedBytes: Int64
    }

    // MARK: - Path helpers

    static func isAbsoluteLocalPath(_ value: String) -> Bool {
        guard !value.contains("\0") else { return false }
        #if os(Windows)
        if value.hasPrefix("/") { return true }
        let scalars = Array(value.unicodeScalars)
        // Drive letter path: C:\... or C:/... or bare drive mount point C:
        if scalars.count >= 2,
           ((scalars[0].value >= 65 && scalars[0].value <= 90) || (scalars[0].value >= 97 && scalars[0].value <= 122)),
           scalars[1] == ":" {
            return scalars.count == 2 || scalars[2] == "\\" || scalars[2] == "/"
        }
        // Extended or UNC path: \\?\... or \\server\share
        if value.hasPrefix("\\\\") { return true }
        return false
        #else
        return value.hasPrefix("/")
        #endif
    }

    static func defaultStateRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        #if os(Windows)
        if let localAppData = environment["LOCALAPPDATA"], !localAppData.isEmpty {
            return URL(fileURLWithPath: localAppData, isDirectory: true)
                .appendingPathComponent("ParaAir", isDirectory: true)
                .appendingPathComponent("StreamDrive", isDirectory: true)
        }
        return home.appendingPathComponent("AppData/Local/ParaAir/StreamDrive", isDirectory: true)
        #elseif os(Linux)
        if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("ParaAir/StreamDrive", isDirectory: true)
        }
        return home.appendingPathComponent(".local/share/ParaAir/StreamDrive", isDirectory: true)
        #else
        return home.appendingPathComponent("Library/Application Support/StreamDrive", isDirectory: true)
        #endif
    }

    static func defaultCloudDrivesFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                         environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        #if os(Windows)
        if let localAppData = environment["LOCALAPPDATA"], !localAppData.isEmpty {
            return URL(fileURLWithPath: localAppData, isDirectory: true)
                .appendingPathComponent("ParaAir", isDirectory: true)
                .appendingPathComponent("Cloud Drives", isDirectory: true)
        }
        return home.appendingPathComponent("AppData/Local/ParaAir/Cloud Drives", isDirectory: true)
        #elseif os(Linux)
        if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("ParaAir/Cloud Drives", isDirectory: true)
        }
        return home.appendingPathComponent(".local/share/ParaAir/Cloud Drives", isDirectory: true)
        #else
        return home.appendingPathComponent("Library/Application Support/ParaAir/Cloud Drives", isDirectory: true)
        #endif
    }

    static func computerName() -> String {
        #if canImport(Darwin)
        return (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "another Mac"
        #elseif os(Windows)
        var size = DWORD(MAX_COMPUTERNAME_LENGTH + 1)
        var buffer = [WCHAR](repeating: 0, count: Int(size))
        if GetComputerNameW(&buffer, &size) {
            return String(decodingCString: buffer, as: UTF16.self)
        }
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "another PC" : host
        #else
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "another computer" : host
        #endif
    }

    // MARK: - Cryptographic randomness

    static func randomBytes(_ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Darwin)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DriveError(EIO, "Cannot generate random bytes")
        }
        #elseif os(Windows)
        let status = bytes.withUnsafeMutableBytes { raw -> NTSTATUS in
            BCryptGenRandom(nil, raw.baseAddress?.assumingMemoryBound(to: UCHAR.self),
                            ULONG(raw.count), ULONG(BCRYPT_USE_SYSTEM_PREFERRED_RNG))
        }
        guard status >= 0 else { throw DriveError(EIO, "Cannot generate random bytes") }
        #else
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &generator) }
        #endif
        return bytes
    }

    // MARK: - Stat / metadata

    /// Returns metadata without following symbolic links, or nil if the path does not exist (ENOENT).
    /// Throws DriveError for other errors.
    static func lstatInfo(_ url: URL) throws -> FileMetadata? {
        #if os(Windows)
        return try windowsLstat(url.path)
        #else
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw DriveError(errno, "Cannot inspect path")
        }
        let kind = info.st_mode & S_IFMT
        #if canImport(Darwin)
        let mSec = Int64(info.st_mtimespec.tv_sec), mNsec = Int64(info.st_mtimespec.tv_nsec)
        let cSec = Int64(info.st_ctimespec.tv_sec), cNsec = Int64(info.st_ctimespec.tv_nsec)
        let aSec = Int64(info.st_atimespec.tv_sec), aNsec = Int64(info.st_atimespec.tv_nsec)
        #else
        let mSec = Int64(info.st_mtim.tv_sec), mNsec = Int64(info.st_mtim.tv_nsec)
        let cSec = Int64(info.st_ctim.tv_sec), cNsec = Int64(info.st_ctim.tv_nsec)
        let aSec = Int64(info.st_atim.tv_sec), aNsec = Int64(info.st_atim.tv_nsec)
        #endif
        return FileMetadata(
            isDirectory: kind == S_IFDIR,
            isRegular: kind == S_IFREG,
            isSymlink: kind == S_IFLNK,
            size: Int64(info.st_size),
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            modifiedSeconds: mSec,
            modifiedNanoseconds: mNsec,
            changedSeconds: cSec,
            changedNanoseconds: cNsec,
            accessedSeconds: aSec,
            accessedNanoseconds: aNsec,
            mode: UInt32(info.st_mode & 0o7777),
            blocksAllocatedBytes: Int64(info.st_blocks) * 512
        )
        #endif
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        (try? lstatInfo(url))?.isSymlink ?? false
    }

    static func isDirectoryOwnedByCurrentUser(_ url: URL) -> Bool {
        #if os(Windows)
        guard let info = try? lstatInfo(url) else { return false }
        return info.isDirectory && !info.isSymlink
        #else
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
        #endif
    }

    static func createDirectoryPrivate(_ url: URL) throws {
        #if os(Windows)
        let wide = windowsWidePath(url.path)
        guard wide.withUnsafeBufferPointer({ CreateDirectoryW($0.baseAddress, nil) }) else {
            throw DriveError(windowsLastErrorToErrno(), "Couldn’t make a state folder for the drive")
        }
        #else
        guard mkdir(url.path, 0o700) == 0 else {
            throw DriveError(errno, "Couldn’t make a state folder for the drive")
        }
        #endif
    }

    static func setPrivatePermissions(_ url: URL, mode: Int = 0o600) throws {
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        #endif
    }

    static func createDirectoryHierarchy(_ url: URL) throws {
        #if os(Windows)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #endif
    }

    // MARK: - File I/O (range read, atomic write, durable append, exclusive create, export)

    static func readRange(from url: URL, offset: Int64, length: Int,
                          unavailableMessage: String = "Local data is unavailable",
                          readErrorMessage: String = "Cannot read local data",
                          shortMessage: String = "Local data is incomplete",
                          disposition: CommitDisposition = .ambiguous) throws -> Data {
        guard offset >= 0, length >= 0 else { throw DriveError(EINVAL, "Invalid read range", disposition: disposition) }
        if length == 0 { return Data() }
        #if os(Windows)
        let handle = try openWindowsFileNoFollow(url.path, access: DWORD(GENERIC_READ),
                                                 share: DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                                                 creation: DWORD(OPEN_EXISTING),
                                                 errorMessage: unavailableMessage, disposition: disposition)
        defer { CloseHandle(handle) }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { raw in
            var done = 0
            while done < length {
                var overlapped = OVERLAPPED()
                let pos = UInt64(offset) + UInt64(done)
                overlapped.Offset = DWORD(pos & 0xFFFF_FFFF)
                overlapped.OffsetHigh = DWORD(pos >> 32)
                var readNow: DWORD = 0
                let chunk = DWORD(min(length - done, Int(DWORD.max)))
                let ok = ReadFile(handle, raw.baseAddress!.advanced(by: done), chunk, &readNow, &overlapped)
                if !ok {
                    throw DriveError(windowsLastErrorToErrno(), readErrorMessage, disposition: disposition)
                }
                guard readNow > 0 else {
                    throw DriveError(EIO, shortMessage, disposition: disposition)
                }
                done += Int(readNow)
            }
        }
        return data
        #else
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw DriveError(errno, unavailableMessage, disposition: disposition) }
        defer { close(fd) }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { raw in
            var done = 0
            while done < length {
                let count = pread(fd, raw.baseAddress!.advanced(by: done), length - done, off_t(offset + Int64(done)))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw DriveError(errno, readErrorMessage, disposition: disposition)
                }
                guard count > 0 else { throw DriveError(EIO, shortMessage, disposition: disposition) }
                done += count
            }
        }
        return data
        #endif
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".tmp-" + UUID().uuidString)
        #if os(Windows)
        let handle = try openWindowsFileNoFollow(temp.path, access: DWORD(GENERIC_WRITE),
                                                 share: 0, creation: DWORD(CREATE_NEW),
                                                 errorMessage: "Cannot stage local data")
        var closed = false
        defer {
            if !closed { CloseHandle(handle) }
            try? FileManager.default.removeItem(at: temp)
        }
        try writeAllWindows(handle, data: data, offset: nil, errorMessage: "Local write failed")
        guard FlushFileBuffers(handle) else { throw DriveError(windowsLastErrorToErrno(), "Cannot persist local data") }
        CloseHandle(handle)
        closed = true
        let src = windowsWidePath(temp.path), dst = windowsWidePath(url.path)
        let moved = src.withUnsafeBufferPointer { s in
            dst.withUnsafeBufferPointer { d in
                MoveFileExW(s.baseAddress, d.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH))
            }
        }
        guard moved else { throw DriveError(windowsLastErrorToErrno(), "Cannot publish local data") }
        #else
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError(errno, "Cannot stage local data") }
        defer { close(fd); try? FileManager.default.removeItem(at: temp) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < data.count {
                let wrote = write(fd, raw.baseAddress!.advanced(by: offset), data.count - offset)
                if wrote < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Local write failed") }
                guard wrote > 0 else { throw DriveError(EIO, "Local write made no progress") }
                offset += wrote
            }
        }
        guard fsyncFull(fd) else { throw DriveError(errno, "Cannot persist local data") }
        guard rename(temp.path, url.path) == 0 else { throw DriveError(errno, "Cannot publish local data") }
        try syncDirectory(url.deletingLastPathComponent())
        #endif
    }

    static func durableAppend(_ data: Data, to url: URL, expectedSize: Int64) throws -> Bool {
        #if os(Windows)
        guard let handle = try? openWindowsFileNoFollow(url.path, access: DWORD(GENERIC_WRITE) | DWORD(FILE_READ_ATTRIBUTES),
                                                        share: DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                                                        creation: DWORD(OPEN_EXISTING),
                                                        errorMessage: "Cannot open local payload") else { return false }
        defer { CloseHandle(handle) }
        var size = LARGE_INTEGER()
        guard GetFileSizeEx(handle, &size), size.QuadPart == expectedSize else { return false }
        try writeAllWindows(handle, data: data, offset: expectedSize, errorMessage: "Local write failed")
        guard FlushFileBuffers(handle) else { throw DriveError(windowsLastErrorToErrno(), "Cannot persist local data") }
        return true
        #else
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, Int64(s.st_size) == expectedSize else { return false }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < data.count {
                let wrote = pwrite(fd, raw.baseAddress!.advanced(by: offset), data.count - offset, off_t(expectedSize) + off_t(offset))
                if wrote < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Local write failed") }
                guard wrote > 0 else { throw DriveError(EIO, "Local write made no progress") }
                offset += wrote
            }
        }
        guard fsyncFull(fd) else { throw DriveError(errno, "Cannot persist local data") }
        return true
        #endif
    }

    static func syncDirectory(_ url: URL) throws {
        #if os(Windows)
        // NTFS directory metadata is made durable by MOVEFILE_WRITE_THROUGH / FlushFileBuffers.
        _ = url
        #else
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw DriveError(errno, "Cannot open state directory") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw DriveError(errno, "Cannot persist state directory") }
        #endif
    }

    static func allocatedBytes(_ url: URL) -> Int64 {
        (try? lstatInfo(url))?.blocksAllocatedBytes ?? 0
    }

    static func freeBytes(_ url: URL) throws -> Int64 {
        #if os(Windows)
        var freeAvailable = ULARGE_INTEGER()
        let wide = windowsWidePath(url.path)
        let ok = wide.withUnsafeBufferPointer { GetDiskFreeSpaceExW($0.baseAddress, &freeAvailable, nil, nil) }
        guard ok else { throw DriveError(EIO, "Cannot read local free space") }
        return Int64(min(freeAvailable.QuadPart, UInt64(Int64.max)))
        #else
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        guard let number = attrs[.systemFreeSize] as? NSNumber else { throw DriveError(EIO, "Cannot read local free space") }
        return number.int64Value
        #endif
    }

    static func unlinkFile(_ url: URL) {
        #if os(Windows)
        let wide = windowsWidePath(url.path)
        _ = wide.withUnsafeBufferPointer { DeleteFileW($0.baseAddress) }
        #else
        _ = unlink(url.path)
        #endif
    }

    /// Deletes `url` on Windows only when zero handles to it are open anywhere on the machine (`dwShareMode = 0` +
    /// `FILE_FLAG_DELETE_ON_CLOSE`), so an open lock handle in this or another process never enters NTFS delete-pending state.
    static func unlinkIfUnopened(_ url: URL) {
        #if os(Windows)
        let wide = windowsWidePath(url.path)
        let h = wide.withUnsafeBufferPointer {
            CreateFileW(
                $0.baseAddress,
                DWORD(DELETE),
                0,
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_ATTRIBUTE_NORMAL) | DWORD(FILE_FLAG_DELETE_ON_CLOSE) | DWORD(FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        if let h, h != INVALID_HANDLE_VALUE {
            CloseHandle(h)
        }
        #else
        _ = unlink(url.path)
        #endif
    }

    /// Creates `url` exclusively (fails without modifying existing file if present) and writes `data` durably.
    /// Returns true if created, false if a file already existed (EEXIST).
    static func exclusiveCreateAndWrite(_ data: Data, to url: URL, mode: UInt32 = 0o600) throws -> Bool {
        #if os(Windows)
        let wide = windowsWidePath(url.path)
        let rawHandle = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_NEW), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let handle = rawHandle, handle != INVALID_HANDLE_VALUE else {
            let err = GetLastError()
            if err == DWORD(ERROR_FILE_EXISTS) || err == DWORD(ERROR_ALREADY_EXISTS) { return false }
            throw DriveError(windowsErrorToErrno(err), "Cannot create local file")
        }
        var ok = false
        defer {
            CloseHandle(handle)
            if !ok { unlinkFile(url) }
        }
        try writeAllWindows(handle, data: data, offset: nil, errorMessage: "Cannot write local file")
        guard FlushFileBuffers(handle) else { throw DriveError(windowsLastErrorToErrno(), "Cannot persist local file") }
        ok = true
        return true
        #else
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(mode))
        if fd < 0 {
            if errno == EEXIST { return false }
            throw DriveError(errno, "Cannot create local file")
        }
        var ok = false
        defer {
            close(fd)
            if !ok { _ = unlink(url.path) }
        }
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < data.count {
                let wrote = write(fd, raw.baseAddress!.advanced(by: done), data.count - done)
                if wrote < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Cannot write local file") }
                guard wrote > 0 else { throw DriveError(EIO, "Local write made no progress") }
                done += wrote
            }
        }
        guard fsync(fd) == 0 else { throw DriveError(errno, "Cannot persist local file") }
        ok = true
        return true
        #endif
    }

    static func canCreateProbeFile(in folder: URL) -> Bool {
        let probe = folder.appendingPathComponent(".paraair-write-probe-\(UUID().uuidString)")
        #if os(Windows)
        let wide = windowsWidePath(probe.path)
        let rawHandle = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_NEW),
                        DWORD(FILE_ATTRIBUTE_NORMAL) | DWORD(FILE_FLAG_DELETE_ON_CLOSE), nil)
        }
        guard let handle = rawHandle, handle != INVALID_HANDLE_VALUE else { return false }
        CloseHandle(handle)
        return true
        #else
        let descriptor = open(probe.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        unlink(probe.path)
        return true
        #endif
    }

    static func touchRefreshMarker(at markerPath: String) -> Bool {
        #if os(Windows)
        let wide = windowsWidePath(markerPath)
        let rawHandle = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_WRITE), DWORD(FILE_SHARE_DELETE), nil,
                        DWORD(CREATE_ALWAYS), DWORD(FILE_ATTRIBUTE_HIDDEN), nil)
        }
        guard let handle = rawHandle, handle != INVALID_HANDLE_VALUE else { return false }
        CloseHandle(handle)
        return wide.withUnsafeBufferPointer { DeleteFileW($0.baseAddress) }
        #else
        func create() -> Int32 { open(markerPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        var descriptor = create()
        if descriptor < 0, errno == EEXIST { _ = unlink(markerPath); descriptor = create() }
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return unlink(markerPath) == 0
        #endif
    }

    static func isParaAirMount(_ mountPoint: String, volumeTypes: Set<String>) -> Bool {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(mountPoint, &info) == 0 else { return false }
        let point = withUnsafePointer(to: &info.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let type = withUnsafePointer(to: &info.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSNAMELEN)) { String(cString: $0) }
        }
        return point == mountPoint && volumeTypes.contains(type.lowercased())
        #elseif os(Windows)
        var root = mountPoint
        if !root.hasSuffix("\\") && !root.hasSuffix("/") { root += "\\" }
        var fsName = [WCHAR](repeating: 0, count: 64)
        let wide = windowsWidePath(root)
        let ok = wide.withUnsafeBufferPointer {
            GetVolumeInformationW($0.baseAddress, nil, 0, nil, nil, nil, &fsName, DWORD(fsName.count))
        }
        guard ok else { return false }
        let name = String(decodingCString: fsName, as: UTF16.self).lowercased()
        return volumeTypes.contains(name)
        #else
        guard let content = try? String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8) else { return false }
        for line in content.split(separator: "\n") {
            let halves = line.components(separatedBy: " - ")
            guard halves.count == 2 else { continue }
            let left = halves[0].split(separator: " ")
            let right = halves[1].split(separator: " ")
            guard left.count >= 5, let fsType = right.first else { continue }
            if String(left[4]) == mountPoint && volumeTypes.contains(String(fsType).lowercased()) { return true }
        }
        return false
        #endif
    }

    /// True if `folder` sits on a mounted ParaAir filesystem (prevents exporting a conflict back into a ParaAir drive).
    static func isInsideParaAirFilesystem(_ folder: URL, fileSystemName: String) -> Bool {
        #if canImport(Darwin)
        var volume = statfs()
        if statfs(folder.path, &volume) == 0,
           withUnsafeBytes(of: volume.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == fileSystemName {
            return true
        }
        return false
        #elseif os(Windows)
        var fsName = [WCHAR](repeating: 0, count: 64)
        var root = [WCHAR](repeating: 0, count: 512)
        let wide = windowsWidePath(folder.path)
        let gotRoot = wide.withUnsafeBufferPointer { GetVolumePathNameW($0.baseAddress, &root, DWORD(root.count)) }
        guard gotRoot else { return false }
        guard GetVolumeInformationW(&root, nil, 0, nil, nil, nil, &fsName, DWORD(fsName.count)) else { return false }
        let type = String(decodingCString: fsName, as: UTF16.self).lowercased()
        return type == fileSystemName.lowercased() || ParaAirBundle.volumeTypes.contains(type)
        #else
        return false
        #endif
    }

    /// Stages `size` bytes via `readChunk`, flushes durably, sets modification time, and moves to `destination`.
    static func exportStagedFile(to destination: URL, size: Int64, modifiedNanoseconds: Int64,
                                 replacing: Bool, readChunk: (Int64, Int) throws -> Data) throws {
        let folder = destination.deletingLastPathComponent()
        let staged = folder.appendingPathComponent(".paraair-export-" + UUID().uuidString)
        #if os(Windows)
        let handle = try openWindowsFileNoFollow(staged.path, access: DWORD(GENERIC_WRITE),
                                                 share: 0, creation: DWORD(CREATE_NEW),
                                                 errorMessage: "Can’t write to that folder")
        var published = false
        var closed = false
        defer {
            if !closed { CloseHandle(handle) }
            if !published { unlinkFile(staged) }
        }
        var offset: Int64 = 0
        while offset < size {
            let bytes = try readChunk(offset, Int(min(size - offset, 8 << 20)))
            guard !bytes.isEmpty else { throw DriveError(EIO, "Your copy is shorter than expected") }
            try writeAllWindows(handle, data: bytes, offset: offset, errorMessage: "Couldn’t write your copy")
            offset += Int64(bytes.count)
        }
        guard FlushFileBuffers(handle) else { throw DriveError(windowsLastErrorToErrno(), "Couldn’t save your copy") }
        CloseHandle(handle)
        closed = true
        let modified = TimeInterval(modifiedNanoseconds) / 1_000_000_000
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: staged.path)
        let flags: DWORD = replacing ? (DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH)) : DWORD(MOVEFILE_WRITE_THROUGH)
        let src = windowsWidePath(staged.path), dst = windowsWidePath(destination.path)
        let moved = src.withUnsafeBufferPointer { s in
            dst.withUnsafeBufferPointer { d in MoveFileExW(s.baseAddress, d.baseAddress, flags) }
        }
        guard moved else {
            let err = windowsLastErrorToErrno()
            throw err == EEXIST ? DriveError(EEXIST, "A file with that name is already there") : DriveError(err, "Couldn’t save your copy")
        }
        published = true
        #else
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw DriveError(errno, "Can’t write to that folder") }
        var published = false
        defer { if !published { _ = unlink(staged.path) } }
        do {
            defer { close(fd) }
            var offset: Int64 = 0
            while offset < size {
                let bytes = try readChunk(offset, Int(min(size - offset, 8 << 20)))
                guard !bytes.isEmpty else { throw DriveError(EIO, "Your copy is shorter than expected") }
                try bytes.withUnsafeBytes { raw in
                    var written = 0
                    while written < raw.count {
                        let count = pwrite(fd, raw.baseAddress!.advanced(by: written), raw.count - written, off_t(offset) + off_t(written))
                        if count < 0 { if errno == EINTR { continue }; throw DriveError(errno, "Couldn’t write your copy") }
                        guard count > 0 else { throw DriveError(EIO, "Couldn’t write your copy") }
                        written += count
                    }
                }
                offset += Int64(bytes.count)
            }
            guard fsyncFull(fd) else { throw DriveError(errno, "Couldn’t save your copy") }
        }
        let modified = TimeInterval(modifiedNanoseconds) / 1_000_000_000
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: staged.path)
        var moved: Int32
        if replacing {
            moved = rename(staged.path, destination.path)
        } else {
            #if canImport(Darwin)
            moved = renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL))
            if moved != 0, errno == ENOTSUP || errno == EINVAL {
                var existing = stat()
                if lstat(destination.path, &existing) == 0 { errno = EEXIST } else { moved = rename(staged.path, destination.path) }
            }
            #else
            var existing = stat()
            if lstat(destination.path, &existing) == 0 { errno = EEXIST; moved = -1 } else { moved = rename(staged.path, destination.path) }
            #endif
        }
        guard moved == 0 else {
            throw errno == EEXIST ? DriveError(EEXIST, "A file with that name is already there") : DriveError(errno, "Couldn’t save your copy")
        }
        published = true
        try syncDirectory(folder)
        #endif
    }

    #if !os(Windows)
    static func fsyncFull(_ fd: Int32) -> Bool {
        guard fsync(fd) == 0 else { return false }
        #if canImport(Darwin)
        return fcntl(fd, F_FULLFSYNC) == 0
        #else
        return true
        #endif
    }
    #endif

    // MARK: - Windows Win32 helpers

    #if os(Windows)
    static func windowsWidePath(_ path: String) -> [WCHAR] {
        // Normalize forward slashes to backslashes for Win32 APIs.
        let normalized = path.replacingOccurrences(of: "/", with: "\\")
        return Array(normalized.utf16) + [0]
    }

    static func windowsLastErrorToErrno() -> Int32 {
        windowsErrorToErrno(GetLastError())
    }

    static func windowsErrorToErrno(_ error: DWORD) -> Int32 {
        switch Int32(error) {
        case ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_INVALID_DRIVE: return ENOENT
        case ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION: return EACCES
        case ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS: return EEXIST
        case ERROR_DIRECTORY: return ENOTDIR
        case ERROR_DIR_NOT_EMPTY: return ENOTEMPTY
        case ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL: return ENOSPC
        case ERROR_WRITE_PROTECT: return EROFS
        case ERROR_FILENAME_EXCED_RANGE: return ENAMETOOLONG
        case ERROR_NOT_SAME_DEVICE: return EXDEV
        case ERROR_INVALID_PARAMETER, ERROR_INVALID_NAME, ERROR_BAD_PATHNAME: return EINVAL
        case ERROR_BUSY: return EBUSY
        case ERROR_NOT_SUPPORTED: return ENOTSUP
        case ERROR_CANT_RESOLVE_FILENAME: return ELOOP
        default: return EIO
        }
    }

    static func openWindowsFileNoFollow(_ path: String, access: DWORD, share: DWORD, creation: DWORD,
                                        errorMessage: String, disposition: CommitDisposition = .ambiguous) throws -> HANDLE {
        let wide = windowsWidePath(path)
        let attrs = wide.withUnsafeBufferPointer { GetFileAttributesW($0.baseAddress) }
        if attrs != INVALID_FILE_ATTRIBUTES && (attrs & DWORD(FILE_ATTRIBUTE_REPARSE_POINT)) != 0 {
            throw DriveError(ELOOP, "Symbolic links and reparse points are not allowed", disposition: disposition)
        }
        let rawHandle = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, access, share, nil, creation,
                        DWORD(FILE_ATTRIBUTE_NORMAL) | DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle = rawHandle, handle != INVALID_HANDLE_VALUE else {
            throw DriveError(windowsLastErrorToErrno(), errorMessage, disposition: disposition)
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        if GetFileInformationByHandle(handle, &info), (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT)) != 0 {
            CloseHandle(handle)
            throw DriveError(ELOOP, "Symbolic links and reparse points are not allowed", disposition: disposition)
        }
        return handle
    }

    static func writeAllWindows(_ handle: HANDLE, data: Data, offset: Int64?, errorMessage: String) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var done = 0
            while done < data.count {
                let chunk = DWORD(min(data.count - done, Int(DWORD.max)))
                var wrote: DWORD = 0
                let ok: Bool
                if let offset {
                    var overlapped = OVERLAPPED()
                    let pos = UInt64(offset) + UInt64(done)
                    overlapped.Offset = DWORD(pos & 0xFFFF_FFFF)
                    overlapped.OffsetHigh = DWORD(pos >> 32)
                    ok = WriteFile(handle, base.advanced(by: done), chunk, &wrote, &overlapped)
                } else {
                    ok = WriteFile(handle, base.advanced(by: done), chunk, &wrote, nil)
                }
                guard ok else { throw DriveError(windowsLastErrorToErrno(), errorMessage) }
                guard wrote > 0 else { throw DriveError(EIO, "Local write made no progress") }
                done += Int(wrote)
            }
        }
    }

    private static func fileTimeToUnixParts(_ ft: FILETIME) -> (seconds: Int64, nanoseconds: Int64) {
        let ticks = (UInt64(ft.dwHighDateTime) << 32) | UInt64(ft.dwLowDateTime)
        let epochTicks: UInt64 = 116_444_736_000_000_000
        guard ticks >= epochTicks else { return (0, 0) }
        let unixTicks = ticks - epochTicks
        return (Int64(unixTicks / 10_000_000), Int64((unixTicks % 10_000_000) * 100))
    }

    private static func windowsLstat(_ path: String) throws -> FileMetadata? {
        let wide = windowsWidePath(path)
        let attrs = wide.withUnsafeBufferPointer { GetFileAttributesW($0.baseAddress) }
        if attrs == INVALID_FILE_ATTRIBUTES {
            let err = GetLastError()
            if err == DWORD(ERROR_FILE_NOT_FOUND) || err == DWORD(ERROR_PATH_NOT_FOUND) { return nil }
            throw DriveError(windowsErrorToErrno(err), "Cannot inspect path")
        }
        let isReparse = (attrs & DWORD(FILE_ATTRIBUTE_REPARSE_POINT)) != 0
        let isDir = (attrs & DWORD(FILE_ATTRIBUTE_DIRECTORY)) != 0
        let flags = DWORD(FILE_FLAG_BACKUP_SEMANTICS) | DWORD(FILE_FLAG_OPEN_REPARSE_POINT)
        let rawHandle = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(FILE_READ_ATTRIBUTES),
                        DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_EXISTING), flags, nil)
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        var haveHandleInfo = false
        if let handle = rawHandle, handle != INVALID_HANDLE_VALUE {
            haveHandleInfo = GetFileInformationByHandle(handle, &info)
            CloseHandle(handle)
        }
        let size: Int64 = haveHandleInfo ? Int64((UInt64(info.nFileSizeHigh) << 32) | UInt64(info.nFileSizeLow)) : 0
        let device: UInt64 = haveHandleInfo ? UInt64(info.dwVolumeSerialNumber) : 0
        let inode: UInt64 = haveHandleInfo ? ((UInt64(info.nFileIndexHigh) << 32) | UInt64(info.nFileIndexLow)) : 0
        let m: (seconds: Int64, nanoseconds: Int64) = haveHandleInfo ? fileTimeToUnixParts(info.ftLastWriteTime) : (0, 0)
        let c: (seconds: Int64, nanoseconds: Int64) = haveHandleInfo ? fileTimeToUnixParts(info.ftCreationTime) : (0, 0)
        let a: (seconds: Int64, nanoseconds: Int64) = haveHandleInfo ? fileTimeToUnixParts(info.ftLastAccessTime) : (0, 0)
        let allocated = isDir ? 0 : ((size + 4095) / 4096) * 4096
        let mode: UInt32 = isDir ? 0o755 : 0o644
        return FileMetadata(
            isDirectory: isDir && !isReparse,
            isRegular: !isDir && !isReparse,
            isSymlink: isReparse,
            size: isDir ? 0 : size,
            device: device,
            inode: inode,
            modifiedSeconds: m.seconds,
            modifiedNanoseconds: m.nanoseconds,
            changedSeconds: c.seconds,
            changedNanoseconds: c.nanoseconds,
            accessedSeconds: a.seconds,
            accessedNanoseconds: a.nanoseconds,
            mode: mode,
            blocksAllocatedBytes: allocated
        )
    }
    #endif

    // MARK: - Process identity & liveness

    static func currentProcessID() -> Int32 {
        #if os(Windows)
        return Int32(bitPattern: GetCurrentProcessId())
        #else
        return getpid()
        #endif
    }

    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if os(Windows)
        let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(bitPattern: pid))
        if handle == nil {
            return GetLastError() == DWORD(ERROR_ACCESS_DENIED)
        }
        defer { CloseHandle(handle) }
        var code: DWORD = 0
        guard GetExitCodeProcess(handle, &code) else { return false }
        return code == DWORD(STILL_ACTIVE)
        #else
        return kill(pid, 0) == 0 || errno == EPERM
        #endif
    }
}

/// Opens an HTTPS (or loopback HTTP) URL in the user's default system browser.
public enum PlatformBrowser {
    public static func open(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw DriveError(EINVAL, "Only HTTP(S) URLs can be opened in the browser")
        }
        #if os(Windows)
        let wideOp = Array("open".utf16) + [0]
        let wideURL = Array(url.absoluteString.utf16) + [0]
        let result = wideOp.withUnsafeBufferPointer { op in
            wideURL.withUnsafeBufferPointer { target in
                ShellExecuteW(nil, op.baseAddress, target.baseAddress, nil, nil, SW_SHOWNORMAL)
            }
        }
        let code = Int(bitPattern: result)
        guard code > 32 else {
            throw DriveError(EIO, "Windows couldn't open the default browser (ShellExecute code \(code))")
        }
        #elseif os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw DriveError(EIO, "macOS couldn't open the default browser")
        }
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["xdg-open", url.absoluteString]
        try process.run()
        #endif
    }
}

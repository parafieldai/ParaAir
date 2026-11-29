import Foundation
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
import CSQLite

final class Database {
    private var handle: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { throw DriveError(EACCES, "State database must be a regular file") }
        }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw DriveError(EIO, "Cannot open state database")
        }
        sqlite3_busy_timeout(handle, 10_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA fullfsync=ON")
        try execute("PRAGMA checkpoint_fullfsync=ON")
        try execute("CREATE TABLE IF NOT EXISTS records (kind TEXT NOT NULL, key TEXT NOT NULL, value BLOB NOT NULL, PRIMARY KEY(kind,key))")
        // Enforce active out-of-lock namespace fences inside SQLite itself so an older binary sharing this state
        // directory cannot acknowledge a journal or metadata mutation under a path currently mid-rename/remove/mkdir.
        for op in [("nsbusy_guard_insert", "INSERT"), ("nsbusy_guard_update", "UPDATE")] {
            try execute("""
            CREATE TRIGGER IF NOT EXISTS \(op.0)
            BEFORE \(op.1) ON records
            WHEN NEW.kind IN ('journal', 'metadata') AND EXISTS (
                SELECT 1 FROM records f, json_each(CAST(f.value AS TEXT), '$.paths') p
                WHERE f.kind = 'nsbusy'
                  AND ((strftime('%s','now') * 1000000000) - json_extract(CAST(f.value AS TEXT), '$.at')) < 600000000000
                  AND (p.value = '/' OR NEW.key = p.value
                       OR substr(NEW.key, 1, length(p.value) + 1) = p.value || '/')
            )
            BEGIN
                SELECT RAISE(ABORT, 'Drive namespace is busy');
            END
            """)
        }
    }
    deinit { sqlite3_close(handle) }
    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DriveError(EIO, "State database statement failed")
        }
        return statement
    }
    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) {
        _ = sqlite3_bind_text(statement, index, value, -1, transient)
    }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DriveError(EIO, "State database transaction failed") }
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let result = try body(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); throw error }
    }
    func put<T: Encodable>(_ kind: String, _ key: String, _ value: T) throws {
        let data = try JSONEncoder().encode(value)
        let stmt = try prepare("INSERT INTO records(kind,key,value) VALUES(?,?,?) ON CONFLICT(kind,key) DO UPDATE SET value=excluded.value")
        defer { sqlite3_finalize(stmt) }
        bind(kind, at: 1, to: stmt); bind(key, at: 2, to: stmt)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32(data.count), transient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            if let handle, let msg = sqlite3_errmsg(handle), String(cString: msg).contains("Drive namespace is busy") {
                throw DriveError(EBUSY, "A rename or deletion is in progress here; retry")
            }
            throw DriveError(EIO, "Cannot persist drive state")
        }
    }
    func get<T: Decodable>(_ kind: String, _ key: String, as: T.Type = T.self) throws -> T? {
        let stmt = try prepare("SELECT value FROM records WHERE kind=? AND key=?")
        defer { sqlite3_finalize(stmt) }; bind(kind, at: 1, to: stmt); bind(key, at: 2, to: stmt)
        let code = sqlite3_step(stmt)
        if code == SQLITE_DONE { return nil }
        guard code == SQLITE_ROW else { throw DriveError(EIO, "Cannot read drive state") }
        return try decode(stmt, as: T.self)
    }
    func all<T: Decodable>(_ kind: String, as: T.Type = T.self) throws -> [T] {
        let stmt = try prepare("SELECT value FROM records WHERE kind=? ORDER BY key")
        defer { sqlite3_finalize(stmt) }; bind(kind, at: 1, to: stmt)
        var values: [T] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return values }
            guard code == SQLITE_ROW else { throw DriveError(EIO, "Cannot enumerate drive state") }
            values.append(try decode(stmt, as: T.self))
        }
    }
    func delete(_ kind: String, _ key: String) throws {
        let stmt = try prepare("DELETE FROM records WHERE kind=? AND key=?")
        defer { sqlite3_finalize(stmt) }; bind(kind, at: 1, to: stmt); bind(key, at: 2, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DriveError(EIO, "Cannot update drive state") }
    }
    /// Deletes `kind` records keyed `path` or anything under it ("/" is everything).
    func deleteSubtree(_ kind: String, _ path: String) throws {
        if path == "/" { return try clear(kind) }
        let stmt = try prepare("DELETE FROM records WHERE kind=? AND (key=? OR substr(key,1,length(?)+1)=?||'/')")
        defer { sqlite3_finalize(stmt) }
        bind(kind, at: 1, to: stmt); bind(path, at: 2, to: stmt); bind(path, at: 3, to: stmt); bind(path, at: 4, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DriveError(EIO, "Cannot update drive state") }
    }
    func clear(_ kind: String) throws {
        let stmt = try prepare("DELETE FROM records WHERE kind=?")
        defer { sqlite3_finalize(stmt) }; bind(kind, at: 1, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DriveError(EIO, "Cannot clear drive state") }
    }
    private func decode<T: Decodable>(_ stmt: OpaquePointer, as: T.Type) throws -> T {
        let count = Int(sqlite3_column_bytes(stmt, 0))
        guard let pointer = sqlite3_column_blob(stmt, 0), count > 0 else { throw DriveError(EIO, "Invalid persisted drive state") }
        return try JSONDecoder().decode(T.self, from: Data(bytes: pointer, count: count))
    }
}

final class StateLock {
    private let local = NSRecursiveLock()
    private let url: URL
    private let replaceable: Bool
    #if os(Windows)
    private var handle: HANDLE = INVALID_HANDLE_VALUE
    #else
    private var fd: Int32
    #endif
    private var depth = 0
    /// A replaceable lock file may be unlinked by its holder (`removeFileWhileHeld`).
    /// Every acquisition then checks that it locked the file currently at `url`.
    init(_ url: URL, replaceable: Bool = false) throws {
        self.url = url; self.replaceable = replaceable
        #if os(Windows)
        handle = try Self.openWindows(url)
        #else
        fd = try Self.open(url)
        #endif
    }
    deinit {
        #if os(Windows)
        if handle != INVALID_HANDLE_VALUE { CloseHandle(handle) }
        #else
        if fd >= 0 { close(fd) }
        #endif
    }
    #if os(Windows)
    private static func openWindows(_ url: URL) throws -> HANDLE {
        let wide = PlatformFS.windowsWidePath(url.path)
        let h = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                        DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL) | DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let h, h != INVALID_HANDLE_VALUE else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot lock drive state") }
        return h
    }
    #else
    private static func open(_ url: URL) throws -> Int32 {
        let fd = StreamDriveCore_open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError(errno, "Cannot lock drive state") }
        return fd
    }
    #endif
    /// Only meaningful for assertions: true while the calling thread holds this lock.
    var isHeldByCurrentThread: Bool {
        guard local.try() else { return false }
        defer { local.unlock() }
        return depth > 0
    }
    func withLock<T>(_ body: () throws -> T) throws -> T { try withLock(timeout: nil, body) }
    /// A nil timeout waits indefinitely. Otherwise both the in-process lock and the
    /// cross-process lock (polled every 20 ms) give up with EBUSY at the deadline.
    func withLock<T>(timeout: TimeInterval?, _ body: () throws -> T) throws -> T {
        let deadline = timeout.map { DispatchTime.now() + max(0, $0) }
        if let timeout {
            guard local.lock(before: Date(timeIntervalSinceNow: max(0, timeout))) else { throw DriveError(EBUSY, "Drive state is busy") }
        } else { local.lock() }
        defer { local.unlock() }
        if depth == 0 { try acquire(deadline: deadline) }
        depth += 1
        defer {
            depth -= 1
            if depth == 0 { releaseOSLock() }
        }
        return try body()
    }
    private func releaseOSLock() {
        #if os(Windows)
        if handle != INVALID_HANDLE_VALUE {
            var overlapped = OVERLAPPED()
            _ = UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &overlapped)
        }
        #else
        if fd >= 0 { flock(fd, LOCK_UN) }
        #endif
    }
    private func acquire(deadline: DispatchTime?) throws {
        #if os(Windows)
        while true {
            if handle == INVALID_HANDLE_VALUE { handle = try Self.openWindows(url) }
            if let deadline {
                while true {
                    var overlapped = OVERLAPPED()
                    if LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK) | DWORD(LOCKFILE_FAIL_IMMEDIATELY),
                                  0, DWORD.max, DWORD.max, &overlapped) {
                        break
                    }
                    let err = GetLastError()
                    guard err == DWORD(ERROR_LOCK_VIOLATION) || err == DWORD(ERROR_IO_PENDING) else {
                        throw DriveError(PlatformFS.windowsErrorToErrno(err), "Cannot acquire drive state lock")
                    }
                    guard DispatchTime.now() < deadline else { throw DriveError(EBUSY, "Drive state is busy") }
                    Sleep(20)
                }
            } else {
                var overlapped = OVERLAPPED()
                guard LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK), 0, DWORD.max, DWORD.max, &overlapped) else {
                    throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot acquire drive state lock")
                }
            }
            guard replaceable, !locksLinkedFile() else { return }
            releaseOSLock(); CloseHandle(handle); handle = INVALID_HANDLE_VALUE
        }
        #else
        while true {
            // After a failed reopen there is no descriptor; never flock or close a
            // number the process may have handed to another file since.
            if fd < 0 { fd = try Self.open(url) }
            if let deadline {
                while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                    let failure = errno
                    if failure == EINTR { continue }
                    guard failure == EWOULDBLOCK else { throw DriveError(failure, "Cannot acquire drive state lock") }
                    guard DispatchTime.now() < deadline else { throw DriveError(EBUSY, "Drive state is busy") }
                    usleep(20_000)
                }
            } else {
                while flock(fd, LOCK_EX) != 0 {
                    if errno != EINTR { throw DriveError(errno, "Cannot acquire drive state lock") }
                }
            }
            guard replaceable, !locksLinkedFile() else { return }
            // The previous holder unlinked this file; lock the one now at `url`.
            flock(fd, LOCK_UN); close(fd); fd = -1
        }
        #endif
    }
    private func locksLinkedFile() -> Bool {
        #if os(Windows)
        var held = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &held),
              let linked = try? PlatformFS.lstatInfo(url) else { return false }
        let heldInode = (UInt64(held.nFileIndexHigh) << 32) | UInt64(held.nFileIndexLow)
        return UInt64(held.dwVolumeSerialNumber) == linked.device && heldInode == linked.inode
        #else
        var held = stat(), linked = stat()
        guard fstat(fd, &held) == 0, lstat(url.path, &linked) == 0 else { return false }
        return held.st_dev == linked.st_dev && held.st_ino == linked.st_ino
        #endif
    }
    /// Unlinks a replaceable lock file. Call only while holding the lock; waiters
    /// and other processes move to a fresh file at the same path.
    func removeFileWhileHeld() {
        guard replaceable else { return }
        local.lock(); defer { local.unlock() }
        guard depth > 0 else { return }
        #if !os(Windows)
        // On Windows NTFS, DeleteFileW marks an open file handle as delete-pending until CloseHandle, causing
        // concurrent CreateFileW openings of the same per-path lock file to fail with ERROR_ACCESS_DENIED.
        PlatformFS.unlinkFile(url)
        #endif
    }
}

#if !os(Windows)
private func StreamDriveCore_open(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    #if canImport(Darwin)
    return Darwin.open(path, flags, mode)
    #else
    return open(path, flags, mode)
    #endif
}
#endif

/// A cross-process shared lock with an in-process holder count: the first holder
/// takes a shared lock and the last releases it. An exclusive holder on the same file
/// excludes every shared holder, and they exclude it.
final class SharedStateLock {
    private let local = NSLock()
    #if os(Windows)
    private let handle: HANDLE
    #else
    private let fd: Int32
    #endif
    private var holders = 0
    init(_ url: URL) throws {
        #if os(Windows)
        let wide = PlatformFS.windowsWidePath(url.path)
        let h = wide.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                        DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL) | DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let h, h != INVALID_HANDLE_VALUE else { throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot lock drive state") }
        handle = h
        #else
        fd = StreamDriveCore_open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError(errno, "Cannot lock drive state") }
        #endif
    }
    deinit {
        #if os(Windows)
        CloseHandle(handle)
        #else
        close(fd)
        #endif
    }
    func withShared<T>(_ body: () throws -> T) throws -> T {
        try acquire()
        defer { release() }
        return try body()
    }
    /// Runs `body` only when no thread in this or any other process currently holds this lock (shared or exclusive).
    func tryWithExclusive(_ body: () -> Void) {
        local.lock(); defer { local.unlock() }
        guard holders == 0 else { return }
        #if os(Windows)
        var overlapped = OVERLAPPED()
        guard LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK) | DWORD(LOCKFILE_FAIL_IMMEDIATELY),
                         0, DWORD.max, DWORD.max, &overlapped) else { return }
        defer {
            var rel = OVERLAPPED()
            _ = UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &rel)
        }
        body()
        #else
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        body()
        #endif
    }
    private func acquire() throws {
        local.lock(); defer { local.unlock() }
        if holders == 0 {
            #if os(Windows)
            var overlapped = OVERLAPPED()
            guard LockFileEx(handle, 0, 0, DWORD.max, DWORD.max, &overlapped) else {
                throw DriveError(PlatformFS.windowsLastErrorToErrno(), "Cannot acquire drive upload lock")
            }
            #else
            while flock(fd, LOCK_SH) != 0 {
                if errno != EINTR { throw DriveError(errno, "Cannot acquire drive upload lock") }
            }
            #endif
        }
        holders += 1
    }
    private func release() {
        local.lock(); defer { local.unlock() }
        holders -= 1
        if holders == 0 {
            #if os(Windows)
            var overlapped = OVERLAPPED()
            _ = UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &overlapped)
            #else
            flock(fd, LOCK_UN)
            #endif
        }
    }
}

enum DurableIO {
    static func directory(_ url: URL) throws {
        try PlatformFS.createDirectoryHierarchy(url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw DriveError(EACCES, "State path must be a directory") }
    }
    static func write(_ data: Data, to url: URL) throws {
        try PlatformFS.atomicWrite(data, to: url)
    }
    /// Appends `data` to the payload at `url` when it is still exactly `expectedSize` bytes long, durably
    /// before returning true; false, writing nothing, when the size differs (for example bytes a crash left past the
    /// recorded length). A failure midway leaves the file longer than `expectedSize`, so the next append refuses it.
    static func append(_ data: Data, to url: URL, expectedSize: Int64) throws -> Bool {
        try PlatformFS.durableAppend(data, to: url, expectedSize: expectedSize)
    }
    static func syncDirectory(_ url: URL) throws {
        try PlatformFS.syncDirectory(url)
    }
    static func allocatedBytes(_ url: URL) -> Int64 {
        PlatformFS.allocatedBytes(url)
    }
    static func freeBytes(_ url: URL) throws -> Int64 {
        try PlatformFS.freeBytes(url)
    }
}

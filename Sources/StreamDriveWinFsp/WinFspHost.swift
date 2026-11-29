import Foundation
import StreamDriveCore
import CWinFspBridge

/// WinFsp FLOSS-exception attribution notice required in user-facing UI and documentation
/// (https://github.com/winfsp/winfsp/blob/master/License.txt).
public enum WinFspLicenseNotice {
    public static let text = """
    ParaAir for Windows uses WinFsp (Windows File System Proxy) to mount streaming drives.
    WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos.
    Source and licence: https://github.com/winfsp/winfsp
    ParaAir is licensed under the Apache License, Version 2.0 (a qualifying FLOSS licence under WinFsp's FLOSS exception).
    """
}

/// Mount configuration for `WinFspHost`.
public struct WinFspMountOptions: Equatable, Sendable {
    /// Drive letter (e.g. `"P:"`), empty folder path (e.g. `"C:\\Mounts\\ParaAir"`), or nil for automatic drive letter.
    public var mountPoint: String?
    /// UNC prefix when `networkDrive == true` (e.g. `"\\paraair\\drive"`).
    public var volumePrefix: String?
    public var filesystemName: String
    public var readOnly: Bool
    /// When true, mounts via WinFsp's network redirector device (`WinFsp.Net`) rather than fixed disk (`WinFsp.Disk`).
    public var networkDrive: Bool
    public var fileInfoTimeoutMs: UInt32
    public var threadCount: UInt32

    public init(mountPoint: String? = nil,
                volumePrefix: String? = nil,
                filesystemName: String = "ParaAir",
                readOnly: Bool = false,
                networkDrive: Bool = false,
                fileInfoTimeoutMs: UInt32 = 1000,
                threadCount: UInt32 = 0) {
        self.mountPoint = mountPoint
        self.volumePrefix = volumePrefix
        self.filesystemName = filesystemName
        self.readOnly = readOnly
        self.networkDrive = networkDrive
        self.fileInfoTimeoutMs = fileInfoTimeoutMs
        self.threadCount = threadCount
    }
}

public enum WinFspHostError: Error, LocalizedError, Equatable {
    case winFspUnavailable
    case mountFailed(ntStatus: UInt32)

    public var errorDescription: String? {
        switch self {
        case .winFspUnavailable:
            return "WinFsp is not installed or unavailable on this system. Install WinFsp 2.x from https://winfsp.dev/rel/ and retry."
        case .mountFailed(let status):
            return String(format: "WinFsp mount failed with NTSTATUS 0x%08X", status)
        }
    }
}

/// Live bridge connecting a `WinFspVolume` to the WinFsp kernel driver via `CWinFspBridge`.
public final class WinFspHost: @unchecked Sendable {
    public let volume: WinFspVolume
    public let options: WinFspMountOptions
    private let lock = NSLock()
    private var hostHandle: OpaquePointer?
    private var retainedContext: Unmanaged<BridgeContext>?
    public var onDispatcherStopped: (@Sendable (_ normally: Bool) -> Void)?

    public static var isWinFspAvailable: Bool {
        paraair_winfsp_is_available() != 0
    }

    public init(volume: WinFspVolume, options: WinFspMountOptions = .init()) {
        self.volume = volume
        self.options = options
    }

    deinit {
        unmount()
    }

    /// Mounts the volume through WinFsp and starts its request dispatcher and background tasks.
    public func mount() throws {
        guard Self.isWinFspAvailable else { throw WinFspHostError.winFspUnavailable }
        let context = BridgeContext(volume: volume, onStopped: { [weak self] normally in
            self?.onDispatcherStopped?(normally)
        })
        let retained = Unmanaged.passRetained(context)
        var callbacks = Self.makeCallbacks()
        var status: UInt32 = 0
        var rawHost: OpaquePointer?

        let mounted: Int32 = withOptionalCString(options.mountPoint) { mpPtr in
            withOptionalCString(options.volumePrefix) { prefixPtr in
                options.filesystemName.withCString { fsNamePtr in
                    var cfg = paraair_winfsp_mount_config_t(
                        mount_point: mpPtr,
                        volume_prefix: prefixPtr,
                        filesystem_name: fsNamePtr,
                        sector_size: 4096,
                        sectors_per_alloc_unit: 1,
                        max_component_length: 255,
                        file_info_timeout_ms: options.fileInfoTimeoutMs,
                        thread_count: options.threadCount,
                        read_only: options.readOnly ? 1 : 0,
                        network_drive: options.networkDrive ? 1 : 0
                    )
                    return paraair_winfsp_mount(&cfg, &callbacks, retained.toOpaque(), &rawHost, &status)
                }
            }
        }
        guard mounted != 0, let rawHost else {
            retained.release()
            throw WinFspHostError.mountFailed(ntStatus: status)
        }
        lock.lock()
        hostHandle = rawHost
        retainedContext = retained
        lock.unlock()

        volume.onRemoteChange = { [weak self] windowsPath, isDirectory in
            self?.notifyExplorer(windowsPath: windowsPath, isDirectory: isDirectory)
        }
        volume.startBackgroundTasks()
    }

    /// Returns the actual mount point assigned by WinFsp (e.g. `"Z:"`), or nil when unmounted.
    public var activeMountPoint: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let h = hostHandle else { return nil }
        var buf = [CChar](repeating: 0, count: 512)
        let len = paraair_winfsp_get_mount_point(h, &buf, buf.count)
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    /// Sends a change notification to Windows Explorer for a remote change.
    public func notifyExplorer(windowsPath: String, isDirectory: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let h = hostHandle else { return }
        // FILE_NOTIFY_CHANGE_FILE_NAME (0x1) | DIR_NAME (0x2) | SIZE (0x8) | LAST_WRITE (0x10)
        let filter: UInt32 = isDirectory ? 0x0000_0003 : 0x0000_0019
        let action: UInt32 = 0x0000_0003 // FILE_ACTION_MODIFIED
        windowsPath.withCString { ptr in
            _ = paraair_winfsp_notify(h, ptr, filter, action)
        }
    }

    /// Stops background tasks, unmounts the WinFsp filesystem, and flushes pending journal state.
    public func unmount() {
        volume.stopBackgroundTasks()
        volume.onRemoteChange = nil
        let ctx: Unmanaged<BridgeContext>?
        lock.lock()
        let h = hostHandle
        hostHandle = nil
        ctx = retainedContext
        retainedContext = nil
        if let h {
            paraair_winfsp_unmount(h)
        }
        lock.unlock()
        ctx?.release()
    }

    // MARK: - C-ABI callback table (public for unit testing C-ABI round-trips on macOS)

    public final class BridgeContext: @unchecked Sendable {
        public let volume: WinFspVolume
        let onStopped: @Sendable (Bool) -> Void
        public init(volume: WinFspVolume, onStopped: @escaping @Sendable (Bool) -> Void = { _ in }) {
            self.volume = volume
            self.onStopped = onStopped
        }
    }

    public static func makeCallbacks() -> paraair_winfsp_callbacks_t {
        var cb = paraair_winfsp_callbacks_t()
        cb.get_volume_info = { userCtx, outInfo in
            guard let userCtx, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.getVolumeInfo() {
            case .success(let info):
                outInfo.pointee.total_bytes = info.totalBytes
                outInfo.pointee.free_bytes = info.freeBytes
                let labelBytes = Array(info.volumeLabel.utf8.prefix(127))
                withUnsafeMutableBytes(of: &outInfo.pointee.volume_label) { buf in
                    buf.initializeMemory(as: UInt8.self, repeating: 0)
                    for (idx, b) in labelBytes.enumerated() { buf[idx] = b }
                }
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.get_security_by_name = { userCtx, fileName, outAttrs in
            guard let userCtx, let fileName else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.getSecurityByName(String(cString: fileName)) {
            case .success(let attrs):
                outAttrs?.pointee = attrs
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.create = { userCtx, fileName, createOpts, access, attrs, allocSize, outHandle, outInfo in
            guard let userCtx, let fileName, let outHandle, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.create(String(cString: fileName),
                                     createOptions: WinFspCreateOptions(rawValue: createOpts),
                                     grantedAccess: access,
                                     fileAttributes: attrs,
                                     allocationSize: allocSize) {
            case .success(let (handle, info)):
                outHandle.pointee = handle
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.open = { userCtx, fileName, createOpts, access, outHandle, outInfo in
            guard let userCtx, let fileName, let outHandle, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.open(String(cString: fileName),
                                   createOptions: WinFspCreateOptions(rawValue: createOpts),
                                   grantedAccess: access) {
            case .success(let (handle, info)):
                outHandle.pointee = handle
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.overwrite = { userCtx, handle, attrs, replaceAttrs, allocSize, outInfo in
            guard let userCtx, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.overwrite(handle: handle, fileAttributes: attrs,
                                        replaceAttributes: replaceAttrs != 0, allocationSize: allocSize) {
            case .success(let info):
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.cleanup = { userCtx, handle, fileName, flags in
            guard let userCtx else { return }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            let path = fileName.map { String(cString: $0) }
            ctx.volume.cleanup(handle: handle, windowsPath: path, flags: WinFspCleanupFlags(rawValue: flags))
        }
        cb.close = { userCtx, handle in
            guard let userCtx else { return }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            ctx.volume.close(handle: handle)
        }
        cb.read = { userCtx, handle, buffer, offset, length, outTransferred in
            guard let userCtx, let outTransferred else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.read(handle: handle, offset: offset, length: length) {
            case .success(let data):
                if let buffer, !data.isEmpty {
                    data.withUnsafeBytes { raw in
                        if let base = raw.baseAddress { buffer.copyMemory(from: base, byteCount: data.count) }
                    }
                }
                outTransferred.pointee = UInt32(data.count)
                return NTStatus.success
            case .failure(let status):
                outTransferred.pointee = 0
                return status
            }
        }
        cb.write = { userCtx, handle, buffer, offset, length, writeToEof, constrainedIo, outTransferred, outInfo in
            guard let userCtx, let outTransferred, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            let data = (buffer != nil && length > 0) ? Data(bytes: buffer!, count: Int(length)) : Data()
            switch ctx.volume.write(handle: handle, data: data, offset: offset,
                                    writeToEndOfFile: writeToEof != 0, constrainedIo: constrainedIo != 0) {
            case .success(let (transferred, info)):
                outTransferred.pointee = transferred
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                outTransferred.pointee = 0
                return status
            }
        }
        cb.flush = { userCtx, handle, outInfo in
            guard let userCtx else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.flush(handle: handle == 0 ? nil : handle) {
            case .success(let info):
                if let info, let outInfo { winfspWriteFileInfo(info, to: outInfo) }
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.get_file_info = { userCtx, handle, outInfo in
            guard let userCtx, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.getFileInfo(handle: handle) {
            case .success(let info):
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.set_basic_info = { userCtx, handle, attrs, ctime, atime, mtime, chgtime, outInfo in
            guard let userCtx, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.setBasicInfo(handle: handle, fileAttributes: attrs,
                                           creationTime: ctime, lastAccessTime: atime,
                                           lastWriteTime: mtime, changeTime: chgtime) {
            case .success(let info):
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.set_file_size = { userCtx, handle, newSize, setAlloc, outInfo in
            guard let userCtx, let outInfo else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            switch ctx.volume.setFileSize(handle: handle, newSize: newSize, setAllocationSize: setAlloc != 0) {
            case .success(let info):
                winfspWriteFileInfo(info, to: outInfo)
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.can_delete = { userCtx, handle, fileName in
            guard let userCtx, let fileName else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            return ctx.volume.canDelete(handle: handle, windowsPath: String(cString: fileName))
        }
        cb.set_delete = { userCtx, handle, fileName, deleteFile in
            guard let userCtx, let fileName else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            return ctx.volume.setDelete(handle: handle, windowsPath: String(cString: fileName), deleteFile: deleteFile != 0)
        }
        cb.rename = { userCtx, handle, fromName, toName, replaceIfExists in
            guard let userCtx, let fromName, let toName else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            return ctx.volume.rename(handle: handle,
                                     fromWindowsPath: String(cString: fromName),
                                     toWindowsPath: String(cString: toName),
                                     replaceIfExists: replaceIfExists != 0)
        }
        cb.read_directory = { userCtx, handle, pattern, marker, emitter, emitterCtx in
            guard let userCtx, let emitter else { return NTStatus.invalidParameter }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            let pat = pattern.map { String(cString: $0) }
            let mkr = marker.map { String(cString: $0) }
            switch ctx.volume.readDirectory(handle: handle, pattern: pat, marker: mkr) {
            case .success(let entries):
                for entry in entries {
                    var cInfo = paraair_winfsp_file_info_t()
                    winfspWriteFileInfo(entry.fileInfo, to: &cInfo)
                    let accepted = entry.name.withCString { namePtr in
                        emitter(emitterCtx, namePtr, &cInfo)
                    }
                    if accepted == 0 { break }
                }
                return NTStatus.success
            case .failure(let status):
                return status
            }
        }
        cb.dispatcher_stopped = { userCtx, normally in
            guard let userCtx else { return }
            let ctx = Unmanaged<BridgeContext>.fromOpaque(userCtx).takeUnretainedValue()
            ctx.onStopped(normally != 0)
        }
        return cb
    }

    private func withOptionalCString<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let value else { return body(nil) }
        return value.withCString(body)
    }
}

private func winfspWriteFileInfo(_ info: WinFspFileInfo, to dst: UnsafeMutablePointer<paraair_winfsp_file_info_t>) {
    dst.pointee = paraair_winfsp_file_info_t(
        file_attributes: info.fileAttributes,
        reparse_tag: info.reparseTag,
        allocation_size: info.allocationSize,
        file_size: info.fileSize,
        creation_time: info.creationTime,
        last_access_time: info.lastAccessTime,
        last_write_time: info.lastWriteTime,
        change_time: info.changeTime,
        index_number: info.indexNumber
    )
}

/// Runs a `WinFspHost` inside WinFsp's `FspService` loop (supports both Windows Service Control
/// Manager and interactive console mode with Ctrl+C).
public enum WinFspServiceRunner {
    private final class RunnerBox {
        let host: WinFspHost
        let onMounted: ((String) -> Void)?
        init(host: WinFspHost, onMounted: ((String) -> Void)?) {
            self.host = host
            self.onMounted = onMounted
        }
    }

    public static func run(serviceName: String = "ParaAir",
                           host: WinFspHost,
                           onMounted: ((String) -> Void)? = nil) -> Int32 {
        let box = RunnerBox(host: host, onMounted: onMounted)
        let retained = Unmanaged.passRetained(box)
        defer { retained.release() }
        return serviceName.withCString { namePtr in
            paraair_winfsp_run_service(
                namePtr,
                { ctx in
                    guard let ctx else { return NTStatus.invalidParameter }
                    let box = Unmanaged<RunnerBox>.fromOpaque(ctx).takeUnretainedValue()
                    do {
                        try box.host.mount()
                        if let mp = box.host.activeMountPoint { box.onMounted?(mp) }
                        return NTStatus.success
                    } catch WinFspHostError.mountFailed(let status) {
                        return status
                    } catch {
                        return NTStatus.ioDeviceError
                    }
                },
                { ctx in
                    guard let ctx else { return NTStatus.success }
                    let box = Unmanaged<RunnerBox>.fromOpaque(ctx).takeUnretainedValue()
                    box.host.unmount()
                    return NTStatus.success
                },
                retained.toOpaque()
            )
        }
    }
}

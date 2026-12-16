import Foundation
import FSKit
import StreamDriveCore
import CryptoKit
import OSLog

/// Probe has no mount options, so a mounted resource must identify one profile.
/// Both probe and load can run in independent extension processes.
struct FinderMountResource {
    let profile: DriveProfile
    let identifier: UUID

    init(stateRoot: URL, requestedProfile: String? = nil) throws {
        let root = stateRoot.standardizedFileURL.resolvingSymlinksInPath()
        let profiles = try ProfileStore(root: root).list()
        guard profiles.count == 1, let profile = profiles.first else {
            throw DriveError(EINVAL, "Finder mounting requires exactly one profile in its state directory. Use a separate --state-dir for each Finder volume.")
        }
        guard requestedProfile == nil || requestedProfile == profile.name else {
            throw DriveError(EINVAL, "The requested profile does not match this Finder state directory. Select its single profile or use that profile's separate --state-dir.")
        }
        self.profile = profile
        // The name and canonical local resource path are nonsecret. Never hash or
        // log a credential-bearing metadata URI. Use a version-8 derived UUID.
        let input = "dev.streamdrive.fskit.v1\0" + root.path + "\0" + profile.name
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        identifier = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                 bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

func filesystemError(_ error: Error) -> Error {
    if let error = error as? DriveError {
        return NSError(domain: NSPOSIXErrorDomain, code: Int(error.code),
                       userInfo: [NSLocalizedDescriptionKey: error.message])
    }
    return error
}

func selectedProfile(_ options: FSTaskOptions) -> String? {
    selectedProfile(options.taskOptions)
}

func selectedProfile(_ args: [String]) -> String? {
    for (index, value) in args.enumerated() {
        if value == "-p", index + 1 < args.count { return args[index + 1] }
        if value.hasPrefix("-p=") { return String(value.dropFirst(3)) }
    }
    return nil
}

/// Resolves a stand-in block device (macOS 15.6 to 26) carrying ParaAir's block-0 marker (`PARAAIR-DRIVE-1`)
/// to its drive state folder: one inside the shared app group container, or one the marker's bookmark gives access to.
/// Access through a bookmark lasts while this object lives, so whoever uses `stateRoot` keeps it.
final class StandInDisk {
    let stateRoot: URL
    let profile: String?
    private let scopedURL: URL?

    init?(resource: FSBlockDeviceResource) {
        let length = StandInDiskConfig.headerBytes
        var buffer = [UInt8](repeating: 0, count: length)
        let count = (try? buffer.withUnsafeMutableBytes { try resource.read(into: $0, startingAt: 0, length: length) }) ?? 0
        guard count > StandInDiskConfig.magic.count,
              let parsed = StandInDiskConfig.parseMarker(Data(buffer.prefix(count))) else { return nil }
        profile = parsed.profile
        switch parsed.state {
        case .appGroup(let relative):
            guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: StandInDiskConfig.appGroup) else { return nil }
            let resolvedContainer = container.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = resolvedContainer.hasSuffix("/") ? resolvedContainer : resolvedContainer + "/"
            let candidate = container.appendingPathComponent(relative, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard candidate.path.hasPrefix(prefix) else { return nil }
            stateRoot = candidate
            scopedURL = nil
        case .bookmark(let data):
            // `stale` only says the bookmark should be made again before it is kept, and this one never is.
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale), url.isFileURL else {
                Logger(subsystem: "dev.streamdrive.app.filesystem", category: "mount").error("Stand-in disk bookmark did not resolve")
                return nil
            }
            scopedURL = url.startAccessingSecurityScopedResource() ? url : nil
            stateRoot = url.standardizedFileURL
        }
    }

    deinit { scopedURL?.stopAccessingSecurityScopedResource() }
}

final class StreamDriveFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, FSManageableResourceMaintenanceOperations {
    private var scopedURL: URL?
    private var scopeStarted = false
    private var volume: StreamDriveVolume?
    /// Kept while the drive is loaded: it holds the access to the drive's state folder.
    private var standInDisk: StandInDisk?

    func probeResource(resource: FSResource, replyHandler: @escaping (FSProbeResult?, Error?) -> Void) {
        if let device = resource as? FSBlockDeviceResource {
            // Only claim a stand-in disk carrying ParaAir's exact marker; never claim any other disk.
            guard let disk = StandInDisk(resource: device) else { replyHandler(.notRecognized, nil); return }
            do {
                let mount = try withExtendedLifetime(disk) {
                    try FinderMountResource(stateRoot: disk.stateRoot, requestedProfile: disk.profile)
                }
                replyHandler(.usable(name: mount.profile.finderName, containerID: FSContainerIdentifier(uuid: mount.identifier)), nil)
            } catch { replyHandler(nil, filesystemError(error)) }
            return
        }
        guard #available(macOS 26.0, *), let resource = resource as? FSPathURLResource, resource.url.isFileURL else {
            replyHandler(.notRecognized, nil)
            return
        }
        // Recognize only a configured state directory. Probing never opens a
        // backend or fetches remote file contents.
        let scoped = resource.url.startAccessingSecurityScopedResource()
        defer { if scoped { resource.url.stopAccessingSecurityScopedResource() } }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resource.url.appendingPathComponent("profiles").path,
                                             isDirectory: &directory), directory.boolValue else {
            replyHandler(.notRecognized, nil); return
        }
        do {
            let mount = try FinderMountResource(stateRoot: resource.url)
            replyHandler(.usable(name: mount.profile.finderName, containerID: FSContainerIdentifier(uuid: mount.identifier)), nil)
        } catch { replyHandler(nil, filesystemError(error)) }
    }

    func loadResource(resource: FSResource, options: FSTaskOptions,
                      replyHandler: @escaping (FSVolume?, Error?) -> Void) {
        guard volume == nil else { replyHandler(nil, POSIXError(.EBUSY)); return }
        if let device = resource as? FSBlockDeviceResource {
            guard let disk = StandInDisk(resource: device) else { replyHandler(nil, POSIXError(.EINVAL)); return }
            do {
                let mount = try FinderMountResource(stateRoot: disk.stateRoot, requestedProfile: selectedProfile(options) ?? disk.profile)
                let canWrite = StateRootAccess.canCreateFiles(in: disk.stateRoot)
                let readonly = !canWrite || options.taskOptions.contains("--rdonly")
                Logger(subsystem: "dev.streamdrive.app.filesystem", category: "mount")
                    .notice("Stand-in disk \(device.bsdName, privacy: .public): state root writable: \(canWrite, privacy: .public), read-only: \(readonly, privacy: .public)")
                let loaded = StreamDriveVolume(stateRoot: disk.stateRoot, mountResource: mount, readOnly: readonly) { [weak self] active in
                    self?.containerStatus = active ? .active : .ready
                }
                volume = loaded
                standInDisk = disk
                containerStatus = .ready
                replyHandler(loaded, nil)
            } catch { replyHandler(nil, filesystemError(error)) }
            return
        }
        guard #available(macOS 26.0, *), let resource = resource as? FSPathURLResource, resource.url.isFileURL else {
            replyHandler(nil, POSIXError(.EINVAL)); return
        }
        let url = resource.url
        scopeStarted = url.startAccessingSecurityScopedResource()
        Logger(subsystem: "dev.streamdrive.app.filesystem", category: "mount")
            .notice("Resource security scope started: \(self.scopeStarted, privacy: .public)")
        scopedURL = url
        do {
            let mount = try FinderMountResource(stateRoot: url, requestedProfile: selectedProfile(options))
            // macOS 26's `mount -F` marks the path resource not writable although its scope lets this extension write
            // the state folder (StateRootAccess). Only a folder that really can't be written, or --rdonly, is read-only.
            let canWrite = resource.isWritable || StateRootAccess.canCreateFiles(in: url)
            let readonly = !canWrite || options.taskOptions.contains("--rdonly")
            Logger(subsystem: "dev.streamdrive.app.filesystem", category: "mount")
                .notice("Resource writable: \(resource.isWritable, privacy: .public), state root writable: \(canWrite, privacy: .public), read-only: \(readonly, privacy: .public)")
            let loaded = StreamDriveVolume(stateRoot: url, mountResource: mount, readOnly: readonly) { [weak self] active in
                self?.containerStatus = active ? .active : .ready
            }
            volume = loaded
            containerStatus = .ready
            replyHandler(loaded, nil)
        } catch {
            if scopeStarted { url.stopAccessingSecurityScopedResource() }
            scopedURL = nil; scopeStarted = false
            replyHandler(nil, filesystemError(error))
        }
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions,
                        replyHandler: @escaping (Error?) -> Void) {
        // deactivate/synchronize have already persisted pending writes.
        volume = nil
        standInDisk = nil
        if scopeStarted { scopedURL?.stopAccessingSecurityScopedResource() }
        scopedURL = nil; scopeStarted = false
        containerStatus = .notReady(status: POSIXError(.ENOTCONN))
        replyHandler(nil)
    }

    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.completedUnitCount = 1
        task.didComplete(error: nil)
        return progress
    }

    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress {
        throw POSIXError(.ENOTSUP)
    }
}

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
import StreamDriveCore

/// Mounts a ParaAir drive on macOS 15.6–15.8 by attaching a 1 MiB raw stand-in disk image carrying
/// the drive's app-group marker so Disk Arbitration probes and mounts it directly at `/Volumes/<name>`.
enum StandInMount {
    /// Default total mount budget (`22`s) leaves room for an 8s detach cleanup well inside `StreamDriveApp`'s 40s
    /// mount-helper deadline (`runMountHelper`).
    static let defaultTimeout: TimeInterval = 22

    static func mount(stateRoot: URL, profile: DriveProfile, timeout: TimeInterval = defaultTimeout,
                      fromAppHelper: Bool = false) throws -> String {
        #if os(macOS)
        // When invoked as the app's helper (`PARAAIR_MOUNT_ROUTE=direct`, 40s limit), cap the total mount + cleanup
        // budget so detach cleanup finishes before the app kills the helper.
        let effectiveTimeout = fromAppHelper ? min(max(timeout, 5), 26) : max(timeout, 5)
        let canonicalRoot = stateRoot.standardizedFileURL
        try FileManager.default.createDirectory(at: canonicalRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let relativeState = StandInDiskConfig.relativeStatePath(for: canonicalRoot) else {
            throw DriveError(EINVAL, "On macOS 15, the drive state folder must be inside ParaAir’s app group container (\(StandInDiskConfig.groupContainerURL().path)).")
        }
        let imageURL = StandInDiskConfig.imageURL(stateRoot: canonicalRoot, profileName: profile.name)
        let canonicalImagePath = imageURL.resolvingSymlinksInPath().standardizedFileURL.path

        // Reuse an active mount for this exact stand-in image, or detach any stale unmounted leftover.
        for existing in attachedImages(matchingImagePath: canonicalImagePath) {
            if let mounted = mountedStreamDrive(forDevice: existing.device) {
                return mounted.mountPoint
            }
            _ = try? SystemCommands.run(executable: "/usr/bin/hdiutil", arguments: ["detach", "-force", existing.device], timeout: 8)
        }

        let marker = try StandInDiskConfig.markerData(relativeState: relativeState, profile: profile.name)
        try marker.write(to: imageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: imageURL.path)

        let overallDeadline = Date().addingTimeInterval(effectiveTimeout)
        let attachTimeout = min(effectiveTimeout, 20)
        let attach: ProcessOutput
        do {
            attach = try SystemCommands.run(
                executable: "/usr/bin/hdiutil",
                arguments: ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-plist", imageURL.path],
                timeout: attachTimeout
            )
        } catch {
            // If `hdiutil attach` timed out after attaching the raw image, detach every matching device before rethrowing.
            detachMatchingDevices(canonicalImagePath: canonicalImagePath)
            throw error
        }

        let attachedDevice = parseAttachedDevice(plistXML: attach.stdout)
            ?? attachedImages(matchingImagePath: canonicalImagePath).first?.device

        guard let dev = attachedDevice else {
            detachMatchingDevices(canonicalImagePath: canonicalImagePath)
            throw DriveError(EIO, "macOS could not mount the drive. Turn on ParaAir file system in System Settings → General → Login Items & Extensions → File System Extensions, then try again.")
        }

        while Date() < overallDeadline {
            if let match = mountedStreamDrive(forDevice: dev) {
                return match.mountPoint
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if let match = mountedStreamDrive(forDevice: dev) {
            return match.mountPoint
        }

        // Clean up so a failed mount never leaves an orphan disk in Disk Utility.
        _ = try? SystemCommands.run(executable: "/usr/bin/hdiutil", arguments: ["detach", "-force", dev], timeout: 8)
        detachMatchingDevices(canonicalImagePath: canonicalImagePath)
        throw DriveError(ETIMEDOUT, "macOS did not mount the ParaAir drive in time. Check that ParaAir file system is turned on in System Settings → General → Login Items & Extensions → File System Extensions.")
        #else
        _ = stateRoot; _ = profile; _ = timeout; _ = fromAppHelper
        throw DriveError(ENOTSUP, "Stand-in block-device mounting is only supported on macOS 15.6–15.8")
        #endif
    }

    #if os(macOS)
    private struct AttachedImage {
        var device: String
        var imagePath: String
    }

    private static func detachMatchingDevices(canonicalImagePath: String) {
        for existing in attachedImages(matchingImagePath: canonicalImagePath) {
            _ = try? SystemCommands.run(executable: "/usr/bin/hdiutil", arguments: ["detach", "-force", existing.device], timeout: 8)
        }
    }

    private static func mountedStreamDrive(forDevice device: String) -> MountedVolume? {
        let short = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
        let full = "/dev/" + short
        return MountController.mountedVolumes().first(where: { volume in
            volume.isStreamDrive && (volume.source == full || volume.source == short)
        })
    }

    private static func parseAttachedDevice(plistXML: String) -> String? {
        guard let data = plistXML.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else { return nil }
        return entities.compactMap { $0["dev-entry"] as? String }.first
    }

    private static func attachedImages(matchingImagePath canonicalPath: String) -> [AttachedImage] {
        guard let output = try? SystemCommands.run(executable: "/usr/bin/hdiutil", arguments: ["info", "-plist"], timeout: 8),
              output.exitCode == 0,
              let data = output.stdout.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        var matches: [AttachedImage] = []
        for image in images {
            guard let rawPath = image["image-path"] as? String else { continue }
            let resolved = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved == canonicalPath else { continue }
            if let entities = image["system-entities"] as? [[String: Any]],
               let dev = entities.compactMap({ $0["dev-entry"] as? String }).first {
                matches.append(AttachedImage(device: dev, imagePath: resolved))
            }
        }
        return matches
    }
    #endif
}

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

/// Mounts a ParaAir drive on macOS 15.6–26.x by attaching a 1 MiB raw stand-in disk image carrying the drive's
/// marker (StandInDiskConfig), so Disk Arbitration probes and mounts it at `/Volumes/<name>` or at `mountPoint`.
enum StandInMount {
    /// Default total mount budget (`30`s) including an 8s failure-cleanup reserve, staying strictly below
    /// `StreamDriveApp`'s 40s mount-helper deadline (`runMountHelper`).
    static let defaultTimeout: TimeInterval = 30
    private static let cleanupReserve: TimeInterval = 8

    /// `mountPoint`: an existing empty folder outside /Volumes to mount on, or nil for `/Volumes/<name>`.
    static func mount(stateRoot: URL, profile: DriveProfile, mountPoint: String? = nil, timeout: TimeInterval = defaultTimeout,
                      fromAppHelper: Bool = false) throws -> String {
        #if os(macOS)
        // Start a single aggregate deadline before discovery so pre-mount checks, attach, mount polling, and failure
        // detach cleanup all share one bounded wall-clock budget (< 32s when invoked by the app's 40s helper).
        let totalBudget = fromAppHelper ? min(max(timeout, 10), 32) : max(timeout, 10)
        let overallDeadline = Date().addingTimeInterval(totalBudget)
        let operationDeadline = overallDeadline.addingTimeInterval(-cleanupReserve)
        func operationRemaining(floor: TimeInterval = 1) -> TimeInterval {
            max(floor, operationDeadline.timeIntervalSinceNow)
        }
        func cleanupRemaining() -> TimeInterval {
            max(1, overallDeadline.timeIntervalSinceNow)
        }

        let canonicalRoot = stateRoot.standardizedFileURL
        try FileManager.default.createDirectory(at: canonicalRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let state = try StandInDiskConfig.stateFolder(for: canonicalRoot)
        if case .bookmark = state, StandInDiskConfig.isMacOS15StandInPlatform {
            throw DriveError(EINVAL, "On macOS 15, the drive state folder must be inside ParaAir’s app group container (\(StandInDiskConfig.groupContainerURL().path)).")
        }
        let imageURL = StandInDiskConfig.imageURL(stateRoot: canonicalRoot, profileName: profile.name)
        let canonicalImagePath = imageURL.resolvingSymlinksInPath().standardizedFileURL.path

        // Reuse an active mount for this exact stand-in image, or detach any stale unmounted leftover within the budget.
        for existing in attachedImages(matchingImagePath: canonicalImagePath, timeout: min(operationRemaining(), 5)) {
            if let mounted = mountedStreamDrive(forDevice: existing.device) {
                return mounted.mountPoint
            }
            guard Date() < operationDeadline else { break }
            _ = try? SystemCommands.run(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", "-force", existing.device],
                timeout: min(operationRemaining(), 5)
            )
        }

        guard Date() < operationDeadline else {
            throw DriveError(ETIMEDOUT, "Timed out cleaning up a previous stand-in disk before mounting.")
        }

        let marker = try StandInDiskConfig.markerData(state: state, profile: profile.name)
        try marker.write(to: imageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: imageURL.path)

        let attach: ProcessOutput
        do {
            attach = try SystemCommands.run(
                executable: "/usr/bin/hdiutil",
                arguments: attachArguments(imagePath: imageURL.path, mountPoint: mountPoint),
                timeout: operationRemaining()
            )
        } catch {
            // If `hdiutil attach` timed out after attaching the raw image, detach matching devices within the reserved cleanup budget.
            detachMatchingDevices(canonicalImagePath: canonicalImagePath, deadline: overallDeadline)
            throw error
        }

        let attachedDevice = parseAttachedDevice(plistXML: attach.stdout)
            ?? attachedImages(matchingImagePath: canonicalImagePath, timeout: min(operationRemaining(), 4)).first?.device

        guard let dev = attachedDevice else {
            detachMatchingDevices(canonicalImagePath: canonicalImagePath, deadline: overallDeadline)
            throw DriveError(EIO, "macOS could not mount the drive. Turn on \(ExtensionSetupGuidance.switchName) in \(ExtensionSetupGuidance.location), then try again.")
        }

        while Date() < operationDeadline {
            if let match = mountedStreamDrive(forDevice: dev) {
                return match.mountPoint
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if let match = mountedStreamDrive(forDevice: dev) {
            return match.mountPoint
        }

        // Clean up within the reserved cleanup budget so a failed mount never leaves an orphan disk in Disk Utility.
        _ = try? SystemCommands.run(
            executable: "/usr/bin/hdiutil",
            arguments: ["detach", "-force", dev],
            timeout: min(cleanupRemaining(), 5)
        )
        detachMatchingDevices(canonicalImagePath: canonicalImagePath, deadline: overallDeadline, excluding: dev)
        throw DriveError(ETIMEDOUT, "macOS did not mount the ParaAir drive in time. Check that \(ExtensionSetupGuidance.switchName) is switched on in \(ExtensionSetupGuidance.location).")
        #else
        _ = stateRoot; _ = profile; _ = mountPoint; _ = timeout; _ = fromAppHelper
        throw DriveError(ENOTSUP, "Stand-in block-device mounting is only supported on macOS 15.6–26")
        #endif
    }

    static func attachArguments(imagePath: String, mountPoint: String?) -> [String] {
        ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-plist"]
            + (mountPoint.map { ["-mountpoint", $0] } ?? []) + [imagePath]
    }

    #if os(macOS)
    private struct AttachedImage {
        var device: String
        var imagePath: String
    }

    private static func detachMatchingDevices(canonicalImagePath: String, deadline: Date, excluding alreadyDetached: String? = nil) {
        let infoBudget = min(max(1, deadline.timeIntervalSinceNow * 0.5), 4)
        guard Date() < deadline else { return }
        let matches = attachedImages(matchingImagePath: canonicalImagePath, timeout: infoBudget)
        for existing in matches where existing.device != alreadyDetached {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.25 else { break }
            _ = try? SystemCommands.run(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", "-force", existing.device],
                timeout: max(1, remaining)
            )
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

    private static func attachedImages(matchingImagePath canonicalPath: String, timeout: TimeInterval) -> [AttachedImage] {
        guard let output = try? SystemCommands.run(executable: "/usr/bin/hdiutil", arguments: ["info", "-plist"], timeout: max(1, timeout)),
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

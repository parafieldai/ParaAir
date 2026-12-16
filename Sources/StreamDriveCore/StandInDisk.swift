import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// How drives mount before macOS 27 (which has FSKit's own mount): ParaAir attaches a 1 MiB raw disk image whose first
/// bytes carry a marker naming the drive's state folder, and Disk Arbitration probes and mounts it at `/Volumes/<name>`.
/// - macOS 15.6–15.x: FSKit supports only block-device resources (FSPathURLResource arrived in macOS 26.0), and
///   `mount -F` fails on 15.7.x with an XPC mismatch.
/// - macOS 26: `mount -F` opens its argument as a block device whenever the extension supports block resources, as
///   this one must for macOS 15, so a state folder fails with "No such file or directory" before the extension runs.
public enum StandInDiskConfig {
    public static let appGroup = "3LHSL95J9H.dev.streamdrive.app"
    public static let magic = Data("PARAAIR-DRIVE-1\n".utf8)
    public static let imageBytes = 1_048_576
    /// How much of the disk's start the marker may fill, and the extension reads. A bookmark grows with the folder's path.
    public static let headerBytes = 16_384
    public static let minimumMacOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)
    public static let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
    public static let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)

    /// The drive's state folder, as the marker names it for the sandboxed extension.
    public enum StateFolder: Equatable {
        /// A path inside the app group container, which the extension can always read.
        case appGroup(String)
        /// A bookmark of a folder anywhere else. It carries the creator's access, so the extension can open the folder.
        /// Made for each mount: the access it carries ends when the Mac restarts.
        case bookmark(Data)
    }

    /// True on macOS 15.6–26.x, where drives mount through the stand-in disk.
    public static var isStandInPlatform: Bool { isMacOS15StandInPlatform || isMacOS26StandInPlatform }

    /// True on macOS 26.x: the stand-in disk route with state folders in Application Support.
    public static var isMacOS26StandInPlatform: Bool {
        #if os(macOS)
        let info = ProcessInfo.processInfo
        return info.isOperatingSystemAtLeast(macOS26) && !info.isOperatingSystemAtLeast(macOS27)
        #else
        return false
        #endif
    }

    /// True on macOS 15.6–15.x, where the stand-in disk is the only route and state folders live in the app group.
    public static var isMacOS15StandInPlatform: Bool {
        #if os(macOS)
        let info = ProcessInfo.processInfo
        return info.isOperatingSystemAtLeast(minimumMacOS15) && !info.isOperatingSystemAtLeast(macOS26)
        #else
        return false
        #endif
    }

    /// True on macOS versions prior to 26.0 (macOS 15.x), where default state roots live in the app group container.
    public static var usesAppGroupDefaultRoot: Bool {
        #if os(macOS)
        return !ProcessInfo.processInfo.isOperatingSystemAtLeast(macOS26)
        #else
        return false
        #endif
    }

    /// The shared app group container directory readable by the app, CLI, and sandboxed FSKit extension.
    public static func groupContainerURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        #if os(macOS)
        if home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            return container.standardizedFileURL
        }
        #endif
        return home.appendingPathComponent("Library/Group Containers/\(appGroup)", isDirectory: true).standardizedFileURL
    }

    /// Returns `stateRoot`'s relative path inside the shared app group container, or nil if it lies outside.
    public static func relativeStatePath(for stateRoot: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let container = groupContainerURL(home: home).resolvingSymlinksInPath().standardizedFileURL.path
        let target = stateRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = container.hasSuffix("/") ? container : container + "/"
        guard target.hasPrefix(prefix) else { return nil }
        let relative = String(target.dropFirst(prefix.count))
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        return relative
    }

    /// How the marker names `stateRoot`: by path inside the app group container, else by a bookmark. A plain bookmark
    /// (no `.withSecurityScope`) is the kind another process of the same user can resolve; the folder must exist.
    public static func stateFolder(for stateRoot: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> StateFolder {
        if let relative = relativeStatePath(for: stateRoot, home: home) { return .appGroup(relative) }
        #if os(macOS)
        let canonical = stateRoot.resolvingSymlinksInPath().standardizedFileURL
        return .bookmark(try canonical.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        #else
        throw DriveError(ENOTSUP, "Stand-in disks are only supported on macOS")
        #endif
    }

    /// Builds the 1 MiB raw disk image payload that starts with the ParaAir stand-in marker.
    public static func markerData(state: StateFolder, profile: String) throws -> Data {
        var fields = ["profile": profile]
        switch state {
        case .appGroup(let relative):
            guard isContained(relative) else {
                throw DriveError(EINVAL, "Stand-in disk state path must be relative inside the ParaAir app group container")
            }
            fields["state"] = relative
        case .bookmark(let data):
            guard !data.isEmpty else { throw DriveError(EINVAL, "Stand-in disk state bookmark is empty") }
            fields["bookmark"] = data.base64EncodedString()
        }
        let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        var header = Data()
        header.append(magic)
        header.append(payload)
        header.append(0x0a)
        guard header.count <= headerBytes else {
            throw DriveError(ENAMETOOLONG, "Stand-in disk marker exceeds \(headerBytes) bytes")
        }
        var image = Data(count: imageBytes)
        image.replaceSubrange(0..<header.count, with: header)
        return image
    }

    private static func isContained(_ relative: String) -> Bool {
        !relative.isEmpty && !relative.hasPrefix("/") && !relative.split(separator: "/").contains("..")
    }

    /// Parses the first `headerBytes` of a raw block device and returns `(state, profile)` if it carries ParaAir's marker.
    public static func parseMarker(_ bytes: Data) -> (state: StateFolder, profile: String?)? {
        guard bytes.count > magic.count, bytes.prefix(magic.count) == magic else { return nil }
        let body = bytes.dropFirst(magic.count).prefix { $0 != 0 && $0 != 0x0a }
        guard let json = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else { return nil }
        let profile = json["profile"] as? String
        if let relative = json["state"] as? String { return isContained(relative) ? (.appGroup(relative), profile) : nil }
        guard let encoded = json["bookmark"] as? String, let bookmark = Data(base64Encoded: encoded), !bookmark.isEmpty else { return nil }
        return (.bookmark(bookmark), profile)
    }

    /// Deterministic location of a drive's 1 MiB stand-in disk image inside its state folder.
    public static func imageURL(stateRoot: URL, profileName: String) -> URL {
        let safe = String(profileName.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" })
        let name = safe.isEmpty ? "drive" : safe
        return stateRoot.standardizedFileURL.appendingPathComponent(".standin-\(name).img")
    }

    /// Extracts `(device: stateRootPath)` pairs from `hdiutil info -plist` XML for ParaAir `.standin-*.img` images.
    public static func parseAttachedStateRoots(hdiutilPlistXML: Data) -> [String: String] {
        guard let plist = try? PropertyListSerialization.propertyList(from: hdiutilPlistXML, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [:] }
        var map: [String: String] = [:]
        for image in images {
            guard let rawPath = image["image-path"] as? String else { continue }
            let imageURL = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
            guard imageURL.lastPathComponent.hasPrefix(".standin-"), imageURL.pathExtension == "img" else { continue }
            let stateRoot = imageURL.deletingLastPathComponent().path
            for entity in (image["system-entities"] as? [[String: Any]] ?? []) {
                if let dev = entity["dev-entry"] as? String, !dev.isEmpty {
                    let short = dev.hasPrefix("/dev/") ? String(dev.dropFirst(5)) : dev
                    map["/dev/" + short] = stateRoot
                    map[short] = stateRoot
                }
            }
        }
        return map
    }

    /// Queries `hdiutil info -plist` once with a strict timeout and returns `(device: stateRootPath)` pairs for
    /// attached ParaAir `.standin-*.img` images. Safe to call off the main actor; returns `[:]` on timeout or failure.
    public static func attachedDeviceStateRoots(timeout: TimeInterval = 3) -> [String: String] {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return [:]
        }
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var bytes = Data()
            var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
            func set(_ value: Data) { lock.lock(); bytes = value; lock.unlock() }
        }
        let box = OutputBox()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            let captured = stdout.fileHandleForReading.readDataToEndOfFile()
            box.set(captured)
            reader.leave()
        }
        if exited.wait(timeout: .now() + max(0.5, timeout)) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 0.5)
            }
            try? stdout.fileHandleForReading.close()
            _ = reader.wait(timeout: .now() + 0.5)
            return [:]
        }
        process.waitUntilExit()
        _ = reader.wait(timeout: .now() + 1)
        try? stdout.fileHandleForReading.close()
        guard process.terminationStatus == 0 else { return [:] }
        return parseAttachedStateRoots(hdiutilPlistXML: box.data)
        #else
        _ = timeout
        return [:]
        #endif
    }

    /// Resolves `/dev/diskN` (the mount source of a stand-in mount) back to its `stateRoot` folder path, or
    /// nil if the device cannot be matched to an attached `.standin-*.img` image within `timeout`.
    public static func stateRoot(forDevice device: String, timeout: TimeInterval = 3) -> String? {
        attachedDeviceStateRoots(timeout: timeout)[device]
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// On macOS 15.6–15.8, FSKit supports only block-device resources (FSPathURLResource arrived in macOS 26.0)
/// and `mount -F` fails on 15.7.x with an XPC mismatch. ParaAir instead attaches a 1 MiB raw disk image whose
/// first block carries a marker naming the drive's state folder inside the shared app group container, and
/// Disk Arbitration probes and mounts it directly at `/Volumes/<name>`.
public enum StandInDiskConfig {
    public static let appGroup = "3LHSL95J9H.dev.streamdrive.app"
    public static let magic = Data("PARAAIR-DRIVE-1\n".utf8)
    public static let imageBytes = 1_048_576
    public static let minimumMacOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)
    public static let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    /// True on macOS 15.6–15.x where FSKit uses the block-device stand-in disk route.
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

    /// Builds the 1 MiB raw disk image payload containing the ParaAir stand-in marker in block 0.
    public static func markerData(relativeState: String, profile: String) throws -> Data {
        guard !relativeState.isEmpty, !relativeState.hasPrefix("/"), !relativeState.split(separator: "/").contains("..") else {
            throw DriveError(EINVAL, "Stand-in disk state path must be relative inside the ParaAir app group container")
        }
        let payload = try JSONSerialization.data(withJSONObject: ["state": relativeState, "profile": profile], options: [.sortedKeys])
        var header = Data()
        header.append(magic)
        header.append(payload)
        header.append(0x0a)
        guard header.count <= 4096 else {
            throw DriveError(ENAMETOOLONG, "Stand-in disk marker exceeds 4096 bytes")
        }
        var image = Data(count: imageBytes)
        image.replaceSubrange(0..<header.count, with: header)
        return image
    }

    /// Parses the first 4096 bytes of a raw block device and returns `(state, profile)` if it carries ParaAir's marker.
    public static func parseMarker(_ bytes: Data) -> (state: String, profile: String?)? {
        guard bytes.count > magic.count, bytes.prefix(magic.count) == magic else { return nil }
        let body = bytes.dropFirst(magic.count).prefix { $0 != 0 && $0 != 0x0a }
        guard let json = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
              let state = json["state"] as? String, !state.isEmpty, !state.hasPrefix("/"),
              !state.split(separator: "/").contains("..") else { return nil }
        return (state, json["profile"] as? String)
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

    /// Resolves `/dev/diskN` (the mount source of a macOS 15 stand-in mount) back to its `stateRoot` folder path, or
    /// nil if the device cannot be matched to an attached `.standin-*.img` image within `timeout`.
    public static func stateRoot(forDevice device: String, timeout: TimeInterval = 3) -> String? {
        attachedDeviceStateRoots(timeout: timeout)[device]
    }
}

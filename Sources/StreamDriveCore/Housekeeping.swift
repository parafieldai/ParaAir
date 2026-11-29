import Foundation

/// OS-generated housekeeping files that should stay local to the machine that created them
/// and never upload to shared storage:
/// - macOS: `.DS_Store`, AppleDouble `._*`, `.paraair-refresh`, root `.fseventsd` and `.Spotlight-V100`
/// - Windows: `desktop.ini`, `Thumbs.db`, Office owner/lock files (`~$*`), root `$RECYCLE.BIN` and `System Volume Information`
/// - Linux: `.directory`, LibreOffice lock files (`.~lock.*#`)
///
/// None of it belongs to the user, and mixed Mac/Windows/Linux teammates writing it to one drive
/// would conflict constantly. So the engine keeps local-only files on this machine (they live in
/// the journal and never upload), refuses the root system folders, and hides copies of either
/// that are already in storage. Paths are classified by name, so nothing extra is persisted.
public enum Housekeeping {
    /// Created and deleted in a folder to make Finder re-read it. Local only, so it never
    /// reaches storage.
    public static let refreshName = ".paraair-refresh"
    static let refusedRootFoldersLowercased: Set<String> = [
        ".fseventsd",
        ".spotlight-v100",
        "$recycle.bin",
        "system volume information"
    ]
    static let localOnlyExactNamesLowercased: Set<String> = [
        "desktop.ini",
        "thumbs.db"
    ]

    /// A file name kept on this machine only, anywhere in the drive.
    public static func isLocalOnlyName(_ name: String) -> Bool {
        if name == ".DS_Store" || name.hasPrefix("._") || name == refreshName { return true }
        if name.hasPrefix("~$") && name.count > 2 { return true }
        if name == ".directory" || (name.hasPrefix(".~lock.") && name.hasSuffix("#")) { return true }
        return localOnlyExactNamesLowercased.contains(name.lowercased())
    }
    /// A canonical path whose last component is a local-only name.
    public static func isLocalOnly(_ path: String) -> Bool {
        path != "/" && isLocalOnlyName((path as NSString).lastPathComponent)
    }
    /// A refused root folder, or anything inside one.
    public static func isRefused(_ path: String) -> Bool {
        guard let first = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first else { return false }
        return refusedRootFoldersLowercased.contains(String(first).lowercased())
    }
    /// Never sent to storage: local-only files and refused folders.
    public static func staysLocal(_ path: String) -> Bool { isLocalOnly(path) || isRefused(path) }
    /// A remote entry that listings hide.
    static func hides(_ entry: FileEntry) -> Bool { staysLocal(entry.path) }

    /// Whether `mountPoint` is where a ParaAir volume is mounted, so nothing is ever written into a plain
    /// folder that merely has the drive's name.
    public static func isParaAirMount(_ mountPoint: String) -> Bool {
        PlatformFS.isParaAirMount(mountPoint, volumeTypes: ParaAirBundle.volumeTypes)
    }
    /// Makes FSEvents report `folder` (a drive path) as changed: creates the refresh marker in it through the volume
    /// mounted at `mountPoint`, then removes it. The marker stays on this machine. False when the folder isn't there.
    @discardableResult
    public static func touchRefreshMarker(in folder: String, mountPoint: String) -> Bool {
        guard let folder = try? canonicalPath(folder), PlatformFS.isAbsoluteLocalPath(mountPoint) else { return false }
        #if os(Windows)
        let sep = "\\"
        let trimmed = mountPoint.hasSuffix("\\") || mountPoint.hasSuffix("/") ? String(mountPoint.dropLast()) : mountPoint
        let rel = folder == "/" ? "" : folder.replacingOccurrences(of: "/", with: "\\")
        let marker = trimmed + rel + sep + refreshName
        #else
        let marker = (folder == "/" ? mountPoint : mountPoint + folder) + "/" + refreshName
        #endif
        return PlatformFS.touchRefreshMarker(at: marker)
    }
}

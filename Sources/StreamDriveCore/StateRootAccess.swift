import Foundation

/// Whether this process may create files in a drive's state folder.
///
/// On macOS 26, `mount -F` hands the file system extension a path resource whose `isWritable` is false, although the
/// security scope that comes with it does let the extension write the folder. The extension asks the file system
/// instead of trusting the flag, so the drive mounts read-write when it really can be written.
public enum StateRootAccess {
    /// Creates and removes an empty, uniquely named file in `folder`. Leaves nothing behind.
    public static func canCreateFiles(in folder: URL) -> Bool {
        PlatformFS.canCreateProbeFile(in: folder)
    }
}

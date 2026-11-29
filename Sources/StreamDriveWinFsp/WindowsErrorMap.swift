import Foundation
import StreamDriveCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

/// Windows NTSTATUS codes returned by WinFsp callbacks.
/// Values match `contract/paraair-cloud-v1/errors-ntstatus.json` and Windows `<ntstatus.h>`.
public enum NTStatus {
    public static let success: UInt32 = 0x0000_0000
    public static let endOfFile: UInt32 = 0xC000_0011
    public static let invalidHandle: UInt32 = 0xC000_0008
    public static let invalidParameter: UInt32 = 0xC000_000D
    public static let noSuchDevice: UInt32 = 0xC000_000E
    public static let accessDenied: UInt32 = 0xC000_0022
    public static let objectNameInvalid: UInt32 = 0xC000_0033
    public static let objectNameNotFound: UInt32 = 0xC000_0034
    public static let objectNameCollision: UInt32 = 0xC000_0035
    public static let objectPathNotFound: UInt32 = 0xC000_003A
    public static let sharingViolation: UInt32 = 0xC000_0043
    public static let diskFull: UInt32 = 0xC000_007F
    public static let fileInvalid: UInt32 = 0xC000_0098
    public static let deviceNotConnected: UInt32 = 0xC000_009D
    public static let mediaWriteProtected: UInt32 = 0xC000_00A2
    public static let ioTimeout: UInt32 = 0xC000_00B5
    public static let fileIsADirectory: UInt32 = 0xC000_00BA
    public static let notSupported: UInt32 = 0xC000_00BB
    public static let remoteNotListening: UInt32 = 0xC000_00BC
    public static let notSameDevice: UInt32 = 0xC000_00D4
    public static let directoryNotEmpty: UInt32 = 0xC000_0101
    public static let notADirectory: UInt32 = 0xC000_0103
    public static let nameTooLong: UInt32 = 0xC000_0106
    public static let cancelled: UInt32 = 0xC000_0120
    public static let ioDeviceError: UInt32 = 0xC000_0185
    public static let connectionReset: UInt32 = 0xC000_020D
    public static let retry: UInt32 = 0xC000_022D
    public static let networkUnreachable: UInt32 = 0xC000_023C
    public static let hostUnreachable: UInt32 = 0xC000_023D
    public static let reparsePointNotResolved: UInt32 = 0xC000_0280
    public static let fileTooLarge: UInt32 = 0xC000_0904
}

/// Maps StreamDriveCore `DriveError` / POSIX errno / `ParaAirCloudErrorCode` into Windows NTSTATUS.
public enum WindowsErrorMap {
    public static func ntStatus(for error: Error) -> UInt32 {
        if let drive = error as? DriveError {
            return ntStatus(forErrno: drive.code)
        }
        return NTStatus.ioDeviceError
    }

    public static func ntStatus(forCloudError code: ParaAirCloudErrorCode) -> UInt32 {
        ntStatus(forErrno: code.errno)
    }

    public static func ntStatus(forErrno code: Int32) -> UInt32 {
        switch code {
        case 0: return NTStatus.success
        case EPERM, EACCES: return NTStatus.accessDenied
        case ENOENT: return NTStatus.objectNameNotFound
        case EIO, EPROTO: return NTStatus.ioDeviceError
        case ENXIO: return NTStatus.noSuchDevice
        case EBADF: return NTStatus.invalidHandle
        case EBUSY: return NTStatus.sharingViolation
        case EEXIST: return NTStatus.objectNameCollision
        case EXDEV: return NTStatus.notSameDevice
        case ENOTDIR: return NTStatus.notADirectory
        case EISDIR: return NTStatus.fileIsADirectory
        case EINVAL: return NTStatus.invalidParameter
        case EFBIG: return NTStatus.fileTooLarge
        case ENOSPC, EDQUOT: return NTStatus.diskFull
        case EROFS: return NTStatus.mediaWriteProtected
        case EAGAIN: return NTStatus.retry
        case ENOTSUP: return NTStatus.notSupported
        case ETIMEDOUT: return NTStatus.ioTimeout
        case ENAMETOOLONG: return NTStatus.nameTooLong
        case ENOTEMPTY: return NTStatus.directoryNotEmpty
        case ESTALE: return NTStatus.fileInvalid
        case ECANCELED: return NTStatus.cancelled
        case ELOOP: return NTStatus.reparsePointNotResolved
        case ENETDOWN, ENETUNREACH: return NTStatus.networkUnreachable
        case EHOSTUNREACH: return NTStatus.hostUnreachable
        case ECONNREFUSED: return NTStatus.remoteNotListening
        case ECONNRESET: return NTStatus.connectionReset
        case ENOTCONN: return NTStatus.deviceNotConnected
        default: return NTStatus.ioDeviceError
        }
    }

    /// Maps a portable POSIX errno name (as used in `contract/paraair-cloud-v1/errors.json`)
    /// directly to its NTSTATUS value, independent of host errno numbers.
    public static func ntStatus(forErrnoName name: String) -> UInt32? {
        switch name {
        case "EPERM", "EACCES": return NTStatus.accessDenied
        case "ENOENT": return NTStatus.objectNameNotFound
        case "EIO", "EPROTO": return NTStatus.ioDeviceError
        case "ENXIO": return NTStatus.noSuchDevice
        case "EBADF": return NTStatus.invalidHandle
        case "EBUSY": return NTStatus.sharingViolation
        case "EEXIST": return NTStatus.objectNameCollision
        case "EXDEV": return NTStatus.notSameDevice
        case "ENOTDIR": return NTStatus.notADirectory
        case "EISDIR": return NTStatus.fileIsADirectory
        case "EINVAL": return NTStatus.invalidParameter
        case "EFBIG": return NTStatus.fileTooLarge
        case "ENOSPC", "EDQUOT": return NTStatus.diskFull
        case "EROFS": return NTStatus.mediaWriteProtected
        case "EAGAIN": return NTStatus.retry
        case "ENOTSUP": return NTStatus.notSupported
        case "ETIMEDOUT": return NTStatus.ioTimeout
        case "ENAMETOOLONG": return NTStatus.nameTooLong
        case "ENOTEMPTY": return NTStatus.directoryNotEmpty
        case "ESTALE": return NTStatus.fileInvalid
        case "ECANCELED": return NTStatus.cancelled
        case "ELOOP": return NTStatus.reparsePointNotResolved
        case "ENETDOWN", "ENETUNREACH": return NTStatus.networkUnreachable
        case "EHOSTUNREACH": return NTStatus.hostUnreachable
        case "ECONNREFUSED": return NTStatus.remoteNotListening
        case "ECONNRESET": return NTStatus.connectionReset
        case "ENOTCONN": return NTStatus.deviceNotConnected
        default: return nil
        }
    }
}

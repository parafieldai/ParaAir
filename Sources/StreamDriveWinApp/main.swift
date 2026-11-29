import Foundation
import StreamDriveWinFsp

if CommandLine.arguments.contains("--cleanup-uninstall") {
    exit(WinAppController.cleanupForUninstall())
}

let controller = WinAppController()
exit(controller.run())

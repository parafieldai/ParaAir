import Foundation
import StreamDriveWinFsp

if CommandLine.arguments.contains("--cleanup-uninstall") {
    WinAppController.cleanupForUninstall()
    exit(0)
}

let controller = WinAppController()
exit(controller.run())

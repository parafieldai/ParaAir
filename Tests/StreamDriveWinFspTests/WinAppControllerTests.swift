import XCTest
import StreamDriveWinFsp
import CWinTrayUI

final class WinAppControllerTests: XCTestCase {
    func testSnapshotWhenWinFspMissingPromptsInstall() {
        let snap = WinAppSnapshot.make(
            winFspInstalled: false,
            signedInEmail: nil,
            drives: [],
            selectedDriveIndex: 0,
            selectedLetterIndex: 1,
            activeMountPoint: nil,
            pendingUploads: 0,
            busyMessage: nil,
            errorMessage: nil,
            autostartEnabled: false
        )
        XCTAssertEqual(snap.tone, .warning)
        XCTAssertEqual(snap.primaryLabel, "Install WinFsp 2.2")
        XCTAssertTrue(snap.primaryEnabled)
        XCTAssertFalse(snap.secondaryEnabled)
        XCTAssertFalse(snap.winFspInstalled)
    }

    func testSnapshotProgressionFromSignedOutToConnectedAndUploading() {
        // Signed out
        let signedOut = WinAppSnapshot.make(
            winFspInstalled: true, signedInEmail: nil, drives: [],
            selectedDriveIndex: 0, selectedLetterIndex: 1, activeMountPoint: nil,
            pendingUploads: 0, busyMessage: nil, errorMessage: nil, autostartEnabled: false
        )
        XCTAssertEqual(signedOut.primaryLabel, "Sign in to ParaAir Cloud")
        XCTAssertEqual(signedOut.tone, .idle)
        XCTAssertFalse(signedOut.isSignedIn)

        // Signed in with drives, ready to connect
        let ready = WinAppSnapshot.make(
            winFspInstalled: true, signedInEmail: "team@example.com",
            drives: ["Client Footage", "Archive"],
            selectedDriveIndex: 1, selectedLetterIndex: 1, activeMountPoint: nil,
            pendingUploads: 0, busyMessage: nil, errorMessage: nil, autostartEnabled: true
        )
        XCTAssertEqual(ready.title, "Archive")
        XCTAssertEqual(ready.primaryLabel, "Connect Drive")
        XCTAssertTrue(ready.secondaryEnabled)
        XCTAssertTrue(ready.autostartEnabled)

        // Connected + idle
        let connected = WinAppSnapshot.make(
            winFspInstalled: true, signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0, selectedLetterIndex: 1, activeMountPoint: "P:",
            pendingUploads: 0, busyMessage: nil, errorMessage: nil, autostartEnabled: true
        )
        XCTAssertEqual(connected.tone, .connected)
        XCTAssertEqual(connected.statusText, "Connected at P:")
        XCTAssertEqual(connected.primaryLabel, "Open in File Explorer")
        XCTAssertEqual(connected.secondaryLabel, "Disconnect")

        // Connected + pending uploads
        let uploading = WinAppSnapshot.make(
            winFspInstalled: true, signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0, selectedLetterIndex: 1, activeMountPoint: "P:",
            pendingUploads: 3, busyMessage: nil, errorMessage: nil, autostartEnabled: true
        )
        XCTAssertEqual(uploading.statusText, "Connected (P:) - Uploading 3 files")

        // Busy disables actions
        let busy = WinAppSnapshot.make(
            winFspInstalled: true, signedInEmail: "team@example.com",
            drives: ["Client Footage"],
            selectedDriveIndex: 0, selectedLetterIndex: 1, activeMountPoint: nil,
            pendingUploads: 0, busyMessage: "Connecting Client Footage...", errorMessage: nil, autostartEnabled: false
        )
        XCTAssertEqual(busy.tone, .busy)
        XCTAssertFalse(busy.primaryEnabled)
        XCTAssertFalse(busy.secondaryEnabled)

        // C-struct marshaling round-trip
        var cState = connected.toCState()
        XCTAssertEqual(cState.is_mounted, 1)
        XCTAssertEqual(cState.is_signed_in, 1)
        XCTAssertEqual(cState.drive_count, 1)
        XCTAssertEqual(cState.autostart_enabled, 1)
        let cTitle = withUnsafePointer(to: &cState.title) {
            $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
        }
        XCTAssertEqual(cTitle, "Client Footage")
    }
}

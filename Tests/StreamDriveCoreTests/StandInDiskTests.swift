import XCTest
@testable import StreamDriveCore

final class StandInDiskTests: XCTestCase {
    func testMarkerRoundTrip() throws {
        let data = try StandInDiskConfig.markerData(relativeState: "StreamDrive", profile: "Demo")
        XCTAssertEqual(data.count, StandInDiskConfig.imageBytes)
        let parsed = StandInDiskConfig.parseMarker(data.prefix(4096))
        XCTAssertEqual(parsed?.state, "StreamDrive")
        XCTAssertEqual(parsed?.profile, "Demo")
    }

    func testMarkerRejectsTraversalAndAbsolutePaths() throws {
        XCTAssertThrowsError(try StandInDiskConfig.markerData(relativeState: "/etc", profile: "Demo"))
        XCTAssertThrowsError(try StandInDiskConfig.markerData(relativeState: "../escape", profile: "Demo"))
        XCTAssertThrowsError(try StandInDiskConfig.markerData(relativeState: "", profile: "Demo"))
        let bad = Data("PARAAIR-DRIVE-1\n{\"state\":\"../escape\",\"profile\":\"Demo\"}\n".utf8)
        XCTAssertNil(StandInDiskConfig.parseMarker(bad))
        let nonParaAir = Data("NOT-PARAAIR-DISK".utf8)
        XCTAssertNil(StandInDiskConfig.parseMarker(nonParaAir))
    }

    func testRelativeStatePathChecksContainment() {
        let container = StandInDiskConfig.groupContainerURL()
        let inside = container.appendingPathComponent("Cloud Drives/abc", isDirectory: true)
        XCTAssertEqual(StandInDiskConfig.relativeStatePath(for: inside), "Cloud Drives/abc")
        let outside = URL(fileURLWithPath: "/tmp/outside-paraair", isDirectory: true)
        XCTAssertNil(StandInDiskConfig.relativeStatePath(for: outside))
    }

    func testImageURLSanitizesName() {
        let root = URL(fileURLWithPath: "/tmp/state", isDirectory: true)
        XCTAssertEqual(StandInDiskConfig.imageURL(stateRoot: root, profileName: "My Drive/1").lastPathComponent,
                       ".standin-My_Drive_1.img")
    }

    func testPluginKitParserExtractsRegisteredPaths() {
        let sample = """
             dev.streamdrive.app.filesystem(0.1.0)\t4A2BCD33-4E95-4F79-A459-C53D2D032B22\t2026-11-28 17:34:01 +0000\t/Applications/ParaAir.app/Contents/Extensions/StreamDriveFS.appex
         (1 plug-in)
        """
        let paths = MacOS15ExtensionDiscovery.parsePluginKitPaths(sample, bundleIdentifier: "dev.streamdrive.app.filesystem")
        XCTAssertEqual(paths, ["/Applications/ParaAir.app/Contents/Extensions/StreamDriveFS.appex"])
    }

    func testDefaultRootPreservesExistingAppGroupStateAcrossMacOSUpgrade() throws {
        #if !os(macOS)
        throw XCTSkip("macOS app-group upgrade migration test")
        #endif
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-upgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let appGroupState = StandInDiskConfig.groupContainerURL(home: fakeHome).appendingPathComponent("StreamDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: appGroupState.appendingPathComponent("profiles", isDirectory: true), withIntermediateDirectories: true)

        // After upgrading from macOS 15 to macOS 26 (`prefersAppGroup: false`), an existing app-group state root is preserved.
        XCTAssertEqual(ProfileStore.defaultRoot(home: fakeHome, environment: [:], prefersAppGroup: false), appGroupState.standardizedFileURL)

        // All Cloud Drives locations include both Application Support and the app-group container.
        let allCloudFolders = CloudDriveSetup.allCloudDrivesFolders(home: fakeHome)
        XCTAssertEqual(allCloudFolders.count, 2)
    }

    func testParseAttachedStateRootsMapsDevDiskToParentStateFolder() throws {
        let plist: [String: Any] = [
            "images": [
                [
                    "image-path": "/tmp/paraair-state/.standin-Demo.img",
                    "system-entities": [["dev-entry": "/dev/disk42"]]
                ],
                [
                    "image-path": "/tmp/other.dmg",
                    "system-entities": [["dev-entry": "/dev/disk43"]]
                ]
            ]
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let resolved = StandInDiskConfig.parseAttachedStateRoots(hdiutilPlistXML: xml)
        let expected = URL(fileURLWithPath: "/tmp/paraair-state").resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertEqual(resolved["/dev/disk42"], expected)
        XCTAssertEqual(resolved["disk42"], expected)
        XCTAssertNil(resolved["/dev/disk43"])
    }
}

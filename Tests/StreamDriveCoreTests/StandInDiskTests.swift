import XCTest
@testable import StreamDriveCore

final class StandInDiskTests: XCTestCase {
    func testMarkerRoundTrip() throws {
        let data = try StandInDiskConfig.markerData(state: .appGroup("StreamDrive"), profile: "Demo")
        XCTAssertEqual(data.count, StandInDiskConfig.imageBytes)
        let parsed = StandInDiskConfig.parseMarker(data.prefix(StandInDiskConfig.headerBytes))
        XCTAssertEqual(parsed?.state, .appGroup("StreamDrive"))
        XCTAssertEqual(parsed?.profile, "Demo")
    }

    func testMarkerRejectsTraversalAndAbsolutePaths() throws {
        XCTAssertThrowsError(try StandInDiskConfig.markerData(state: .appGroup("/etc"), profile: "Demo"))
        XCTAssertThrowsError(try StandInDiskConfig.markerData(state: .appGroup("../escape"), profile: "Demo"))
        XCTAssertThrowsError(try StandInDiskConfig.markerData(state: .appGroup(""), profile: "Demo"))
        let bad = Data("PARAAIR-DRIVE-1\n{\"state\":\"../escape\",\"profile\":\"Demo\"}\n".utf8)
        XCTAssertNil(StandInDiskConfig.parseMarker(bad))
        let nonParaAir = Data("NOT-PARAAIR-DISK".utf8)
        XCTAssertNil(StandInDiskConfig.parseMarker(nonParaAir))
        for body in ["{\"profile\":\"Demo\"}", "{\"bookmark\":\"\"}", "{\"bookmark\":\"not base64!\"}",
                     "{\"bookmark\":\"AAAA\",\"state\":\"../escape\"}"] {
            XCTAssertNil(StandInDiskConfig.parseMarker(Data("PARAAIR-DRIVE-1\n\(body)\n".utf8)), body)
        }
        XCTAssertThrowsError(try StandInDiskConfig.markerData(state: .bookmark(Data()), profile: "Demo"))
        XCTAssertThrowsError(try StandInDiskConfig.markerData(state: .bookmark(Data(count: StandInDiskConfig.headerBytes)), profile: "Demo"))
    }

    /// macOS 26 keeps state folders in Application Support, outside the app group: the marker carries a bookmark that
    /// leads back to the same folder, still fits the header with a long path, and is found in the header alone.
    func testMarkerCarriesABookmarkForAStateFolderOutsideTheAppGroup() throws {
        #if !os(macOS)
        throw XCTSkip("Bookmarks are a macOS feature")
        #else
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("paraair-standin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let deep = (0..<6).reduce(base) { $0.appendingPathComponent("folder \($1) " + String(repeating: "n", count: 100), isDirectory: true) }
        for root in [base.appendingPathComponent("StreamDrive", isDirectory: true), deep] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let state = try StandInDiskConfig.stateFolder(for: root)
            guard case .bookmark = state else { return XCTFail("Expected a bookmark, got \(state)") }
            let image = try StandInDiskConfig.markerData(state: state, profile: "Demo")
            XCTAssertEqual(image.count, StandInDiskConfig.imageBytes)
            let parsed = try XCTUnwrap(StandInDiskConfig.parseMarker(image.prefix(StandInDiskConfig.headerBytes)))
            XCTAssertEqual(parsed.state, state)
            XCTAssertEqual(parsed.profile, "Demo")
            guard case .bookmark(let data) = parsed.state else { return XCTFail("Expected a bookmark") }
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
            XCTAssertEqual(url.resolvingSymlinksInPath().standardizedFileURL.path, root.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        XCTAssertThrowsError(try StandInDiskConfig.stateFolder(for: base.appendingPathComponent("missing")))
        #endif
    }

    func testStateFolderInsideTheAppGroupIsNamedByPath() throws {
        let inside = StandInDiskConfig.groupContainerURL().appendingPathComponent("Cloud Drives/abc", isDirectory: true)
        XCTAssertEqual(try StandInDiskConfig.stateFolder(for: inside), .appGroup("Cloud Drives/abc"))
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

import XCTest
import StreamDriveCore
import StreamDriveWinFsp

final class WindowsNameMappingTests: XCTestCase {
    func testSFMPrivateUseAreaRoundTripsIllegalCharacters() {
        let cases: [(remote: String, expectedWin: String)] = [
            ("photo 12:30.jpg", "photo 12\u{F022}30.jpg"),
            ("a<b>c\"d|e?f*g\\h.txt", "a\u{F023}b\u{F024}c\u{F020}d\u{F027}e\u{F025}f\u{F021}g\u{F026}h.txt"),
            ("trailing space ", "trailing space\u{F028}"),
            ("trailing dot.", "trailing dot\u{F029}"),
            ("ctrl\u{0007}bell.log", "ctrl\u{F007}bell.log"),
            ("normal-file_01.pdf", "normal-file_01.pdf")
        ]
        for item in cases {
            let encoded = WindowsNameMapping.encodeComponent(item.remote)
            XCTAssertEqual(encoded, item.expectedWin, item.remote)
            XCTAssertEqual(WindowsNameMapping.decodeComponent(encoded), item.remote, item.remote)
        }

        // Literal SFM PUA scalars (e.g. U+F022 and escape marker U+F02A) round-trip losslessly.
        for literal in ["literal\u{F022}pua.txt", "escape\u{F02A}marker.txt", "both\u{F02A}\u{F022}:mix.txt"] {
            let encoded = WindowsNameMapping.encodeComponent(literal)
            XCTAssertEqual(WindowsNameMapping.decodeComponent(encoded), literal, literal)
        }
    }

    func testReservedDeviceNamesGetVisibleSuffix() {
        for name in ["CON", "con", "PRN.txt", "CON.tar.gz", "aux.log", "NUL", "COM1", "com9.cfg", "LPT1.bin", "COM\u{00B2}"] {
            XCTAssertTrue(WindowsNameMapping.isReservedDeviceName(name), name)
            XCTAssertFalse(WindowsNameMapping.isPortableComponent(name), name)
            let encoded = WindowsNameMapping.encodeComponent(name)
            XCTAssertFalse(WindowsNameMapping.isReservedDeviceName(encoded), encoded)
            XCTAssertTrue(encoded.contains("(reserved)"), encoded)
            XCTAssertLessThanOrEqual(encoded.utf16.count, WindowsNameMapping.maxComponentUTF16Units, encoded)
        }
        XCTAssertEqual(WindowsNameMapping.encodeComponent("CON"), "CON (reserved)")
        XCTAssertEqual(WindowsNameMapping.encodeComponent("nul.txt"), "nul (reserved).txt")
        XCTAssertEqual(WindowsNameMapping.encodeComponent("CON.tar.gz"), "CON (reserved).tar.gz")
        XCTAssertTrue(WindowsNameMapping.isPortableComponent("console.txt"))
        XCTAssertTrue(WindowsNameMapping.isPortableComponent("report 2026.docx"))
    }

    func testSuffixBudgetingStaysWithin255UTF16Units() {
        let stem = String(repeating: "a", count: 251)
        let upper = stem.uppercased() + ".txt"
        let lower = stem + ".txt"
        XCTAssertEqual(upper.utf16.count, 255)
        let entries = [
            FileEntry(id: 1, path: "/" + upper, kind: .file, size: 1, modifiedNanoseconds: 1, version: "v1"),
            FileEntry(id: 2, path: "/" + lower, kind: .file, size: 2, modifiedNanoseconds: 1, version: "v2")
        ]
        let map = WindowsDirectoryMap(entries: entries)
        for item in map.items {
            XCTAssertLessThanOrEqual(item.windowsName.utf16.count, WindowsNameMapping.maxComponentUTF16Units)
            XCTAssertEqual(map.resolve(item.windowsName)?.path, item.remoteEntry.path)
        }
        XCTAssertEqual(Set(map.items.map { $0.windowsName.lowercased() }).count, 2)

        // Reserved device name with a 251-char extension stays <= 255 UTF-16 units and non-reserved.
        let longReserved = "CON." + String(repeating: "x", count: 251)
        let encodedReserved = WindowsNameMapping.encodeComponent(longReserved)
        XCTAssertLessThanOrEqual(encodedReserved.utf16.count, WindowsNameMapping.maxComponentUTF16Units)
        XCTAssertFalse(WindowsNameMapping.isReservedDeviceName(encodedReserved))
    }

    func testDirectoryMapDisambiguatesCaseConflictsDeterministically() {
        let entries = [
            FileEntry(id: 1, path: "/readme.md", kind: .file, size: 10, modifiedNanoseconds: 1, version: "v1"),
            FileEntry(id: 2, path: "/README.md", kind: .file, size: 20, modifiedNanoseconds: 1, version: "v2"),
            FileEntry(id: 3, path: "/Readme.md", kind: .file, size: 30, modifiedNanoseconds: 1, version: "v3")
        ]
        let map = WindowsDirectoryMap(entries: entries)
        // Lexicographically sorted UTF-8: "README.md" < "Readme.md" < "readme.md"
        XCTAssertEqual(map.windowsName(forRemote: "README.md"), "README.md")
        XCTAssertEqual(map.windowsName(forRemote: "Readme.md"), "Readme (Case Conflict 2).md")
        XCTAssertEqual(map.windowsName(forRemote: "readme.md"), "readme (Case Conflict 3).md")

        // Case-insensitive lookup finds each distinct sibling cleanly.
        XCTAssertEqual(map.resolve("readme.md")?.path, "/README.md")
        XCTAssertEqual(map.resolve("README (case conflict 2).MD")?.path, "/Readme.md")
        XCTAssertEqual(map.resolve("README (CASE CONFLICT 3).md")?.path, "/readme.md")
    }

    func testDirectoryMapMatchesNFDAndNFCForms() {
        let nfc = "caf\u{00E9}.txt"
        let nfd = "cafe\u{0301}.txt"
        let entry = FileEntry(id: 7, path: "/" + nfc, kind: .file, size: 5, modifiedNanoseconds: 1, version: "v1")
        let map = WindowsDirectoryMap(entries: [entry])
        XCTAssertEqual(map.resolve(nfd)?.path, "/" + nfc)
        XCTAssertEqual(map.resolve("CAF\u{00C9}.TXT")?.path, "/" + nfc)
    }

    func testWindowsPathSplittingAndWildcardMatching() {
        XCTAssertEqual(WindowsNameMapping.splitWindowsPath("\\"), [])
        XCTAssertEqual(WindowsNameMapping.splitWindowsPath("\\Docs\\Q4\\Plan.docx"), ["Docs", "Q4", "Plan.docx"])
        XCTAssertNil(WindowsNameMapping.splitWindowsPath("\\..\\secret"))
        XCTAssertNil(WindowsNameMapping.splitWindowsPath("relative\\path"))
        XCTAssertNil(WindowsNameMapping.splitWindowsPath("\\a\0b"))

        XCTAssertTrue(WinFspVolume.matchesWindowsPattern("README", pattern: "*.*"))
        XCTAssertTrue(WinFspVolume.matchesWindowsPattern("Report.DOCX", pattern: "*.docx"))
        XCTAssertTrue(WinFspVolume.matchesWindowsPattern("img01.png", pattern: "img??.png"))
        XCTAssertFalse(WinFspVolume.matchesWindowsPattern("img001.png", pattern: "img??.png"))
        XCTAssertFalse(WinFspVolume.matchesWindowsPattern("notes.txt", pattern: "*.md"))
    }
}

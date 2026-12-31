import XCTest
@testable import StreamDriveCore

final class DirectoryListingsTests: XCTestCase {
    private func entries(_ folder: String, _ names: [String], version: String = "1") -> [DirectoryListings.Entry] {
        names.map { .init(name: $0, file: FileEntry(id: 1, path: folder + "/" + $0, kind: .file, size: 1, modifiedNanoseconds: 0, version: version)) }
    }
    /// The names left from `position` on, without those that changed; nil when the position leads nowhere.
    private func rest(_ listings: inout DirectoryListings, _ position: UInt64, _ folder: String) -> [String]? {
        switch listings.resume(at: position, in: folder) {
        case .entries(let listing, let start):
            return (start..<listing.entries.count).filter { !listing.hasChanged($0) }.map { listing.entries[$0].file.path }
        case .end: return []
        case nil: return nil
        }
    }

    func testAListingBeingReadOutlivesAnyNumberOfOthers() {
        var listings = DirectoryListings()
        let read = listings.start("/big", withAttributes: false, entries: entries("/big", ["a", "b", "c"]))
        for index in 0..<1_000 {
            let other = listings.start("/\(index)", withAttributes: false, entries: entries("/\(index)", ["x"]))
            listings.finish(other.id)
        }
        XCTAssertEqual(rest(&listings, read.position(after: 0), "/big"), ["/big/b", "/big/c"])
        XCTAssertLessThanOrEqual(listings.count, DirectoryListings.finishedKept + 1)
    }

    func testReadersOfOneFolderEachKeepTheirOwnPlace() {
        var listings = DirectoryListings()
        let first = listings.start("/f", withAttributes: false, entries: entries("/f", ["a", "b", "c"]))
        // Another device added a file at the front before the second reader started.
        let second = listings.start("/f", withAttributes: false, entries: entries("/f", ["0", "a", "b", "c"]))
        let third = listings.start("/f", withAttributes: true, entries: entries("/f", ["0", "a", "b", "c"]))
        XCTAssertEqual(Set([first.id, second.id, third.id]).count, 3)
        listings.finish(second.id); listings.finish(third.id)
        XCTAssertEqual(rest(&listings, first.position(after: 0), "/f"), ["/f/b", "/f/c"])
        XCTAssertEqual(rest(&listings, second.position(after: 0), "/f"), ["/f/a", "/f/b", "/f/c"])
    }

    func testListingsNeverFinishedAreBounded() {
        var listings = DirectoryListings()
        let abandoned = listings.start("/old", withAttributes: false, entries: entries("/old", ["a", "b"]))
        let used = listings.start("/used", withAttributes: false, entries: entries("/used", ["a", "b"]))
        for index in 0..<(DirectoryListings.unfinishedKept * 2) {
            _ = listings.start("/\(index)", withAttributes: false, entries: entries("/\(index)", ["a", "b"]))
            XCTAssertNotNil(rest(&listings, used.position(after: 0), "/used"), "a listing still being read went")
        }
        XCTAssertEqual(listings.count, DirectoryListings.unfinishedKept)
        XCTAssertNil(rest(&listings, abandoned.position(after: 0), "/old"))
    }

    func testAFolderReadAgainAndAgainKeepsFewListings() {
        var listings = DirectoryListings()
        for round in 0..<50 {
            let listing = listings.start("/f", withAttributes: true, entries: entries("/f", ["a", "b"], version: "\(round)"))
            listings.finish(listing.id)
        }
        XCTAssertLessThanOrEqual(listings.count, 2)
    }

    func testTheEndNeedsNoListing() {
        var listings = DirectoryListings()
        let read = listings.start("/f", withAttributes: false, entries: entries("/f", ["a", "b"]))
        listings.finish(read.id)
        listings.removeAll()
        XCTAssertEqual(rest(&listings, read.position(after: 1), "/f"), [])
        XCTAssertNil(rest(&listings, read.position(after: 0), "/f"))
    }

    func testPositionsAreNeverTheStartAndStayPositive() {
        var listings = DirectoryListings()
        let read = listings.start("/f", withAttributes: false, entries: entries("/f", ["a", "b"]))
        for index in 0..<2 {
            XCTAssertNotEqual(read.position(after: index), 0)
            XCTAssertGreaterThan(Int64(bitPattern: read.position(after: index)), 0)
        }
        for madeUp in [UInt64(1), 987_654_321, read.id << 32 | 2, (read.id + 1) << 32 | 1] {
            XCTAssertNil(rest(&listings, madeUp, "/f"))
        }
        XCTAssertNil(rest(&listings, read.position(after: 0), "/another"))
    }

    func testChangesAreLookedUpAgainAndOnlyInTheirFolder() {
        var listings = DirectoryListings()
        let read = listings.start("/f", withAttributes: false, entries: entries("/f", ["a", "b", "c", "d"]))
        let other = listings.start("/f2", withAttributes: false, entries: entries("/f2", ["a", "b", "c"]))
        listings.changed("/f/b"); listings.changed("/f/new"); listings.changed("/f/c/inside"); listings.removed("/f/d")
        XCTAssertEqual(rest(&listings, read.position(after: 0), "/f"), ["/f/c"])
        XCTAssertEqual(rest(&listings, other.position(after: 0), "/f2"), ["/f2/b", "/f2/c"])
    }

    func testARenamedFolderIsReadOnAtItsNewPath() {
        var listings = DirectoryListings()
        let read = listings.start("/f", withAttributes: false, entries: entries("/f", ["a", "b", "c"]))
        let inside = listings.start("/f/sub", withAttributes: false, entries: entries("/f/sub", ["x", "y"]))
        let lookAlike = listings.start("/f2", withAttributes: false, entries: entries("/f2", ["x", "y"]))
        let replaced = listings.start("/g", withAttributes: false, entries: entries("/g", ["x", "y"]))
        listings.moved("/f", to: "/g")
        XCTAssertNil(rest(&listings, read.position(after: 0), "/f"))
        XCTAssertEqual(rest(&listings, read.position(after: 0), "/g"), ["/g/b", "/g/c"])
        XCTAssertEqual(rest(&listings, inside.position(after: 0), "/g/sub"), ["/g/sub/y"])
        XCTAssertEqual(rest(&listings, lookAlike.position(after: 0), "/f2"), ["/f2/y"])
        XCTAssertNil(rest(&listings, replaced.position(after: 0), "/g"))
        // Changes after the rename are still noticed.
        listings.removed("/g/b")
        XCTAssertEqual(rest(&listings, read.position(after: 0), "/g"), ["/g/c"])
    }

    func testTheRootFolder() {
        var listings = DirectoryListings()
        let read = listings.start("/", withAttributes: false, entries: ["a", "b", "c"].map {
            .init(name: $0, file: FileEntry(id: 1, path: "/" + $0, kind: .file, size: 1, modifiedNanoseconds: 0, version: "1"))
        })
        listings.changed("/b")
        XCTAssertEqual(rest(&listings, read.position(after: 0), "/"), ["/c"])
    }
}

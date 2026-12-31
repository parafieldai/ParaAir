import Foundation

/// The folder listings a mounted drive is giving out. The kernel reads a folder a page at a time and comes back for each
/// next page with the position it was given for it (FSKit's directory cookie). An app has no way to start a listing over:
/// if a page fails, it misses the rest of the folder. So every reader gets a listing of its own, made when it starts, and
/// it stays until it has been given out: other listings, other readers of the folder and changes in it don't end it.
///
/// Positions name the listing they belong to. FSKit's directory verifier can't: the kernel keeps one per folder and passes
/// it for every reader of that folder (macOS 27.3).
///
/// Not thread-safe: the volume uses it under its state lock.
public struct DirectoryListings {
    public struct Entry: Equatable, Sendable {
        /// The name given out: the file's, "." or "..".
        public var name: String
        public var file: FileEntry
        public init(name: String, file: FileEntry) { self.name = name; self.file = file }
    }
    public struct Listing {
        /// Never 0, so it also serves as the verifier.
        public let id: UInt64
        /// The folder's path, kept up to date when it is renamed.
        public fileprivate(set) var folder: String
        public let withAttributes: Bool
        public fileprivate(set) var entries: [Entry]
        /// Entries this Mac changed or removed since the listing was made.
        fileprivate var changed: Set<Int> = []
        /// Where each name is in `entries`; worked out at the first change in the folder.
        fileprivate var indexes: [String: Int]?
        /// The last entry was given out.
        fileprivate var finished = false
        /// Grows with every use; the lowest was used longest ago.
        fileprivate var used: UInt64

        /// Whether the entry must be looked up again before it is given out: it changed, or is gone.
        public func hasChanged(_ index: Int) -> Bool { changed.contains(index) }
        /// The position after the entry at `index`, for the kernel to come back with.
        public func position(after index: Int) -> UInt64 {
            id << 32 | (index + 1 < entries.count ? UInt64(index + 1) : DirectoryListings.end)
        }
    }
    public enum Page {
        /// Goes on with the entry at `index`.
        case entries(Listing, from: Int)
        /// Everything was given out. Answered without the listing, which may be gone by then.
        case end
    }
    /// How many finished listings are kept, in case a reader goes back in one.
    static let finishedKept = 128
    /// How many unfinished ones: an app can stop reading part way and never say so. Only folders larger than a page get
    /// here, and the one unused longest goes first.
    static let unfinishedKept = 256
    private static let end: UInt64 = 0xffff_ffff
    private var listings: [UInt64: Listing] = [:]
    private var lastID: UInt64 = 0
    private var uses: UInt64 = 0

    public init() {}
    /// Listings kept; for tests.
    var count: Int { listings.count }

    /// A reader starts on `folder`.
    public mutating func start(_ folder: String, withAttributes: Bool, entries: [Entry]) -> Listing {
        let earlier = listings.values.filter { $0.folder == folder && $0.withAttributes == withAttributes }.sorted { $0.used > $1.used }
        // A folder read again and again: its unchanged entries are shared, and one finished listing of it is enough.
        let shared = earlier.first.flatMap { $0.entries == entries ? $0.entries : nil } ?? entries
        for listing in earlier.filter(\.finished).dropFirst() { listings[listing.id] = nil }
        makeRoom()
        // 30 bits, so that a position stays positive as the signed offset the kernel keeps it in.
        lastID = lastID % 0x3fff_ffff + 1
        uses += 1
        let listing = Listing(id: lastID, folder: folder, withAttributes: withAttributes, entries: shared, used: uses)
        listings[lastID] = listing
        return listing
    }
    /// A reader of `folder` comes back with `position`; nil when it leads nowhere.
    public mutating func resume(at position: UInt64, in folder: String) -> Page? {
        let id = position >> 32, index = position & Self.end
        guard id > 0 else { return nil }
        if index == Self.end { return .end }
        guard let listing = listings[id], listing.folder == folder, index < UInt64(listing.entries.count) else { return nil }
        uses += 1
        listings[id]?.used = uses
        return .entries(listing, from: Int(index))
    }
    /// The last entry of the listing was given out.
    public mutating func finish(_ id: UInt64) { listings[id]?.finished = true }

    /// This Mac created, changed or removed the item at `path`.
    public mutating func changed(_ path: String) {
        guard let folder = PathOrderedQueue.parent(path) else { return }
        let name = (path as NSString).lastPathComponent
        // Every write comes here, so only the numbers are taken out: a listing held twice would be copied to change it.
        let here = listings.compactMap { $0.value.folder == folder ? $0.key : nil }
        for id in here { listings[id]?.noteChange(name) }
    }
    /// This Mac removed the item at `path`, with everything in it.
    public mutating func removed(_ path: String) {
        listings = listings.filter { !Self.isInside($0.value.folder, path) }
        changed(path)
    }
    /// This Mac renamed `source` to `destination`, replacing what was there.
    public mutating func moved(_ source: String, to destination: String) {
        removed(destination)
        changed(source)
        for (id, listing) in listings where Self.isInside(listing.folder, source) {
            listings[id]?.move(to: destination + listing.folder.dropFirst(source.count))
        }
    }
    public mutating func removeAll() { listings.removeAll() }

    private mutating func makeRoom() {
        for (finished, kept) in [(true, Self.finishedKept), (false, Self.unfinishedKept)] {
            let these = listings.values.filter { $0.finished == finished }
            guard these.count >= kept else { continue }
            for listing in these.sorted(by: { $0.used < $1.used }).prefix(these.count - kept + 1) { listings[listing.id] = nil }
        }
    }
    private static func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
}

private extension DirectoryListings.Listing {
    mutating func noteChange(_ name: String) {
        if indexes == nil {
            indexes = Dictionary(entries.enumerated().map { ($0.element.name, $0.offset) }) { first, _ in first }
        }
        if let index = indexes?[name] { changed.insert(index) }
    }
    mutating func move(to folder: String) {
        self.folder = folder
        for index in entries.indices {
            switch entries[index].name {
            case ".": entries[index].file.path = folder
            case "..": entries[index].file.path = PathOrderedQueue.parent(folder) ?? "/"
            default: entries[index].file.path = folder + "/" + entries[index].name
            }
        }
    }
}

// Make File Provider items online-only again, as Finder's "Remove Download" does (Google Drive, Dropbox, OneDrive...).
// Usage: swiftc -O -o fp-evict scripts/fp-evict.swift && ./fp-evict <file>...
// A file still in use (EBUSY) is retried every 2 s for up to 30 s.
import Foundation
var failed = false
for path in CommandLine.arguments.dropFirst() {
    var done = false
    for attempt in 1...15 {
        do { try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path)); print("evicted \(path) (attempt \(attempt))"); done = true; break }
        catch { if attempt == 15 { FileHandle.standardError.write("\(path): \(error)\n".data(using: .utf8)!) }; Thread.sleep(forTimeInterval: 2) }
    }
    if !done { failed = true }
}
exit(failed ? 1 : 0)

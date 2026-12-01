import Foundation

/// The storage changes sent in the last minute by every process and every drive of one account on this computer, and
/// when storage last asked them all to slow down. ParaAir Cloud counts changes per person (about 600 a minute across
/// their devices, 429 `rate_limited` past it), so the app, the file system extension and the command-line tool, on
/// every drive of one account, draw from one budget: a small file in the shared state folder (`budgets/<account>`),
/// read and written under a file lock. Changes made on other computers can't be seen here; the margin under the
/// service's limit (EngineTuning.changesPerMinute) is left for them and for what someone does at once.
///
/// Times are system uptime in nanoseconds, the same in every process and unaffected by changes to the wall clock. A
/// restart of the computer resets uptime: entries that then look like they are in the future are dropped.
final class ChangeBudget: @unchecked Sendable {
    struct Entry: Codable, Equatable {
        var id: UUID
        var pid: Int32
        /// When the change was sent (uptime), or reserved while `inFlight`.
        var at: UInt64
        var count: Int
        /// Reserved for an upload not yet finished. Kept until finished or refunded, unless its process is gone or it is
        /// older than ten minutes.
        var inFlight: Bool
    }
    struct State: Codable, Equatable {
        var entries: [Entry] = []
        /// No background upload starts before this (uptime): storage asked to slow down (EAGAIN, honouring Retry-After).
        var pausedUntil: UInt64?
    }
    enum Answer: Equatable {
        case reserved(UUID)
        /// Not now: the budget frees up in about this many nanoseconds (or the shared file is busy).
        case wait(UInt64)
        /// Storage throttled the account: the pause ends in this many nanoseconds.
        case paused(UInt64)
    }

    private let lockFile: StateLock?
    private let stateFile: URL?
    /// The state while the file can't be used (or for a budget with no file).
    private var memoryState = State()
    private let local = NSLock()
    private let pid = PlatformFS.currentProcessID()
    var uptime: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    /// How long to wait for another process holding the file; shortened in tests.
    var lockTimeout: TimeInterval = 10

    static let staleInFlight: UInt64 = 600_000_000_000
    /// The longest pause storage can ask for that is honoured (a larger Retry-After is cut to this).
    static let longestPause: UInt64 = 900_000_000_000
    /// The pause after EAGAIN when storage didn't say how long.
    static let defaultPause: UInt64 = 15_000_000_000

    /// A budget kept in memory only (tests, or storage without a limit).
    init() { lockFile = nil; stateFile = nil }
    /// A budget shared through `directory/<key>.json`, guarded by `directory/<key>.lock`.
    init(directory: URL, key: String) throws {
        try DurableIO.directory(directory)
        let name = Self.fileName(key)
        lockFile = try StateLock(directory.appendingPathComponent(name + ".lock"))
        stateFile = directory.appendingPathComponent(name + ".json")
    }

    /// One budget object per file in a process, so its engines don't contend on the file lock through separate opens.
    private static var shared: [String: ChangeBudget] = [:]
    private static let sharedLock = NSLock()
    static func shared(directory: URL, key: String) -> ChangeBudget {
        let id = directory.standardizedFileURL.path + "/" + fileName(key)
        return sharedLock.withLock {
            if let existing = shared[id] { return existing }
            let made = (try? ChangeBudget(directory: directory, key: key)) ?? ChangeBudget()
            shared[id] = made
            return made
        }
    }
    /// A file name for `key`: its letters, digits, "-" and "_" when that is all it has, otherwise a stable hash.
    static func fileName(_ key: String) -> String {
        let allowed = key.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" || $0 == "_" }
        if allowed, !key.isEmpty, key.utf8.count <= 64 { return key }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return "h" + String(hash, radix: 16)
    }

    /// Runs `body` on the current state under the budget's locks, with stale entries dropped, and saves what it leaves.
    /// When the file lock can't be had in `lockTimeout`, nothing is read or written and `unavailable` answers: the file is
    /// never written without the lock, which would drop other processes' reservations.
    private func update<T>(window: UInt64, unavailable: @autoclosure () -> T, _ body: (inout State, UInt64) -> T) -> T {
        withoutActuallyEscaping(body) { body in
            local.withLock {
                let run = { () -> T in
                    var state = self.load()
                    let now = self.uptime()
                    self.prune(&state, now: now, window: window)
                    let before = state
                    let result = body(&state, now)
                    if state != before { self.save(state) }
                    return result
                }
                guard let lockFile else { return run() }
                var answer: T?
                do { try lockFile.withLock(timeout: lockTimeout) { answer = run() } } catch {}
                return answer ?? unavailable()
            }
        }
    }
    private func load() -> State {
        guard let stateFile else { return memoryState }
        guard let data = try? Data(contentsOf: stateFile), !data.isEmpty else { return memoryState }
        return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
    }
    private func save(_ state: State) {
        memoryState = state
        guard let stateFile, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }
    private func prune(_ state: inout State, now: UInt64, window: UInt64) {
        let me = pid
        state.entries.removeAll { entry in
            if entry.at > now { return true } // From before a restart.
            if !entry.inFlight { return now - entry.at >= window }
            if now - entry.at >= Self.staleInFlight { return true }
            return entry.pid != me && !PlatformFS.isProcessAlive(entry.pid)
        }
        if let until = state.pausedUntil, until <= now || until - now > Self.longestPause { state.pausedUntil = nil }
    }

    /// Reserves `count` changes in the last `window` up to `limit`, unless storage asked to slow down.
    func reserve(_ count: Int, limit: Int, window: UInt64) -> Answer {
        // A busy file: no budget for a moment (a waiting caller asks again).
        update(window: window, unavailable: .wait(100_000_000)) { state, now in
            if let until = state.pausedUntil { return .paused(until - now) }
            let used = state.entries.reduce(0) { $0 + $1.count }
            if used + count <= limit {
                let id = UUID()
                state.entries.append(Entry(id: id, pid: pid, at: now, count: count, inFlight: true))
                return .reserved(id)
            }
            // When enough finished changes leave the window; an in-flight one has to finish first.
            var needed = used + count - limit, releaseAt = now
            for entry in state.entries.filter({ !$0.inFlight }).sorted(by: { $0.at < $1.at }) {
                releaseAt = entry.at &+ window; needed -= entry.count
                if needed <= 0 { break }
            }
            if needed > 0 { return .wait(10_000_000) }
            return .wait(max(1_000_000, releaseAt > now ? releaseAt - now : 0))
        }
    }
    /// Counts `count` changes about to be sent, whatever the budget says, until finished or refunded.
    func begin(_ count: Int, window: UInt64) -> UUID {
        let id = UUID()
        update(window: window, unavailable: ()) { state, now in state.entries.append(Entry(id: id, pid: pid, at: now, count: count, inFlight: true)) }
        return id
    }
    /// Counts `count` changes sent now (a rename, removal or new folder), whatever the budget says.
    func note(_ count: Int, window: UInt64) {
        update(window: window, unavailable: ()) { state, now in state.entries.append(Entry(id: UUID(), pid: pid, at: now, count: count, inFlight: false)) }
    }
    /// The reserved changes went to storage: they count from now for the window.
    func finish(_ id: UUID, count: Int, window: UInt64) {
        update(window: window, unavailable: ()) { state, now in
            if let index = state.entries.firstIndex(where: { $0.id == id }) {
                state.entries[index].at = now; state.entries[index].inFlight = false
            } else {
                state.entries.append(Entry(id: id, pid: pid, at: now, count: count, inFlight: false))
            }
        }
    }
    /// The reserved changes were never sent.
    func refund(_ id: UUID, window: UInt64) {
        update(window: window, unavailable: ()) { state, _ in state.entries.removeAll { $0.id == id } }
    }
    /// Storage asked to slow down: no background upload starts for `nanoseconds` (at most `longestPause`), in any
    /// process on this account. A longer pause already set stays.
    func pause(_ nanoseconds: UInt64, window: UInt64) {
        update(window: window, unavailable: ()) { state, now in
            let until = now &+ min(max(nanoseconds, 1), Self.longestPause)
            state.pausedUntil = max(state.pausedUntil ?? 0, until)
        }
    }
    /// How long uploads stay paused (nil: not paused).
    func pausedFor(window: UInt64) -> UInt64? {
        update(window: window, unavailable: nil) { state, now in state.pausedUntil.map { $0 - now } }
    }
    /// Changes counted in the window; for tests and diagnostics.
    func used(window: UInt64) -> Int {
        update(window: window, unavailable: 0) { state, _ in state.entries.reduce(0) { $0 + $1.count } }
    }
}

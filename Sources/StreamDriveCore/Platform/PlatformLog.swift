import Foundation
#if canImport(os)
import os
#endif
#if os(Windows)
import WinSDK
#endif

/// Thin cross-platform wrapper over Apple's `os.Logger` and `os.OSSignposter`.
/// On macOS it delegates directly to unified logging; on Windows and Linux it writes
/// concise diagnostics without pulling in Apple frameworks.
struct PlatformLogger: Sendable {
    #if canImport(os)
    private let inner: Logger
    #else
    private let subsystem: String
    private let category: String
    #endif

    init(subsystem: String, category: String) {
        #if canImport(os)
        self.inner = Logger(subsystem: subsystem, category: category)
        #else
        self.subsystem = subsystem
        self.category = category
        #endif
    }

    func debug(_ message: String) {
        #if canImport(os)
        inner.debug("\(message, privacy: .public)")
        #else
        #if DEBUG
        emit("DEBUG", message)
        #endif
        #endif
    }

    func notice(_ message: String) {
        #if canImport(os)
        inner.notice("\(message, privacy: .public)")
        #else
        emit("NOTICE", message)
        #endif
    }

    func error(_ message: String) {
        #if canImport(os)
        inner.error("\(message, privacy: .public)")
        #else
        emit("ERROR", message)
        #endif
    }

    #if !canImport(os)
    private func emit(_ level: String, _ message: String) {
        let line = "[\(subsystem)/\(category)] \(level): \(message)\n"
        #if os(Windows)
        let wide = Array(line.utf16) + [0]
        wide.withUnsafeBufferPointer { OutputDebugStringW($0.baseAddress) }
        #endif
        if ProcessInfo.processInfo.environment["PARAAIR_LOG_STDERR"] == "1" {
            FileHandle.standardError.write(Data(line.utf8))
        }
    }
    #endif
}

struct PlatformSignposter: @unchecked Sendable {
    struct IntervalState: @unchecked Sendable {
        #if canImport(os)
        let inner: OSSignpostIntervalState
        #endif
    }

    #if canImport(os)
    private let inner: OSSignposter
    #endif

    init(subsystem: String, category: String) {
        #if canImport(os)
        self.inner = OSSignposter(subsystem: subsystem, category: category)
        #endif
    }

    func beginInterval(_ name: StaticString) -> IntervalState {
        #if canImport(os)
        return IntervalState(inner: inner.beginInterval(name, id: inner.makeSignpostID()))
        #else
        return IntervalState()
        #endif
    }

    func endInterval(_ name: StaticString, _ state: IntervalState) {
        #if canImport(os)
        inner.endInterval(name, state.inner)
        #else
        _ = name
        _ = state
        #endif
    }
}

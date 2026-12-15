import Foundation
#if canImport(os)
import os
#endif
#if os(Windows)
import WinSDK
#endif

/// A log line whose interpolated values are private unless marked public.
///
/// Literal text in the message is always public. `\(value)` is private: the unified log and the Windows debug output
/// show `<private>` in its place. `\(public: value)` is for fixed labels, error numbers, status codes and timings that
/// can never carry a token, key, path or account detail. A plain `String` variable cannot be passed as a message, so
/// a caller cannot log runtime text publicly by accident.
struct PlatformLogMessage: ExpressibleByStringInterpolation, Sendable {
    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var redacted = ""
        fileprivate var privateValues: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            redacted.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ literal: String) {
            redacted += literal
        }

        mutating func appendInterpolation<T>(public value: T) {
            redacted += String(describing: value)
        }

        mutating func appendInterpolation<T>(_ value: T) {
            redacted += "<private>"
            privateValues.append(String(describing: value))
        }
    }

    /// The message with every private value replaced by `<private>`. Safe to write anywhere.
    let redacted: String
    /// The private values in order, for the unified log's private field only.
    let privateValues: [String]

    init(stringLiteral value: String) {
        redacted = value
        privateValues = []
    }

    init(stringInterpolation: StringInterpolation) {
        redacted = stringInterpolation.redacted
        privateValues = stringInterpolation.privateValues
    }
}

/// Thin cross-platform wrapper over Apple's `os.Logger` and `os.OSSignposter`.
/// On macOS it delegates directly to unified logging; on Windows and Linux it writes
/// concise diagnostics without pulling in Apple frameworks. Interpolated values are private by default; see
/// `PlatformLogMessage`.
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

    func debug(_ message: PlatformLogMessage) {
        #if canImport(os)
        if message.privateValues.isEmpty {
            inner.debug("\(message.redacted, privacy: .public)")
        } else {
            inner.debug("\(message.redacted, privacy: .public) \(message.privateValues.joined(separator: " | "), privacy: .private)")
        }
        #else
        #if DEBUG
        emit("DEBUG", message)
        #endif
        #endif
    }

    func notice(_ message: PlatformLogMessage) {
        #if canImport(os)
        if message.privateValues.isEmpty {
            inner.notice("\(message.redacted, privacy: .public)")
        } else {
            inner.notice("\(message.redacted, privacy: .public) \(message.privateValues.joined(separator: " | "), privacy: .private)")
        }
        #else
        emit("NOTICE", message)
        #endif
    }

    func error(_ message: PlatformLogMessage) {
        #if canImport(os)
        if message.privateValues.isEmpty {
            inner.error("\(message.redacted, privacy: .public)")
        } else {
            inner.error("\(message.redacted, privacy: .public) \(message.privateValues.joined(separator: " | "), privacy: .private)")
        }
        #else
        emit("ERROR", message)
        #endif
    }

    #if !canImport(os)
    /// Debug output and stderr are readable by other software on the machine, so only the redacted text goes there.
    private func emit(_ level: String, _ message: PlatformLogMessage) {
        let line = "[\(subsystem)/\(category)] \(level): \(message.redacted)\n"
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

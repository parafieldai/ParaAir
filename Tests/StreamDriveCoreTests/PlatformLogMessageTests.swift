import XCTest
@testable import StreamDriveCore

/// The redacted text is what reaches stderr and the Windows debug output, and the public half of each unified log
/// line, so a plain interpolation must never show its value there. These tests read the message type only; nothing is
/// written to the log.
final class PlatformLogMessageTests: XCTestCase {
    func testDefaultInterpolationIsPrivate() {
        let token = "secret-token-\(UUID().uuidString)"
        let message: PlatformLogMessage = "Sign-in failed for \(token)"
        XCTAssertEqual(message.redacted, "Sign-in failed for <private>")
        XCTAssertFalse(message.redacted.contains(token))
        XCTAssertEqual(message.privateValues, [token])
    }

    func testPublicInterpolationShowsTheValue() {
        let status = 503
        let message: PlatformLogMessage = "Request failed with status \(public: status)"
        XCTAssertEqual(message.redacted, "Request failed with status 503")
        XCTAssertTrue(message.privateValues.isEmpty)
    }

    func testMixedInterpolationKeepsOrderAndRedactsOnlyPrivateValues() {
        let path = "/Users/someone/Drive/report.pdf", code = 5
        let message: PlatformLogMessage = "Upload \(path) ended with error \(public: code) after \(public: "retry")"
        XCTAssertEqual(message.redacted, "Upload <private> ended with error 5 after retry")
        XCTAssertEqual(message.privateValues, [path])
    }

    func testLiteralMessageHasNoPrivateValues() {
        let message: PlatformLogMessage = "Mounted"
        XCTAssertEqual(message.redacted, "Mounted")
        XCTAssertTrue(message.privateValues.isEmpty)
    }
}

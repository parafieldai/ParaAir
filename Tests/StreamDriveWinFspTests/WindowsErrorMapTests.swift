import XCTest
import StreamDriveCore
import StreamDriveWinFsp

final class WindowsErrorMapTests: XCTestCase {
    private func contract(_ name: String) throws -> Any {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/paraair-cloud-v1", isDirectory: true)
        return try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(name)))
    }

    func testNTStatusMapMatchesContractTable() throws {
        let table = try XCTUnwrap(try contract("errors-ntstatus.json") as? [String: Any])
        XCTAssertEqual(table["version"] as? Int, 1)
        let rows = try XCTUnwrap(table["errnoToNtStatus"] as? [String: [String: Any]])
        XCTAssertGreaterThanOrEqual(rows.count, 24)
        for (errnoName, entry) in rows {
            let expected = try XCTUnwrap(entry["value"] as? NSNumber, errnoName).uint32Value
            let actual = try XCTUnwrap(WindowsErrorMap.ntStatus(forErrnoName: errnoName), "Missing mapping for \(errnoName)")
            XCTAssertEqual(actual, expected, "Mismatch for \(errnoName)")
        }
    }

    func testEveryCloudErrorMapsToNonZeroNTStatus() throws {
        let table = try XCTUnwrap(try contract("errors.json") as? [String: Any])
        let ntTable = try XCTUnwrap(try contract("errors-ntstatus.json") as? [String: Any])
        let ntMap = try XCTUnwrap(ntTable["errnoToNtStatus"] as? [String: [String: Any]])
        let rows = try XCTUnwrap(table["errors"] as? [[String: Any]])

        for row in rows {
            let codeName = try XCTUnwrap(row["code"] as? String)
            let errnoName = try XCTUnwrap(row["errno"] as? String)
            let cloudError = try XCTUnwrap(ParaAirCloudErrorCode(rawValue: codeName))
            let expected = try XCTUnwrap(ntMap[errnoName]?["value"] as? NSNumber, errnoName).uint32Value
            XCTAssertEqual(WindowsErrorMap.ntStatus(forCloudError: cloudError), expected, codeName)
        }
    }

    func testWindowsTimeConversionRoundTrips() {
        // 1970-01-01T00:00:00Z -> Windows FILETIME epoch offset.
        XCTAssertEqual(WindowsTime.fromUnixNanoseconds(0), WindowsTime.unixEpochOffsetTicks)
        XCTAssertEqual(WindowsTime.toUnixNanoseconds(WindowsTime.unixEpochOffsetTicks), 0)

        // 2026-11-29T00:00:00Z with 100ns precision.
        let ns: Int64 = 1_795_910_400_123_456_700
        let ft = WindowsTime.fromUnixNanoseconds(ns)
        XCTAssertEqual(WindowsTime.toUnixNanoseconds(ft), ns)

        // WinFsp SetBasicInfo "do not change" sentinels return nil.
        XCTAssertNil(WindowsTime.toUnixNanoseconds(0))
        XCTAssertNil(WindowsTime.toUnixNanoseconds(UInt64.max))
    }
}

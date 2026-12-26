import Foundation
import XCTest
@testable import Silo

/// Dates in server responses. Some are stored and later compared with a fresh
/// read of the same row (`OfflineTrackPrefs`), so the decoder has to keep
/// returning exactly what `ISO8601DateFormatter` returns, to the bit.
final class ResponseDateDecodingTests: XCTestCase {
    private struct Row: Decodable { let updatedAt: Date }

    private func decode(_ raw: String) throws -> Date {
        let body = try JSONEncoder().encode(["updated_at": raw])
        return try HTTPClient.makeJSONDecoder().decode(Row.self, from: body).updatedAt
    }

    private func formatted(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }

    func testDatesMatchTheSystemFormatterExactly() throws {
        var values = [
            // The server's own form, and fractions of other lengths.
            "2026-04-13T04:46:42.211Z", "2026-04-13T04:46:42Z", "2026-04-13T04:46:42.5Z",
            "2026-04-13T04:46:42.05Z", "2026-04-13T04:46:42.211973Z", "2026-04-13T04:46:42.999999999Z",
            // Offsets and case.
            "2026-04-13T04:46:42.211+05:30", "2026-04-13T04:46:42-0530", "2026-04-13T04:46:42.211z",
            // The ends of the range, and a server's zero time.
            "1970-01-01T00:00:00Z", "1969-12-31T23:59:59.999Z", "0001-01-01T00:00:00Z", "9999-12-31T23:59:59.999Z",
        ]
        // Month lengths and leap years, 2100 included.
        for year in [1970, 2000, 2024, 2026, 2100] {
            for month in 1...12 {
                for day in [1, 28, 29, 30, 31] {
                    values.append(String(format: "%04d-%02d-%02dT23:59:59.999Z", year, month, day))
                }
            }
        }
        for value in values {
            let expected = try XCTUnwrap(formatted(value), value)
            XCTAssertEqual(try decode(value).timeIntervalSinceReferenceDate,
                           expected.timeIntervalSinceReferenceDate, value)
        }
    }

    func testMalformedDatesAreRefused() {
        for value in ["", "soon", "2026-04-13", "2026-04-13T04:46:42", "2026-13-01T00:00:00Z", "2026-01-32T00:00:00Z",
                      "2026-04-13T25:00:00Z", "2026-04-13T04:60:00Z", "2026-04-13T04:46:42.Z", "2026-04-13T04:46:42.2x1Z"] {
            XCTAssertThrowsError(try decode(value), value) { error in
                guard case DecodingError.dataCorrupted(let context) = error else {
                    return XCTFail("\(value): \(error)")
                }
                XCTAssertEqual(context.codingPath.map(\.stringValue), ["updatedAt"], value)
            }
        }
    }
}

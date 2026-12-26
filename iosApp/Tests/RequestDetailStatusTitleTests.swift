import XCTest
@testable import Silo

/// The request detail page's status line for a request record: a failed
/// request must not read as declined, and it names its own reason.
final class RequestDetailStatusTitleTests: XCTestCase {
    private func record(outcome: RequestOutcome, state: RequestUserState?, lastError: String?) -> MediaRequest {
        let date = Date(timeIntervalSince1970: 0)
        return MediaRequest(
            id: "request-1", mediaType: .movie, tmdbId: 949, title: "Heat", year: 1995,
            overview: nil, posterPath: nil, backdropPath: nil,
            status: .queued, outcome: outcome, state: state, targets: nil,
            libraryContentId: nil, lastError: lastError,
            createdAt: date, updatedAt: date, completedAt: nil
        )
    }

    func testRecordsKeepTheirOwnReasonAndKind() {
        // Servers without `state` decide from `outcome`.
        XCTAssertEqual(
            RequestDisplayState(record: record(outcome: .declined, state: nil, lastError: "no space")),
            .needsAttention(.declined, reason: "no space")
        )
        XCTAssertEqual(
            RequestDisplayState(record: record(outcome: .failed, state: nil, lastError: "grab failed")),
            .needsAttention(.failed, reason: "grab failed")
        )
        let failed = RequestDisplayState(record: record(outcome: .failed, state: .failed, lastError: "grab failed"))
        XCTAssertEqual(failed, .needsAttention(.failed, reason: "grab failed"))
        // The status line appends the reason to the kind.
        XCTAssertEqual(failed.detailTitle, "Request failed · Grab failed")
    }
}

import XCTest
@testable import Silo

final class RequestErrorCopyTests: XCTestCase {
    func testUnknownTokenHumanizes() {
        // A newly-added server reason must never render as a raw token or
        // a blank chip.
        XCTAssertEqual(RequestErrorCopy.message(forToken: "waiting_for_release"), "Waiting For Release")
        XCTAssertEqual(RequestErrorCopy.message(forToken: "some-dash-reason"), "Some Dash Reason")
    }

    /// An admin's `last_error` is a sentence and can name a server.
    func testASentenceKeepsItsPunctuation() {
        XCTAssertEqual(
            RequestErrorCopy.message(forToken: "radarr-4k: not bound to a plugin; re-save it in admin"),
            "Radarr-4k: not bound to a plugin; re-save it in admin"
        )
    }

    func testBlankTokenIsNil() {
        XCTAssertNil(RequestErrorCopy.message(forToken: nil))
        XCTAssertNil(RequestErrorCopy.message(forToken: ""))
    }

    func testNonHTTPErrorFallsBackToErrorState() {
        struct Boom: Error {}
        XCTAssertFalse(RequestErrorCopy.message(for: Boom()).isEmpty)
    }
}

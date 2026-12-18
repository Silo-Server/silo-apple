#if os(tvOS)
@testable import Silo
import XCTest

/// Where focus starts on the Apple TV playback error card.
final class TVPlayerErrorCardFocusTests: XCTestCase {
    /// A Retry that only plays again is what a viewer most likely wants.
    func testRetryTakesFocusWhenItOnlyPlaysAgain() {
        XCTAssertEqual(TVPlayerErrorCard.initialFocus(offersRetry: true, retryChangesASetting: false), .retry)
    }

    /// Switch to Automatic changes the device's Connection path. The card
    /// can appear under a press meant for the title that was loading, so
    /// that press lands on Go Back.
    func testGoBackTakesFocusWhenRetryWouldChangeASetting() {
        XCTAssertEqual(TVPlayerErrorCard.initialFocus(offersRetry: true, retryChangesASetting: true), .goBack)
    }

    func testGoBackTakesFocusWhenThereIsNoRetry() {
        XCTAssertEqual(TVPlayerErrorCard.initialFocus(offersRetry: false, retryChangesASetting: false), .goBack)
        XCTAssertEqual(TVPlayerErrorCard.initialFocus(offersRetry: false, retryChangesASetting: true), .goBack)
    }
}
#endif

#if os(iOS)
@testable import Silo
import SwiftUI
import XCTest

/// Change Account hides the floating tab bar where it would cover the list:
/// over the app at a compact width. A regular-width iPad keeps its top tabs
/// and sidebar, and before a profile opens there is no tab bar.
final class ChangeAccountTabBarTests: XCTestCase {
    func testHidesTheBottomBarOnlyOverTheAppAtACompactWidth() {
        XCTAssertTrue(ChangeAccountView.hidesTabBar(overMarqueeBackdrop: false, horizontalSizeClass: .compact))
        XCTAssertFalse(ChangeAccountView.hidesTabBar(overMarqueeBackdrop: false, horizontalSizeClass: .regular))
        XCTAssertFalse(ChangeAccountView.hidesTabBar(overMarqueeBackdrop: true, horizontalSizeClass: .compact))
        XCTAssertFalse(ChangeAccountView.hidesTabBar(overMarqueeBackdrop: false, horizontalSizeClass: nil))
    }
}
#endif

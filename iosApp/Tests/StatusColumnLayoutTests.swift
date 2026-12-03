#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// The iPhone Duo's folded screen is 466 x 678pt with the time and connection
/// status in an 84pt column down its right side.
final class StatusColumnLayoutTests: XCTestCase {
    func testFoldedDuoScreenGetsTheColumn() throws {
        let layout = try XCTUnwrap(StatusColumnLayout(
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84)
        ))
        XCTAssertEqual(layout.edge, .trailing)
        XCTAssertEqual(layout.width, 84)
    }

    /// A detail page showing its navigation bar in the column gains a small
    /// top inset; it still sits beside the column.
    func testPageWithANavigationBarStillGetsTheColumn() throws {
        let layout = try XCTUnwrap(StatusColumnLayout(
            safeArea: EdgeInsets(top: 16, leading: 0, bottom: 0, trailing: 76)
        ))
        XCTAssertEqual(layout.edge, .trailing)
        XCTAssertEqual(layout.width, 76)
    }

    /// Right-to-left layouts report the same physical column as leading.
    func testRightToLeftReportsTheColumnAsLeading() throws {
        let layout = try XCTUnwrap(StatusColumnLayout(
            safeArea: EdgeInsets(top: 0, leading: 84, bottom: 34, trailing: 0)
        ))
        XCTAssertEqual(layout.edge, .leading)
    }

    /// Portrait phones and iPads inset neither side, and landscape phones
    /// inset both; all keep the bottom tab bar.
    func testOtherWindowsKeepTheTabBar() {
        let windows = [
            EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0),
            EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62),
            EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0),
            EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
        ]
        for safeArea in windows {
            XCTAssertNil(StatusColumnLayout(safeArea: safeArea), "\(safeArea)")
        }
    }

    func testFiveDestinationsAllFit() {
        let split = StatusColumnLayout.split(Array(1...5))
        XCTAssertEqual(split.primary, [1, 2, 3, 4, 5])
        XCTAssertEqual(split.overflow, [])
    }

    /// Past five, the fifth slot becomes More, as in the system tab bar.
    func testExtraDestinationsMoveBehindMore() {
        let split = StatusColumnLayout.split(Array(1...9))
        XCTAssertEqual(split.primary, [1, 2, 3, 4])
        XCTAssertEqual(split.overflow, [5, 6, 7, 8, 9])
    }

    /// Horizontal rails bleed underneath the status column while expanding the
    /// column-side scroll margin by the column width so trailing cards remain
    /// reachable clear of the glass pill.
    func testRailBleedMarginsExpandColumnSide() throws {
        let trailing = try XCTUnwrap(StatusColumnLayout(
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84)
        ))
        let trailingMargins = trailing.railContentMargins(gutter: 16)
        XCTAssertEqual(trailingMargins.leading, 16)
        XCTAssertEqual(trailingMargins.trailing, 100)

        let leading = try XCTUnwrap(StatusColumnLayout(
            safeArea: EdgeInsets(top: 0, leading: 84, bottom: 34, trailing: 0)
        ))
        let leadingMargins = leading.railContentMargins(gutter: 16)
        XCTAssertEqual(leadingMargins.leading, 100)
        XCTAssertEqual(leadingMargins.trailing, 16)
    }

    /// On the 678pt folded iPhone Duo cover screen, an active Dynamic Island
    /// Live Activity pushes the clock, battery, Wi-Fi, and signal indicators
    /// down to ~232pt (and taller with stacked Live Activities). The bottom-
    /// anchored destinations pill must leave generous breathing room below
    /// `systemStatusClearanceTop`.
    func testStatusColumnBarClearsActiveLiveActivityOnFoldedDuo() {
        let foldedHeight: CGFloat = 678
        let destinationsTop = foldedHeight - StatusColumnBar.maxOccupiedBottomHeight
        XCTAssertEqual(StatusColumnBar.maxOccupiedBottomHeight, 284)
        XCTAssertEqual(destinationsTop, 394)
        XCTAssertGreaterThanOrEqual(destinationsTop - StatusColumnBar.systemStatusClearanceTop, 100)
    }

    /// The audiobook player's folded status-column controls (Minimize/Stop)
    /// are bottom-anchored so playing an audiobook — which activates a Now
    /// Playing Live Activity — never collides with the status indicators.
    func testFoldedAudioPlayerControlsClearActiveLiveActivity() {
        let foldedSheetHeight: CGFloat = 640
        let controlsTop = foldedSheetHeight - AudioFullPlayerLayout.foldedControlsOccupiedBottomHeight
        XCTAssertEqual(AudioFullPlayerLayout.foldedControlsOccupiedBottomHeight, 126)
        XCTAssertGreaterThan(controlsTop, StatusColumnBar.systemStatusClearanceTop + 200)
    }

    /// Presented sheets must stay inset beside the status column while their
    /// top is inside the Live Activity + status region, and only widen once
    /// they sit below `systemStatusClearanceTop` (e.g. a `.medium` detent).
    func testSheetWidthDoesNotWidenBehindLiveActivity() {
        XCTAssertFalse(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 24))
        XCTAssertFalse(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 168))
        XCTAssertFalse(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 232))
        XCTAssertFalse(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 289))
        XCTAssertTrue(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 290))
        XCTAssertTrue(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 339))
        XCTAssertFalse(StatusColumnBar.sheetClearsSystemStatus(windowTopInset: 59, sheetTop: 339))
    }
}
#endif

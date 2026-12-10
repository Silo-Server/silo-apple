#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// Side safe-area detection and active-fold geometry on iPhone Duo.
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
    /// inset both; none report a single-side status column.
    func testOtherWindowsReportNoSingleSideColumn() {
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

    /// The audiobook player's folded status-column controls (Minimize/Stop)
    /// are bottom-anchored so playing an audiobook — which activates a Now
    /// Playing Live Activity — never collides with the status indicators.
    func testFoldedAudioPlayerControlsClearActiveLiveActivity() {
        let foldedSheetHeight: CGFloat = 640
        let controlsTop = foldedSheetHeight - AudioFullPlayerLayout.foldedControlsOccupiedBottomHeight
        XCTAssertEqual(AudioFullPlayerLayout.foldedControlsOccupiedBottomHeight, 126)
        XCTAssertGreaterThan(controlsTop, StatusColumnLayout.systemStatusClearanceTop + 200)
    }

    /// Presented sheets must stay inset beside the status column while their
    /// top is inside the Live Activity + status region, and only widen once
    /// they sit below `systemStatusClearanceTop` (e.g. a `.medium` detent).
    func testSheetWidthDoesNotWidenBehindLiveActivity() {
        XCTAssertFalse(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 24))
        XCTAssertFalse(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 168))
        XCTAssertFalse(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 232))
        XCTAssertFalse(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 289))
        XCTAssertTrue(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 290))
        XCTAssertTrue(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 0, sheetTop: 339))
        XCTAssertFalse(StatusColumnLayout.sheetClearsSystemStatus(windowTopInset: 59, sheetTop: 339))
    }

    /// Book posture (centered 951 x 669 half-open and off-center vertical folds)
    /// keeps the split detail sidebar and content pane strictly clear of the
    /// active hinge.
    func testActiveFoldDivisionBookClearance() throws {
        let margin = PhoneDetailHeroLayout.splitSidebarMargin
        let cases: [(name: String, container: CGSize, foldFrame: CGRect)] = [
            ("centered Duo Book", CGSize(width: 951, height: 669), CGRect(x: 455.5, y: 0, width: 40, height: 669)),
            ("off-center vertical fold", CGSize(width: 800, height: 600), CGRect(x: 250, y: 0, width: 40, height: 600)),
        ]
        for entry in cases {
            let bookFold = try XCTUnwrap(ActiveFoldDivision(
                containerSize: entry.container,
                foldFrame: entry.foldFrame,
                isActive: true
            ), entry.name)
            XCTAssertEqual(bookFold.orientation, .vertical, entry.name)

            let defaultWidth = PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: entry.container.width)
            let sidebarWidth = bookFold.bookSidebarWidth(defaultWidth: defaultWidth, margin: margin)
            let foldGap = bookFold.bookFoldGap(sidebarWidth: sidebarWidth, margin: margin)

            XCTAssertGreaterThan(sidebarWidth, 0, entry.name)
            XCTAssertLessThanOrEqual(
                sidebarWidth + margin * 2,
                bookFold.frame.minX - ActiveFoldDivision.clearance,
                entry.name
            )
            XCTAssertGreaterThanOrEqual(
                sidebarWidth + margin * 2 + foldGap,
                bookFold.frame.maxX + ActiveFoldDivision.clearance,
                entry.name
            )
        }
    }

    /// Tabletop posture (669 x 951 half-open, horizontal crease) detects a
    /// horizontal fold, while inactive (flat 180-degree) folds report nil.
    func testActiveFoldDivisionTabletopAndFlat() throws {
        let tabletop = try XCTUnwrap(ActiveFoldDivision(
            containerSize: CGSize(width: 669, height: 951),
            foldFrame: CGRect(x: 0, y: 455.5, width: 669, height: 40),
            isActive: true
        ))
        XCTAssertEqual(tabletop.orientation, .horizontal)

        // Flat (inactive) division at the exact same window dimensions returns nil.
        XCTAssertNil(ActiveFoldDivision(
            containerSize: CGSize(width: 669, height: 951),
            foldFrame: CGRect(x: 0, y: 455.5, width: 669, height: 40),
            isActive: false
        ))
    }

    func testRootToolbarMergesProfileOnVerticalBarsAndPrioritizesIdleRemoteForOverflow() {
        // Horizontal bars (regular iPhone, Open Duo Portrait, iPad) keep the
        // fixed spacer before Profile; vertical Duo rails merge Profile into
        // the top glass pill so spacing is uniform and vertical space is saved.
        XCTAssertTrue(SiloRootToolbarLayout.separatesProfileWithSpacer(verticalToolbarEdge: nil))
        XCTAssertFalse(SiloRootToolbarLayout.separatesProfileWithSpacer(verticalToolbarEdge: .trailing))
        XCTAssertFalse(SiloRootToolbarLayout.separatesProfileWithSpacer(verticalToolbarEdge: .leading))

        // Idle Remote yields first if a Live Activity compresses the rail;
        // an actively engaged TV session promotes to standard priority.
        XCTAssertEqual(SiloRootToolbarLayout.remoteVisibilityPriority(isRemoteEngaged: false), .low)
        XCTAssertEqual(SiloRootToolbarLayout.remoteVisibilityPriority(isRemoteEngaged: true), .standard)
    }
}
#endif

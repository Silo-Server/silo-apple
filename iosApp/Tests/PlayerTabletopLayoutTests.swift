#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// The iPhone Duo's open display in portrait is 669 x 951pt; half-folded, its
/// fold runs across the middle.
final class PlayerTabletopLayoutTests: XCTestCase {
    private let portrait = CGRect(x: 0, y: 0, width: 669, height: 951)
    private let fold = CGRect(x: 0, y: 470, width: 669, height: 11)

    func testFoldAcrossTheScreenSplitsVideoAboveControls() throws {
        let layout = try XCTUnwrap(PlayerTabletopLayout(bounds: portrait, fold: fold, isActive: true))
        XCTAssertEqual(layout.videoMaxY, fold.minY - PlayerTabletopLayout.foldClearance)
        XCTAssertEqual(layout.controlsMinY, fold.maxY + PlayerTabletopLayout.foldClearance)
    }

    /// A flexible display can report its crease with no height; the panes
    /// still stay clear of it.
    func testZeroHeightFoldKeepsClearance() throws {
        let crease = CGRect(x: 0, y: 475, width: 669, height: 0)
        let layout = try XCTUnwrap(PlayerTabletopLayout(bounds: portrait, fold: crease, isActive: true))
        XCTAssertLessThan(layout.videoMaxY, crease.minY)
        XCTAssertGreaterThan(layout.controlsMinY, crease.maxY)
    }

    /// Flat open, or held as a book with the fold down the middle, the player
    /// keeps its full-screen layout.
    func testFlatOrBookPostureKeepsFullScreen() {
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: fold, isActive: false))
        let landscape = CGRect(x: 0, y: 0, width: 951, height: 669)
        let bookFold = CGRect(x: 470, y: 0, width: 11, height: 669)
        XCTAssertNil(PlayerTabletopLayout(bounds: landscape, fold: bookFold, isActive: true))
    }

    /// A fold near an edge, or one that only crosses part of the player,
    /// leaves no useful pane on one side.
    func testFoldWithoutRoomForBothPanesKeepsFullScreen() {
        let nearTop = CGRect(x: 0, y: 120, width: 669, height: 11)
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: nearTop, isActive: true))
        let partial = CGRect(x: 200, y: 470, width: 469, height: 11)
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: partial, isActive: true))
    }

    func testAudioFullPlayerLayoutModes() {
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 669, height: 951),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: true
            ),
            .tabletop
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 466, height: 678),
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular,
                hasStatusColumn: true,
                hasTabletop: false
            ),
            .foldedStatusColumn
        )
        // Open Duo landscape reports a trailing status column on iOS 27.2 as
        // well, yet must still pick the two-pane split player over folded mode.
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 951, height: 669),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: true,
                hasTabletop: false
            ),
            .splitLandscape
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 669, height: 951),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .portrait
        )
    }

    func testVideoPlayerInspectorDrawerSelection() {
        XCTAssertTrue(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 951, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            isTabletop: false
        ))
        XCTAssertFalse(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            isTabletop: true
        ))
        XCTAssertFalse(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 852, height: 393),
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact,
            isTabletop: false
        ))
    }

    func testSearchMasterDetailSplitSelection() {
        // Open Duo landscape beside the open sidebar (~693 x 669) and collapsed (951 x 669).
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 693, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 951, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        // Open Duo portrait (669 x 951) and folded cover screen (382 x 678) stay single-column.
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 382, height: 678),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
    }
}
#endif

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

    /// A full screen player hides the status bar. SwiftUI then reports no side
    /// inset on the open Duo, but its window does, and touches there are lost.
    func testWindowKeepsTheColumnWhileTheStatusBarIsHidden() throws {
        let right = UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84)
        let left = UIEdgeInsets(top: 0, left: 84, bottom: 34, right: 0)
        XCTAssertEqual(StatusColumnLayout(window: right, direction: .leftToRight)?.edge, .trailing)
        XCTAssertEqual(StatusColumnLayout(window: right, direction: .rightToLeft)?.edge, .leading)
        XCTAssertEqual(StatusColumnLayout(window: left, direction: .leftToRight)?.edge, .leading)
        XCTAssertNil(StatusColumnLayout(
            window: UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62), direction: .leftToRight
        ), "an ordinary phone held sideways")
    }

    /// "Done" above the channel list lay in the Duo's rounded corner. The
    /// numbers are what iOS 27.2 reports for the corner and the safe area.
    func testChannelListHeaderClearsTheCorner() {
        // Folded sideways, camera on the far side: nothing but the corner.
        XCTAssertEqual(StatusColumnLayout.cornerBeyondSafeArea(59, safeArea: 0), 59)
        // Open sideways with the status shown: the column is the safe area.
        XCTAssertEqual(StatusColumnLayout.cornerBeyondSafeArea(84, safeArea: 84), 0)
        // Folded sideways, camera on the list's side.
        XCTAssertEqual(StatusColumnLayout.cornerBeyondSafeArea(0, safeArea: 84), 0)
    }

    /// The live player's column holds the whole set of buttons below the status
    /// (folded) or the picture (open). When a Live Activity takes that room,
    /// filter and search return to their row above the list.
    func testLivePlayerColumnHoldsBrowsingOnlyWhereItFits() {
        XCTAssertTrue(LiveTVSideLayout.holdsBrowsing(icons: 5, top: 174, windowHeight: 678), "folded")
        XCTAssertTrue(LiveTVSideLayout.holdsBrowsing(icons: 5, top: 376, windowHeight: 869), "open upright")
        XCTAssertFalse(LiveTVSideLayout.holdsBrowsing(icons: 4, top: 290, windowHeight: 678), "folded with a Live Activity")
    }

    /// While the live player's controls show, captions touch neither the bars
    /// at the bottom nor the buttons in the middle.
    func testCaptionsClearTheLivePlayersControls() {
        for window in [CGFloat(466), 669] {
            let bars: CGFloat = 182
            let captionBottom = window - LiveTVSideLayout.captionObstruction(barsHeight: bars, windowHeight: window)
            let buttons = (window / 2 - 32)...(window / 2 + 32)
            XCTAssertLessThanOrEqual(captionBottom, window - bars, "\(window)")
            XCTAssertTrue(captionBottom <= buttons.lowerBound || captionBottom - 72 >= buttons.upperBound, "\(window)")
        }
    }

    /// The audiobook player's folded status-column controls (Minimize/Stop)
    /// are bottom-anchored so playing an audiobook — which activates a Now
    /// Playing Live Activity — never collides with the status indicators.
    func testFoldedAudioPlayerControlsClearActiveLiveActivity() {
        typealias Layout = AudioFullPlayerLayout
        let foldedSheetHeight: CGFloat = 640
        let controlsHeight = Layout.foldedControlsButtonSize * 2 + Layout.foldedControlsSpacing
            + Layout.foldedControlsVerticalPadding * 2 + StatusColumnLayout.bottomMargin
        XCTAssertGreaterThan(foldedSheetHeight - controlsHeight, StatusColumnLayout.systemStatusClearanceTop + 200)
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

    /// With the hinge on top the cover display's camera is bottom right, in
    /// either reading direction; turned the other way it is top left.
    func testLandscapeCameraIsAtTheBottomOnlyWithTheHingeOnTop() throws {
        let trailing = try XCTUnwrap(StatusColumnLayout(safeArea: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84)))
        let leading = try XCTUnwrap(StatusColumnLayout(safeArea: EdgeInsets(top: 0, leading: 84, bottom: 34, trailing: 0)))
        XCTAssertTrue(trailing.hasCameraAtBottom(in: .leftToRight))
        XCTAssertFalse(leading.hasCameraAtBottom(in: .leftToRight))
        XCTAssertTrue(leading.hasCameraAtBottom(in: .rightToLeft))
        XCTAssertFalse(trailing.hasCameraAtBottom(in: .rightToLeft))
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

    func testMarqueeDisplayCenteringOnOpenDuoLandscapeAndCompactPoses() {
        // Open iPhone Duo landscape (951pt wide, 96pt trailing vertical bar,
        // 855pt safe width): shift by +48pt so the 440pt column sits at the
        // physical center (475.5pt) rather than shifted left.
        let openLandscapeShift = MarqueeDisplayCentering.horizontalShift(
            safeWidth: 855,
            leadingInset: 0,
            trailingInset: 96,
            maxContentWidth: 440,
            horizontalPadding: 24,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(openLandscapeShift, 48, accuracy: 0.5)

        // Mirrored / leading vertical bar shifts the opposite direction.
        let leadingBarShift = MarqueeDisplayCentering.horizontalShift(
            safeWidth: 855,
            leadingInset: 96,
            trailingInset: 0,
            maxContentWidth: 440,
            horizontalPadding: 24,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(leadingBarShift, -48, accuracy: 0.5)

        // Narrow regular window clamps the shift so content never enters the bar.
        let clampedShift = MarqueeDisplayCentering.horizontalShift(
            safeWidth: 520,
            leadingInset: 0,
            trailingInset: 96,
            maxContentWidth: 440,
            horizontalPadding: 24,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(clampedShift, 16, accuracy: 0.5)

        // Folded Duo (compact width) and symmetric screens keep zero shift.
        XCTAssertEqual(
            MarqueeDisplayCentering.horizontalShift(
                safeWidth: 394,
                leadingInset: 0,
                trailingInset: 72,
                maxContentWidth: 440,
                horizontalPadding: 24,
                horizontalSizeClass: .compact
            ),
            0
        )
        XCTAssertEqual(
            MarqueeDisplayCentering.horizontalShift(
                safeWidth: 669,
                leadingInset: 0,
                trailingInset: 0,
                maxContentWidth: 440,
                horizontalPadding: 24,
                horizontalSizeClass: .regular
            ),
            0
        )

        // Vertical centering applies only on regular widths while no keyboard is up.
        XCTAssertTrue(MarqueeDisplayCentering.centersVertically(horizontalSizeClass: .regular, keyboardInset: 0))
        XCTAssertFalse(MarqueeDisplayCentering.centersVertically(horizontalSizeClass: .regular, keyboardInset: 310))
        XCTAssertFalse(MarqueeDisplayCentering.centersVertically(horizontalSizeClass: .compact, keyboardInset: 0))

        // Floating top chrome clears corner radii when the status bar moves to the side.
        XCTAssertEqual(MarqueeDisplayCentering.floatingTopPadding(topSafeArea: 0), 18)
        XCTAssertEqual(MarqueeDisplayCentering.floatingTopPadding(topSafeArea: 59), 6)

        // Idle scroll anchor starts at the top so tall forms keep their headline
        // visible; keyboard-up switches to the bottom to keep the primary action visible.
        XCTAssertEqual(MarqueeDisplayCentering.scrollAnchor(keyboardInset: 0), .top)
        XCTAssertEqual(MarqueeDisplayCentering.scrollAnchor(keyboardInset: 310), .bottom)
    }

    func testMarqueeKeyboardTrackingIgnoresMismatchedRotationUpdatesAndResyncs() {
        var tracker = MarqueeKeyboardTracking()

        // Idle Open Duo portrait (669×855): zero keyboard overlap.
        XCTAssertEqual(
            tracker.update(fullSize: CGSize(width: 669, height: 855), roomSize: CGSize(width: 669, height: 855)),
            .none
        )

        // Rotating Portrait -> Landscape with no keyboard updates roomSize first;
        // mismatched widths must NOT spike keyboardInset.
        XCTAssertEqual(tracker.update(roomSize: CGSize(width: 867, height: 669)), .none)
        XCTAssertEqual(tracker.inset, 0)
        XCTAssertEqual(tracker.update(fullSize: CGSize(width: 867, height: 669)), .cancelCollapse)
        XCTAssertEqual(tracker.inset, 0)

        // Keyboard opens in Landscape (339pt overlap).
        XCTAssertEqual(
            tracker.update(roomSize: CGSize(width: 867, height: 330)),
            .setInset(339, animated: true)
        )
        // Secure field slightly shrinks keyboard (295pt overlap) -> keep room without jitter.
        XCTAssertEqual(tracker.update(roomSize: CGSize(width: 867, height: 374)), .cancelCollapse)
        XCTAssertEqual(tracker.inset, 339)

        // Rotating Landscape -> Portrait while keyboard is up updates fullSize first;
        // mismatched widths must NOT spike to 855 - 374 = 481, and once roomSize
        // catches up the inset resyncs to the true portrait keyboard height (361pt).
        XCTAssertEqual(tracker.update(fullSize: CGSize(width: 669, height: 855)), .none)
        XCTAssertEqual(tracker.inset, 339)
        XCTAssertEqual(
            tracker.update(roomSize: CGSize(width: 669, height: 494)),
            .setInset(361, animated: false)
        )
        XCTAssertEqual(tracker.inset, 361)

        // Rotating Portrait -> Landscape while keyboard is up shrinks inset back to 339pt.
        XCTAssertEqual(tracker.update(roomSize: CGSize(width: 867, height: 330)), .none)
        XCTAssertEqual(
            tracker.update(fullSize: CGSize(width: 867, height: 669)),
            .setInset(339, animated: false)
        )
        XCTAssertEqual(tracker.inset, 339)

        // Dismissing keyboard schedules collapse.
        XCTAssertEqual(tracker.update(roomSize: CGSize(width: 867, height: 669)), .scheduleCollapse)
        tracker.commitCollapse()
        XCTAssertEqual(tracker.inset, 0)
    }

    func testSettingsBalancedMarginsCenterOnOpenDuoDisplay() {
        // Open Duo landscape (951pt display = 867pt safe + 84pt trailing bar):
        // SwiftUI List measures `.contentMargins` from the full display edges,
        // so symmetric 225pt margins put the 500pt column at [225, 726]
        // (physical center 475.5pt) and 141pt clear of the trailing bar.
        let margins = SettingsColumnLayout.balancedMargins(
            pageWidth: 867,
            leadingInset: 0,
            trailingInset: 84,
            isLandscape: true
        )
        XCTAssertEqual(margins.leading, 225)
        XCTAssertEqual(margins.trailing, 225)

        // Narrow regular window with an 84pt trailing bar clamps the trailing
        // margin so the list stays at least 20pt clear of the vertical bar.
        let clamped = SettingsColumnLayout.balancedMargins(
            pageWidth: 500,
            leadingInset: 0,
            trailingInset: 84,
            isLandscape: true
        )
        XCTAssertEqual(clamped.leading, 42)
        XCTAssertEqual(clamped.trailing, 104)

        let symmetric = SettingsColumnLayout.balancedMargins(
            pageWidth: 669,
            leadingInset: 0,
            trailingInset: 0,
            isLandscape: false
        )
        XCTAssertEqual(symmetric.leading, 54)
        XCTAssertEqual(symmetric.trailing, 54)
    }

    func testPhoneDetailSplitChromeMetricsMatchTabletopAndBookFolds() {
        // Flat wide page uses standard split sidebar chrome.
        let flat = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: CGSize(width: 951, height: 669),
            verticalSizeClass: .regular,
            activeFold: nil
        )
        XCTAssertTrue(flat.isSplitSidebar)
        XCTAssertEqual(
            flat.sidebarWidth,
            PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: 951)
        )

        // Active horizontal fold (tabletop) disables split sidebar chrome even
        // when the overall container size would otherwise split.
        let tabletopFold = ActiveFoldDivision(
            containerSize: CGSize(width: 951, height: 669),
            foldFrame: CGRect(x: 0, y: 315, width: 951, height: 40),
            isActive: true
        )
        XCTAssertNotNil(tabletopFold)
        let tabletop = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: CGSize(width: 951, height: 669),
            verticalSizeClass: .regular,
            activeFold: tabletopFold
        )
        XCTAssertFalse(tabletop.isSplitSidebar)
        XCTAssertEqual(tabletop.sidebarWidth, 0)

        // Active vertical fold (book) shrinks the sidebar width and passes the
        // exact same narrowed width to the top button row so Remote stays inside.
        let bookFold = ActiveFoldDivision(
            containerSize: CGSize(width: 800, height: 600),
            foldFrame: CGRect(x: 250, y: 0, width: 40, height: 600),
            isActive: true
        )
        XCTAssertNotNil(bookFold)
        let book = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: CGSize(width: 800, height: 600),
            verticalSizeClass: .regular,
            activeFold: bookFold
        )
        XCTAssertTrue(book.isSplitSidebar)
        XCTAssertEqual(book.sidebarWidth, 210)
    }

    func testCappedIdealWidthLayoutCapsNaturalWidthWithoutCollapsing() {
        // Long titles cap at maxWidth while shorter titles preserve their full
        // natural width without collapsing under narrow UIKit navigation-bar probes.
        XCTAssertEqual(
            CappedIdealWidthLayout.resolvedWidth(naturalWidth: 260, maxWidth: 184),
            184
        )
        XCTAssertEqual(
            CappedIdealWidthLayout.resolvedWidth(naturalWidth: 110, maxWidth: 184),
            110
        )
        XCTAssertEqual(
            CappedIdealWidthLayout.resolvedWidth(naturalWidth: 260, maxWidth: 320),
            260
        )
        XCTAssertEqual(
            CappedIdealWidthLayout.resolvedWidth(naturalWidth: 420, maxWidth: 320),
            320
        )
    }

    @MainActor
    func testResponseCacheInvalidationTokenAdvancesOnExactAndPrefixInvalidations() {
        let cache = ResponseCache.shared
        let key = "test.invalidationToken.series.\(UUID().uuidString)"
        let initial = cache.invalidationToken(for: key)
        XCTAssertFalse(cache.wasInvalidated(key, after: initial))

        cache.remove(key)
        let afterExact = cache.invalidationToken(for: key)
        XCTAssertGreaterThan(afterExact, initial)
        XCTAssertTrue(cache.wasInvalidated(key, after: initial))
        XCTAssertFalse(cache.wasInvalidated(key, after: afterExact))

        cache.removeAll(withPrefix: "test.invalidationToken.")
        let afterPrefix = cache.invalidationToken(for: key)
        XCTAssertGreaterThan(afterPrefix, afterExact)
        XCTAssertTrue(cache.wasInvalidated(key, after: afterExact))
        XCTAssertFalse(cache.wasInvalidated(key, after: afterPrefix))
    }
}
#endif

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

        // Regular iPhones (portrait and landscape, including Pro Max landscape)
        // keep the bottom PageDock instead of moving section menus into the top bar.
        XCTAssertFalse(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: nil,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        XCTAssertFalse(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: nil,
            horizontalSizeClass: .compact,
            verticalSizeClass: .compact
        ))
        XCTAssertFalse(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: nil,
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact
        ))

        // Every iPhone Duo pose uses the native dynamic toolbar menus:
        // Folded Duo (trailing/leading vertical edge), Open Duo Portrait
        // (regular x regular), and Open Duo Landscape (regular x regular + vertical edge).
        XCTAssertTrue(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: .trailing,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: .leading,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: nil,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: true,
            verticalToolbarEdge: .trailing,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))

        // iPad keeps its own top-tab/shortcut layout, not phone toolbar menus.
        XCTAssertFalse(SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: false,
            verticalToolbarEdge: nil,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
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

    func testDuoLandscapeCanvasAndNativeVerticalBarChromeRouting() {
        let duoLandscape = CGSize(width: 875, height: 669)
        let duoPortrait = CGSize(width: 669, height: 951)
        let closedDuo = CGSize(width: 382, height: 678)
        let iPadLandscape = CGSize(width: 1210, height: 802)

        // Flat Open iPhone Duo landscape activates the full-bleed cinema canvas
        // and keeps Close, Remote, Rate, and actions in iOS 27.1's native bar.
        let flatDuo = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: duoLandscape,
            verticalSizeClass: .regular,
            activeFold: nil,
            isPhoneIdiom: true,
            hasVerticalEdgeBar: true
        )
        XCTAssertTrue(flatDuo.isDuoLandscapeCanvas)
        XCTAssertFalse(flatDuo.isSplitSidebar)
        XCTAssertTrue(flatDuo.usesNativeVerticalBar)
        XCTAssertFalse(flatDuo.pairsTrailingInSplitSidebar)
        XCTAssertEqual(flatDuo.sidebarWidth, 0)

        // Half-folded Book posture on Duo keeps the fold-safe split while still
        // hosting Close and Remote in the native vertical bar instead of top-left.
        let duoBookFold = ActiveFoldDivision(
            containerSize: duoLandscape,
            foldFrame: CGRect(x: 418, y: 0, width: 40, height: 669),
            isActive: true
        )
        XCTAssertNotNil(duoBookFold)
        let bookDuo = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: duoLandscape,
            verticalSizeClass: .regular,
            activeFold: duoBookFold,
            isPhoneIdiom: true,
            hasVerticalEdgeBar: true
        )
        XCTAssertFalse(bookDuo.isDuoLandscapeCanvas)
        XCTAssertTrue(bookDuo.isSplitSidebar)
        XCTAssertTrue(bookDuo.usesNativeVerticalBar)
        XCTAssertFalse(bookDuo.pairsTrailingInSplitSidebar)

        // Closed Duo and Open Duo portrait never activate the landscape canvas.
        XCTAssertFalse(PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
            isPhoneIdiom: true,
            pageSize: closedDuo,
            verticalSizeClass: .regular,
            hasVerticalEdgeBar: true,
            activeFold: nil
        ))
        XCTAssertFalse(PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
            isPhoneIdiom: true,
            pageSize: duoPortrait,
            verticalSizeClass: .regular,
            hasVerticalEdgeBar: false,
            activeFold: nil
        ))

        // iPad landscape keeps the split sidebar with paired top-left Close + Remote.
        let iPad = PhoneDetailSplitChromeMetrics.resolve(
            pageSize: iPadLandscape,
            verticalSizeClass: .regular,
            activeFold: nil,
            isPhoneIdiom: false,
            hasVerticalEdgeBar: false
        )
        XCTAssertFalse(iPad.isDuoLandscapeCanvas)
        XCTAssertTrue(iPad.isSplitSidebar)
        XCTAssertFalse(iPad.usesNativeVerticalBar)
        XCTAssertTrue(iPad.pairsTrailingInSplitSidebar)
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

    @MainActor
    func testPhoneDetailScrollStateHeroScrolledPastThreshold() {
        let state = PhoneDetailScrollState()
        XCTAssertFalse(state.isHeroScrolledPast)

        state.update(180)
        XCTAssertFalse(state.isHeroScrolledPast)

        state.update(220)
        XCTAssertTrue(state.isHeroScrolledPast)

        state.update(360)
        XCTAssertTrue(state.isHeroScrolledPast)

        state.update(160)
        XCTAssertFalse(state.isHeroScrolledPast)

        state.update(260)
        XCTAssertTrue(state.isHeroScrolledPast)

        // Deep-stage Duo landscape pages wait until the lower-anchored Play pill
        // actually clears the top edge before surfacing the toolbar Play CTA.
        state.update(360, heroScrolledPastThreshold: 420)
        XCTAssertFalse(state.isHeroScrolledPast)

        state.update(430, heroScrolledPastThreshold: 420)
        XCTAssertTrue(state.isHeroScrolledPast)

        state.reset()
        XCTAssertFalse(state.isHeroScrolledPast)
        XCTAssertEqual(state.offset, 0)

        // Boundary-driven Duo hero tracking follows inline Play's rendered top edge,
        // even if banners or wrapped droplets extend below Play or synopsis expands above it.
        XCTAssertFalse(PhoneDetailScrollState.isDuoInlinePlayScrolledPast(
            actionsFrame: CGRect(x: 0, y: 140, width: 520, height: 120)
        ))
        XCTAssertFalse(PhoneDetailScrollState.isDuoInlinePlayScrolledPast(
            actionsFrame: CGRect(x: 0, y: -20, width: 520, height: 120)
        ))
        XCTAssertTrue(PhoneDetailScrollState.isDuoInlinePlayScrolledPast(
            actionsFrame: CGRect(x: 0, y: -44, width: 520, height: 120)
        ))
        state.setHeroScrolledPast(true)
        XCTAssertTrue(state.isHeroScrolledPast)
        state.update(480, updatesHeroScrolledPast: false)
        XCTAssertTrue(state.isHeroScrolledPast)
        state.setHeroScrolledPast(false)
        XCTAssertFalse(state.isHeroScrolledPast)
    }

    func testHostsDuoLandscapeToolbarRailHandlesEpisodeAndSeasonAliases() {
        XCTAssertTrue(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "movie"))
        XCTAssertTrue(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "series"))
        XCTAssertTrue(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: true, type: "audiobook"))

        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "episode"))
        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "episodes"))
        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: " Episode "))
        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "season"))
        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "seasons"))
        XCTAssertFalse(ItemDetailView.hostsDuoLandscapeToolbarRail(isAudiobook: false, type: "SEASONS"))
    }

    func testAudiobookPrimaryTapDecisionPreservesActiveSession() {
        XCTAssertEqual(
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: "book-1",
                isActivePlaying: true,
                activeCurrentTime: 120,
                activeDuration: 3_600,
                fallbackAction: .resume(at: 120)
            ),
            .showFullPlayer
        )

        XCTAssertEqual(
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: "book-1",
                isActivePlaying: false,
                activeCurrentTime: 120,
                activeDuration: 3_600,
                fallbackAction: .resume(at: 120)
            ),
            .resumeAndShowFullPlayer
        )

        XCTAssertEqual(
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: "book-1",
                isActivePlaying: false,
                activeCurrentTime: 3_599,
                activeDuration: 3_600,
                fallbackAction: .resume(at: 120)
            ),
            .startPlayback(restart: true)
        )

        XCTAssertEqual(
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: "book-2",
                isActivePlaying: true,
                activeCurrentTime: 60,
                activeDuration: 3_600,
                fallbackAction: .playAgain
            ),
            .startPlayback(restart: true)
        )

        XCTAssertEqual(
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: nil,
                isActivePlaying: false,
                activeCurrentTime: 0,
                activeDuration: 0,
                fallbackAction: .resume(at: 120)
            ),
            .startPlayback(restart: false)
        )
    }

    func testSelectorDropletFlowLayoutWrapsAndClampsWithinAvailableWidth() {
        // Short labels stay compact on one row.
        let compact = SelectorDropletFlowLayout.computeFrames(
            itemSizes: [
                CGSize(width: 90, height: 52),
                CGSize(width: 110, height: 52),
                CGSize(width: 100, height: 52),
            ],
            maxWidth: 500,
            spacing: 8
        )
        XCTAssertEqual(compact.frames.map(\.minY), [0, 0, 0])
        XCTAssertEqual(compact.size.width, 90 + 8 + 110 + 8 + 100, accuracy: 0.5)
        XCTAssertEqual(compact.size.height, 52, accuracy: 0.5)

        // Long edition + 3 other droplets wrap cleanly onto a second row instead of overflowing.
        let wrapped = SelectorDropletFlowLayout.computeFrames(
            itemSizes: [
                CGSize(width: 240, height: 52),
                CGSize(width: 120, height: 52),
                CGSize(width: 120, height: 52),
                CGSize(width: 100, height: 52),
            ],
            maxWidth: 420,
            spacing: 8
        )
        XCTAssertEqual(wrapped.frames[0].minY, 0)
        XCTAssertEqual(wrapped.frames[1].minY, 0)
        XCTAssertEqual(wrapped.frames[2].minY, 60)
        XCTAssertEqual(wrapped.frames[3].minY, 60)
        XCTAssertLessThanOrEqual(wrapped.size.width, 420)
        XCTAssertEqual(wrapped.size.height, 112, accuracy: 0.5)

        // Single oversized droplet clamps to maxWidth so its text truncates instead of clipping offscreen.
        let clamped = SelectorDropletFlowLayout.computeFrames(
            itemSizes: [CGSize(width: 600, height: 52)],
            maxWidth: 320,
            spacing: 8
        )
        XCTAssertEqual(clamped.frames[0].width, 320, accuracy: 0.5)
        XCTAssertEqual(clamped.size.width, 320, accuracy: 0.5)
    }

    @MainActor
    func testDownloadMenuControllerRevalidatesIdentityAndStatusBeforeDeleting() {
        func makeRecord(id: String, status: LocalDownloadStatus, bytes: Int64 = 512) -> DownloadRecord {
            DownloadRecord(
                id: id,
                contentId: "movie-1",
                episodeId: nil,
                batchId: nil,
                mediaFileId: "101",
                format: "original",
                serverStatus: "ready",
                localStatus: status,
                fileSize: 1_000,
                bytesDownloaded: bytes,
                mediaFilename: nil,
                manifestFilename: nil,
                posterFilename: nil,
                backdropFilename: nil,
                logoFilename: nil,
                subtitleFilenames: [:],
                title: "Test Movie",
                subtitle: "2026",
                type: "movie",
                seriesId: nil,
                seriesTitle: nil,
                seasonNumber: nil,
                episodeNumber: nil,
                posterThumbhash: nil,
                container: "mp4",
                stableIdentity: nil,
                registeredAt: Date(timeIntervalSince1970: 1_700_000_000),
                downloadedAt: nil,
                lastError: nil,
                retryCount: 0,
                taskIdentifier: nil
            )
        }

        var currentRecord: DownloadRecord? = makeRecord(id: "dl-1", status: .downloading)
        var deletedIds: [String] = []
        let controller = DownloadMenuController(
            lookupRecord: { _ in currentRecord },
            isRegisteringCheck: { _ in false },
            performDelete: { deletedIds.append($0) }
        )

        // 1. Download completes while in-progress cancel confirmation is open -> must NOT delete.
        controller.requestConfirmation(for: currentRecord!, action: .cancelInProgress)
        XCTAssertNotNil(controller.pendingDeletion)
        currentRecord = makeRecord(id: "dl-1", status: .completed, bytes: 1_000)
        XCTAssertFalse(controller.confirmPendingDeletion())
        XCTAssertNil(controller.pendingDeletion)
        XCTAssertTrue(deletedIds.isEmpty)

        // 2. Replacement record starts for the same content while confirmation is open -> must NOT delete.
        let activeFirst = makeRecord(id: "dl-1", status: .downloading)
        currentRecord = activeFirst
        controller.requestConfirmation(for: activeFirst, action: .cancelInProgress)
        currentRecord = makeRecord(id: "dl-2", status: .downloading)
        XCTAssertFalse(controller.confirmPendingDeletion())
        XCTAssertTrue(deletedIds.isEmpty)

        // 3. Stale menu button (captured active record already completed) -> confirmation does not open.
        currentRecord = makeRecord(id: "dl-2", status: .completed)
        controller.requestConfirmation(for: makeRecord(id: "dl-2", status: .downloading), action: .cancelInProgress)
        XCTAssertNil(controller.pendingDeletion)

        // 4. Same record still active -> cancel confirmation deletes it.
        let activeSecond = makeRecord(id: "dl-2", status: .paused)
        currentRecord = activeSecond
        controller.requestConfirmation(for: activeSecond, action: .cancelInProgress)
        XCTAssertTrue(controller.confirmPendingDeletion())
        XCTAssertEqual(deletedIds, ["dl-2"])

        // 5. Direct destructive actions reject mismatched record ID or ineligible status.
        currentRecord = makeRecord(id: "dl-3", status: .downloading)
        XCTAssertFalse(controller.deleteIfEligible(contentId: "movie-1", recordId: "dl-3", action: .deleteFinished))
        XCTAssertFalse(controller.deleteIfEligible(contentId: "movie-1", recordId: "dl-3", action: .removeFailed))
        XCTAssertEqual(deletedIds, ["dl-2"])

        currentRecord = makeRecord(id: "dl-3", status: .completed)
        XCTAssertFalse(controller.deleteIfEligible(contentId: "movie-1", recordId: "dl-2", action: .deleteFinished))
        XCTAssertTrue(controller.deleteIfEligible(contentId: "movie-1", recordId: "dl-3", action: .deleteFinished))
        XCTAssertEqual(deletedIds, ["dl-2", "dl-3"])
    }
}
#endif

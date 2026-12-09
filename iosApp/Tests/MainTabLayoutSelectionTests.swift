#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

final class MainTabLayoutSelectionTests: XCTestCase {
    /// Split View, Slide Over, and resized windows get the iPhone tab bar even
    /// when they are regular width.
    func testIPadUsesSidebarOnlyWhenFullScreen() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: false, windowFillsScreen: true,
            windowSize: CGSize(width: 1376, height: 1032)
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: false, windowFillsScreen: false,
            windowSize: CGSize(width: 688, height: 1032)
        ))
    }

    /// Plus/Max iPhones become regular-width while the player is rotated to
    /// landscape, but keep a compact vertical size class. The tab tree must
    /// survive that so Search is not rebuilt underneath the player.
    func testStandardAndPlusMaxIPhonesKeepTabs() {
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .regular,
            windowSize: CGSize(width: 440, height: 956)
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .compact,
            windowSize: CGSize(width: 956, height: 440)
        ))
        // Default nil size classes (e.g. pre-layout) stay in tab layout,
        // even with a landscape window.
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            windowSize: Self.openLandscape
        ))
    }

    private static let openLandscape = CGSize(width: 951, height: 669)
    private static let openPortrait = CGSize(width: 669, height: 951)
    private static let folded = CGSize(width: 466, height: 678)

    /// The open iPhone Duo reports regular in both dimensions in both
    /// orientations. Landscape gets the sidebar; portrait, where it would
    /// take a third of the width, gets the tab bar.
    func testOpenIPhoneDuoUsesSidebarOnlyInLandscape() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular,
            windowSize: Self.openLandscape
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular,
            windowSize: Self.openPortrait
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: false,
            horizontalSizeClass: .regular, verticalSizeClass: .regular,
            windowSize: Self.openLandscape
        ))
    }

    /// The folded screen is compact width and portrait-shaped, so it keeps
    /// tabs, with the status column as the rail.
    func testFoldedIPhoneDuoKeepsTabs() {
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .regular,
            windowSize: Self.folded
        ))
        XCTAssertFalse(MainTabView.isOpenDuoWindow(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
    }

    /// Standard iPhones never get the sidebar, in either orientation, even
    /// with a landscape window.
    func testStandardIPhonesKeepTabsInBothOrientations() {
        let portrait = CGSize(width: 402, height: 874)
        let landscape = CGSize(width: 874, height: 402)
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .regular,
            windowSize: portrait
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .compact,
            windowSize: landscape
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .compact,
            windowSize: landscape
        ))
    }

    /// iPad ignores the window's shape: full screen gets the sidebar in
    /// both orientations, Split View gets tabs in both.
    func testIPadFollowsFullScreenNotOrientation() {
        for size in [CGSize(width: 1032, height: 1376), CGSize(width: 1376, height: 1032)] {
            XCTAssertTrue(MainTabView.prefersSidebarLayout(
                isPad: true, isiOSAppOnMac: false, windowFillsScreen: true,
                horizontalSizeClass: .regular, verticalSizeClass: .regular,
                windowSize: size
            ))
            XCTAssertFalse(MainTabView.prefersSidebarLayout(
                isPad: true, isiOSAppOnMac: false, windowFillsScreen: false,
                horizontalSizeClass: .regular, verticalSizeClass: .regular,
                windowSize: CGSize(width: size.width / 2, height: size.height)
            ))
        }
        XCTAssertFalse(MainTabView.isOpenDuoWindow(
            isPad: true, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
    }

    /// The system status band (and with it the header placement beside the
    /// clock) belongs to the open iPhone Duo in both orientations only.
    func testOpenDuoWindowCoversBothOpenOrientations() {
        XCTAssertTrue(MainTabView.isOpenDuoWindow(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(MainTabView.isOpenDuoWindow(
            isPad: false, isiOSAppOnMac: true, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(MainTabView.isOpenDuoWindow(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .compact
        ))
    }

    /// Only the open iPhone Duo's landscape sidebar layout puts the library's
    /// page switcher and Browse controls into the header row. Open portrait
    /// uses the bottom dock so Search, Remote and Profile keep their room in
    /// the top bar beside the status pill.
    func testOpenDuoLibraryHeaderHoldsPageControlsOnlyInLandscape() {
        XCTAssertTrue(LibrariesTabView.headerHoldsPageControls(
            hasSystemStatusBand: true, isSidebarLayout: true
        ))
        XCTAssertFalse(LibrariesTabView.headerHoldsPageControls(
            hasSystemStatusBand: true, isSidebarLayout: false
        ))
        XCTAssertFalse(LibrariesTabView.headerHoldsPageControls(
            hasSystemStatusBand: false, isSidebarLayout: false
        ))
        XCTAssertFalse(LibrariesTabView.headerHoldsPageControls(
            hasSystemStatusBand: false, isSidebarLayout: true
        ))
    }

    func testOpenDuoSidebarRevealSwipeRespectsLayoutDirection() {
        // LTR: a rightward drag from the left edge reveals.
        XCTAssertTrue(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .leftToRight
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .leftToRight
        ))
        // A mostly vertical drag is a scroll, not a reveal.
        XCTAssertFalse(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: 60, height: 90),
            layoutDirection: .leftToRight
        ))

        // RTL: the leading edge sits on the right, so leftward reveals.
        XCTAssertTrue(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .rightToLeft
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .rightToLeft
        ))
    }

    /// Rotating the open Duo to portrait swaps the sidebar for the tab bar:
    /// a library row becomes the Libraries tab showing that library, and
    /// Search or Requests, which have no tab, open over Home.
    func testSidebarToTabsKeepsThePage() {
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .library(7), usesSidebar: false, isOpenDuo: false),
            .librariesTab(showing: 7)
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .app(.search), usesSidebar: false, isOpenDuo: false),
            .home(opening: .search)
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .app(.requests), usesSidebar: false, isOpenDuo: false),
            .home(opening: .requestsHub)
        )
        for id: MainTabDestinationID in [.app(.home), .app(.recommendations), .app(.calendar), .app(.libraries)] {
            XCTAssertEqual(
                MainTabView.shellChangeDestination(from: id, usesSidebar: false, isOpenDuo: false),
                .unchanged, "\(id)"
            )
        }
    }

    /// Back to landscape, the Libraries tab becomes the remembered library's
    /// sidebar row. iPad's sidebar lists the tab bar's destinations, so it
    /// keeps the tab.
    func testTabsToSidebarRestoresTheLibraryRowOnlyOnTheDuo() {
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .app(.libraries), usesSidebar: true, isOpenDuo: true),
            .storedLibraryRow
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .app(.libraries), usesSidebar: true, isOpenDuo: false),
            .unchanged
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(from: .app(.home), usesSidebar: true, isOpenDuo: true),
            .unchanged
        )
    }

    /// Search or Requests opened over Home in portrait become the sidebar's
    /// rows again in landscape, so a round trip never leaves Search pushed
    /// with a Cancel button. Anything else pushed, and iPad, stay as they are.
    func testTabsToSidebarTurnsSearchOverHomeBackIntoItsRow() {
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.search]
            ),
            .sidebarRow(.app(.search))
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.requestsHub]
            ),
            .sidebarRow(.app(.requests))
        )
        // A page pushed over Search stays over the Search row.
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.search, .settings]
            ),
            .sidebarRow(.app(.search))
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.requestsHub, .myRequests]
            ),
            .sidebarRow(.app(.requests))
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.settings, .search]
            ),
            .unchanged
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.calendar), usesSidebar: true, isOpenDuo: true, pushedRoutes: [.search]
            ),
            .unchanged
        )
        XCTAssertEqual(
            MainTabView.shellChangeDestination(
                from: .app(.home), usesSidebar: true, isOpenDuo: false, pushedRoutes: [.search]
            ),
            .unchanged
        )
    }

    /// The shell change keeps pages pushed over Search or Requests on top:
    /// in portrait the root page goes beneath them, so Back ends on it, and
    /// in landscape it comes off the bottom again when it becomes a row.
    @MainActor
    func testShellChangeKeepsPagesPushedOverTheRootPage() {
        let router = AppRouter()
        router.navigate(to: .myRequests)
        router.pushBeneathStack(.requestsHub)
        XCTAssertEqual(router.visiblePushedRoutes, [.requestsHub, .myRequests])
        XCTAssertEqual(router.path.count, 2)
        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.requestsHub])

        router.navigate(to: .settings)
        router.removeStackBottom()
        XCTAssertEqual(router.visiblePushedRoutes, [.settings])
        XCTAssertEqual(router.path.count, 1)

        let empty = AppRouter()
        empty.pushBeneathStack(.search)
        XCTAssertEqual(empty.visiblePushedRoutes, [.search])
        empty.removeStackBottom()
        XCTAssertTrue(empty.path.isEmpty)
    }

    func testIOSAppOnMacAlwaysUsesSidebar() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: true, windowFillsScreen: false,
            windowSize: CGSize(width: 800, height: 600)
        ))
    }

    /// The bar matches the Android phone bar; nothing about it is
    /// configurable. Search, Requests and Profile live in each page's header.
    func testTabBarIsFixed() {
        XCTAssertEqual(
            mainTabDestinations(downloadsEnabled: false).map(\.id),
            [.app(.home), .app(.libraries), .app(.recommendations), .app(.calendar)]
        )
        XCTAssertEqual(
            mainTabDestinations(downloadsEnabled: true).map(\.id),
            [.app(.home), .app(.libraries), .app(.recommendations), .app(.calendar), .app(.downloads)]
        )
    }
}

final class PageDockLayoutTests: XCTestCase {
    /// On a wide accessory slot (e.g. open portrait Duo or Pro Max) where
    /// Recommended / Browse / Collections are just short of equal-slot width,
    /// the segments share the spare width equally so no empty gap opens to
    /// the left of the leading library button.
    func testWideAccessorySlotFillsWidthWithoutLeadingGap() {
        let ideals: [CGFloat] = [104, 62, 84]
        let gap: CGFloat = 4
        let idealTotal = ideals.reduce(0, +) + gap * 2 // 258
        let rowWidth: CGFloat = 386
        let hairlineWidth: CGFloat = 15

        let resolved = PageDockSlotRowLayout.resolveWidths(
            rowWidth: rowWidth,
            hairlineWidth: hairlineWidth,
            segmentsIdealWidth: idealTotal,
            buttonMinWidth: 44,
            buttonMaxWidth: 64
        ) { room in
            PageDockSegmentsLayout.fittedWidth(
                proposalWidth: room,
                ideals: ideals,
                gap: gap,
                fillsWidth: false
            )
        }

        XCTAssertEqual(resolved.button, 64)
        XCTAssertEqual(resolved.button + resolved.hairline + resolved.segments, rowWidth, accuracy: 0.01)

        let placed = PageDockSegmentsLayout.segmentWidths(in: resolved.segments, ideals: ideals, gap: gap)
        XCTAssertEqual(placed.count, 3)
        XCTAssertEqual(placed.reduce(0, +) + gap * 2, resolved.segments, accuracy: 0.01)
        // Every segment keeps its ideal width plus the same share of spare room.
        let extra0 = placed[0] - ideals[0]
        let extra1 = placed[1] - ideals[1]
        let extra2 = placed[2] - ideals[2]
        XCTAssertGreaterThan(extra0, 0)
        XCTAssertEqual(extra0, extra1, accuracy: 0.01)
        XCTAssertEqual(extra1, extra2, accuracy: 0.01)
    }

    /// A library without Collections keeps the leading button at the exact
    /// same width and leading edge as a three-segment library.
    func testTwoSegmentLibraryKeepsLeadingButtonAnchored() {
        let threeSegmentIdeal: CGFloat = 258
        let twoIdeals: [CGFloat] = [104, 62]
        let gap: CGFloat = 4
        let rowWidth: CGFloat = 386
        let hairlineWidth: CGFloat = 15

        let resolved = PageDockSlotRowLayout.resolveWidths(
            rowWidth: rowWidth,
            hairlineWidth: hairlineWidth,
            segmentsIdealWidth: threeSegmentIdeal,
            buttonMinWidth: 44,
            buttonMaxWidth: 64
        ) { room in
            PageDockSegmentsLayout.fittedWidth(
                proposalWidth: room,
                ideals: twoIdeals,
                gap: gap,
                fillsWidth: false
            )
        }

        XCTAssertEqual(resolved.button, 64)
        XCTAssertEqual(resolved.button + resolved.hairline + resolved.segments, rowWidth, accuracy: 0.01)
        let placed = PageDockSegmentsLayout.segmentWidths(in: resolved.segments, ideals: twoIdeals, gap: gap)
        XCTAssertEqual(placed[0], placed[1], accuracy: 0.01)
    }

    /// When a narrow slot offers less room than the segments' ideals before
    /// label shrinking settles, non-inline segments keep their ideal width
    /// rather than crushing labels.
    func testNarrowSlotPreservesIdealWidthUntilLabelsShrink() {
        let ideals: [CGFloat] = [104, 62, 84]
        let gap: CGFloat = 4
        let idealTotal: CGFloat = 258
        let fitted = PageDockSegmentsLayout.fittedWidth(
            proposalWidth: 220,
            ideals: ideals,
            gap: gap,
            fillsWidth: false
        )
        XCTAssertEqual(fitted, idealTotal)
    }
}
#endif

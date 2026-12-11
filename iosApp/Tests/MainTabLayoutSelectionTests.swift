#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

final class MainTabLayoutSelectionTests: XCTestCase {
    /// Only iPad and iOS-app-on-Mac request sidebar placement. Regular iPhones
    /// and iPhone Duo (across all poses: closed, open portrait, open landscape,
    /// and half-folded) use native adaptive tabs and dynamic toolbars with no
    /// sidebar.
    func testOnlyIPadAndMacCatalystAllowSidebarPlacement() {
        XCTAssertTrue(MainTabView.allowsSidebarPlacement(isPad: true, isiOSAppOnMac: false))
        XCTAssertTrue(MainTabView.allowsSidebarPlacement(isPad: true, isiOSAppOnMac: true))
        XCTAssertTrue(MainTabView.allowsSidebarPlacement(isPad: false, isiOSAppOnMac: true))
        XCTAssertFalse(MainTabView.allowsSidebarPlacement(isPad: false, isiOSAppOnMac: false))
    }

    /// When an iPad narrows to compact width (Split View / Slide Over),
    /// sidebar-only destinations map back onto core tabs without losing place.
    func testCompactFallbackMapsSidebarOnlyDestinations() {
        XCTAssertEqual(
            MainTabView.compactFallbackDestination(from: .library(7)),
            .librariesTab(showing: 7)
        )
        XCTAssertEqual(
            MainTabView.compactFallbackDestination(from: .app(.search)),
            .home(opening: .search)
        )
        XCTAssertEqual(
            MainTabView.compactFallbackDestination(from: .app(.requests)),
            .home(opening: .requestsHub)
        )
        for id: MainTabDestinationID in [.app(.home), .app(.libraries), .app(.recommendations), .app(.calendar), .app(.downloads)] {
            XCTAssertEqual(
                MainTabView.compactFallbackDestination(from: id),
                .unchanged,
                "\(id)"
            )
        }
    }

    /// Each authenticated tab keeps its own independent navigation stack on
    /// iOS, while `router.path` and `visiblePushedRoutes` always reflect the
    /// active destination.
    @MainActor
    func testAppRouterMaintainsIndependentPerTabStacks() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.home)
        router.navigate(to: .settings)
        XCTAssertEqual(router.visiblePushedRoutes, [.settings])
        XCTAssertEqual(router.path.count, 1)

        router.activeDestinationID = .app(.libraries)
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertTrue(router.visiblePushedRoutes.isEmpty)

        router.navigate(to: .search)
        XCTAssertEqual(router.visiblePushedRoutes, [.search])
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.home)), [.settings])

        router.activeDestinationID = .app(.home)
        XCTAssertEqual(router.visiblePushedRoutes, [.settings])
    }

    /// Adapting an iPad sidebar-only tab (Search / Requests) into compact mode
    /// transfers pushed sub-routes onto Home beneath the destination root so
    /// Back returns through the same chain and preserves any existing Home stack.
    @MainActor
    func testTransferStackPreservesPushedSubRoutesAndExistingHomeStack() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.home)
        router.navigate(to: .settings)

        router.activeDestinationID = .app(.requests)
        router.navigate(to: .myRequests)

        router.transferStack(
            from: .app(.requests),
            to: .app(.home),
            prepending: .requestsHub,
            preservingDestination: true
        )
        router.activeDestinationID = .app(.home)

        XCTAssertEqual(router.visiblePushedRoutes, [.settings, .requestsHub, .myRequests])
        XCTAssertEqual(router.path.count, 3)
        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.requests)).isEmpty)
        XCTAssertTrue(router.pathBinding(for: .app(.requests)).wrappedValue.isEmpty)

        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.settings, .requestsHub])
        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.settings])

        // Widening back restores Home's original prefix and moves pushed
        // sub-routes back onto the sidebar tab.
        let roundTripRouter = AppRouter()
        roundTripRouter.authState = .authenticated
        roundTripRouter.activeDestinationID = .app(.home)
        roundTripRouter.navigate(to: .settings)
        roundTripRouter.activeDestinationID = .app(.requests)
        roundTripRouter.navigate(to: .myRequests)
        roundTripRouter.transferStack(
            from: .app(.requests),
            to: .app(.home),
            prepending: .requestsHub,
            preservingDestination: true
        )
        roundTripRouter.activeDestinationID = .app(.home)
        XCTAssertTrue(roundTripRouter.restoreTransferredStack(
            from: .app(.home),
            to: .app(.requests),
            separatorRoute: .requestsHub,
            prefixCount: 1
        ))
        XCTAssertEqual(roundTripRouter.visiblePushedRoutes(for: .app(.home)), [.settings])
        XCTAssertEqual(roundTripRouter.visiblePushedRoutes(for: .app(.requests)), [.myRequests])

        // Popping past the separator while compact skips restoration on widen.
        let poppedRouter = AppRouter()
        poppedRouter.authState = .authenticated
        poppedRouter.activeDestinationID = .app(.home)
        poppedRouter.navigate(to: .settings)
        poppedRouter.transferStack(
            from: .app(.search),
            to: .app(.home),
            prepending: .search,
            preservingDestination: true
        )
        poppedRouter.activeDestinationID = .app(.home)
        poppedRouter.goBack()
        XCTAssertFalse(poppedRouter.restoreTransferredStack(
            from: .app(.home),
            to: .app(.search),
            separatorRoute: .search,
            prefixCount: 1
        ))
        XCTAssertEqual(poppedRouter.visiblePushedRoutes(for: .app(.home)), [.settings])

        // Compact toolbar Search/Requests opened on any tab restores onto its
        // sidebar tab when widening, and Home ending in the separator still
        // restores the folded sidebar sub-routes cleanly.
        let regularDestinations: [MainTabDestination] = [.app(.home), .app(.calendar), .app(.search), .app(.requests)]
        let compactToolbarCandidate = MainTabView.regularSidebarRestoreCandidate(
            activeDestination: .app(.calendar),
            visibleRoutesOnActiveTab: [.search, .personDetail(personId: "9")],
            foldedTab: nil,
            visibleDestinations: regularDestinations
        )
        XCTAssertEqual(compactToolbarCandidate?.destination, .app(.search))
        XCTAssertEqual(compactToolbarCandidate?.separatorRoute, .search)
        XCTAssertEqual(compactToolbarCandidate?.prefixCount, 0)

        let duplicateSeparatorCandidate = MainTabView.regularSidebarRestoreCandidate(
            activeDestination: .app(.home),
            visibleRoutesOnActiveTab: [.settings, .requestsHub, .myRequests],
            foldedTab: (destination: .app(.requests), separatorRoute: .requestsHub, prefixCount: 1),
            visibleDestinations: regularDestinations
        )
        XCTAssertEqual(duplicateSeparatorCandidate?.destination, .app(.requests))
        XCTAssertEqual(duplicateSeparatorCandidate?.prefixCount, 1)

        // Empty Home still pops cleanly from sub-route -> Search -> Home.
        let freshRouter = AppRouter()
        freshRouter.authState = .authenticated
        freshRouter.activeDestinationID = .app(.search)
        freshRouter.navigate(to: .personDetail(personId: "42"))
        freshRouter.transferStack(
            from: .app(.search),
            to: .app(.home),
            prepending: .search,
            preservingDestination: true
        )
        freshRouter.activeDestinationID = .app(.home)
        XCTAssertEqual(freshRouter.visiblePushedRoutes, [.search, .personDetail(personId: "42")])
        freshRouter.goBack()
        XCTAssertEqual(freshRouter.visiblePushedRoutes, [.search])
        freshRouter.goBack()
        XCTAssertTrue(freshRouter.visiblePushedRoutes.isEmpty)
    }

    /// Turning Requests off closes Requests routes across background tabs too,
    /// emptying the underlying NavigationPath without changing the active tab.
    @MainActor
    func testCloseRequestsScreensSweepsAllTabs() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.home)
        router.navigate(to: .requestsHub)
        router.navigate(to: .myRequests)

        router.activeDestinationID = .app(.calendar)
        router.closeRequestsScreens()

        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.home)).isEmpty)
        XCTAssertTrue(router.pathBinding(for: .app(.home)).wrappedValue.isEmpty)
        XCTAssertEqual(router.activeDestinationID, .app(.calendar))
    }

    /// Deep-linking to Downloads resets only the Downloads tab's stack instead
    /// of wiping the currently selected tab.
    @MainActor
    func testDownloadsDeepLinkResetsOnlyDownloadsStack() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.downloads)
        router.navigate(to: .settings)

        router.activeDestinationID = .app(.home)
        router.navigate(to: .search)

        router.popToRoot(for: .app(.downloads))
        router.switchTab(to: .downloads)

        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.downloads)).isEmpty)
        XCTAssertTrue(router.pathBinding(for: .app(.downloads)).wrappedValue.isEmpty)
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.home)), [.search])
        XCTAssertEqual(router.requestedTab, .downloads)
    }

    /// Siri search pops the sidebar Search tab's stack on regular-width iPad
    /// without clearing the previous tab, and pushes Search onto the active
    /// tab's cleared stack on compact layouts.
    @MainActor
    func testRouteRequestedSearchPopsTargetStackWithoutWipingOtherTabs() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.search)
        router.navigate(to: .personDetail(personId: "7"))

        router.activeDestinationID = .app(.calendar)
        router.navigate(to: .settings)

        MainTabView.routeRequestedSearch(on: router, usesSidebarSearchTab: true)

        XCTAssertEqual(router.activeDestinationID, .app(.search))
        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.search)).isEmpty)
        XCTAssertTrue(router.pathBinding(for: .app(.search)).wrappedValue.isEmpty)
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.calendar)), [.settings])

        // Compact / phone route clears the active tab and pushes Search.
        router.activeDestinationID = .app(.calendar)
        MainTabView.routeRequestedSearch(on: router, usesSidebarSearchTab: false)
        XCTAssertEqual(router.activeDestinationID, .app(.calendar))
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.calendar)), [.search])
    }

    /// Inline editors (such as Home customization) hold the tab bar expanded
    /// until every active hold is released.
    @MainActor
    func testTabBarExpansionHostReferenceCountsHolds() {
        let host = TabBarExpansionHost()
        XCTAssertTrue(host.tabBarMinimizesOnScroll)

        host.holdTabBarExpanded()
        XCTAssertFalse(host.tabBarMinimizesOnScroll)

        host.holdTabBarExpanded()
        host.releaseTabBarExpanded()
        XCTAssertFalse(host.tabBarMinimizesOnScroll)

        host.releaseTabBarExpanded()
        XCTAssertTrue(host.tabBarMinimizesOnScroll)

        // Extra releases clamp at zero.
        host.releaseTabBarExpanded()
        XCTAssertTrue(host.tabBarMinimizesOnScroll)
    }

    /// `pushBeneathStack` and `removeStackBottom` keep stacked routes in order.
    @MainActor
    func testStackBottomMutationPreservesOrder() {
        let router = AppRouter()
        router.authState = .authenticated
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
        empty.authState = .authenticated
        empty.pushBeneathStack(.search)
        XCTAssertEqual(empty.visiblePushedRoutes, [.search])
        empty.removeStackBottom()
        XCTAssertTrue(empty.path.isEmpty)
    }

    /// On iOS 27.1+, detail presentation uses the default full-screen cover
    /// transition instead of `.zoom` so folding while Details is presented
    /// never restores stale horizontal bar traits on Home after dismissal.
    func testDetailZoomTransitionDisabledOnIOS27_1AndNewer() {
        if #available(iOS 27.1, *) {
            XCTAssertFalse(DetailTransitionPolicy.usesZoomTransition)
        } else {
            XCTAssertTrue(DetailTransitionPolicy.usesZoomTransition)
        }
    }

    /// Core tab destinations remain fixed in order and gate Downloads on server
    /// capability.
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
#endif

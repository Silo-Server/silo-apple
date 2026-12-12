#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

final class MainTabLayoutSelectionTests: XCTestCase {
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

    @MainActor
    func testBackFromToolbarDestinationsReturnsToTheOriginatingTab() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .settings)

        router.activeDestinationID = .app(.libraries)
        router.navigate(to: .requestsHub)
        router.navigate(to: .myRequests)

        router.activeDestinationID = .app(.calendar)
        router.navigate(to: .search)
        router.navigate(to: .personDetail(personId: "42"))
        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.search])

        router.activeDestinationID = .app(.libraries)
        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.requestsHub])
        router.goBack()
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.activeDestinationID, .app(.libraries))
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.calendar)), [.search])
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.home)), [.settings])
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

    @MainActor
    func testRouteRequestedSearchPopsTargetStackWithoutWipingOtherTabs() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .settings)
        router.activeDestinationID = .app(.calendar)
        router.navigate(to: .requestsHub)
        router.navigate(to: .myRequests)

        MainTabView.routeRequestedSearch(on: router)

        XCTAssertEqual(router.activeDestinationID, .app(.calendar))
        XCTAssertEqual(router.visiblePushedRoutes, [.search])
        XCTAssertEqual(router.path.count, 1)
        router.goBack()
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.home)), [.settings])
    }

    @MainActor
    func testOfflineLaunchLeavesPendingAndPresentedSearchOnHome() {
        let router = AppRouter()
        router.authState = .authenticated
        router.requestSearch(query: "Moon")
        MainTabView.routeOfflineLaunch(on: router)
        XCTAssertEqual(router.activeDestinationID, .app(.home))

        router.requestedSearch = nil
        MainTabView.routeRequestedSearch(on: router)
        MainTabView.routeOfflineLaunch(on: router)
        XCTAssertEqual(router.activeDestinationID, .app(.home))
        XCTAssertEqual(router.visiblePushedRoutes, [.search])

        router.goBack()
        MainTabView.routeOfflineLaunch(on: router)
        XCTAssertEqual(router.activeDestinationID, .app(.downloads))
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

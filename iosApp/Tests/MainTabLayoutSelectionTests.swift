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
    /// Back returns through the same chain.
    @MainActor
    func testTransferStackPreservesPushedSubRoutes() {
        let router = AppRouter()
        router.authState = .authenticated
        router.activeDestinationID = .app(.requests)
        router.navigate(to: .myRequests)

        router.transferStack(from: .app(.requests), to: .app(.home), prepending: .requestsHub)
        router.activeDestinationID = .app(.home)

        XCTAssertEqual(router.visiblePushedRoutes, [.requestsHub, .myRequests])
        XCTAssertEqual(router.path.count, 2)
        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.requests)).isEmpty)

        router.goBack()
        XCTAssertEqual(router.visiblePushedRoutes, [.requestsHub])
    }

    /// Turning Requests off closes Requests routes across background tabs too,
    /// not just the currently selected tab.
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

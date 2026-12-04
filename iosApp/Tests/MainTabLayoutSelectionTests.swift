#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

final class MainTabLayoutSelectionTests: XCTestCase {
    /// Split View, Slide Over, and resized windows get the iPhone tab bar even
    /// when they are regular width.
    func testIPadUsesSidebarOnlyWhenFullScreen() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: false, windowFillsScreen: true
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: false, windowFillsScreen: false
        ))
    }

    /// Plus/Max iPhones become regular-width while the player is rotated to
    /// landscape, but keep a compact vertical size class. The tab tree must
    /// survive that so Search is not rebuilt underneath the player.
    func testStandardAndPlusMaxIPhonesKeepTabs() {
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .compact
        ))
        // Default nil size classes (e.g. pre-layout) stay in tab layout.
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true
        ))
    }

    /// Open iPhone Duo reports regular in both dimensions (`951 x 669` and
    /// `669 x 951`) and enters the collapsible left-sidebar layout.
    func testOpenIPhoneDuoUsesSidebarLayout() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: true,
            horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(MainTabView.prefersSidebarLayout(
            isPad: false, isiOSAppOnMac: false, windowFillsScreen: false,
            horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
    }

    func testOpenDuoSidebarModeFollowsOrientation() {
        let landscapeMode = OpenDuoSidebarLayout.mode(for: CGSize(width: 951, height: 669))
        XCTAssertEqual(landscapeMode, .sideBySide)
        XCTAssertTrue(OpenDuoSidebarLayout.defaultExpanded(for: landscapeMode))

        let portraitMode = OpenDuoSidebarLayout.mode(for: CGSize(width: 669, height: 951))
        XCTAssertEqual(portraitMode, .overlay)
        XCTAssertFalse(OpenDuoSidebarLayout.defaultExpanded(for: portraitMode))
    }

    func testOpenDuoSidebarSwipesRespectLayoutDirection() {
        // LTR: rightward drag reveals from left edge; leftward drag dismisses.
        XCTAssertTrue(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .leftToRight
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .leftToRight
        ))
        XCTAssertTrue(OpenDuoSidebarLayout.triggersDismiss(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .leftToRight
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersDismiss(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .leftToRight
        ))

        // RTL: leading edge sits on the right, so leftward reveals and rightward dismisses.
        XCTAssertTrue(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .rightToLeft
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersReveal(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .rightToLeft
        ))
        XCTAssertTrue(OpenDuoSidebarLayout.triggersDismiss(
            translation: CGSize(width: 60, height: 8),
            layoutDirection: .rightToLeft
        ))
        XCTAssertFalse(OpenDuoSidebarLayout.triggersDismiss(
            translation: CGSize(width: -60, height: 8),
            layoutDirection: .rightToLeft
        ))
    }

    func testIOSAppOnMacAlwaysUsesSidebar() {
        XCTAssertTrue(MainTabView.prefersSidebarLayout(
            isPad: true, isiOSAppOnMac: true, windowFillsScreen: false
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
#endif

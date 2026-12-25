import SwiftUI
import XCTest
@testable import Silo

/// A revoked session sends the person to sign-in. Signing back in as the same
/// profile of the same account returns them to the screens they were on;
/// anyone else starts at Home.
@MainActor
final class SessionReturnNavigationTests: XCTestCase {
    private let owner = SessionOwner(serverID: "server-a", accountID: "account-1", profileID: "profile-1")

    /// Signs in as `owner`, opens Settings and a series detail, then expires
    /// the session and walks the sign-in flow back to Home as `next`.
    private func expireAndSignBackIn(as next: SessionOwner?) -> AppRouter {
        let router = AppRouter()
        var current: SessionOwner? = owner
        router.sessionOwner = { current }
        router.resetToHome()
        router.navigate(to: .settings)
        router.presentItemDetail(contentId: "series:the-wire")

        router.expiredSession()
        XCTAssertNotEqual(router.authState, .authenticated)
        XCTAssertTrue(router.path.isEmpty)
        #if os(iOS)
        XCTAssertNil(router.presentedItemDetail)
        #endif

        current = next
        router.showProfileSelection()
        router.resetToHome()
        return router
    }

    func testSignedOutRoutePreservesOnlyTheCurrentRenewal() {
        let router = AppRouter()
        let expired = SavedAccountSummary(Account(
            localAccountId: "old", serverId: "server-a", origin: "https://a.example",
            username: "viewer", accessToken: nil, refreshToken: nil, epoch: nil, needsSignIn: true
        ))
        router.routeSignedOut(to: .signIn(renewing: expired))
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertEqual(router.accountSignIn, AccountSignInRequest(
            serverId: "server-a", username: "viewer", renewingAccountId: "old"
        ))

        router.routeSignedOut(to: .signIn(renewing: nil))
        XCTAssertNil(router.accountSignIn)
        router.routeSignedOut(to: .signIn(renewing: expired))
        router.routeSignedOut(to: .changeAccount)
        XCTAssertEqual(router.authState, .needsProfile)
        XCTAssertNil(router.accountSignIn)
    }

    func testSameProfileReturnsToTheScreensItWasOn() {
        let router = expireAndSignBackIn(as: owner)

        XCTAssertEqual(router.authState, .authenticated)
        #if os(iOS)
        XCTAssertEqual(router.path.count, 1)
        XCTAssertEqual(router.presentedItemDetail?.contentId, "series:the-wire")
        #else
        // tvOS pushes detail onto the same stack.
        XCTAssertEqual(router.path.count, 2)
        #endif
    }

    func testAnotherProfileStartsAtHome() {
        let router = expireAndSignBackIn(as: SessionOwner(
            serverID: "server-a", accountID: "account-1", profileID: "profile-2"
        ))
        assertStartsAtHome(router)
    }

    /// Profile ids are unique only within an account.
    func testSameProfileIdOnAnotherAccountStartsAtHome() {
        let router = expireAndSignBackIn(as: SessionOwner(
            serverID: "server-a", accountID: "account-2", profileID: "profile-1"
        ))
        assertStartsAtHome(router)
    }

    /// Left set, it would play again over the next sign-in, for whichever
    /// profile that is.
    func testAnExpiredSessionClosesItsPlayer() {
        let router = AppRouter()
        router.sessionOwner = { self.owner }
        router.resetToHome()
        router.presentPlayer(contentId: "movie:alien")
        XCTAssertNotNil(router.presentedPlayer)

        router.expiredSession()

        XCTAssertNil(router.presentedPlayer)
    }

    func testUnknownOwnerStartsAtHome() {
        assertStartsAtHome(expireAndSignBackIn(as: nil))
    }

    func testReturnPointIsUsedOnce() {
        let router = expireAndSignBackIn(as: owner)
        router.showProfileSelection()
        router.resetToHome()
        assertStartsAtHome(router)
    }

    func testChangingServerDropsTheReturnPoint() {
        let router = AppRouter()
        router.sessionOwner = { self.owner }
        router.resetToHome()
        router.navigate(to: .settings)
        router.expiredSession()
        router.resetToServerSetup()
        router.showProfileSelection()
        router.resetToHome()
        assertStartsAtHome(router)
    }

    #if os(iOS)
    func testSameProfileRestoresInactiveTabStacksAfterSessionExpiry() {
        let router = AppRouter()
        router.sessionOwner = { self.owner }
        router.resetToHome()

        // Push a route in Libraries (inactive tab), then switch to Home root.
        router.activeDestinationID = .app(.libraries)
        router.navigate(to: .settings)
        router.activeDestinationID = .app(.calendar)
        router.navigate(to: .search)
        router.activeDestinationID = .app(.home)

        router.expiredSession()
        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.libraries)).isEmpty)
        XCTAssertTrue(router.visiblePushedRoutes(for: .app(.calendar)).isEmpty)

        router.showProfileSelection()
        router.resetToHome()

        XCTAssertEqual(router.activeDestinationID, .app(.home))
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.libraries)), [.settings])
        XCTAssertEqual(router.pathBinding(for: .app(.libraries)).wrappedValue.count, 1)
        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.calendar)), [.search])
        XCTAssertEqual(router.pathBinding(for: .app(.calendar)).wrappedValue.count, 1)
    }
    #endif

    private func assertStartsAtHome(_ router: AppRouter, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(router.authState, .authenticated, file: file, line: line)
        XCTAssertTrue(router.path.isEmpty, file: file, line: line)
        #if os(iOS)
        XCTAssertNil(router.presentedItemDetail, file: file, line: line)
        #endif
    }
}

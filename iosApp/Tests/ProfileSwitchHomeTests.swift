#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// The phone's profile menu opens a profile while Home is still fading out
/// into the profile flow. The profile gets a Home of its own, never that one.
@MainActor
final class ProfileSwitchHomeTests: XCTestCase {
    func testAProfileOpenedWhileHomeFadesOutGetsItsOwnHome() async throws {
        try await useTestServer()
        await TokenStore.shared.setProfileId("first")
        let router = AppRouter()
        router.setAuthState(.authenticated, reason: "test")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let root = UIHostingController(rootView: ContentView(router: router))
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitUntil("the first profile's Home") { await MainActor.run { !self.homes(in: root).isEmpty } }
        let first = try XCTUnwrap(homes(in: root).first)

        router.showProfileSelection()
        try await waitUntil("the picker") { await MainActor.run { self.showsPicker(in: root) } }
        XCTAssertTrue(homes(in: root).contains { $0 === first }, "Home is gone already, so this proves nothing")
        await TokenStore.shared.setProfileId("second")
        router.resetToHome()

        try await waitUntil("the second profile's own Home, and only that") {
            await MainActor.run {
                let homes = self.homes(in: root)
                return homes.count == 1 && homes[0] !== first
            }
        }
    }

    // MARK: - Helpers

    /// The signed-in screens, each in the tab bar controller SwiftUI made for
    /// them.
    private func homes(in root: UIViewController) -> [UITabBarController] {
        descendants(of: root).compactMap { $0 as? UITabBarController }
    }

    /// The picker's stack is the one outside a tab bar controller.
    private func showsPicker(in root: UIViewController) -> Bool {
        descendants(of: root).contains { $0 is UINavigationController && $0.tabBarController == nil }
    }

    private func descendants(of controller: UIViewController) -> [UIViewController] {
        controller.children.flatMap { [$0] + descendants(of: $0) }
    }

    /// A signed-in server with nothing on it.
    private func useTestServer() async throws {
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        let prior = ServerRegistry.shared.activeServerId, serverId = "switch-test-\(UUID().uuidString.lowercased())"
        let server = try LoopbackHTTPListener(status: 200, body: Data("{}".utf8), headers: ["Content-Type": "application/json"])
        let port = try await server.start()
        addTeardownBlock { @MainActor in
            if let prior, ServerRegistry.shared.entry(with: prior) != nil { _ = await ServerRegistry.shared.switchTo(serverId: prior) }
            _ = await ServerRegistry.shared.remove(serverId: serverId)
            server.stop()
        }
        XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(
            ServerEntry(id: serverId, url: "http://127.0.0.1:\(port)", fetchedName: "Switch", lastUsedAt: Date())))
        let switched = await ServerRegistry.shared.switchTo(serverId: serverId)
        XCTAssertTrue(switched)
        _ = try await TokenStore.shared.installAccountSession(accessToken: "access", refreshToken: "refresh", accountID: "1")
    }
}
#endif

#if os(iOS) || os(tvOS)
import Network
import SwiftUI
import XCTest
@testable import Silo

/// A profile opens while the signed-in screens of the last one are still on
/// their way out.
@MainActor
final class ProfileSwitchHomeTests: XCTestCase {
    #if os(iOS)
    /// The phone's profile menu opens a profile while Home is still fading out
    /// into the profile flow. The profile gets a Home of its own, never that one.
    func testAProfileOpenedWhileHomeFadesOutGetsItsOwnHome() async throws {
        _ = try await useTestServer(profile: "first")
        let router = AppRouter()
        let root = try show(router)

        // A busy Mac can hold the main thread until the fade is over, and
        // then the switch proves nothing. Go again.
        for _ in 1...5 {
            try await waitUntil("one Home") { homes(in: root).count == 1 }
            let first = try XCTUnwrap(homes(in: root).first)
            router.showProfileSelection()
            try await waitUntil("the picker") { showsPicker(in: root) }
            await TokenStore.shared.setProfileId("second")
            router.resetToHome()
            guard homes(in: root).contains(where: { $0 === first }) else { continue }

            try await waitUntil("the second profile's own Home, and only that") {
                let homes = homes(in: root)
                return homes.count == 1 && homes[0] !== first
            }
            return
        }
        XCTFail("Home was gone before the profile opened every time, so this proves nothing")
    }

    /// The signed-in screens, each in the tab bar controller SwiftUI made for
    /// them.
    private func homes(in root: UIViewController) -> [UITabBarController] {
        descendants(of: root).compactMap { $0 as? UITabBarController }
    }

    /// The picker's stack is the one outside a tab bar controller.
    private func showsPicker(in root: UIViewController) -> Bool {
        descendants(of: root).contains { $0 is UINavigationController && $0.tabBarController == nil }
    }
    #else
    /// Profile Selection asks on a return from the background and the only
    /// profile opens at once. Phones still find this Apple TV afterwards.
    func testPhonesStillFindTheTVAfterAQuickReturnFromProfileSelection() async throws {
        let phone = PhoneBrowser(serverId: try await useTestServer(profile: "only"))
        defer { phone.stop() }
        let router = AppRouter()
        let root = try show(router)
        try await waitUntil("the phone to find the TV", timeout: .seconds(10)) { phone.findsTV }
        let first = stacks(in: root)

        router.showProfileSelectionAfterReturn()
        try await waitUntil("the picker") { !stacks(in: root).allSatisfy(first.contains) }
        let left = first + stacks(in: root)
        router.resetToHome()

        try await expectShell(in: root, replacing: left, foundBy: phone)
    }

    /// Another signed-in server replaces the shell with one of its own.
    func testPhonesFindTheTVOnTheNewServerAfterAServerChange() async throws {
        let next = try await useTestServer(profile: "next")
        let phoneBefore = PhoneBrowser(serverId: try await useTestServer(profile: "first"))
        let phone = PhoneBrowser(serverId: next)
        defer { phoneBefore.stop(); phone.stop() }
        let router = AppRouter()
        let root = try show(router)
        try await waitUntil("a phone to find the TV", timeout: .seconds(10)) { phoneBefore.findsTV }
        let first = stacks(in: root)

        let switched = await ServerRegistry.shared.switchTo(serverId: next, resolveDestinationProfile: true)
        XCTAssertTrue(switched)
        router.resetAfterServerResolution(to: .authenticated)

        try await expectShell(in: root, replacing: first, foundBy: phone)
    }

    /// Waits until a new shell is all there is, then for the phone to find
    /// the TV. The second in between lets a receiver that was stopped with
    /// the old shell disappear from the phone.
    private func expectShell(in root: UIViewController, replacing left: [UINavigationController],
                             foundBy phone: PhoneBrowser) async throws {
        try await waitUntil("the old screens to go") {
            let stacks = stacks(in: root)
            return !stacks.isEmpty && !stacks.contains(where: left.contains)
        }
        try await Task.sleep(for: .seconds(1))
        try await waitUntil("the phone to find the TV", timeout: .seconds(10)) { phone.findsTV }
    }

    /// The shell and the picker each have one navigation stack.
    private func stacks(in root: UIViewController) -> [UINavigationController] {
        descendants(of: root).compactMap { $0 as? UINavigationController }
    }

    /// Looks for an Apple TV on one server the way a phone does.
    @MainActor
    private final class PhoneBrowser {
        private let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: SiloControlProtocol.serviceType, domain: nil), using: NWParameters())
        private(set) var findsTV = false

        init(serverId: String) {
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.contains {
                    guard case .bonjour(let txt) = $0.metadata else { return false }
                    return txt.dictionary["server"] == serverId
                }
                MainActor.assumeIsolated { self?.findsTV = found }
            }
            browser.start(queue: .main)
        }

        func stop() { browser.cancel() }
    }
    #endif

    // MARK: - Helpers

    /// The app's real root, signed in, in a window of its own.
    private func show(_ router: AppRouter) throws -> UIViewController {
        router.setAuthState(.authenticated, reason: "test")
        #if os(tvOS)
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        #else
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        #endif
        let root = UIHostingController(rootView: ContentView(router: router))
        window.rootViewController = root
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            #if os(tvOS)
            TVControlReceiver.shared.stop()
            #endif
        }
        return root
    }

    private func descendants(of controller: UIViewController) -> [UIViewController] {
        controller.children.flatMap { [$0] + descendants(of: $0) }
    }

    /// A signed-in server with nothing on it, and `profile` open there.
    private func useTestServer(profile: String) async throws -> String {
        #if os(iOS)
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        #endif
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
        try await AuthService.shared.selectProfile(profileId: profile)
        return serverId
    }
}
#endif

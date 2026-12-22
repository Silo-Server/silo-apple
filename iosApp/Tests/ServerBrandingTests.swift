import XCTest
@testable import Silo

/// Server branding read before sign-in.
final class ServerBrandingTests: XCTestCase {
    func testBrandingAssetsResolveSameOriginOnly() {
        let base = "https://silo.example.com/prefix"
        XCTAssertEqual(ServerBranding.resolve("/api/v2/theme/mark.png", base: base)?.absoluteString,
                       "https://silo.example.com/prefix/api/v2/theme/mark.png")
        XCTAssertNil(ServerBranding.resolve("https://elsewhere.example.com/mark.png", base: base))
        XCTAssertNil(ServerBranding.resolve("  ", base: base))
    }

    func testRemovingAServerForgetsItsCachedBranding() {
        let removed = "https://removed-\(UUID().uuidString).example.com"
        let kept = "https://kept-\(UUID().uuidString).example.com"
        let branding = ServerBranding(document: ServerBrandingDocument(serverName: "Den"), baseURL: kept)
        ServerBrandingCache.store(branding, for: removed)
        ServerBrandingCache.store(branding, for: kept)
        defer { ServerBrandingCache.remove(for: kept) }

        ServerBrandingCache.remove(for: removed)
        XCTAssertNil(ServerBrandingCache.branding(for: removed))
        XCTAssertNotNil(ServerBrandingCache.branding(for: kept))
    }

    func testBrandingAssetsTreatTheDefaultPortAsSameOrigin() {
        XCTAssertNotNil(ServerBranding.resolve("https://silo.example.com:443/mark.png", base: "https://silo.example.com"))
        XCTAssertNotNil(ServerBranding.resolve("http://SILO.example.com/mark.png", base: "http://silo.example.com:80"))
        XCTAssertNil(ServerBranding.resolve("https://silo.example.com:8443/mark.png", base: "https://silo.example.com"))
        XCTAssertNil(ServerBranding.resolve("http://silo.example.com/mark.png", base: "https://silo.example.com"))
    }
}

/// Where a successful connect leads.
@MainActor
final class ServerSetupRoutingTests: XCTestCase {
    func testSavedSignedInServerGoesToProfilesNotSignIn() async {
        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in APIv2SetupStatus(needsSetup: false) },
            hasSession: { true }
        )
        viewModel.host = "https://silo.example.com"
        await viewModel.connect(router: router)
        XCTAssertEqual(router.authState, .needsProfile)
    }

    func testServerWithoutSessionOpensSignIn() async {
        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in APIv2SetupStatus(needsSetup: false) },
            hasSession: { false }
        )
        viewModel.host = "https://silo.example.com"
        await viewModel.connect(router: router)
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertTrue(router.path.isEmpty)
    }

    func testServerNeedingSetupOpensSetupEvenWithASession() async {
        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in APIv2SetupStatus(needsSetup: true) },
            hasSession: { true }
        )
        viewModel.host = "https://silo.example.com"
        await viewModel.connect(router: router)
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertEqual(router.path.count, 1)
    }

    private final class Finished { var ids: [String] = [] }

    private func linkModel(_ check: @escaping @Sendable (String) async throws -> APIv2SetupStatus,
                           hasSession: Bool, finished: Finished, saved: String = "") -> ServerSetupViewModel {
        ServerSetupViewModel(checkServer: check, hasSession: { hasSession },
                             finishLink: { finished.ids.append($0) }, activeServerURL: { saved })
    }

    /// A link that leads to sign-in stays until sign-in finishes: connecting
    /// doesn't finish it, and a failed connect keeps it for setup to retry.
    func testASetupLinkOutlivesItsConnect() async {
        let finished = Finished()
        let failing = linkModel({ _ in throw URLError(.cannotConnectToHost) }, hasSession: false, finished: finished)
        failing.link = .init(id: "link-1", server: "https://silo.example.com")
        await failing.connect(scanned: "https://silo.example.com", router: AppRouter())
        XCTAssertEqual(finished.ids, [])

        let router = AppRouter()
        let connecting = linkModel({ _ in APIv2SetupStatus(needsSetup: false) }, hasSession: false, finished: finished)
        connecting.link = .init(id: "link-1", server: "https://silo.example.com")
        await connecting.connect(scanned: "https://silo.example.com", router: router)
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertEqual(finished.ids, [], "a connected link waits for sign-in")
    }

    /// `silo://connect` (a server, no code) for a server already signed in
    /// goes to its profiles, and the link is finished there. Left waiting, it
    /// would send the app straight back to setup, over and over.
    func testALinkToASignedInServerIsFinishedSoSetupDoesNotLoop() async {
        let suite = "ServerSetupLinkTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        PendingSetupCode.shared.clear()
        let link = SetupHandoff.opened(server: "https://silo.example.com", code: nil)
        SetupHandoffStore.save(link, defaults: defaults)

        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in APIv2SetupStatus(needsSetup: false) }, hasSession: { true },
            finishLink: { SetupHandoffStore.discard(linkID: $0, defaults: defaults) }, activeServerURL: { "" })
        viewModel.link = .init(id: link.id, server: link.server)
        await viewModel.connect(scanned: "https://silo.example.com", router: router)

        // The auth state that follows the connect doesn't reopen setup.
        XCTAssertEqual(router.authState, .needsProfile)
        XCTAssertFalse(SetupLinkRouting.opensServerSetup(
            hasFreshHandoff: SetupHandoffStore.hasFresh(defaults: defaults), authState: router.authState))
        XCTAssertNil(viewModel.link)
    }

    /// A connect that got through keeps "Connecting…" while the screen
    /// leaves. If the app comes straight back to the same screen for the
    /// link, that state is cleared instead of hanging there.
    func testASetupScreenShownAgainAfterItsConnectSettles() async {
        let viewModel = linkModel({ _ in APIv2SetupStatus(needsSetup: false) }, hasSession: false,
                                  finished: Finished())
        viewModel.begin { await viewModel.connect(scanned: "https://silo.example.com", router: AppRouter()) }
        for _ in 0..<200 where !viewModel.isLoading { await Task.yield() }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(viewModel.isLoading, "still showing the connect that got through")
        XCTAssertTrue(viewModel.settleAfterConnectLeft())
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertFalse(viewModel.settleAfterConnectLeft(), "nothing to settle")
    }

    /// A second link while setup is still connecting to the first wins: the
    /// first connect stops and the newest starts as soon as it has.
    func testANewerLinkReplacesAConnectStillRunning() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        final class Seen: @unchecked Sendable { var servers: [String] = [] }
        let seen = Seen()
        let viewModel = ServerSetupViewModel(
            checkServer: { server in
                seen.servers.append(server)
                if server.contains("first") {
                    for await _ in gate { break }
                    try Task.checkCancellation()
                    throw URLError(.cannotConnectToHost)
                }
                return APIv2SetupStatus(needsSetup: false)
            },
            hasSession: { false }, finishLink: { _ in }, activeServerURL: { "" })
        let router = AppRouter()
        viewModel.replaceConnect { await viewModel.connect(scanned: "https://first.example.com", router: router) }
        while !viewModel.isLoading { await Task.yield() }
        viewModel.replaceConnect { await viewModel.connect(scanned: "https://second.example.com", router: router) }
        release.yield()
        release.finish()
        for _ in 0..<200 where router.authState != .needsLogin { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertEqual(viewModel.host, "https://second.example.com")
        XCTAssertEqual(seen.servers.map { ServerRegistry.normalize(url: $0) },
                       ["https://first.example.com", "https://second.example.com"])
    }

    /// Connecting saved a verified HTTPS address for an `http://` code: the
    /// code follows it there, and nowhere else.
    func testAHeldCodeFollowsOnlyTheUpgradeConnectingMade() async {
        PendingSetupCode.shared.clear()
        defer { PendingSetupCode.shared.clear() }
        PendingSetupCode.shared.hold("code", server: "http://silo.example.com:8090")
        let finished = Finished()
        let viewModel = linkModel({ _ in APIv2SetupStatus(needsSetup: false) }, hasSession: false,
                                  finished: finished, saved: "https://silo.example.com")
        let router = AppRouter()
        await viewModel.connect(scanned: "http://silo.example.com:8090", router: router)
        // A scanned plain-HTTP address asks first.
        XCTAssertNotNil(viewModel.insecurePrompt)
        await viewModel.confirmInsecure(router: router)
        XCTAssertFalse(PendingSetupCode.shared.holds(server: "http://silo.example.com:8090"))
        XCTAssertFalse(PendingSetupCode.shared.holds(server: "https://silo.example.com:8443"))
        XCTAssertTrue(PendingSetupCode.shared.holds(server: "https://silo.example.com"))
    }

    /// The fields keep the keyboard during a slow connect, but the probe is
    /// for what was submitted; an edit then must not show over that server.
    func testAddressCannotChangeWhileConnecting() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in
                for await _ in gate { break }
                throw URLError(.cannotConnectToHost)
            },
            hasSession: { false }
        )
        viewModel.host = "https://silo.example.com"
        let connecting = Task { await viewModel.connect(router: AppRouter()) }
        while !viewModel.isLoading { await Task.yield() }

        viewModel.host = "https://other.example.com"
        viewModel.selectedScheme = .http
        viewModel.port = "8090"
        viewModel.restoreSubmittedInputs()
        XCTAssertEqual(viewModel.host, "https://silo.example.com")
        XCTAssertEqual(viewModel.selectedScheme, .auto)
        XCTAssertEqual(viewModel.port, "")

        release.yield()
        await connecting.value
        XCTAssertFalse(viewModel.isLoading)
        viewModel.host = "https://other.example.com"
        viewModel.restoreSubmittedInputs()
        XCTAssertEqual(viewModel.host, "https://other.example.com")
    }

    /// A protocol and port chosen for a manual attempt must not redirect a
    /// saved server picked from Recent.
    func testRecentServerIgnoresEarlierProtocolAndPortOverrides() throws {
        let viewModel = ServerSetupViewModel(checkServer: { _ in APIv2SetupStatus(needsSetup: false) })
        viewModel.selectedScheme = .http
        viewModel.port = "8090"
        viewModel.useRecent("https://media.example.com")
        XCTAssertEqual(try viewModel.buildCandidateURLs().first, "https://media.example.com")
    }

    /// SwiftUI clears the alert's binding before the Connect action's task
    /// runs; connecting must still use the prompt the alert showed.
    func testConnectingOverHTTPWorksAfterTheAlertIsDismissed() async throws {
        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { url in
                guard url.hasPrefix("http://") else { throw URLError(.cannotConnectToHost) }
                return APIv2SetupStatus(needsSetup: false)
            },
            hasSession: { false }
        )
        viewModel.host = "media.lan"
        await viewModel.connect(router: router)
        let prompt = try XCTUnwrap(viewModel.insecurePrompt)

        viewModel.dismissInsecurePrompt()
        await viewModel.confirmInsecure(prompt, router: router)

        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertNil(viewModel.error)
    }
}

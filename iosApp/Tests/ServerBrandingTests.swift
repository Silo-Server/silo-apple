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

    /// A setup link stays saved until a connect to its server succeeds: one
    /// that connects is dropped, one that fails stays for setup to try again.
    func testASetupLinkOutlivesItsConnect() async {
        let suite = "ServerSetupLinkTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        SetupHandoffStore.save(SetupHandoff(server: "https://silo.example.com", serverID: nil, serverName: nil,
                                            savedAt: Date(), state: .pending), defaults: defaults)

        let failing = ServerSetupViewModel(checkServer: { _ in throw URLError(.cannotConnectToHost) },
                                           hasSession: { false })
        failing.linkServer = "https://silo.example.com"
        await failing.connect(scanned: "https://silo.example.com", router: AppRouter())
        XCTAssertTrue(SetupHandoffStore.hasFresh(defaults: defaults), "a failed connect keeps the link")

        // A connect leads to sign-in, but a late launch re-route can still
        // land elsewhere: the link waits until sign-in finishes.
        let router = AppRouter()
        let connecting = ServerSetupViewModel(checkServer: { _ in APIv2SetupStatus(needsSetup: false) },
                                              hasSession: { false })
        connecting.linkServer = "https://silo.example.com"
        await connecting.connect(scanned: "https://silo.example.com", router: router)
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertTrue(SetupHandoffStore.hasFresh(defaults: defaults), "a connected link waits for sign-in")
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

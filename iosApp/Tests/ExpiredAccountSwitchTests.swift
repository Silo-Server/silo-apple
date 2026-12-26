import Observation
import XCTest
@testable import Silo

/// Switching to a saved account on another server. The destination account
/// sends requests as soon as its server is active, so the server can refuse
/// its login while the switch is still running.
@MainActor
final class ExpiredAccountSwitchTests: XCTestCase {
    private struct Harness {
        let router: AppRouter
        let stores: AccountSessions.Stores
        let stub: APIv2TestStub
        let first: Account
        let second: Account

        var secondIsSignedIn: Bool? {
            (try? stores.accounts.account(second.localAccountId, onServer: second.serverId))?.isSignedIn
        }

        func openSecond() async throws {
            try await router.openAccount(second.localAccountId, onServer: second.serverId)
        }
    }

    /// Home is open for a profile on server A; server B has one saved account.
    private func harness() async throws -> Harness {
        let name = "ExpiredAccountSwitchTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let defaults = SharedDefaults(suite: suite, standard: suite)
        defaults.set(true, forKey: ServerRegistry.migratedKey)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: defaults)
        addTeardownBlock {
            _ = try? accounts.removeServer("a")
            _ = try? accounts.removeServer("b")
            UserDefaults().removePersistentDomain(forName: name)
        }
        let tokens = TokenStore(keychain: keychain, defaults: defaults, accounts: accounts)
        let stub = APIv2TestStub()
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        let preferences = ProfileLaunchPreferences(defaults: defaults)
        let registry = ServerRegistry(
            defaults: defaults, keychain: keychain, accounts: accounts, launchPreferences: preferences,
            tokenStore: tokens, httpClient: http, unregisterPush: { _ in }, restorePush: { _ in }
        )
        for id in ["a", "b"] {
            XCTAssertNotNil(registry.addOrUpdate(ServerEntry(
                id: id, url: "https://\(id).example", fetchedName: id, lastUsedAt: Date()
            )))
        }
        let second = try accounts.saveSignIn(
            serverId: "b", origin: "https://b.example", serverUserId: "2", username: "second",
            accessToken: "b-access", refreshToken: "b-refresh", replacingOtherAccounts: false
        ).account
        let switched = await registry.switchTo(serverId: "a")
        XCTAssertTrue(switched)
        let first = try await tokens.installAccountSession(
            accessToken: "a-access", refreshToken: "a-refresh", accountID: "1").account
        await tokens.setProfileId("profile")

        let auth = AuthService(
            serverRegistry: registry, launchPreferences: preferences, httpClient: http, tokenStore: tokens,
            defaults: defaults, accounts: accounts, purgeDiagnostics: { _ in true },
            unregisterPush: { _ in }, restorePush: { _ in }
        )
        let stores = AccountSessions.Stores(
            registry: registry, tokenStore: tokens, httpClient: http, auth: auth, accounts: accounts)
        let router = AppRouter()
        router.accountStores = stores
        router.setAuthState(.authenticated, reason: "test")
        router.navigate(to: .changeAccount)
        return Harness(router: router, stores: stores, stub: stub, first: first, second: second)
    }

    /// Runs `body` when the registry makes another server active, where the
    /// main screens start sending requests to it.
    private func onServerChange(_ registry: ServerRegistry, _ body: @escaping @Sendable () -> Void) {
        withObservationTracking { _ = registry.activeServerId } onChange: { body() }
    }

    private func assertAtSignIn(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.router.authState, .needsLogin, file: file, line: line)
        XCTAssertEqual(h.router.accountSignIn, AccountSignInRequest(
            serverId: "b", username: "second", renewingAccountId: h.second.localAccountId,
            returnsToChangeAccount: true
        ), file: file, line: line)
        XCTAssertEqual(h.router.loginNotice, .sessionExpired, file: file, line: line)
        XCTAssertTrue(h.router.path.isEmpty, file: file, line: line)
        XCTAssertNil(h.router.accountActionError, file: file, line: line)
        XCTAssertEqual(h.secondIsSignedIn, false, file: file, line: line)
        XCTAssertEqual((try? h.stores.accounts.account(h.first.localAccountId, onServer: "a"))?.isSignedIn, true,
                       "The account left behind keeps its login", file: file, line: line)
    }

    /// The refusal lands before the switch looks at the destination account,
    /// and no expiry is reported: the switch cancelled the refresh first.
    func testLoginRefusedDuringTheSwitchOpensThatAccountsSignIn() async throws {
        let h = try await harness()
        let accounts = h.stores.accounts
        let credentials = h.second.credentials
        onServerChange(h.stores.registry) {
            try? accounts.markNeedsSignIn(expected: credentials, onServer: "b")
        }

        try await h.openSecond()

        assertAtSignIn(h)
    }

    /// The refusal as the app meets it: a request from the screens underneath
    /// answers 401 and so does its refresh, at whatever point of the switch
    /// they land. The expiry report, if one gets out, changes nothing.
    func testRefusedRefreshRacingTheSwitchOpensThatAccountsSignIn() async throws {
        let h = try await harness()
        h.stub.reply(401, "{}")
        let http = h.stores.httpClient
        let request = expectation(description: "The destination's first request was answered")
        onServerChange(h.stores.registry) {
            Task {
                _ = await http.waitForRequestDispatchOpen()
                _ = try? await http.requestData(method: "GET", path: "/api/v2/account/me")
                request.fulfill()
            }
        }

        try await h.openSecond()
        await fulfillment(of: [request], timeout: 5)
        if h.secondIsSignedIn == true {
            // The switch cancelled the first request before its refresh was
            // answered; the picker sends the next one.
            _ = try? await http.requestData(method: "GET", path: "/api/v2/account/me")
        }
        // `ContentView` answers a `.siloSessionExpired` this way.
        h.router.expiredSession()

        assertAtSignIn(h)
    }

    /// The login is refused only once the account's picker asks for its profiles.
    func testLoginRefusedByThePickerOpensThatAccountsSignIn() async throws {
        let h = try await harness()
        try await h.openSecond()
        XCTAssertEqual(h.router.authState, .needsProfile)
        XCTAssertFalse(h.router.showsChangeAccountRoot)

        h.stub.reply(401, "{}")
        _ = try? await h.stores.httpClient.requestData(method: "GET", path: "/api/v2/account/me")
        h.router.expiredSession()

        assertAtSignIn(h)
    }

    /// A profile without a PIN opens without a request, and the login is
    /// refused by the first one after it. Home must not open over the route
    /// the expiry chose, whether or not that ran first.
    func testLoginRefusedAfterChoosingAProfileDoesNotOpenHome() async throws {
        for expiryRoutesFirst in [true, false] {
            let h = try await harness()
            try await h.openSecond()
            let picker = h.router.profileFlowRevision
            XCTAssertTrue(h.router.canOpenHome(fromPicker: picker))

            h.stub.reply(401, "{}")
            _ = try? await h.stores.httpClient.requestData(method: "GET", path: "/api/v2/account/me")
            if expiryRoutesFirst { h.router.expiredSession() }

            XCTAssertFalse(h.router.canOpenHome(fromPicker: picker))
            assertAtSignIn(h)
            h.router.expiredSession()
            assertAtSignIn(h)
        }
    }

    func testRefusedLoginAfterHomeOpensStillRenewsTheChosenAccount() async throws {
        for notificationFirst in [true, false] {
            let h = try await harness()
            try await h.openSecond()
            await h.stores.tokenStore.setProfileId("picked")
            let finish = try XCTUnwrap(h.router.beginPickedAccountCheck())
            h.router.resetToHome()
            XCTAssertEqual(h.router.authState, .authenticated)

            h.stub.reply(401, "{}")
            _ = try? await h.stores.httpClient.requestData(method: "GET", path: "/api/v2/account/me")
            if notificationFirst { h.router.expiredSession() }
            finish()
            h.router.expiredSession()
            assertAtSignIn(h)
        }
    }

    func testCompletedLoginCheckDoesNotChangeLaterExpiryOrAnotherPicker() async throws {
        let h = try await harness()
        try await h.openSecond()
        let previous = try XCTUnwrap(h.router.beginPickedAccountCheck())
        h.router.resetToHome()
        try await h.openSecond()
        let current = try XCTUnwrap(h.router.beginPickedAccountCheck())
        h.router.resetToHome()
        previous()
        XCTAssertEqual(h.router.justOpenedAccount?.localAccountId, h.second.localAccountId)
        current()
        XCTAssertNil(h.router.justOpenedAccount)
    }

    /// An unreachable server says nothing about the login.
    func testUnreachableServerOpensThePickerAndKeepsTheLogin() async throws {
        let h = try await harness()
        h.stub.fail(.cannotConnectToHost)
        let http = h.stores.httpClient
        let request = expectation(description: "The destination's first request failed")
        onServerChange(h.stores.registry) {
            Task {
                _ = await http.waitForRequestDispatchOpen()
                _ = try? await http.requestData(method: "GET", path: "/api/v2/account/me")
                request.fulfill()
            }
        }

        try await h.openSecond()
        await fulfillment(of: [request], timeout: 5)

        XCTAssertEqual(h.router.authState, .needsProfile)
        XCTAssertFalse(h.router.showsChangeAccountRoot, "The account's own picker shows")
        XCTAssertEqual(h.stores.auth.openAccount?.localAccountId, h.second.localAccountId)
        XCTAssertEqual(h.secondIsSignedIn, true)
        XCTAssertNil(h.router.loginNotice)
        XCTAssertTrue(h.router.canOpenHome(fromPicker: h.router.profileFlowRevision))
    }

    /// The account is gone but its server became active: the main screens
    /// have no profile left, so Change Account shows with the error.
    func testFailureAfterTheServerChangedLeavesTheMainScreens() async throws {
        let h = try await harness()

        do {
            try await h.router.openAccount(UUID().uuidString, onServer: "b")
            XCTFail("expected the switch to fail")
        } catch AccountSwitchError.accountUnavailable {}

        XCTAssertEqual(h.router.authState, .needsProfile)
        XCTAssertTrue(h.router.showsChangeAccountRoot)
    }

    func testFailureBeforeAnythingChangedKeepsTheMainScreens() async throws {
        let h = try await harness()

        do {
            try await h.router.openAccount(UUID().uuidString, onServer: "unknown")
            XCTFail("expected the switch to fail")
        } catch AccountSwitchError.serverSwitchFailed {}

        XCTAssertEqual(h.router.authState, .authenticated)
        XCTAssertEqual(h.stores.auth.openAccount?.localAccountId, h.first.localAccountId)
        XCTAssertEqual(h.stores.auth.profileId, "profile")
    }
}

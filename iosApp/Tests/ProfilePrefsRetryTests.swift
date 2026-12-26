import XCTest
@testable import Silo

/// Settings changes that are sent again after a failed attempt.
@MainActor
final class ProfilePrefsRetryTests: XCTestCase {
    /// Two accounts on one server can both have a profile with the ID
    /// `default`, so that ID alone doesn't say whose change it is. The first
    /// attempt fails, and the person opens their other account while the
    /// retry waits. It must not save the language on that account.
    func testARetriedMetadataLanguageIsNotSavedOnTheAccountOpenedMeanwhile() async throws {
        let name = "ProfilePrefsRetryTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: defaults)
        let server = "owner-test"
        let origin = "https://owner-test.example"
        addTeardownBlock {
            _ = try? accounts.removeServer(server)
            UserDefaults().removePersistentDomain(forName: name)
        }

        let tokens = TokenStore(keychain: keychain, defaults: defaults, accounts: accounts)
        await tokens.switchActiveServer(serverId: server)
        await tokens.setServerUrl(origin)
        let second = try accounts.saveSignIn(
            serverId: server, origin: origin, serverUserId: "2", username: "second",
            accessToken: "second-access", refreshToken: "second-refresh", replacingOtherAccounts: false
        ).account
        let first = try await tokens.installAccountSession(
            accessToken: "first-access", refreshToken: "first-refresh", accountID: "1", replacingOtherAccounts: false
        ).account
        await tokens.setProfileId("default")

        let stub = APIv2TestStub(fallback: .json(200, """
        {"key":"catalog.metadata_language","scope":"profile","profile_id":"default",
         "value":"de","revision":2,"updated_at":"2026-12-25T00:00:00Z"}
        """))
        stub.sequence([.json(503, "{}")])
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let writer = ProfileSettingsWriter(transport: SiloProfileSettingsTransport(api: api), sleep: { _ in
            _ = await tokens.switchActiveAccount(localAccountId: second.localAccountId)
            await tokens.setProfileId("default")
        })
        let owner = HTTPRequestIdentity(
            serverId: server, serverURL: origin, profileId: "default",
            clientFamily: AppleDeviceIdentity.current.clientFamily, localAccountId: first.localAccountId
        )
        let editor = ProfilePrefsEditor(writer: writer, requestIdentity: { owner })
        editor.bindProfile(id: "default")

        await editor.setPreferredMetadataLanguage("de")

        let senders = stub.requests
            .filter { $0.method == "PUT" && $0.path == "/api/v2/settings/values/catalog.metadata_language" }
            .map { $0.header("Authorization") }
        XCTAssertEqual(senders, ["Bearer first-access"])
    }

    /// Settings is read again while "Try Again" is still sending the
    /// subtitles. The held language has to stay on screen and go out too.
    func testTryAgainSendsAHeldLanguageWhenSettingsAreReadMeanwhile() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: ProfileSettingsWriter(transport: transport, sleep: { _ in }))
        editor.seed(from: nil)
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        await editor.setPreferredMetadataLanguage("de")
        XCTAssertTrue(editor.hasHeldChanges)

        transport.failWritesWith = nil
        let failed = transport.writes().count
        await transport.writeGate.block(.string("always"))
        let retry = Task { await editor.retryHeldChanges() }
        try await waitUntil("the subtitle write") { transport.writes().count > failed }
        editor.seed(from: nil)
        await transport.writeGate.release(.string("always"))
        await retry.value

        XCTAssertEqual(transport.writes().dropFirst(failed).map(\.value), [.string("always"), .string("de")])
        XCTAssertEqual(editor.preferredMetadataLanguage, "de")
        XCTAssertFalse(editor.hasHeldChanges)
    }
}

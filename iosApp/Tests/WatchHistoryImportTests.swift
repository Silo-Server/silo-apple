import Foundation
import XCTest
@testable import Silo

/// Bring your watch history: what the policy offers, each way of signing
/// in, and when the introduction's task is answered (contract C3).
@MainActor
final class WatchHistoryImportTests: XCTestCase {
    final class Server: WatchHistoryAPI, @unchecked Sendable {
        var capability = HistoryImportCapability(state: "available", allowed: true, embyCustomServer: true,
                                                 personalImportPolicy: true)
        var policy = HistoryImportPolicy(personalImports: "own_servers", adminSourcesAllowed: true,
                                         ownServersAllowed: true,
                                         watchProviders: [.init(key: "trakt", displayName: "Trakt", allowed: true),
                                                          .init(key: "simkl", displayName: "Simkl", allowed: false)],
                                         childProfile: nil)
        var sourceList: [HistoryImportSource] = []
        var providerList: [WatchProviderSummary] = []
        var plexAuthenticated = false
        var plexCheckError: Error?
        var connected = false
        var authMethod = "device_code"
        var startError: Error?
        var credentialsConfigured = true
        /// The settings' switches; all off until enabled.
        var importsOn = false
        var settingsTag: String? = "\"tag-1\""
        var events: [String] = []
        var requests: [HistoryImportRunRequest] = []

        static let caps = WatchProviderSummary.Capabilities(importWatched: true, importProgress: true,
                                                            importFavorites: false, importWatchlist: true,
                                                            importRatings: false)

        func capability() async throws -> HistoryImportCapability { capability }
        func policy() async throws -> HistoryImportPolicy { policy }
        func sources() async throws -> [HistoryImportSource] { events.append("sources"); return sourceList }
        func providers() async throws -> [WatchProviderSummary] { events.append("providers"); return providerList }
        func plexPin() async throws -> HistoryImportPlexPin {
            events.append("plex:pin")
            return HistoryImportPlexPin(sessionId: "pin-1", pinCode: "ABCD", authUrl: "https://plex.example/auth", expiresAt: "")
        }
        func plexCheck(sessionId: String) async throws -> HistoryImportPlexStatus {
            events.append("plex:check")
            if let plexCheckError { throw plexCheckError }
            return HistoryImportPlexStatus(authenticated: plexAuthenticated, servers: [
                HistoryImportPlexServer(name: "Den", clientIdentifier: "srv-1", owned: true)])
        }
        func embyConnect(username: String, password: String) async throws -> HistoryImportEmbyConnect {
            events.append("emby:connect:\(username)")
            return HistoryImportEmbyConnect(connectSessionId: "conn-1",
                                            servers: [HistoryImportEmbyServer(serverId: "e-1", name: "Loft")])
        }
        func start(_ request: HistoryImportRunRequest) async throws -> HistoryImportRun {
            if let startError { throw startError }
            requests.append(request)
            events.append("run:\(request.source)")
            return Self.run(status: "queued", terminal: false)
        }
        func run(id: String) async throws -> HistoryImportRun { Self.run(status: "completed", terminal: true) }
        func connection(_ provider: String) async throws -> WatchProviderConnection {
            events.append("connection:\(provider)")
            return WatchProviderConnection(authMethod: authMethod, connected: connected, displayName: "Trakt",
                                           providerUsername: nil, importWatchedEnabled: importsOn,
                                           importProgressEnabled: importsOn, importFavoritesEnabled: false,
                                           importWatchlistEnabled: importsOn, importRatingsEnabled: false,
                                           capabilities: Self.caps, credentialsConfigured: credentialsConfigured)
        }
        func settings(_ provider: String) async throws -> (settings: WatchProviderSettings, etag: String?) {
            events.append("settings:\(provider)")
            return (WatchProviderSettings(importWatchedEnabled: importsOn, importProgressEnabled: importsOn,
                                          importFavoritesEnabled: false, importWatchlistEnabled: importsOn,
                                          importRatingsEnabled: false), settingsTag)
        }
        func deviceCode(_ provider: String) async throws -> WatchProviderDeviceAuth {
            events.append("device-code:\(provider)")
            return WatchProviderDeviceAuth(id: "auth-1", userCode: "WXYZ", verificationUrl: "https://trakt.example/activate",
                                           intervalSeconds: 1, expiresAt: "")
        }
        func poll(_ provider: String, authSessionId: String) async throws -> WatchProviderConnection {
            events.append("poll:\(authSessionId)")
            connected = true
            return try await connection(provider)
        }
        func apiKey(_ provider: String, key: String) async throws -> WatchProviderConnection {
            events.append("api-key:\(key)")
            connected = true
            return try await connection(provider)
        }
        func enableImports(_ provider: String, capabilities: WatchProviderSummary.Capabilities, etag: String) async throws {
            events.append("enable:\(provider):\(etag)")
            importsOn = true
        }
        func sync(_ provider: String) async throws -> WatchProviderSyncRun {
            events.append("sync:\(provider)")
            return WatchProviderSyncRun(id: "s-1", status: "running", inboundWatchedImported: 0, inboundProgressImported: 0,
                                        inboundFavoritesImported: 0, inboundWatchlistImported: 0,
                                        inboundRatingsImported: 0, error: nil, completedAt: nil)
        }
        func syncRuns(_ provider: String) async throws -> [WatchProviderSyncRun] { [] }
        func recordAnswered() async throws { events.append("task:watch_history:answered") }

        static func run(status: String, terminal: Bool) -> HistoryImportRun {
            HistoryImportRun(id: "run-1", status: status, terminal: terminal, sourceType: "plex", fetched: 10, matched: 8,
                             unmatched: 2, progressUpdated: 1, historyCreated: 7, watchlistAdded: 0, favoritesImported: 0,
                             ratingsImported: 0, skipped: 0, warnings: [], unmatchedSamples: [], errorMessage: nil)
        }
    }

    private func source(_ id: String, _ type: String, token: Bool) -> HistoryImportSource {
        HistoryImportSource(id: id, name: "Shared \(type)", sourceType: type, hasAdminToken: token, enabled: true)
    }

    private func provider(_ key: String, required: Bool = false) -> WatchProviderSummary {
        WatchProviderSummary(key: key, displayName: key.capitalized, capabilities: Server.caps,
                             connectionConfigSchema: required ? [.init(key: "list", required: true)] : nil)
    }

    // MARK: What's offered

    func testOffersOnlyWhatThePolicyAllows() async {
        let server = Server()
        server.sourceList = [source("p1", "plex", token: true), source("p2", "plex", token: false), source("e1", "emby", token: false)]
        server.providerList = [provider("trakt"), provider("simkl")]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertEqual(model.options.map(\.id), [
            "source:p1", "source:p2", "source:e1", "plex", "emby-connect", "emby", "jellyfin", "service:trakt",
        ], "a blocked service is left out")
    }

    func testAdminSourcesOnlyHidesTheOwnServers() async {
        let server = Server()
        server.policy = HistoryImportPolicy(personalImports: "admin_sources", adminSourcesAllowed: true,
                                            ownServersAllowed: false, watchProviders: [], childProfile: nil)
        server.sourceList = [source("e1", "emby", token: false)]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        XCTAssertEqual(model.options.map(\.id), ["source:e1"])
        XCTAssertFalse(server.events.contains("providers"))
    }

    func testAChildProfileOrImportsOffShowsNothing() async {
        for policy in [
            HistoryImportPolicy(personalImports: "off", adminSourcesAllowed: false, ownServersAllowed: false,
                                watchProviders: [], childProfile: nil),
            HistoryImportPolicy(personalImports: "own_servers", adminSourcesAllowed: true, ownServersAllowed: true,
                                watchProviders: [], childProfile: true),
        ] {
            let server = Server()
            server.policy = policy
            let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
            await model.load()
            XCTAssertEqual(model.loadState, .unavailable)
        }
    }

    func testTheStepListsAdminServersOwnServersOnceAndServices() {
        let names = WatchHistoryStepSources.names([
            .adminSource(id: "e1", name: "Loft", type: "emby", hasAdminToken: false),
            .ownPlex, .embyConnect, .jellyfinServer,
            .watchService(key: "trakt", name: "Trakt"),
        ])
        XCTAssertEqual(names.count, 3)
    }

    // MARK: Signing in and importing

    /// An administrator's Plex source, even one with an admin token, imports
    /// with the person's own Plex sign-in, never the admin's token.
    func testAnAdminPlexSourceWithATokenStillUsesThePersonsSignIn() async throws {
        let server = Server()
        server.sourceList = [source("p1", "plex", token: true)]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(model.options[0])
        guard case .plexSignIn = model.flow else { return XCTFail("expected the Plex sign-in") }
        XCTAssertTrue(server.requests.isEmpty, "nothing starts on the admin's token")
        server.plexAuthenticated = true
        for _ in 0..<100 {
            if case .importing = model.flow { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.requests.first?.sourceId, "p1")
        XCTAssertEqual(server.requests.first?.plexSessionId, "pin-1")
        XCTAssertTrue(model.started)
        XCTAssertTrue(server.events.contains("task:watch_history:answered"))
    }

    func testJellyfinSendsItsAddressAndCredentials() async {
        let server = Server()
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.jellyfinServer)
        XCTAssertFalse(model.canSubmitForm)
        model.serverURL = " https://jf.example "
        model.username = "sam"
        model.password = "pw"
        XCTAssertTrue(model.canSubmitForm)
        await model.submitForm()
        let request = server.requests.first
        XCTAssertEqual(request?.source, "jellyfin")
        XCTAssertEqual(request?.jellyfinBaseUrl, "https://jf.example")
        XCTAssertEqual(request?.jellyfinUsername, "sam")
        XCTAssertEqual(request?.jellyfinPassword, "pw")
        XCTAssertNil(request?.password)
    }

    func testEmbyConnectListsServersThenImportsTheChosenOne() async {
        let server = Server()
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.embyConnect)
        model.username = "sam@example.com"
        model.password = "pw"
        await model.submitForm()
        guard case .chooseEmbyServer(_, let servers) = model.flow else { return XCTFail("expected servers") }
        XCTAssertFalse(model.started, "signing in alone doesn't answer the task")
        await model.chooseEmbyServer(servers[0])
        XCTAssertEqual(server.requests.first?.connectSessionId, "conn-1")
        XCTAssertEqual(server.requests.first?.serverId, "e-1")
        XCTAssertTrue(model.started)
    }

    func testPlexPollsUntilSignedInThenImportsTheChosenServer() async throws {
        let server = Server()
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(.ownPlex)
        guard case .plexSignIn = model.flow else { return XCTFail("expected the Plex sign-in") }
        XCTAssertEqual(model.plexAuthURL?.absoluteString, "https://plex.example/auth")
        try await Task.sleep(for: .milliseconds(30))
        guard case .plexSignIn = model.flow else { return XCTFail("still waiting until Plex says signed in") }
        server.plexAuthenticated = true
        for _ in 0..<50 {
            if case .choosePlexServer = model.flow { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .choosePlexServer(_, let servers) = model.flow else { return XCTFail("expected servers") }
        await model.choosePlexServer(servers[0])
        XCTAssertEqual(server.requests.first?.plexSessionId, "pin-1")
        XCTAssertEqual(server.requests.first?.plexServerId, "srv-1")
    }

    func testARefusalShowsTheServersWords() async {
        let server = Server()
        let json = #"{"type":"https://siloserver.org/docs/api/v2/problems/conflict","title":"x","status":409,"detail":"An import is already running."}"#
        server.startError = APIv2Error.problem(try! HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.jellyfinServer)
        model.serverURL = "https://jf.example"
        model.username = "sam"
        await model.submitForm()
        XCTAssertEqual(model.errorText, "An import is already running.")
        XCTAssertFalse(model.started)
        XCTAssertFalse(server.events.contains("task:watch_history:answered"))
    }

    // MARK: Watch services

    func testADeviceCodeServiceConnectsThenTurnsImportsOnAndSyncs() async throws {
        let server = Server()
        server.providerList = [provider("trakt")]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(.watchService(key: "trakt", name: "Trakt"))
        guard case .deviceCode(_, _, let auth) = model.flow else { return XCTFail("expected a device code") }
        XCTAssertEqual(auth.userCode, "WXYZ")
        for _ in 0..<300 {
            if case .serviceSyncing = model.flow { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .serviceSyncing = model.flow else { return XCTFail("expected syncing") }
        XCTAssertTrue(server.events.contains("enable:trakt:\"tag-1\""))
        XCTAssertTrue(server.events.contains("sync:trakt"))
        XCTAssertTrue(model.started)
    }

    func testAnAPIKeyServiceAndAConnectedOne() async {
        let server = Server()
        server.providerList = [provider("trakt")]
        server.authMethod = "api_key"
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.watchService(key: "trakt", name: "Trakt"))
        guard case .apiKey = model.flow else { return XCTFail("expected the API key field") }
        model.apiKeyText = " key-1 "
        await model.submitAPIKey()
        XCTAssertTrue(server.events.contains("api-key:key-1"))
        guard case .serviceSyncing = model.flow else { return XCTFail("expected syncing") }

        // Already connected with its imports on: nothing to change, just a sync.
        let again = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await again.load()
        server.events.removeAll()
        await again.choose(.watchService(key: "trakt", name: "Trakt"))
        XCTAssertEqual(Array(server.events.prefix(5)), ["connection:trakt", "connection:trakt", "settings:trakt",
                                                         "task:watch_history:answered", "sync:trakt"])
        XCTAssertFalse(server.events.contains { $0.hasPrefix("enable:") })
    }

    /// The switch is sent under the settings' tag, not the connection's.
    func testAConnectedServiceWithImportsOffIsTurnedOnUnderTheSettingsTag() async {
        let server = Server()
        server.providerList = [provider("trakt")]
        server.connected = true
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.watchService(key: "trakt", name: "Trakt"))
        XCTAssertTrue(server.events.contains("enable:trakt:\"tag-1\""))
        XCTAssertTrue(model.started)
        // Without a tag the change can't be sent, so nothing is claimed.
        let tagless = Server()
        tagless.providerList = [provider("trakt")]
        tagless.connected = true
        tagless.settingsTag = nil
        let other = WatchHistoryImportModel(api: tagless, interval: .milliseconds(1))
        await other.load()
        await other.choose(.watchService(key: "trakt", name: "Trakt"))
        XCTAssertFalse(other.started)
        XCTAssertNotNil(other.errorText)
        XCTAssertFalse(tagless.events.contains("task:watch_history:answered"))
    }

    /// A device-code service the administrator hasn't set up isn't offered.
    func testAServiceWithoutAdminCredentialsIsLeftOut() async {
        let server = Server()
        server.providerList = [provider("trakt")]
        server.credentialsConfigured = false
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        XCTAssertFalse(model.options.contains(.watchService(key: "trakt", name: "Trakt")))
    }

    /// Polling stops when the screen goes away and doesn't restart from a
    /// request that answers afterwards.
    func testNoPollingAfterTheScreenWentAway() async throws {
        let server = Server()
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(.ownPlex)
        model.stop()
        let checks = server.events.filter { $0 == "plex:check" }.count
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(server.events.filter { $0 == "plex:check" }.count, checks)
        model.resume()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertGreaterThan(server.events.filter { $0 == "plex:check" }.count, checks)
        model.stop()
    }

    func testAServiceNeedingSettingsPointsToTheWeb() async {
        let server = Server()
        server.providerList = [provider("trakt", required: true)]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(1))
        await model.load()
        await model.choose(.watchService(key: "trakt", name: "Trakt"))
        XCTAssertEqual(model.flow, .needsWeb(name: "Trakt"))
        XCTAssertFalse(server.events.contains("device-code:trakt"))
    }

    /// An administrator's Plex source without an admin token imports with
    /// the person's own Plex sign-in, and no server choice.
    func testATokenlessPlexSourceImportsWithThePersonsSignIn() async throws {
        let server = Server()
        server.sourceList = [source("p2", "plex", token: false)]
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(model.options[0])
        guard case .plexSignIn = model.flow else { return XCTFail("expected the Plex sign-in") }
        server.plexAuthenticated = true
        for _ in 0..<100 {
            if case .importing = model.flow { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .importing = model.flow else { return XCTFail("expected the run") }
        let request = server.requests.first
        XCTAssertEqual(request?.sourceId, "p2")
        XCTAssertEqual(request?.plexSessionId, "pin-1")
        XCTAssertNil(request?.plexServerId)
        XCTAssertTrue(model.started)
    }

    /// A refusal for that source (the account can't see its server) lands
    /// back on the list with the server's words.
    func testATokenlessPlexRefusalReturnsToTheList() async throws {
        let server = Server()
        server.sourceList = [source("p2", "plex", token: false)]
        let json = #"{"type":"https://siloserver.org/docs/api/v2/problems/validation_failed","title":"x","status":422,"detail":"This Plex account can't see that server."}"#
        server.startError = APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(model.options[0])
        server.plexAuthenticated = true
        for _ in 0..<100 {
            if model.errorText != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.flow, .choosing)
        XCTAssertEqual(model.errorText, "This Plex account can't see that server.")
        XCTAssertFalse(model.started)
    }


    /// A used Plex sign-in (409) or an expired one (422) ends the sign-in on
    /// the list of sources with the server's words; 503 keeps waiting.
    func testAUsedOrExpiredPlexSignInReturnsToTheSources() async throws {
        for (status, id) in [(409, "conflict"), (422, "validation_failed"), (400, "bad_request")] {
            let server = Server()
            server.sourceList = [source("p1", "plex", token: false)]
            let json = #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(id)","title":"x","status":\#(status),"detail":"That Plex sign-in can't be used again."}"#
            let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
            await model.load()
            await model.choose(model.options[0])
            server.plexCheckError = APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
            for _ in 0..<100 {
                if model.flow == .choosing { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.flow, .choosing, "status \(status)")
            XCTAssertEqual(model.errorText, "That Plex sign-in can't be used again.")
            XCTAssertTrue(server.requests.isEmpty)
        }
        let server = Server()
        let json = #"{"type":"https://siloserver.org/docs/api/v2/problems/dependency_unavailable","title":"x","status":503,"detail":"plex.tv"}"#
        let model = WatchHistoryImportModel(api: server, interval: .milliseconds(5))
        await model.load()
        await model.choose(.ownPlex)
        server.plexCheckError = APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
        try await Task.sleep(for: .milliseconds(60))
        guard case .plexSignIn = model.flow else { return XCTFail("a 503 keeps waiting") }
        model.stop()
    }

}

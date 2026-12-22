import Foundation
import XCTest
@testable import Silo

/// The reachability probe asks the active server for its public health
/// endpoint without credentials, so a dead session cannot make a live server
/// look unreachable or start a token refresh.
final class ConnectionMonitorProbeTests: XCTestCase {
    private static let serverURL = "https://probe.example"

    private func client(_ stub: StubURLProtocol.Handler) async throws -> HTTPClient {
        let name = "ConnectionMonitorProbeTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        addTeardownBlock {
            _ = await tokens.clearTokens()
            UserDefaults().removePersistentDomain(forName: name)
            await MainActor.run {
                ConnectionMonitor.shared.healthClientProvider = { .shared }
                ConnectionMonitor.shared.noteServerResponded()
            }
        }
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl(Self.serverURL)
        await tokens.setProfileId("profile")
        await tokens.setProfileToken("profile-token")
        let saved = await tokens.saveTokens(accessToken: "expired", refreshToken: "revoked")
        XCTAssertTrue(saved)
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        await MainActor.run { ConnectionMonitor.shared.healthClientProvider = { http } }
        return http
    }

    @MainActor
    private var status: ConnectionMonitor.ServerStatus { ConnectionMonitor.shared.serverStatus }

    func testProbeSendsNoCredentialsAndMarksTheServerReachable() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.method("GET", path: ConnectionMonitor.healthPath)) { request in
            // A dead session would answer 401 on any authenticated request.
            request.header("Authorization") == nil ? .json(#"{"status":"ok"}"#) : .status(401)
        }
        let http = try await client(stub)
        await MainActor.run { ConnectionMonitor.shared.noteServerUnreachable() }

        let healthy = await ConnectionMonitor.shared.probeServer(using: http)

        XCTAssertTrue(healthy)
        let current = await status
        XCTAssertEqual(current, .reachable)
        XCTAssertEqual(stub.requests.map(\.path), [ConnectionMonitor.healthPath], "no refresh attempt")
        let probe = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(probe.url?.host, "probe.example")
        XCTAssertNil(probe.header("Authorization"))
        XCTAssertNil(probe.header("X-Profile-Id"))
        XCTAssertNil(probe.header("X-Profile-Token"))
    }

    func testTransportFailureMarksTheServerUnreachable() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in
            throw URLError(.cannotConnectToHost)
        }
        let http = try await client(stub)
        await MainActor.run { ConnectionMonitor.shared.noteServerResponded() }

        let healthy = await ConnectionMonitor.shared.probeServer(using: http)

        XCTAssertFalse(healthy)
        let current = await status
        XCTAssertEqual(current, .unreachable)
    }

    /// A write that never gets an answer, while the server answers everything
    /// else. Taking that for an outage started a full refresh with each of the
    /// other answers, and that sent the write again.
    func testOneRequestThatKeepsFailingIsNoOutage() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in .json(#"{"status":"ok"}"#) }
        stub.route(StubURLProtocol.path("/api/v2/account/me")) { _ in .json("{}") }
        stub.route(StubURLProtocol.method("PUT", path: "/api/v2/settings/values/ui.app_language")) { _ in
            throw URLError(.networkConnectionLost)
        }
        let http = try await client(stub)
        await MainActor.run { ConnectionMonitor.shared.noteServerResponded() }
        let log = await MainActor.run { ReachabilityLog() }

        for _ in 0..<5 {
            do {
                _ = try await http.requestData(method: "PUT", path: "/api/v2/settings/values/ui.app_language", body: Data("{}".utf8))
                XCTFail("it has no answer")
            } catch HTTPError.network {}
            _ = try await http.requestData(method: "GET", path: "/api/v2/account/me")
        }

        let changes = await log.changes
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(stub.requests.filter { $0.path == ConnectionMonitor.healthPath }.count, 5, "one question per failure")
    }

    /// Nothing answers. Whoever handles the failure already finds the verdict,
    /// and requests that fail together ask once.
    func testAnOutageIsKnownAsItsFirstFailureSurfaces() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in
            try await Task.sleep(for: .milliseconds(200))
            throw URLError(.timedOut)
        }
        stub.route(StubURLProtocol.path("/api/v2/account/me")) { _ in throw URLError(.timedOut) }
        let http = try await client(stub)
        await MainActor.run { ConnectionMonitor.shared.noteServerResponded() }

        await withTaskGroup(of: ConnectionMonitor.ServerStatus?.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    do { _ = try await http.requestData(method: "GET", path: "/api/v2/account/me"); return nil } catch {
                        return await ConnectionMonitor.shared.serverStatus
                    }
                }
            }
            for await verdict in group { XCTAssertEqual(verdict, .unreachable) }
        }
        XCTAssertEqual(stub.requests.filter { $0.path == ConnectionMonitor.healthPath }.count, 1)
    }

    /// The health endpoint itself may be the one that fails, behind a proxy.
    func testAnAnswerToAnythingElseOutweighsASilentHealthCheck() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in
            try await Task.sleep(for: .milliseconds(400))
            throw URLError(.networkConnectionLost)
        }
        stub.route(StubURLProtocol.path("/api/v2/account/me")) { _ in .json("{}") }
        let http = try await client(stub)
        await MainActor.run { ConnectionMonitor.shared.noteServerResponded() }

        let log = await MainActor.run { ReachabilityLog() }

        async let failure: Void = ConnectionMonitor.shared.noteRequestFailed()
        try await Task.sleep(for: .milliseconds(100))
        _ = try await http.requestData(method: "GET", path: "/api/v2/account/me")
        await failure

        let current = await status, changes = await log.changes
        XCTAssertEqual(current, .reachable)
        XCTAssertEqual(changes, 0)
    }

    /// Whatever keeps failing, the refresh cannot feed itself.
    @MainActor func testAFlappingServerIsRefreshedOnceAndThenSpacedOut() async throws {
        let (rests, wake) = AsyncStream<Void>.makeStream()
        let recovery = RecoveryRefresh { for await _ in rests { return } }
        var refreshes = 0
        func flap(_ times: Int) { for _ in 0..<times { recovery.serverIsBack { refreshes += 1 } } }
        func settle(_ condition: () -> Bool) async throws {
            for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        }

        flap(40)
        XCTAssertEqual(refreshes, 1, "at once, and only once")
        wake.yield()
        try await settle { refreshes == 2 }
        XCTAssertEqual(refreshes, 2, "the last recovery is not lost")
        flap(1)
        XCTAssertEqual(refreshes, 2, "that one starts a rest as well")
        wake.yield()
        try await settle { refreshes == 3 }
        wake.yield()
        try await settle { !recovery.isResting }
        XCTAssertEqual(refreshes, 3, "nothing is owed")
        flap(1)
        XCTAssertEqual(refreshes, 4, "a later outage counts anew")
        wake.finish()
    }
}

/// Counts how often the shared monitor changes its mind, as SwiftUI sees it.
@MainActor
private final class ReachabilityLog {
    private(set) var changes = 0

    init() { watch() }

    private func watch() {
        withObservationTracking { _ = ConnectionMonitor.shared.isServerReachable } onChange: { [weak self] in
            Task { @MainActor in
                self?.changes += 1
                self?.watch()
            }
        }
    }
}

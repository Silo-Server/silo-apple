import Foundation
import XCTest
@testable import Silo

/// The reachability probe asks the active server for its public health
/// endpoint without credentials, so a dead session cannot make a live server
/// look unreachable or start a token refresh.
final class ConnectionMonitorProbeTests: XCTestCase {
    private static let serverURL = "https://probe.example"

    private func client(
        _ stub: StubURLProtocol.Handler, route: LocalRoute? = nil, profileProof: String? = nil
    ) async throws -> HTTPClient {
        let name = "ConnectionMonitorProbeTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        addTeardownBlock {
            _ = await tokens.clearTokens()
            UserDefaults().removePersistentDomain(forName: name)
            await MainActor.run {
                ConnectionMonitor.shared.healthClientProvider = { .shared }
                ConnectionMonitor.shared.healthDeadline = .seconds(5)
                ConnectionMonitor.shared.activeServerIdProvider = { ServerRegistry.shared.activeServerId }
                ConnectionMonitor.shared.noteServerResponded()
            }
        }
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl(Self.serverURL)
        await tokens.setProfileId("profile")
        let saved = await tokens.saveTokens(accessToken: "expired", refreshToken: "revoked")
        XCTAssertTrue(saved)
        // A profile proof belongs to a signed-in account: set before the sign-in
        // it is refused, and the probe would have none to leak.
        if let profileProof {
            let kept = await tokens.setProfileToken(profileProof)
            XCTAssertTrue(kept)
        }
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens, localRoute: { route })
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
        let http = try await client(stub, profileProof: "profile-token")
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

    /// The answer comes after the failure and before the question goes out.
    @MainActor func testAnAnswerRightAfterTheFailureCounts() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in throw URLError(.networkConnectionLost) }
        _ = try await client(stub)
        let monitor = ConnectionMonitor.shared
        monitor.noteServerResponded()

        // The main actor runs these in order, and the question only after both.
        let failure = Task { await monitor.noteRequestFailed() }
        let answer = Task { monitor.noteServerResponded() }
        await answer.value
        await failure.value

        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertEqual(status, .reachable)
    }

    /// The local route fails first, and the saved address then hangs. Whoever
    /// waits for the verdict gets it at the deadline all the same.
    @MainActor func testTheDeadlineCoversEveryAttempt() async throws {
        for answersMeanwhile in [false, true] {
            let stub = StubURLProtocol.Handler()
            stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { request in
                let isLocal = request.url?.host == "192.168.1.20"
                try await Task.sleep(for: isLocal ? .milliseconds(200) : .seconds(8))
                throw URLError(isLocal ? .cannotConnectToHost : .timedOut)
            }
            _ = try await client(stub, route: LocalRoute(
                serverID: "server", savedOrigin: Self.serverURL, localOrigin: "https://192.168.1.20", generation: 1))
            let monitor = ConnectionMonitor.shared
            monitor.healthDeadline = .milliseconds(600)
            monitor.noteServerResponded()

            let began = ContinuousClock.now
            let failure = Task { await monitor.noteRequestFailed() }
            _ = try await stub.waitForRequest { $0.url?.host == "probe.example" }
            if answersMeanwhile { monitor.noteServerResponded() }
            await failure.value

            XCTAssertLessThan(began.duration(to: .now), .seconds(4))
            XCTAssertEqual(stub.requests.map { $0.url?.host }, ["192.168.1.20", "probe.example"])
            XCTAssertEqual(status, answersMeanwhile ? .reachable : .unreachable)
        }
    }

    /// The viewer switches servers while the first one is still being asked.
    @MainActor func testEachServerIsAskedForItself() async throws {
        let stub = StubURLProtocol.Handler(), first = StubURLProtocol.Gate()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { [stub] _ in
            if stub.requests.count == 1 {
                await first.wait()
                throw URLError(.timedOut)
            }
            return .json(#"{"status":"ok"}"#)
        }
        _ = try await client(stub)
        let monitor = ConnectionMonitor.shared
        monitor.activeServerIdProvider = { "old" }
        monitor.noteServerResponded()

        let old = Task { await monitor.noteRequestFailed() }
        _ = try await stub.waitForRequest { _ in true }
        monitor.activeServerIdProvider = { "new" }
        let new = Task { await monitor.noteRequestFailed() }
        for _ in 0..<100 where stub.requests.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(stub.requests.count, 2, "the new one gets its own question")
        // Nothing the new server said may hide what the old one did.
        if stub.requests.count == 2 { await new.value }
        let answered = status
        await first.open()
        await old.value
        await new.value

        XCTAssertEqual(answered, .reachable)
        XCTAssertEqual(status, .reachable, "the silence was the old server's")
    }

    /// The old server alone, so that no answer of the new one covers for it.
    @MainActor func testASilentServerThatIsNoLongerActiveSaysNothing() async throws {
        let stub = StubURLProtocol.Handler(), asked = StubURLProtocol.Gate()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in
            await asked.wait()
            throw URLError(.timedOut)
        }
        _ = try await client(stub)
        let monitor = ConnectionMonitor.shared
        monitor.activeServerIdProvider = { "old" }
        monitor.noteServerResponded()

        let old = Task { await monitor.noteRequestFailed() }
        _ = try await stub.waitForRequest { _ in true }
        monitor.activeServerIdProvider = { "new" }
        await asked.open()
        await old.value

        XCTAssertEqual(status, .reachable)
    }

    func testProbesSpaceOutToTheRateOfALongOutage() {
        var probes = [Duration.zero]
        while probes.last! < .seconds(720) { probes.append(probes.last! + ConnectionMonitor.reprobeDelay(after: probes.last!)) }
        for (outage, late) in [(3, 1), (5, 2), (19, 5), (45, 12), (600, 15)] {
            let noticed = probes.first { $0 >= .seconds(outage) }!
            XCTAssertLessThanOrEqual(noticed - .seconds(outage), .seconds(late), "after \(outage) s")
        }
        XCTAssertLessThanOrEqual(probes.filter { $0 > .zero && $0 <= .seconds(60) }.count, 16)
        XCTAssertEqual(probes.filter { $0 > .seconds(120) && $0 <= .seconds(720) }.count, 40, "every 15 s, as in any long outage")
        XCTAssertFalse(ConnectionMonitor.isNewOutage(after: .seconds(2)), "a flapping link goes on spacing them out")
        XCTAssertTrue(ConnectionMonitor.isNewOutage(after: .seconds(30)))
        XCTAssertTrue(ConnectionMonitor.isNewOutage(after: nil))
    }

    /// The periodic probe goes by the same rule as a failed request.
    @MainActor func testAnAnswerDuringTheProbeCounts() async throws {
        let stub = StubURLProtocol.Handler(), asked = StubURLProtocol.Gate()
        stub.route(StubURLProtocol.path(ConnectionMonitor.healthPath)) { _ in
            await asked.wait()
            throw URLError(.timedOut)
        }
        let http = try await client(stub)
        let monitor = ConnectionMonitor.shared
        monitor.noteServerResponded()

        let probe = Task { await monitor.probeServer(using: http) }
        _ = try await stub.waitForRequest { _ in true }
        monitor.noteServerResponded()
        await asked.open()
        _ = await probe.value

        XCTAssertEqual(status, .reachable)
    }
}

/// The refresh after an outage, with a rest that ends when the test says so.
@MainActor
final class RecoveryRefreshTests: XCTestCase {
    private var wake: AsyncStream<Void>.Continuation!
    private var recovery: RecoveryRefresh!

    override func setUp() async throws {
        let (rests, wake) = AsyncStream<Void>.makeStream()
        self.wake = wake
        recovery = RecoveryRefresh { for await _ in rests { return } }
    }

    override func tearDown() async throws { wake.finish() }

    /// Ends the rest. Whether a refresh was due shows in `due`.
    private func endRest() async throws {
        wake.yield()
        for _ in 0..<500 where recovery.isResting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(recovery.isResting)
    }

    func testAFlappingServerIsRefreshedOnceAndThenSpacedOut() async throws {
        let now = (0..<40).filter { _ in recovery.serverIsBack(for: 1) }
        XCTAssertEqual(now, [0], "at once, and only once")
        XCTAssertEqual(recovery.count, 1, "pages retry no more often")
        try await endRest()
        XCTAssertEqual(recovery.due, 1, "the last recovery is not lost")
        XCTAssertTrue(recovery.claim(for: 1, if: true))
        XCTAssertFalse(recovery.serverIsBack(for: 1), "that one starts a rest as well")
        XCTAssertEqual(recovery.count, 2)
        try await endRest()
        XCTAssertTrue(recovery.claim(for: 1, if: true))
        try await endRest()
        XCTAssertEqual(recovery.due, 2, "nothing is owed")
        XCTAssertTrue(recovery.serverIsBack(for: 1), "a later outage counts anew")
    }

    /// The server is gone again.
    func testARefreshNobodyWantsIsDroppedAndHoldsUpNothing() async throws {
        XCTAssertTrue(recovery.serverIsBack(for: 1))
        XCTAssertFalse(recovery.serverIsBack(for: 1))
        try await endRest()
        XCTAssertFalse(recovery.claim(for: 1, if: false))
        XCTAssertFalse(recovery.isResting)
        XCTAssertFalse(recovery.claim(for: 1, if: true), "it is gone, not postponed")
        XCTAssertTrue(recovery.serverIsBack(for: 1), "the next recovery does not wait")
    }

    /// A request sent during the outage can still fail this long after it.
    func testARecoveryExplainsErrorsUntilAPageRetriesOrTimePasses() {
        for isShown in [true, false] {
            XCTAssertFalse(recovery.explainsNewError(onShownPage: isShown))
        }
        _ = recovery.serverIsBack(for: 1)
        for isShown in [true, false] {
            XCTAssertTrue(recovery.explainsNewError(onShownPage: isShown, at: .now + .seconds(19)))
            XCTAssertFalse(recovery.explainsNewError(onShownPage: isShown, at: .now + .seconds(21)))
        }
        recovery.notePageRetried()
        XCTAssertFalse(recovery.explainsNewError(onShownPage: true))
        XCTAssertTrue(recovery.explainsNewError(onShownPage: false), "a hidden page did not make that retry")
        XCTAssertFalse(recovery.explainsNewError(onShownPage: false, at: .now + .seconds(21)))
    }

    /// Another profile or server loads what it needs by itself.
    func testAnotherSessionDoesNotInheritTheRefresh() async throws {
        XCTAssertTrue(recovery.serverIsBack(for: 1))
        XCTAssertFalse(recovery.serverIsBack(for: 1))
        try await endRest()
        XCTAssertFalse(recovery.claim(for: 2, if: true))
        XCTAssertTrue(recovery.serverIsBack(for: 2))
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

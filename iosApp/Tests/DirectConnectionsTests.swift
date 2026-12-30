@testable import Silo
@_spi(Testing) @testable import SiloDirect
import XCTest

// MARK: - Fixtures

/// A status as the bundle publishes it, decoded from the contract's JSON.
private func status(_ generation: Int = 1, reason: String = "not_enrolled", actions: [String] = [],
                    engine: String = "starting", facts: [String] = [], lowPower: Bool = false,
                    path: String = "regular") -> SiloDirect.Status {
    let json = """
    {"generation":\(generation),"engine":"\(engine)","path":"\(path)","advice":"regular",\
    "advice_reason":"\(reason)","facts":[\(facts.map { "\"\($0)\"" }.joined(separator: ","))],\
    "low_power":\(lowPower),"actions":[\(actions.joined(separator: ","))]}
    """
    return try! JSONDecoder().decode(SiloDirect.Status.self, from: Data(json.utf8))
}

/// What `mediaTransport()` answers on an Automatic device with no path.
private func regularAdvice(_ reason: String = "path_unconfirmed") -> String {
    #"{"media_transport":"regular","reason":"\#(reason)","stop":false}"#
}

private let directAdvice = #"{"media_transport":"direct","reason":"","stop":false}"#

/// A status with the direct path up.
private func directStatus(_ generation: Int) -> SiloDirect.Status {
    let json = """
    {"generation":\(generation),"engine":"active","path":"direct","advice":"direct",\
    "advice_reason":"","facts":[],"low_power":false,"actions":[]}
    """
    return try! JSONDecoder().decode(SiloDirect.Status.self, from: Data(json.utf8))
}

/// A Direct-only device, as the bundle reports it: enrolled or not, off the
/// Local route and not refused, such a client is advised the direct path
/// whatever path it has.
private func directOnlyStatus(_ generation: Int, path: String, engine: String = "active", facts: [String] = [],
                              actions: [String] = []) -> SiloDirect.Status {
    let json = """
    {"generation":\(generation),"engine":"\(engine)","path":"\(path)","advice":"direct",\
    "advice_reason":"","facts":[\(facts.map { "\"\($0)\"" }.joined(separator: ","))],\
    "low_power":false,"actions":[\(actions.joined(separator: ","))]}
    """
    return try! JSONDecoder().decode(SiloDirect.Status.self, from: Data(json.utf8))
}

private let nodeKey = "nodekey:" + String(repeating: "ab", count: 32)
private let defaultStatus = status()

private func enrollAction(id: String = "a-1", enrollID: String = "e-1", path: String = "automatic") -> String {
    """
    {"id":"\(id)","type":"enroll","generation":1,"enroll_id":"\(enrollID)","reason":"missing",\
    "node_key":"\(nodeKey)","connection_path":"\(path)"}
    """
}

private func refreshAction(id: String = "r-1") -> String {
    #"{"id":"\#(id)","type":"refresh_capability","generation":1,"operation":"netmap","status":409}"#
}

private func replanAction(
    id: String = "p-1", plan: String = "plan-1", transport: String = "regular", reason: String = "path_failed"
) -> String {
    """
    {"id":"\(id)","type":"replan","generation":1,"plan_id":"\(plan)","media_transport":"\(transport)",\
    "require_http11":false,"reason":"\(reason)"}
    """
}

private func stopAction(id: String = "s-1", plan: String = "plan-1") -> String {
    #"{"id":"\#(id)","type":"stop_direct_only","generation":1,"plan_id":"\#(plan)","reason":"path_failed"}"#
}

private func reopenAction(id: String = "o-1", plans: [String]) -> String {
    let ids = plans.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"id":"\#(id)","type":"reopen_plans","generation":1,"plan_ids":[\#(ids)]}"#
}

private func sampleAction(id: String = "m-1", sample: String = "sample-1", plan: String = "plan-1") -> String {
    """
    {"id":"\(id)","type":"regular_sample","generation":1,"sample_id":"\(sample)","plan_id":"\(plan)",\
    "max_bytes":8000000,"max_ms":4000,"require_http11":false}
    """
}

/// A `playback_plan` as the server sends it, as far as the coordinator reads it.
private func serverPlan(_ id: String = "plan-1") -> Data {
    Data(#"{"plan_id":"\#(id)","stream":{"url":"/api/v2/stream/session-1","headers":{"X-Plan":"\#(id)"}}}"#.utf8)
}

private func problem(_ code: String, status: Int = 409) -> APIv2Error {
    let json = #"{"type":"https://siloserver.org/problems/\#(code)","title":"t","status":\#(status),"detail":"d"}"#
    return .problem(try! HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
}

private func auth(server: String = "registry-1", account: String = "local-1",
                  token: String = "token") -> CapturedOrdinaryRequestAuth {
    CapturedOrdinaryRequestAuth(
        account: RefreshAccountIdentity(serverId: server, serverURL: "https://silo.example",
                                        credentialGenerationID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                                        localAccountId: account),
        credentialOwner: .persistentServer(serverId: server),
        accessToken: token, profileId: "p-1", profileToken: nil)
}

private func pair(server: String = "server-1", account: String = "user-1", url: String = "https://silo.example",
                  registry: String = "registry-1", local: String = "local-1") -> DirectConnectionsCoordinator.Pair {
    DirectConnectionsCoordinator.Pair(serverID: server, accountID: account, baseURL: URL(string: url)!,
                                      registryServerID: registry, localAccountID: local)
}

/// Set when a request a test left running has its answer.
@MainActor
private final class Answered {
    var isSet = false
}

/// One list both fakes write to, so a test can read the order of calls
/// across the server and the engine.
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
}

/// The bundle's client, as far as the coordinator uses it. The test
/// publishes its statuses and reads what was called on it.
private final class FakeEngine: DirectConnectionsEngine, @unchecked Sendable {
    let log: CallLog
    let name: String
    private let lock = NSLock()
    private var continuation: AsyncStream<SiloDirect.Status>.Continuation?
    private var ticketError: Error?

    init(log: CallLog = CallLog(), name: String = "engine") {
        self.log = log
        self.name = name
    }

    var calls: [String] { log.all.filter { $0.hasPrefix(name + ".") }.map { String($0.dropFirst(name.count + 1)) } }

    func failTickets(with error: Error) { lock.withLock { ticketError = error } }

    func publish(_ status: SiloDirect.Status) {
        raise(status)
        lock.withLock { continuation }?.yield(status)
    }

    /// Makes `status` the engine's own without delivering it: what a call
    /// that raised an action leaves behind before the stream catches up.
    func raise(_ status: SiloDirect.Status) { lock.withLock { latest = status } }

    func statuses() -> AsyncStream<SiloDirect.Status> {
        let (stream, continuation) = AsyncStream.makeStream(of: SiloDirect.Status.self)
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func setCapability(_ document: String) async throws { log.add("\(name).capability \(document)") }
    func setConnectionPath(_ path: SiloDirect.ConnectionPath) async { log.add("\(name).path \(path.rawValue)") }
    /// Runs inside `setLocalRoute` before it lands.
    var duringLocalRoute: (@Sendable (Bool) async -> Void)?

    func setLocalRoute(_ active: Bool) async {
        await lock.withLock { duringLocalRoute }?(active)
        log.add("\(name).local \(active)")
    }

    func setTicket(enrollID: String, ticket: String, expiresAtUnixMs: Int64) async throws {
        log.add("\(name).ticket \(enrollID) \(ticket) \(expiresAtUnixMs)")
        if let error = lock.withLock({ ticketError }) { throw error }
    }

    func enrollFailed(enrollID: String, code: String) async throws { log.add("\(name).failed \(enrollID) [\(code)]") }
    func noteIntent(_ intent: SiloDirect.Intent) async { log.add("\(name).intent \(intent.rawValue)") }

    private var latest: SiloDirect.Status?
    /// What `mediaTransport()` answers, as the bundle's JSON.
    var advice = #"{"media_transport":"regular","reason":"not_enrolled","stop":false}"#
    /// The executor and transport of the route `openPlan` answers with.
    var routes: (executor: SiloDirect.PlanRoute.Executor, transport: SiloDirect.MediaTransport) = (.app, .regular)
    var openError: Error?
    /// Runs inside `openPlan` before it answers.
    var duringOpen: (@Sendable () async -> Void)?
    /// Runs before an authorization write reaches its route.
    var duringAuthorization: (@Sendable (String) async -> Void)?
    /// Synthetic credentials in the order they reached each gateway handle.
    private var bearerHistory: [String: [String]] = [:]
    var bearers: [String: [String]] { lock.withLock { bearerHistory } }
    private var opens = 0

    func status() async throws -> SiloDirect.Status { lock.withLock { latest } ?? defaultStatus }

    var adviceError: Error?
    /// Runs inside `mediaTransport()` before it answers.
    var duringTransport: (@Sendable () async -> Void)?

    func mediaTransport() async throws -> SiloDirect.TransportAdvice {
        log.add("\(name).transport")
        await lock.withLock { duringTransport }?()
        if let error = lock.withLock({ adviceError }) { throw error }
        return try JSONDecoder().decode(SiloDirect.TransportAdvice.self, from: Data(lock.withLock { advice }.utf8))
    }

    /// The loopback URL a gateway route of the `n`th open serves its media on.
    static func gatewayURL(_ n: Int) -> String {
        "http://127.0.0.1:5000/d/\(String(repeating: "0", count: 31))\(n)/api/v2/stream/session-1"
    }

    func openPlan(_ plan: Data, authorization: SiloDirect.MediaAuthorization) async throws -> SiloDirect.PlanRoute {
        let planID = ((try? JSONSerialization.jsonObject(with: plan)) as? [String: Any])?["plan_id"] as? String ?? "plan-1"
        log.add("\(name).open \(planID)")
        await lock.withLock { duringOpen }?()
        if let error = lock.withLock({ openError }) { throw error }
        let (executor, transport, n) = lock.withLock { () -> (SiloDirect.PlanRoute.Executor, SiloDirect.MediaTransport, Int) in
            opens += 1
            return (routes.executor, routes.transport, opens)
        }
        let opened = executor == .gateway
            ? Data(#"{"plan_id":"\#(planID)","stream":{"url":"\#(Self.gatewayURL(n))","headers":{}}}"#.utf8) : plan
        let handle = "handle-\(n)"
        if executor == .gateway {
            lock.withLock { bearerHistory[handle] = [authorization.bearer] }
        }
        return SiloDirect.PlanRoute(plan: opened, planID: planID, executor: executor, mediaTransport: transport,
                                    requireHTTP11: false, handle: handle)
    }

    func closePlan(_ route: SiloDirect.PlanRoute) async { log.add("\(name).closePlan \(route.planID) \(route.handle)") }

    func updateAuthorization(_ route: SiloDirect.PlanRoute, _ authorization: SiloDirect.MediaAuthorization) async throws {
        await lock.withLock { duringAuthorization }?(authorization.bearer)
        lock.withLock { bearerHistory[route.handle, default: []].append(authorization.bearer) }
        log.add("\(name).authorization \(route.handle)")
    }

    func dismissAction(_ actionID: String, planID: String?) async throws {
        log.add("\(name).dismiss \(actionID) \(planID ?? "-")")
    }

    func recordReading(_ reading: SiloDirect.Reading) async throws {
        log.add("\(name).reading \(reading.transport.rawValue) \(reading.kbps)kbps \(reading.bytes)B \(reading.ms)ms"
            + " lanes=\(reading.lanes) \(reading.source.rawValue) \(reading.httpProtocol.rawValue)"
            + " lower=\(reading.lowerBound) \(reading.sampleID)")
    }

    func sampleFailed(sampleID: String) async throws { log.add("\(name).sampleFailed \(sampleID)") }
    func setBackgroundMedia(_ playing: Bool) async { log.add("\(name).background \(playing)") }

    /// What the next calls of `openProbe` throw, one each.
    var probeErrors: [Error] = []

    func openProbe(sizeBytes: Int64, authorization: SiloDirect.MediaAuthorization) async throws -> SiloDirect.ProbeRoute {
        log.add("\(name).probe \(sizeBytes)")
        if let error = lock.withLock({ probeErrors.isEmpty ? nil : probeErrors.removeFirst() }) { throw error }
        return SiloDirect.ProbeRoute(url: URL(string: "http://127.0.0.1:5000/d/\(String(repeating: "1", count: 32))/api/v2/playback/bandwidth-probe")!)
    }

    func close() async {
        log.add("\(name).close")
        lock.withLock { continuation }?.finish()
    }
}

/// The server's three operations, with answers the test sets.
@MainActor
private final class FakeServer: DirectConnectionsServer {
    let log: CallLog
    var documents: [Result<Data, Error>] = []
    var document = Data(#"{"state":"available"}"#.utf8)
    var enrollment: Result<APIv2DirectConnectionEnrollment, Error> = .success(
        APIv2DirectConnectionEnrollment(ticket: "ticket-1", expiresAt: Date(timeIntervalSince1970: 1_800_000_000.5)))
    /// Enrollments and capability reads wait here until ``release()``.
    var holdsEnrollments = false
    var holdsDocuments = false
    var withdrawalHangs = false
    /// Runs while the withdrawal waits for its answer.
    var duringWithdrawal: (@MainActor () async -> Void)?
    private var held: [CheckedContinuation<Void, Never>] = []

    init(log: CallLog = CallLog()) { self.log = log }

    var calls: [String] { log.all.filter { $0.hasPrefix("server.") }.map { String($0.dropFirst(7)) } }

    func release() {
        holdsEnrollments = false
        holdsDocuments = false
        held.forEach { $0.resume() }
        held = []
    }

    func capabilityDocument(auth: CapturedOrdinaryRequestAuth) async throws -> Data {
        log.add("server.capability")
        if holdsDocuments { await withCheckedContinuation { held.append($0) } }
        if !documents.isEmpty { return try documents.removeFirst().get() }
        return document
    }

    func enroll(nodeKey: String, connectionPath: String,
                auth: CapturedOrdinaryRequestAuth) async throws -> APIv2DirectConnectionEnrollment {
        log.add("server.enroll \(nodeKey) \(connectionPath)")
        if holdsEnrollments { await withCheckedContinuation { held.append($0) } }
        return try enrollment.get()
    }

    func withdraw(auth: CapturedOrdinaryRequestAuth) async throws {
        log.add("server.withdraw")
        await duringWithdrawal?()
        if withdrawalHangs { try await Task.sleep(for: .seconds(3_600)) }
    }
}

// MARK: - Coordinator

/// What the coordinator does with the status the bundle publishes, and how
/// it ends (silo-direct contract v1, steps 4, 8 and 12).
@MainActor
final class DirectConnectionsCoordinatorTests: XCTestCase {
    private var log: CallLog!
    private var engine: FakeEngine!
    private var server: FakeServer!
    private var session: CapturedOrdinaryRequestAuth?
    private var slept: [Duration] = []
    /// Waits never end unless a test lets them, so nothing here depends on
    /// whether a timer or the work it bounds finishes first.
    private var sleepsHang = true
    private var coordinator: DirectConnectionsCoordinator!

    override func setUp() async throws {
        log = CallLog()
        engine = FakeEngine(log: log)
        server = FakeServer(log: log)
        session = auth()
        slept = []
        sleepsHang = true
        coordinator = DirectConnectionsCoordinator(
            pair: pair(), engine: engine, server: server,
            currentAuth: { [unowned self] in self.session },
            sleep: { [unowned self] delay in try await self.sleep(delay) },
            // A start's wait for the path has its own tests
            // (``DirectConnectionsStartTests``).
            startPathWait: .zero)
    }

    /// Records the wait, then waits until cancelled, or returns at once
    /// when a test has let time pass.
    private func sleep(_ delay: Duration) async throws {
        slept.append(delay)
        if sleepsHang { try await Task.sleep(for: .seconds(3_600)) }
    }

    private func settled(_ condition: @escaping @MainActor () -> Bool, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let met = await eventually { await condition() }
        XCTAssertTrue(met, message, file: file, line: line)
    }

    func testAnEnrollActionEnrollsWithItsKeyAndPathAndHandsOverTheTicket() async {
        engine.publish(status(actions: [enrollAction(path: "direct_only")]))
        await settled({ self.engine.calls.count == 1 }, "the action is answered")
        XCTAssertEqual(server.calls, ["enroll \(nodeKey) direct_only"])
        // The lease's end, as Unix milliseconds.
        XCTAssertEqual(engine.calls, ["ticket e-1 ticket-1 1800000000500"])
        XCTAssertFalse(coordinator.deviceLimitReached)
    }

    func testAnActionIsStartedOnceHoweverOftenTheStatusChanges() async {
        server.holdsEnrollments = true
        engine.publish(status(1, actions: [enrollAction()]))
        engine.publish(status(2, actions: [enrollAction()]))
        engine.publish(status(3, actions: [enrollAction()]))
        await settled({ self.coordinator.status?.generation == 3 }, "every status is read")
        XCTAssertEqual(server.calls.count, 1)
        server.release()
        await settled({ self.engine.calls.count == 1 }, "and the one answer is given")
    }

    func testAnActionThatComesBackUnderANewIDIsStartedAgain() async {
        engine.publish(status(1, actions: [enrollAction(id: "a-1", enrollID: "e-1")]))
        await settled({ self.engine.calls.count == 1 }, "the first is answered")
        engine.publish(status(2, actions: []))
        engine.publish(status(3, actions: [enrollAction(id: "a-2", enrollID: "e-2")]))
        await settled({ self.engine.calls.count == 2 }, "the renewal is answered")
        XCTAssertEqual(engine.calls.last, "ticket e-2 ticket-1 1800000000500")
    }

    func testARefusedEnrollmentAnswersWithTheServersProblemCode() async {
        server.enrollment = .failure(problem("direct_node_key_conflict"))
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the action is answered")
        XCTAssertEqual(engine.calls, ["failed e-1 [direct_node_key_conflict]"])
        XCTAssertFalse(coordinator.deviceLimitReached)
    }

    func testTheDeviceLimitIsRememberedUntilAnEnrollmentSucceeds() async {
        server.enrollment = .failure(problem("direct_device_limit"))
        engine.publish(status(1, actions: [enrollAction(id: "a-1", enrollID: "e-1")]))
        await settled({ self.engine.calls.count == 1 }, "the refusal is passed on")
        XCTAssertEqual(engine.calls, ["failed e-1 [direct_device_limit]"])
        XCTAssertTrue(coordinator.deviceLimitReached)

        server.enrollment = .success(APIv2DirectConnectionEnrollment(ticket: "ticket-2", expiresAt: Date(timeIntervalSince1970: 10)))
        engine.publish(status(2, actions: [enrollAction(id: "a-2", enrollID: "e-2")]))
        await settled({ self.engine.calls.count == 2 }, "the next enrollment is made")
        XCTAssertFalse(coordinator.deviceLimitReached)
    }

    /// With no answer there is no code to give, and the bundle retries after
    /// its own back-off.
    func testAnEnrollmentWithNoAnswerFailsWithAnEmptyCode() async {
        server.enrollment = .failure(HTTPError.network(underlying: URLError(.timedOut)))
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the action is answered")
        XCTAssertEqual(engine.calls, ["failed e-1 []"])
    }

    /// No profile is selected, or another account is in use: nothing can
    /// call the server as this account.
    func testWithoutASessionNoEnrollmentIsSent() async {
        session = nil
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the action is answered")
        XCTAssertEqual(engine.calls, ["failed e-1 []"])
        XCTAssertEqual(server.calls, [])
    }

    func testATicketForAnActionThatWasReplacedIsDropped() async {
        engine.failTickets(with: SiloDirectError.native(#"{"code":"stale"}"#))
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the ticket is offered")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(engine.calls, ["ticket e-1 ticket-1 1800000000500"], "and nothing is failed after it")
    }

    func testATicketTheBundleRefusesRetiresTheAction() async {
        engine.failTickets(with: SiloDirectError.native(#"{"code":"invalid_argument","detail":"the ticket"}"#))
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 2 }, "the action is retired")
        XCTAssertEqual(engine.calls.last, "failed e-1 []")
    }

    func testARefreshCapabilityActionRefetchesTheDocumentAsFetched() async {
        server.document = Data(#"{"state":"available","hosts":[ ]}"#.utf8)
        engine.publish(status(actions: [refreshAction()]))
        await settled({ self.engine.calls.count == 1 }, "the document is handed over")
        XCTAssertEqual(engine.calls, [#"capability {"state":"available","hosts":[ ]}"#])
        XCTAssertEqual(slept, [])
    }

    func testAFailedRefetchIsTriedAgainAfterADelay() async {
        sleepsHang = false
        server.documents = [.failure(problem("dependency_unavailable", status: 503)), .success(Data("{}".utf8))]
        engine.publish(status(actions: [refreshAction()]))
        await settled({ self.engine.calls.count == 1 }, "the second read is handed over")
        XCTAssertEqual(server.calls, ["capability", "capability"])
        XCTAssertEqual(slept, [.seconds(5)])
    }

    func testARefetchStopsAfterItsLastRetry() async {
        sleepsHang = false
        server.documents = Array(repeating: .failure(problem("dependency_unavailable", status: 503)), count: 5)
        engine.publish(status(actions: [refreshAction()]))
        await settled({ self.slept.count == 2 }, "both retries wait")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(server.calls.count, 3)
        XCTAssertEqual(engine.calls, [])
    }

    /// A later bundle can list an action this app does not know. It is
    /// skipped, and the actions it does know are still done.
    func testAnActionOfAnUnknownTypeIsSkipped() async {
        engine.publish(status(actions: [#"{"id":"x-1","type":"future_thing","generation":1}"#, enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the known action is answered")
        XCTAssertEqual(server.calls, ["enroll \(nodeKey) automatic"])
    }

    /// The contract's order: withdraw with the login session, then close.
    /// The caller discards the credentials only after both.
    func testSigningOutWithdrawsTheEnrollmentThenClosesTheClient() async {
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the device enrolls")
        await coordinator.signOut(expectedGeneration: session?.account.credentialGenerationID)
        XCTAssertEqual(Array(log.all.suffix(2)), ["server.withdraw", "engine.close"])
    }

    func testADetachedClientNeverWithdrawsWithAReplacementLogin() async {
        await coordinator.signOut(expectedGeneration: UUID())
        XCTAssertEqual(log.all, ["engine.close"])
    }

    /// Withdrawing ends the engine's ticket, and the engine answers by
    /// asking to enroll again. Seen on a live server: answering that enrolls
    /// the device again a moment after it was withdrawn.
    func testTheEnrollActionAWithdrawalProvokesIsNotAnswered() async {
        engine.publish(status(1, actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the device enrolls")
        server.duringWithdrawal = { [unowned self] in
            self.engine.publish(status(2, actions: [enrollAction(id: "a-2", enrollID: "e-2")]))
            for _ in 0..<20 { await Task.yield() }
        }
        await coordinator.signOut()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(server.calls, ["enroll \(nodeKey) automatic", "withdraw"])
        XCTAssertEqual(engine.calls.last, "close")
    }

    /// An enrollment on its way when sign-out begins is ended first, so it
    /// cannot reach the server after the withdrawal.
    func testAnEnrollmentInProgressEndsBeforeTheWithdrawal() async {
        engine.publish(status(1, actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the device enrolls")
        server.holdsEnrollments = true
        engine.publish(status(2, actions: [enrollAction(id: "a-2", enrollID: "e-2")]))
        await settled({ self.server.calls.count == 2 }, "the renewal is on its way")
        let coordinator = coordinator!
        let signOut = Task { await coordinator.signOut() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(server.calls.contains("withdraw"), "the withdrawal waits for the enrollment to end")
        server.release()
        await signOut.value
        XCTAssertEqual(Array(log.all.suffix(2)), ["server.withdraw", "engine.close"])
    }

    /// An enrollment lasts ten minutes and outlives the app, so a launch
    /// that has not enrolled yet still withdraws: the server may hold the
    /// one the last launch made.
    func testSigningOutWithdrawsEvenWhenThisLaunchNeverEnrolled() async {
        engine.publish(status())
        await settled({ self.coordinator.status != nil }, "the status is read")
        await coordinator.signOut()
        XCTAssertEqual(log.all, ["server.withdraw", "engine.close"])
    }

    func testAServerWhoseDocumentRulesDirectOutIsNotAskedToWithdraw() async {
        engine.publish(status(reason: "capability_unavailable"))
        await settled({ self.coordinator.status != nil }, "the status is read")
        await coordinator.signOut()
        XCTAssertEqual(log.all, ["engine.close"])
    }

    /// The withdrawal is profile-scoped on the server. With no profile
    /// selected it cannot be sent; the server withdraws at logout.
    func testWithNoProfileSelectedSignOutOnlyClosesTheClient() async {
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the device enrolls")
        session = nil
        await coordinator.signOut()
        XCTAssertEqual(log.all.last, "engine.close")
        XCTAssertFalse(server.calls.contains("withdraw"))
    }

    /// Sign-out never waits on the network past the limit: the server
    /// withdraws the enrollment itself when the session ends.
    func testAWithdrawalWithNoAnswerDoesNotHoldSignOut() async {
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the device enrolls")
        server.withdrawalHangs = true
        sleepsHang = false
        await coordinator.signOut()
        XCTAssertTrue(slept.contains(DirectConnectionsCoordinator.withdrawalTimeout))
        XCTAssertEqual(engine.calls.last, "close")
        await settled({ self.server.calls.contains("withdraw") }, "the withdrawal was sent")
    }

    func testAClosedCoordinatorAnswersNothing() async {
        await coordinator.close()
        await coordinator.close()
        engine.publish(status(actions: [enrollAction()]))
        await coordinator.noteIntent(.play)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(log.all, ["engine.close"])
    }

    /// The node key is stored under this name, so two pairs must never spell
    /// the same one, and every address of one server must spell the same.
    func testTheStorageKeyNamesOneServerAndOneAccount() {
        XCTAssertEqual(pair(server: "abc", account: "42").storageKey, "silo-direct-v1:3:abc2:42")
        XCTAssertNotEqual(pair(server: "ab", account: "c").storageKey, pair(server: "a", account: "bc").storageKey)
        XCTAssertNotEqual(pair(server: "a1", account: "1:b").storageKey, pair(server: "a", account: "11:b").storageKey)
        XCTAssertEqual(pair(url: "https://silo.example").storageKey,
                       pair(url: "https://10.0.0.2:8443", registry: "registry-2").storageKey)
        XCTAssertNotEqual(pair(url: "https://silo.example"), pair(url: "https://10.0.0.2:8443"))
    }
}

// MARK: - The account in use

/// Which account gets a client, when it is made, and when it closes
/// (silo-direct contract v1, steps 2, 3 and 12).
@MainActor
final class DirectConnectionsTests: XCTestCase {
    private var log: CallLog!
    private var server: FakeServer!
    private var resolution = DirectConnections.Resolution.signedOut
    private var learned: [DirectConnections.MissingIdentity] = []
    /// What ``learned`` turns the resolution into.
    private var afterLearning: DirectConnections.Resolution?
    private var localRoute = false
    private var engines: [FakeEngine] = []
    private var made: [String] = []
    private var refusesEngines = false
    private var signedOut = false
    private var waits: [Duration] = []
    /// The Connection path kept for each saved account, by "server/account".
    private var comparisons: [String: DirectRouteComparison] = [:]
    /// The networks where the direct path kept stalling.
    private var stalled: Set<String> = []
    private var network = "home"
    private var storedPaths: [String: DirectConnectionPath] = [:]
    /// The choice of the account the tests sign in.
    private var storedPath: DirectConnectionPath {
        get { storedPaths["registry-1/local-1"] ?? .automatic }
        set { storedPaths["registry-1/local-1"] = newValue }
    }
    private var savedPaths: [String] = []
    private var accountInUse: AccountSelection? = AccountSelection(serverId: "registry-1", localAccountId: "local-1")
    /// What the engines made from now on answer `mediaTransport()` with.
    private var engineAdvice: String?
    private var environment: DirectConnections.Environment!
    private var direct: DirectConnections!

    private struct Refused: Error {}

    override func setUp() async throws {
        log = CallLog()
        server = FakeServer(log: log)
        resolution = .identified(pair(), auth: auth())
        learned = []
        afterLearning = nil
        localRoute = false
        engines = []
        made = []
        refusesEngines = false
        signedOut = false
        waits = []
        storedPaths = [:]
        savedPaths = []
        accountInUse = AccountSelection(serverId: "registry-1", localAccountId: "local-1")
        engineAdvice = nil
        environment = DirectConnections.Environment(
            resolve: { [unowned self] in self.resolution },
            learn: { [unowned self] missing in
                self.learned.append(missing)
                if let next = self.afterLearning { self.resolution = next }
            },
            server: server,
            makeEngine: { [unowned self] baseURL, deviceID, storageKey in
                try await self.makeEngine("\(baseURL.absoluteString) \(deviceID) \(storageKey)")
            },
            deviceID: { "device-1" },
            accountInUse: { [unowned self] in self.accountInUse },
            connectionPath: { [unowned self] account in
                self.storedPaths["\(account.serverId)/\(account.localAccountId)"] ?? .automatic
            },
            saveConnectionPath: { [unowned self] path, account in
                let key = "\(account.serverId)/\(account.localAccountId)"
                self.storedPaths[key] = path
                self.savedPaths.append("\(key) \(path.rawValue)")
            },
            routeComparison: { [unowned self] account, network in
                account.localAccountId == "local-1" ? self.comparisons[network] : nil
            },
            saveRouteComparison: { [unowned self] comparison, _, network in self.comparisons[network] = comparison },
            directStalled: { [unowned self] account, network in
                account.localAccountId == "local-1" && self.stalled.contains(network)
            },
            saveDirectStalled: { [unowned self] stalled, _, network in
                if stalled { self.stalled.insert(network) } else { self.stalled.remove(network) }
            },
            network: { [unowned self] in self.network },
            localRouteActive: { [unowned self] registryServerID in self.localRoute && registryServerID == "registry-1" }
        )
        // The tests of a start's wait and of the engine's lifetime set these.
        environment.startPathWait = .zero
        environment.engineRenewal = nil
        direct = DirectConnections(environment: environment)
    }

    private func record(_ delay: Duration) { waits.append(delay) }

    private func makeEngine(_ description: String) throws -> FakeEngine {
        if refusesEngines { throw Refused() }
        made.append(description)
        let engine = FakeEngine(log: log, name: "engine\(engines.count + 1)")
        if let engineAdvice { engine.advice = engineAdvice }
        engines.append(engine)
        return engine
    }

    private func settled(_ condition: @escaping @MainActor () -> Bool, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let met = await eventually { await condition() }
        XCTAssertTrue(met, message, file: file, line: line)
    }

    func testTheFirstDocumentMakesTheClientAndHandsOverTheInputs() async {
        localRoute = true
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(made, ["https://silo.example device-1 silo-direct-v1:8:server-16:user-1"])
        XCTAssertEqual(log.all, [
            "server.capability", "engine1.path automatic", "engine1.local true",
            #"engine1.capability {"state":"available"}"#,
        ])
    }

    /// A server without the operation, or one that cannot be reached, has
    /// served no document: nothing is created for it.
    func testNoClientIsMadeWithoutADocument() async {
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(made, [])
        XCTAssertNil(direct.coordinator)
    }

    func testALaterRefreshReusesTheClient() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.refresh(reason: "foreground_refresh")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(engines[0].calls.filter { $0.hasPrefix("capability") }.count, 2)
    }

    /// A client is named by the server's `server_id` and the account's ID,
    /// so none is made until the app knows both.
    func testAMissingIdentityIsAskedForOnceAndMakesNoClient() async {
        resolution = .unidentified(registryServerID: "registry-1", localAccountID: "local-1", missing: .serverID)
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(learned, [.serverID])
        XCTAssertEqual(server.calls, [])
        XCTAssertEqual(made, [])
    }

    func testAnIdentityLearnedDuringTheRefreshMakesTheClient() async {
        resolution = .unidentified(registryServerID: "registry-1", localAccountID: "local-1", missing: .accountID)
        afterLearning = .identified(pair(), auth: auth())
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(learned, [.accountID])
        XCTAssertEqual(made.count, 1)
    }

    /// The three server operations are profile-scoped: with no profile
    /// selected nothing is fetched, and the client stays as it is.
    func testWithNoProfileSelectedNothingIsFetchedAndTheClientStays() async {
        await direct.refresh(reason: "session_hydrate")
        resolution = .identified(pair(), auth: nil)
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(server.calls, ["capability"])
        XCTAssertEqual(engines[0].calls.contains("close"), false)
    }

    func testAnotherAccountClosesTheClientAndMakesItsOwn() async {
        await direct.refresh(reason: "session_hydrate")
        resolution = .identified(pair(account: "user-2", local: "local-2"), auth: auth(account: "local-2"))
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(engines[0].calls.last, "close")
        XCTAssertEqual(made.last, "https://silo.example device-1 silo-direct-v1:8:server-16:user-2")
        XCTAssertFalse(server.calls.contains("withdraw"), "a switch is not a sign-out")
    }

    /// Another verified address of the same server is another client, and
    /// the node key follows it there.
    func testAnotherAddressOfTheServerMakesANewClientWithTheSameStorageKey() async {
        await direct.refresh(reason: "session_hydrate")
        resolution = .identified(pair(url: "https://silo.example/silo", registry: "registry-2"),
                                 auth: auth(server: "registry-2"))
        await direct.refresh(reason: "session_hydrate")
        XCTAssertEqual(engines[0].calls.last, "close")
        XCTAssertEqual(made, [
            "https://silo.example device-1 silo-direct-v1:8:server-16:user-1",
            "https://silo.example/silo device-1 silo-direct-v1:8:server-16:user-1",
        ])
    }

    func testAnAccountThatChangedWhileTheDocumentWasReadGetsNoClient() async {
        server.holdsDocuments = true
        let direct = direct!
        let refresh = Task { await direct.refresh(reason: "session_hydrate") }
        await settled({ self.server.calls == ["capability"] }, "the document is requested")
        resolution = .identified(pair(account: "user-2", local: "local-2"), auth: auth(account: "local-2"))
        server.release()
        await refresh.value
        XCTAssertEqual(made, [], "the document was the first account's")
        XCTAssertNil(direct.coordinator)
    }

    func testATemporaryIdentityLeavesTheClientAlone() async {
        await direct.refresh(reason: "session_hydrate")
        resolution = .temporary
        await direct.refresh(reason: "foreground_refresh")
        direct.accountChanged()
        direct.notePlayCommitted()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(server.calls, ["capability"])
        XCTAssertFalse(engines[0].calls.contains("close"))
        XCTAssertFalse(engines[0].calls.contains("intent play"), "Direct is not used under a temporary identity")
    }

    /// The safety net for the paths that lose their credentials without a
    /// sign-out (a rejected session): the client closes, and nothing can be
    /// withdrawn.
    func testAnAccountThatIsNoLongerSignedInClosesTheClient() async {
        await direct.refresh(reason: "session_hydrate")
        resolution = .signedOut
        direct.accountChanged()
        await settled({ self.engines[0].calls.last == "close" }, "the client closes")
        XCTAssertFalse(server.calls.contains("withdraw"))
        XCTAssertNil(direct.coordinator)
    }

    func testSigningOutWithdrawsAndClosesBeforeItReturns() async {
        await direct.refresh(reason: "session_hydrate")
        engines[0].publish(status(actions: [enrollAction()]))
        await settled({ self.engines[0].calls.contains { $0.hasPrefix("ticket") } }, "the device enrolls")
        await direct.signOut(registryServerID: "registry-1", localAccountID: "local-1")
        XCTAssertEqual(Array(log.all.suffix(2)), ["server.withdraw", "engine1.close"])
        XCTAssertNil(direct.coordinator)
    }

    func testRefusingServerRemovalLeavesTheClientAndItsRoutesIntact() async throws {
        await direct.refresh(reason: "session_hydrate")
        let client = try XCTUnwrap(direct.coordinator)
        engines[0].routes = (.gateway, .direct)
        let opened = try await client.openPlan(serverPlan())
        let route = try XCTUnwrap(opened).route
        XCTAssertTrue(route.usesGateway)
        let accepted = await direct.signOut(registryServerID: "registry-1", localAccountID: nil, onlyIf: { false })
        XCTAssertFalse(accepted)
        XCTAssertTrue(direct.coordinator === client)
        XCTAssertFalse(server.calls.contains("withdraw"))
        XCTAssertFalse(engines[0].calls.contains("close"))
        await client.closePlan(route.id)
        XCTAssertEqual(engines[0].calls.last, "closePlan plan-1 handle-1")
    }

    func testServerRemovalJoinsAccountSignOut() async {
        await assertSharedWithdrawal(firstAccount: "local-1", secondAccount: nil)
    }

    func testAccountSignOutJoinsServerRemoval() async {
        await assertSharedWithdrawal(firstAccount: nil, secondAccount: "local-1")
    }

    private func assertSharedWithdrawal(firstAccount: String?, secondAccount: String?) async {
        let direct = direct!
        await direct.refresh(reason: "session_hydrate")
        let (wait, release) = AsyncStream.makeStream(of: Void.self)
        server.duringWithdrawal = { for await _ in wait {} }
        let first = Task { await direct.signOut(registryServerID: "registry-1", localAccountID: firstAccount) }
        await settled({ self.server.calls.contains("withdraw") }, "the first withdrawal is in flight")
        let entered = Answered()
        let second = Task {
            await direct.signOut(registryServerID: "registry-1", localAccountID: secondAccount, onlyIf: {
                entered.isSet = true
                return true
            })
            self.log.add("second returned")
        }
        await settled({ entered.isSet }, "the overlapping sign-out reached its guard")
        XCTAssertFalse(log.all.contains("second returned"))
        release.finish()
        _ = await first.value
        await second.value
        XCTAssertEqual(Array(log.all.suffix(3)), ["server.withdraw", "engine1.close", "second returned"])
        XCTAssertEqual(server.calls.filter { $0 == "withdraw" }.count, 1)
    }

    /// Between the withdrawal and the moment the credentials go, the account
    /// is still signed in. A refresh that lands there must not bring its
    /// client back.
    func testNoClientIsMadeForAnAccountWhileItSignsOut() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.signOut(registryServerID: "registry-1", localAccountID: "local-1")
        await direct.refresh(reason: "foreground_refresh")
        XCTAssertEqual(made.count, 1)
        XCTAssertNil(direct.coordinator)
        XCTAssertEqual(server.calls.filter { $0 == "capability" }.count, 1, "nothing is read for it either")
    }

    /// A sign-out that is refused leaves the account signed in with its
    /// enrollment withdrawn. Its client is made again once the sign-out is
    /// over.
    func testARefusedSignOutGetsItsClientBack() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.signOut(registryServerID: "registry-1", localAccountID: "local-1")
        direct.signOutEnded(registryServerID: "registry-1", localAccountID: "local-1")
        await settled({ self.made.count == 2 }, "the client is made again")
        XCTAssertNotNil(direct.coordinator)
    }

    func testASignOutThatFinishedLeavesNoClient() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.signOut(registryServerID: "registry-1", localAccountID: "local-1")
        resolution = .signedOut
        direct.signOutEnded(registryServerID: "registry-1", localAccountID: "local-1")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(made.count, 1)
        XCTAssertNil(direct.coordinator)
    }

    /// Signing out is bounded by the withdrawal alone: it does not wait for
    /// a capability read that is slow to answer, and the client that read
    /// would have made is not made.
    func testSigningOutDoesNotWaitBehindARefreshInProgress() async {
        server.holdsDocuments = true
        let direct = direct!
        let refresh = Task { await direct.refresh(reason: "session_hydrate") }
        await settled({ self.server.calls == ["capability"] }, "the document is requested")
        Task {
            await direct.signOut(registryServerID: "registry-1", localAccountID: "local-1")
            self.signedOut = true
        }
        await settled({ self.signedOut }, "sign-out returns while the read is still out")
        server.release()
        await refresh.value
        XCTAssertEqual(made, [], "the read's client is not made for an account that is signing out")
    }

    func testSigningOutOfAnotherAccountLeavesTheClient() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.signOut(registryServerID: "registry-1", localAccountID: "local-2")
        await direct.signOut(registryServerID: "registry-2", localAccountID: nil)
        XCTAssertFalse(engines[0].calls.contains("close"))
    }

    func testADelayedTokenNotificationUsesTheCurrentAccountBearer() async throws {
        await direct.refresh(reason: "session_hydrate")
        let client = try XCTUnwrap(direct.coordinator)
        engines[0].routes = (.gateway, .direct)
        _ = try await client.openPlan(serverPlan())
        resolution = .identified(pair(), auth: auth(token: "first"))
        direct.accessTokenRefreshed(registryServerID: "registry-1", localAccountID: "local-1")
        resolution = .identified(pair(), auth: auth(token: "latest"))
        await settled({ self.engines[0].calls.contains("authorization handle-1") }, "the gateway received the refresh")
        XCTAssertEqual(engines[0].bearers["handle-1"], ["token", "latest"])
    }

    func testTheLocalRouteIsHandedOverWhenItChanges() async {
        await direct.refresh(reason: "session_hydrate")
        localRoute = true
        direct.localRouteChanged()
        await settled({ self.engines[0].calls.last == "local true" }, "the route in use is reported")
        localRoute = false
        direct.localRouteChanged()
        await settled({ self.engines[0].calls.last == "local false" }, "and so is its end")
    }

    func testIntentIsReportedForTheAccountInUse() async {
        await direct.refresh(reason: "session_hydrate")
        direct.noteDetailOpened()
        await settled({ self.engines[0].calls.last == "intent detail" }, "the detail page is reported")
        direct.notePlayCommitted()
        await settled({ self.engines[0].calls.last == "intent play" }, "and the play")
    }

    /// A server that is not ready yet answers 503 and asks for another try
    /// in a few seconds. One more read follows, and no more than one.
    func testAnUnavailableCapabilityIsReadOnceMoreAfterTheServersDelay() async {
        var environment: DirectConnections.Environment = self.environment
        environment.sleep = { [unowned self] delay in await self.record(delay) }
        let direct = DirectConnections(environment: environment)
        server.documents = [.failure(problem("dependency_unavailable", status: 503)), .success(Data("{}".utf8))]
        await direct.refresh(reason: "session_hydrate")
        await settled({ self.made.count == 1 }, "the second read makes the client")
        XCTAssertEqual(server.calls, ["capability", "capability"])
        XCTAssertEqual(waits.first, DirectConnections.unavailableRetryDelay)
    }

    func testARetriedReadThatFailsAgainIsNotRetried() async {
        var environment: DirectConnections.Environment = self.environment
        environment.sleep = { _ in }
        let direct = DirectConnections(environment: environment)
        server.documents = Array(repeating: .failure(APIv2Error.httpStatus(503)), count: 4)
        await direct.refresh(reason: "session_hydrate")
        await settled({ self.server.calls.count == 2 }, "one more read is made")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(server.calls.count, 2)
        XCTAssertEqual(made, [])
    }

    /// What a server offers in the first minutes after a restart: Direct is
    /// on, and its host takes no connections yet.
    private func capability(host state: String) -> Result<Data, Error> {
        .success(Data(#"{"state":"available","allowed":true,"hosts":[{"host_id":"api","state":"\#(state)"}]}"#.utf8))
    }

    private func readingAgainAtOnce() -> DirectConnections {
        var environment: DirectConnections.Environment = self.environment
        environment.sleep = { [unowned self] delay in await self.record(delay) }
        return DirectConnections(environment: environment)
    }

    /// Nothing announces that the host became ready, so an app opened
    /// meanwhile would stay without Direct until it was opened again.
    func testAHostThatIsNotReadyIsReadAgainUntilItIs() async {
        let direct = readingAgainAtOnce()
        server.documents = [capability(host: "unavailable"), capability(host: "draining"), capability(host: "available")]
        await direct.refresh(reason: "foreground_refresh")
        await settled({ self.server.calls.count == 3 }, "it is read until the host is ready")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(server.calls, ["capability", "capability", "capability"])
        XCTAssertEqual(waits.filter { $0 == DirectConnections.hostRetryDelay }.count, 2)
    }

    /// A server whose host never comes up, as one with several API
    /// replicas, is not asked for ever. The next read the app makes starts over.
    func testAHostThatStaysUnavailableIsReadALimitedNumberOfTimes() async {
        let direct = readingAgainAtOnce()
        let reads = 1 + DirectConnections.hostRetryLimit
        server.documents = Array(repeating: capability(host: "unavailable"), count: 4 * reads)
        await direct.refresh(reason: "foreground_refresh")
        await settled({ self.server.calls.count == reads }, "the limit is reached")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(server.calls.count, reads)

        await direct.refresh(reason: "foreground_refresh")
        await settled({ self.server.calls.count == 2 * reads }, "a new read starts over")
    }

    /// A client the bundle refuses (an address it cannot take, a key store
    /// it cannot read) leaves the account on the regular path.
    func testAClientTheBundleRefusesLeavesNone() async {
        refusesEngines = true
        await direct.refresh(reason: "session_hydrate")
        XCTAssertNil(direct.coordinator)
        direct.notePlayCommitted()
        direct.localRouteChanged()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(log.all, ["server.capability"])
    }
}

// MARK: - Which account may have a client

/// How the account in use is read (silo-direct contract v1, step 2: no
/// client before the server's `server_id` and the account's ID are known).
final class DirectConnectionsResolutionTests: XCTestCase {
    private func resolve(_ auth: CapturedOrdinaryRequestAuth, accountID: String? = "user-1",
                         serverID: String? = "server-1") -> DirectConnections.Resolution {
        DirectConnections.resolution(auth: auth, accountID: accountID, verifiedServerID: serverID)
    }

    private func session(token: String? = "token", profile: String? = "p-1", account: String? = "local-1",
                         url: String = "https://silo.example/silo",
                         owner: CapturedHTTPRequestCredentialOwner = .persistentServer(serverId: "registry-1"))
        -> CapturedOrdinaryRequestAuth {
        CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "registry-1", serverURL: url,
                                            credentialGenerationID: UUID(), localAccountId: account),
            credentialOwner: owner, accessToken: token, profileId: profile, profileToken: nil)
    }

    func testASignedInAccountWithBothIdentitiesIsNamed() {
        let auth = session()
        guard case .identified(let pair, let used) = resolve(auth) else { return XCTFail("the pair is known") }
        XCTAssertEqual(pair.storageKey, "silo-direct-v1:8:server-16:user-1")
        XCTAssertEqual(pair.baseURL.absoluteString, "https://silo.example/silo", "the saved address, path included")
        XCTAssertEqual(pair.registryServerID, "registry-1")
        XCTAssertEqual(pair.localAccountID, "local-1")
        XCTAssertEqual(used, auth)
    }

    /// The server operations are profile-scoped, so a session with no
    /// profile selected names its pair and calls nothing.
    func testWithNoProfileThePairIsNamedAndNothingCanBeCalled() {
        for profile in [nil, ""] {
            guard case .identified(_, let used) = resolve(session(profile: profile)) else {
                return XCTFail("the pair is known")
            }
            XCTAssertNil(used)
        }
    }

    func testAMissingIdentityNamesWhatIsMissing() {
        func missing(_ resolution: DirectConnections.Resolution) -> DirectConnections.MissingIdentity? {
            if case .unidentified("registry-1", "local-1", let missing) = resolution { return missing }
            return nil
        }
        XCTAssertEqual(missing(resolve(session(), accountID: nil)), .accountID)
        XCTAssertEqual(missing(resolve(session(), accountID: "")), .accountID)
        XCTAssertEqual(missing(resolve(session(), serverID: nil)), .serverID)
        XCTAssertEqual(missing(resolve(session(), serverID: "  ")), .serverID)
        XCTAssertEqual(missing(resolve(session(url: "not a url"))), .address)
    }

    func testNoCredentialsIsSignedOut() {
        XCTAssertEqual(resolve(session(token: nil)), .signedOut)
        XCTAssertEqual(resolve(session(token: "")), .signedOut)
        XCTAssertEqual(resolve(session(account: nil)), .signedOut)
    }

    /// A playback identity handed over by another device is never the
    /// signed-in account's: Direct is not used under it.
    func testATemporaryIdentityIsNeitherSignedInNorSignedOut() {
        XCTAssertEqual(resolve(session(owner: .temporary)), .temporary)
    }
}

// MARK: - Connection path

extension DirectConnectionsTests {
    /// The device's choice is kept per saved account and handed to the
    /// client when it is made and at every capability read.
    func testTheStoredConnectionPathGoesToTheClientWithTheCapability() async {
        storedPath = .directOnly
        await direct.refresh(reason: "test")
        XCTAssertTrue(engines[0].calls.contains("path direct_only"))
        XCTAssertEqual(direct.connectionPath, .directOnly)
    }

    func testChoosingAConnectionPathSavesItForTheAccountAndTellsTheClient() async {
        await direct.refresh(reason: "test")
        XCTAssertEqual(direct.connectionPath, .automatic)

        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(savedPaths, ["registry-1/local-1 direct_only"])
        XCTAssertEqual(engines[0].calls.last, "path direct_only")
        XCTAssertEqual(direct.connectionPath, .directOnly)

        // The same choice again changes nothing.
        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(savedPaths.count, 1)
    }

    /// With no client yet (the server has not served the account its
    /// capability), the choice is still the account's, and the client is
    /// made with it.
    func testAChoiceMadeWithoutAClientIsKeptForTheAccount() async {
        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(savedPaths, ["registry-1/local-1 direct_only"])

        await direct.refresh(reason: "test")
        XCTAssertTrue(engines[0].calls.contains("path direct_only"))
    }

    /// Adds "said" to the log each time this client says Direct only was
    /// chosen, until the returned token is removed.
    private func logsDirectOnlyChosen() -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: DirectConnections.directOnlyChosen, object: direct, queue: nil
        ) { [log] _ in log?.add("said") }
    }

    /// A player that hears of the choice asks for its transport at once, so
    /// the choice is said after the client holds it, and only when the
    /// account's choice became Direct only.
    func testChoosingDirectOnlyIsSaidOnceTheClientHoldsIt() async {
        await direct.refresh(reason: "test")
        let token = logsDirectOnlyChosen()
        defer { NotificationCenter.default.removeObserver(token) }

        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(Array(log.all.suffix(2)), ["engine1.path direct_only", "said"])

        // The same choice again is no change, and a play on an Automatic
        // device is held to nothing.
        await direct.setConnectionPath(.directOnly)
        await direct.setConnectionPath(.automatic)
        XCTAssertEqual(log.all.filter { $0 == "said" }.count, 1)
    }

    /// With no client the choice is the account's all the same, and a play
    /// from the saved address is one the device may no longer play.
    func testChoosingDirectOnlyIsSaidWithoutAClient() async {
        let token = logsDirectOnlyChosen()
        defer { NotificationCenter.default.removeObserver(token) }

        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(log.all, ["said"])

        // With no account selected there is nobody to choose for.
        storedPath = .automatic
        accountInUse = nil
        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(log.all, ["said"])
    }

    func testOnlyTheAccountsOwnPlaybackIsHeldToDirectOnly() async {
        await direct.refresh(reason: "test")
        XCTAssertFalse(direct.isDirectOnly(for: auth()))
        await direct.setConnectionPath(.directOnly)
        XCTAssertTrue(direct.isDirectOnly(for: auth()))
        XCTAssertFalse(direct.isDirectOnly(for: auth(account: "someone-else")), "another account made no such choice")
        // A temporary playback identity is another device's, and no saved
        // account of this one.
        let temporary = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "registry-1", serverURL: "https://silo.example",
                                            credentialGenerationID: UUID()),
            credentialOwner: .temporary, accessToken: "token", profileId: "p-1", profileToken: nil)
        XCTAssertFalse(direct.isDirectOnly(for: temporary))
        let unsaved = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "registry-1", serverURL: "https://silo.example",
                                            credentialGenerationID: UUID()),
            credentialOwner: .persistentServer(serverId: "registry-1"), accessToken: "token", profileId: "p-1",
            profileToken: nil)
        XCTAssertFalse(direct.isDirectOnly(for: unsaved), "a session with no saved account has no choice")
    }

    // MARK: Direct only without a client

    /// The choice the viewer made decides, not whether the account has a
    /// client: at app start before the first capability read returned, after
    /// one that failed, and where the bundle refused the client.
    func testAnAccountSetToDirectOnlyIsHeldToItWithoutAClient() async {
        storedPath = .directOnly
        XCTAssertNil(direct.coordinator)
        XCTAssertTrue(direct.isDirectOnly(for: auth()))
        XCTAssertEqual(direct.connectionPath, .directOnly)

        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        await direct.refresh(reason: "session_hydrate")
        XCTAssertNil(direct.coordinator)
        XCTAssertTrue(direct.isDirectOnly(for: auth()))

        refusesEngines = true
        await direct.refresh(reason: "foreground_refresh")
        XCTAssertNil(direct.coordinator)
        XCTAssertTrue(direct.isDirectOnly(for: auth()))
    }

    /// The switch back to Automatic works exactly where Direct is
    /// unavailable: with no client, and before the pair can be named.
    func testTheChoiceIsSetBackWithoutAClientOrAVerifiedIdentity() async {
        storedPath = .directOnly
        resolution = .unidentified(registryServerID: "registry-1", localAccountID: "local-1", missing: .serverID)
        await direct.setConnectionPath(.automatic)
        XCTAssertEqual(savedPaths, ["registry-1/local-1 automatic"])
        XCTAssertFalse(direct.isDirectOnly(for: auth()))
    }

    /// A start without a transport is planned as regular. A Direct-only
    /// device asked before its first capability read returned waits for the
    /// client that read makes, and sends what the client advises.
    func testARequestOnADirectOnlyDeviceWaitsForTheClientBeingMade() async {
        storedPath = .directOnly
        engineAdvice = directAdvice
        server.holdsDocuments = true
        let direct = direct!
        let refresh = Task { await direct.refresh(reason: "session_hydrate") }
        await settled({ self.server.calls == ["capability"] }, "the app's own read is in flight")

        let answered = Answered()
        let asked = Task {
            let advice = await direct.transportAdvice(for: auth(), choice: .advised)
            answered.isSet = true
            return advice
        }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(answered.isSet, "the request is not answered before the client exists")
        server.release()
        let advice = await asked.value
        await refresh.value
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(server.calls, ["capability"], "the read in flight made the client: no second one")
        XCTAssertEqual(Array(engines[0].calls.suffix(2)), ["local false", "transport"])
    }

    /// After a capability read that failed there is no client and no read
    /// in flight: the request makes one more.
    func testARequestOnADirectOnlyDeviceReadsTheCapabilityAgainForItsClient() async {
        storedPath = .directOnly
        engineAdvice = directAdvice
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        await direct.refresh(reason: "session_hydrate")
        XCTAssertNil(direct.coordinator)

        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(server.calls, ["capability", "capability"])
    }

    func testARequestOnADirectOnlyDeviceThatGetsNoClientIsToldToStop() async {
        storedPath = .directOnly
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        let start = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(start, .stop, "no start is sent: it would be planned as regular")
        XCTAssertEqual(server.calls, ["capability"])

        // A recovery of a regular plan has no regular path to go to either.
        refusesEngines = true
        let recovery = await direct.transportAdvice(
            for: auth(), choice: .recovery(planID: "plan-1", current: .regular))
        XCTAssertEqual(recovery, .stop)
        XCTAssertEqual(made, [])
    }

    /// The wait has an end: a server that does not answer the capability
    /// read does not hold the request for as long as the read may take.
    func testAClientThatDoesNotComeInTimeIsNotWaitedFor() async {
        storedPath = .directOnly
        environment.clientWait = .milliseconds(200)
        direct = DirectConnections(environment: environment)
        server.holdsDocuments = true
        let clock = ContinuousClock()
        let began = clock.now
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .stop)
        XCTAssertLessThan(clock.now - began, .seconds(3))
        // The read goes on, and makes the client for the next request.
        server.release()
        await settled({ self.direct.coordinator != nil }, "the read that was slow still makes the client")
    }

    func testARequestWhoseCallerWalkedAwayDuringTheWaitNamesNothing() async {
        storedPath = .directOnly
        server.holdsDocuments = true
        let direct = direct!
        let asked = Task { await direct.transportAdvice(for: auth(), choice: .advised) }
        await settled({ self.server.calls == ["capability"] }, "the read is in flight")
        let clock = ContinuousClock()
        let cancelled = clock.now
        asked.cancel()
        let advice = await asked.value
        XCTAssertEqual(advice, .unspecified, "the caller checks for cancellation and sends nothing")
        XCTAssertLessThan(clock.now - cancelled, DirectConnections.clientWait - .seconds(3),
                          "the wait ended with its caller, not with its limit")
        server.release()
        await settled({ self.direct.coordinator != nil }, "the read goes on without its caller")
    }

    /// On its Local route a Direct-only device plays a regular plan, so it
    /// neither waits for a client nor stops.
    func testADirectOnlyDeviceOnItsLocalRouteAsksNoClient() async {
        storedPath = .directOnly
        localRoute = true
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
    }

    /// Automatic takes the direct path whenever there is one, so a start
    /// made while the app is still opening waits for the client its first
    /// capability read makes.
    func testAnAutomaticStartMadeBeforeTheFirstReadEndsWaitsForItsClient() async {
        engineAdvice = directAdvice
        server.holdsDocuments = true
        let direct = direct!
        let refresh = Task { await direct.refresh(reason: "session_hydrate") }
        await settled({ self.server.calls == ["capability"] }, "the app's own read is in flight")

        let answered = Answered()
        let asked = Task {
            let advice = await direct.transportAdvice(for: auth(), choice: .advised)
            answered.isSet = true
            return advice
        }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(answered.isSet, "the start is not answered before the client exists")
        server.release()
        let advice = await asked.value
        await refresh.value
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(server.calls, ["capability"], "the read in flight made the client: no second one")
    }

    /// A start can come before the app has read anything, as one a deep
    /// link or another device begins: it makes the first read itself.
    func testAnAutomaticStartWithNoReadYetMakesTheFirst() async {
        engineAdvice = directAdvice
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(server.calls, ["capability"])
    }

    /// A server without Direct connections leaves no client. Its starts
    /// wait for nothing and read nothing again.
    func testAnAutomaticStartAfterAReadThatLeftNoClientWaitsForNothing() async {
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        await direct.refresh(reason: "session_hydrate")
        XCTAssertNil(direct.coordinator)
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, ["capability"], "no second read")
    }

    /// The read in flight leaves no client: the start that waited behind it
    /// makes no read of its own.
    func testAnAutomaticStartBehindAReadThatLeavesNoClientReadsNothingAgain() async {
        server.holdsDocuments = true
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        let direct = direct!
        let refresh = Task { await direct.refresh(reason: "session_hydrate") }
        await settled({ self.server.calls == ["capability"] }, "the app's own read is in flight")
        let answered = Answered()
        let asked = Task {
            let advice = await direct.transportAdvice(for: auth(), choice: .advised)
            answered.isSet = true
            return advice
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(answered.isSet, "the start waits behind the read")
        server.release()
        let advice = await asked.value
        await refresh.value
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, ["capability"])
    }

    /// Signing out ends what was read for the account. Signed in again, it
    /// has its first read to make, and a start waits for it.
    func testAnAccountSignedInAgainHasItsFirstReadToMake() async {
        engineAdvice = directAdvice
        await direct.refresh(reason: "session_hydrate")
        let signedIn = resolution
        resolution = .signedOut
        await direct.refresh(reason: "signed_out")
        XCTAssertNil(direct.coordinator)

        resolution = signedIn
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(server.calls, ["capability", "capability"], "the start made the new sign-in's first read")
    }

    /// Nothing takes the direct path while the Local route is in use, and
    /// the client hears of the route on a queued turn. An Automatic start
    /// tells it first.
    func testAnAutomaticStartOnTheLocalRouteTellsTheClientFirst() async {
        await direct.refresh(reason: "session_hydrate")
        localRoute = true
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(Array(engines[0].calls.suffix(2)), ["local true", "transport"])
    }

    /// A start can wait some seconds for its answer. A Local route that
    /// came into use meanwhile keeps it off the direct path.
    func testALocalRouteThatCameUpWhileAStartWasAdvisedKeepsItOffTheDirectPath() async {
        engineAdvice = directAdvice
        await direct.refresh(reason: "session_hydrate")
        let engine = engines[0]
        engine.duringTransport = { [unowned self] in await MainActor.run { self.localRoute = true } }
        // The bundle advises the regular path once it knows of the route.
        engine.duringLocalRoute = { active in
            if active { engine.advice = regularAdvice("local_route") }
        }
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified, "not the direct path")
        XCTAssertEqual(Array(engine.calls.suffix(3)), ["transport", "local true", "transport"])
    }

    /// On the Local route nothing takes the direct path, so no client is
    /// waited for there.
    func testAnAutomaticStartOnTheLocalRouteWaitsForNoClient() async {
        localRoute = true
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
    }

    /// A search that found nothing stands through a capability read under
    /// the same profile, and another profile gives the engine its time
    /// again.
    func testAnotherProfileGivesTheEngineItsTimeAgain() async {
        environment.startPathWait = .milliseconds(150)
        direct = DirectConnections(environment: environment)
        await direct.refresh(reason: "session_hydrate")
        func waits() -> Int { engines[0].calls.filter { $0 == "intent play" }.count }

        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(waits(), 1, "the start waited for the path")
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(waits(), 1, "the engine has had its time")

        await direct.refresh(reason: "foreground_refresh")
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(waits(), 1, "a read that changed nothing leaves that standing")

        var other = auth()
        other = CapturedOrdinaryRequestAuth(
            account: other.account, credentialOwner: other.credentialOwner,
            accessToken: other.accessToken, profileId: "p-2", profileToken: nil)
        resolution = .identified(pair(), auth: other)
        await direct.refresh(reason: "profile_selected")
        _ = await direct.transportAdvice(for: other, choice: .advised)
        XCTAssertEqual(waits(), 2)
    }

    /// Settings and the player's Switch to Automatic both set the choice
    /// here. A device that leaves Direct only after its engine has had its
    /// time without finding a path does not hold its next start for one.
    func testAStartAfterTheChoiceLeavesDirectOnlyWithoutAPathDoesNotWait() async {
        storedPath = .directOnly
        environment.startPathWait = .milliseconds(150)
        direct = DirectConnections(environment: environment)
        await direct.refresh(reason: "session_hydrate")
        engines[0].publish(directOnlyStatus(2, path: "regular"))
        await settled({ self.direct.coordinator?.status?.generation == 2 }, "the status is read")
        // The engine has its time, and more, on Direct only.
        try? await Task.sleep(for: .milliseconds(300))

        await direct.setConnectionPath(.automatic)
        XCTAssertEqual(savedPaths, ["registry-1/local-1 automatic"])
        engines[0].publish(status(3, reason: "path_unconfirmed", engine: "active"))
        await settled({ self.direct.coordinator?.status?.generation == 3 }, "the status is read")
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertFalse(engines[0].calls.contains("intent play"), "the start waited for no path")
    }

    /// Only a start waits for a client. A replan the viewer asked for holds
    /// a playing stream for nothing.
    func testAReplanTheViewerAskedForWaitsForNoClient() async {
        let advice = await direct.transportAdvice(for: auth(), choice: .advisedNow)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
    }

    /// A capability read is made when the app opens or returns to the
    /// foreground. The engine is brought up then, ahead of the first play.
    func testACapabilityReadBringsTheEngineUp() async {
        environment.engineRenewal = .seconds(3_600)
        direct = DirectConnections(environment: environment)
        await direct.refresh(reason: "session_hydrate")
        XCTAssertFalse(engines[0].calls.contains { $0.hasPrefix("intent") }, "the client has said nothing of Direct yet")
        engines[0].publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.engines[0].calls.suffix(2) == ["intent detail", "intent play"] }, "Direct is usable: the engine is woken")

        await direct.refresh(reason: "foreground_refresh")
        XCTAssertEqual(Array(engines[0].calls.suffix(3)),
                       [#"capability {"state":"available"}"#, "intent detail", "intent play"])
        // Closing the client ends the round it keeps.
        resolution = .signedOut
        await direct.refresh(reason: "signed_out")
    }

    /// Playback that never takes the direct path asks nothing of a client.
    /// Its load is what a Direct-only device refuses.
    func testPlaybackThatNeverTakesTheDirectPathWaitsForNoClient() async {
        storedPath = .directOnly
        let advice = await direct.transportAdvice(for: auth(), choice: .fixed(.regular))
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
    }

    /// Requests that wait together share one capability read: a server
    /// that cannot be reached is not asked once for each of them.
    func testRequestsThatWaitTogetherShareOneCapabilityRead() async {
        storedPath = .directOnly
        server.holdsDocuments = true
        server.documents = [.failure(APIv2Error.serverUpdateRequired)]
        let direct = direct!
        let first = Task { await direct.transportAdvice(for: auth(), choice: .advised) }
        let second = Task { await direct.transportAdvice(for: auth(), choice: .advised) }
        await settled({ self.server.calls == ["capability"] }, "one read is in flight")
        try? await Task.sleep(for: .milliseconds(100))
        server.release()
        let (one, two) = (await first.value, await second.value)
        XCTAssertEqual([one, two], [.stop, .stop])
        XCTAssertEqual(server.calls, ["capability"])
    }

    /// The wait ends without a client, and the Local route came into use
    /// meanwhile: the regular plan may play over it.
    func testALocalRouteThatCameUpDuringTheWaitLetsTheRequestGo() async {
        storedPath = .directOnly
        environment.clientWait = .milliseconds(600)
        direct = DirectConnections(environment: environment)
        server.holdsDocuments = true
        let direct = direct!
        let asked = Task { await direct.transportAdvice(for: auth(), choice: .advised) }
        await settled({ self.server.calls == ["capability"] }, "the read is in flight")
        localRoute = true
        let advice = await asked.value
        XCTAssertEqual(advice, .unspecified)
        server.release()
        await settled({ self.direct.coordinator != nil }, "the read ends")
    }

    func testAChoiceIsKeptForTheAccountInUseAndToldOnlyToItsOwnClient() async {
        await direct.refresh(reason: "session_hydrate")
        // Another account came into use; the first one's client still waits
        // to be closed.
        accountInUse = AccountSelection(serverId: "registry-1", localAccountId: "local-2")
        await direct.setConnectionPath(.directOnly)
        XCTAssertEqual(savedPaths, ["registry-1/local-2 direct_only"])
        XCTAssertFalse(engines[0].calls.contains("path direct_only"), "the choice is not the first account's")
        XCTAssertFalse(direct.isDirectOnly(for: auth()))
        XCTAssertTrue(direct.isDirectOnly(for: auth(account: "local-2")))

        // With no account selected there is nobody to keep a choice for.
        accountInUse = nil
        await direct.setConnectionPath(.automatic)
        XCTAssertEqual(savedPaths.count, 1)
        XCTAssertEqual(direct.connectionPath, .automatic)
    }

    // MARK: Direct only when the Local route goes

    /// The client hears of the Local route on a queued turn, behind any
    /// capability read. A Direct-only request tells it first, whichever way
    /// the route went, so a route that came up is not advised around.
    func testADirectOnlyRequestTellsTheClientOfTheLocalRouteFirst() async {
        storedPath = .directOnly
        await direct.refresh(reason: "session_hydrate")
        localRoute = true
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(Array(engines[0].calls.suffix(2)), ["local true", "transport"])

        // An Automatic account's advice does not turn on the route.
        storedPath = .automatic
        localRoute = false
        _ = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(Array(engines[0].calls.suffix(2)), ["transport", "transport"])
    }

    /// A regular plan played over the Local route, and the route went. The
    /// plan's own transport is a path this device may not use, so its
    /// recovery asks the client as a start does.
    func testARecoveryOfARegularPlanWhoseLocalRouteWentAsksForTheDirectPath() async {
        storedPath = .directOnly
        localRoute = true
        engineAdvice = directAdvice
        await direct.refresh(reason: "session_hydrate")
        let recovery = PlaybackTransportChoice.recovery(planID: "plan-1", current: .regular)

        let onLocalRoute = await direct.transportAdvice(for: auth(), choice: recovery)
        XCTAssertEqual(onLocalRoute, .unspecified, "on the Local route the plan keeps its own transport")
        XCTAssertFalse(engines[0].calls.contains("transport"))

        localRoute = false
        let afterItWent = await direct.transportAdvice(for: auth(), choice: recovery)
        XCTAssertEqual(afterItWent, .transport(.direct))
        // The engine is told first: it hears of the route on a queued turn.
        XCTAssertEqual(Array(engines[0].calls.suffix(2)), ["local false", "transport"])
    }

    func testAnAutomaticDevicesRecoveryKeepsThePlansOwnTransport() async {
        engineAdvice = directAdvice
        await direct.refresh(reason: "session_hydrate")
        let advice = await direct.transportAdvice(
            for: auth(), choice: .recovery(planID: "plan-1", current: .regular))
        XCTAssertEqual(advice, .unspecified)
        XCTAssertFalse(engines[0].calls.contains("transport"))
    }

    /// With no direct path and no Local route a Direct-only device is told to
    /// stop, and a stop sends no start (`PlaybackSessionTransportTests`).
    func testAnAdvisedStopReachesADirectOnlyDevicesStart() async {
        storedPath = .directOnly
        engineAdvice = #"{"media_transport":"regular","reason":"direct_unavailable","stop":true}"#
        await direct.refresh(reason: "session_hydrate")
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .stop)
    }

    // MARK: What a start, a replan and a stream may take

    /// On an Automatic device a Watch Party and an AirPlay route keep a
    /// start on the regular path. A Direct-only device has no regular path
    /// to give either: every start of its own is asked of the client.
    func testAPartyOrAnAirPlayRouteKeepsAStartOnTheRegularPathUnlessTheDeviceIsDirectOnly() {
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: false, directOnly: false), .advised)
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: true, directOnly: false),
                       .fixed(.regular), "a receiver cannot reach the gateway")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: false),
                       .fixed(.regular), "an Automatic device's party stays as it was")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: true, directOnly: true),
                       .advised, "there is no regular path to give a receiver")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: true),
                       .advised, "nor one to play a party on")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: true, directOnly: true), .advised)
    }

    /// A replan the app starts itself keeps the transport of the plan it
    /// replaces. A party whose start is fixed names that instead. On a
    /// Direct-only device a party's start is not fixed, and its replans are
    /// those of any other play.
    func testAPartysReplanNamesTheRegularPathOnlyWhereItsStartDoes() {
        let automaticParty = PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: false)
        let directOnlyParty = PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: true)
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: false, start: .advised),
                     "the plan's own transport")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: true, start: automaticParty),
                       .fixed(.regular))
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: true, start: directOnlyParty),
                     "a room's seek or a recovery keeps the plan's own transport")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: false, start: .advised),
                       .advisedNow, "asked afresh, without the start's wait for a path")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: true, start: automaticParty),
                       .fixed(.regular))
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: true, start: directOnlyParty),
                       .advisedNow)
        // An AirPlay start outside a party is fixed too, and its own replans
        // keep the plan's transport as before.
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: false, start: .fixed(.regular)))
    }

    /// A party stays on the saved address, which it can always load from
    /// again. A Direct-only device may not play from there, so its party's
    /// stream takes the Local route, and off it a regular plan is refused.
    func testAPartysStreamTakesTheLocalRouteOnlyOnADirectOnlyDevice() {
        func takesRoute(party: Bool, directOnly: Bool, offered: Bool = true, credentials: Bool = true) -> Bool {
            PlaybackTransportChoice.streamTakesLocalRoute(
                offered: offered, credentialsPerRequest: credentials, watchParty: party, directOnly: directOnly)
        }
        XCTAssertTrue(takesRoute(party: false, directOnly: false))
        XCTAssertFalse(takesRoute(party: true, directOnly: false), "an Automatic device's party stays on the saved address")
        XCTAssertTrue(takesRoute(party: true, directOnly: true))
        XCTAssertFalse(takesRoute(party: true, directOnly: true, offered: false), "the load that retries the saved address")
        XCTAssertFalse(takesRoute(party: true, directOnly: true, credentials: false))

        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: true, directOnly: true),
                       "a regular plan on the Local route plays")
        XCTAssertTrue(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: false, directOnly: true),
                      "from the saved address it is refused")
        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: true, onLocalRoute: false, directOnly: true))
        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: false, directOnly: false))
    }

    // MARK: The much faster path

    private static func comparison(regular: Int, direct: Int, lowerBound: Bool = false,
                                   at measuredAt: Date = Date()) -> DirectRouteComparison {
        DirectRouteComparison(
            regularKbps: regular, directKbps: direct, directIsLowerBound: lowerBound, measuredAt: measuredAt)
    }

    /// The server enrolls the device, so its requests name a transport.
    private func enroll() async {
        engines[0].publish(status(2, actions: [enrollAction()]))
        await settled({ self.engines[0].calls.contains { $0.hasPrefix("ticket") } }, "the device enrolls")
    }

    /// Where the regular path measured much faster, a start takes it and
    /// does not ask the engine. Another network has its own comparison.
    func testAStartTakesTheRegularPathOnlyWhereItMeasuredMuchFaster() async {
        engineAdvice = directAdvice
        await direct.refresh(reason: "test")
        await enroll()
        comparisons["home"] = Self.comparison(regular: 484_000, direct: 60_000)

        let slow = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(slow, .transport(.regular))
        let replan = await direct.transportAdvice(for: auth(), choice: .advisedNow)
        XCTAssertEqual(replan, .transport(.regular))
        XCTAssertFalse(engines[0].calls.contains("transport"))

        network = "office"
        let other = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(other, .transport(.direct))
        comparisons["office"] = Self.comparison(regular: 90_000, direct: 60_000)
        let close = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(close, .transport(.direct), "faster, but not by enough")
    }

    /// The first start after launch waits for the account's client only where
    /// it could take the direct path.
    func testAStartWithNoClientYetDoesNotWaitWhereTheRegularPathIsMuchFaster() async {
        comparisons["home"] = Self.comparison(regular: 484_000, direct: 60_000)
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
    }

    func testADirectOnlyDeviceKeepsTheDirectPathHoweverSlow() async {
        storedPath = .directOnly
        engineAdvice = directAdvice
        await direct.refresh(reason: "test")
        await enroll()
        comparisons["home"] = Self.comparison(regular: 484_000, direct: 60_000)
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .transport(.direct))
    }

    /// An automatic test compares the paths only where a direct one is up
    /// and nothing compared them lately.
    func testAComparisonIsNeededOnceWhereADirectPathIsUp() async {
        await direct.refresh(reason: "test")
        engines[0].publish(status(2, reason: "udp_blocked"))
        await settled({ self.direct.coordinator?.status?.generation == 2 }, "the status is read")
        let without = await direct.needsRouteComparison(for: auth(), network: "home", waitsForPath: false)
        XCTAssertFalse(without, "no direct path")

        engines[0].publish(directStatus(3))
        await settled({ self.direct.coordinator?.status?.path == .direct }, "the path is up")
        let needed = await direct.needsRouteComparison(for: auth(), network: "home", waitsForPath: false)
        XCTAssertTrue(needed)

        direct.record(Self.comparison(regular: 100_000, direct: 100_000), network: "home", for: auth())
        let again = await direct.needsRouteComparison(for: auth(), network: "home", waitsForPath: false)
        XCTAssertFalse(again)
        let elsewhere = await direct.needsRouteComparison(for: auth(), network: "office", waitsForPath: false)
        XCTAssertTrue(elsewhere)
    }

    /// A speed test can find a path fast that then stalls. The stall decides
    /// there, until the regular path stalls too.
    func testAStartTakesTheRegularPathWhereDirectPlaybackStalled() async {
        engineAdvice = directAdvice
        await direct.refresh(reason: "test")
        await enroll()
        comparisons["home"] = Self.comparison(regular: 200_000, direct: 420_000)
        direct.noteDirectStalled(for: auth())

        let home = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(home, .transport(.regular))
        network = "office"
        let office = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(office, .transport(.direct))

        network = "home"
        direct.noteRegularStalled(for: auth())
        let again = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(again, .transport(.direct))
    }

    /// A stalling play leaves the direct path unless a test found the
    /// regular one too slow for it, or the device plays nothing else.
    func testAStallingPlayLeavesTheDirectPathOnlyWhereTheRegularOneCarriesIt() async {
        await direct.refresh(reason: "test")
        XCTAssertTrue(direct.canLeaveStallingPath(for: auth(), kbps: 25_000), "never measured")
        comparisons["home"] = Self.comparison(regular: 31_250, direct: 420_000)
        XCTAssertTrue(direct.canLeaveStallingPath(for: auth(), kbps: 25_000))
        comparisons["home"] = Self.comparison(regular: 31_249, direct: 420_000)
        XCTAssertFalse(direct.canLeaveStallingPath(for: auth(), kbps: 25_000))

        comparisons = [:]
        await direct.coordinator?.setConnectionPath(.directOnly)
        XCTAssertFalse(direct.canLeaveStallingPath(for: auth(), kbps: 25_000))
    }

    /// `model` playing an original file over the direct path or the regular one.
    private func play(on model: PlayerViewModel, over transport: PlaybackMediaTransport) throws {
        let fixture = try APIv2FixtureTestSupport.data(named: "playback_start_opaque_ids", bundleClass: Self.self)
        var plan = try APIv2Client.playbackPlan(
            from: XCTUnwrap(JSONMemberSlice.value(of: "playback_plan", inObject: fixture)))
        XCTAssertEqual(plan.delivery, PlaybackProtocolV3.PlanDelivery.originalHTTP)
        plan.mediaTransport = transport.rawValue
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt", planAttemptId: "apple-plan:attempt",
            planAttemptKey: plan.planAttemptKey, outputContextId: nil, serverFeatures: [], plan: plan,
            route: PlaybackPlanRoute(id: UUID(), planID: plan.planId, usesGateway: transport == .direct,
                                     mediaTransport: transport, requiresHTTP11: false))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        model.stallingPathConnections = direct
        model.installPlayingProtocolV3(
            watchDetail: WatchDetail(
                contentId: "movie-1", type: "movie", title: "Movie", year: nil, overview: nil,
                versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
                seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
                effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
                effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil),
            prepared: prepared, owner: auth())
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")
    }

    /// The bridge holds no session here, so the replan gets no plan: the
    /// title plays on, and later stalls are the quality ladder's.
    func testAStallingPlayAsksForTheRegularPathOnceAndPlaysOnWithoutAnAnswer() async throws {
        await direct.refresh(reason: "test")
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(on: model, over: .direct)
        var asked = 0
        model.replanWillAsk = { asked += 1 }

        XCTAssertTrue(model.leaveStallingDirectPath())
        await settled({ asked == 1 && !model.isLoading }, "the replan ends")
        XCTAssertNil(model.error)
        XCTAssertEqual(stalled, ["home"])
        XCTAssertEqual(model.mediaTransportChoice, .advised, "it still plays on the direct path")
        XCTAssertFalse(model.leaveStallingDirectPath(), "once per title")

        try play(on: model, over: .regular)
        XCTAssertEqual(model.mediaTransportChoice, .fixed(.regular), "a track change does not go back")
        // Another version drops the plan before it asks for its own.
        try play(on: model, over: .direct)
        XCTAssertEqual(model.mediaTransportChoice, .fixed(.regular), "the choice is the title's, not the plan's")
    }

    /// The note holds with no Direct client, so it is forgotten without one.
    func testAStallOnTheRegularPathForgetsTheNetwork() async throws {
        XCTAssertNil(direct.coordinator)
        stalled = ["home", "office"]
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(on: model, over: .regular)
        XCTAssertFalse(model.leaveStallingDirectPath())
        XCTAssertEqual(stalled, ["office"])
    }

    func testATitleThatEndedLeavesNoPath() async throws {
        await direct.refresh(reason: "test")
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(on: model, over: .direct)
        model.hasReachedEndOfFile = true
        XCTAssertFalse(model.leaveStallingDirectPath())
        XCTAssertEqual(stalled, [])
    }

    func testAStalledNetworkIsRememberedForADayPerAccount() throws {
        let name = "DirectStallStoreTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let store = DirectStallStore(defaults: SharedDefaults(suite: suite, standard: suite))
        let first = pair().account, second = pair(local: "local-2").account
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000), day: TimeInterval = 86_400
        store.note(for: first, network: "home", at: start)
        XCTAssertTrue(store.hasStalled(for: first, network: "home", at: start.addingTimeInterval(day - 1)))
        XCTAssertFalse(store.hasStalled(for: first, network: "home", at: start.addingTimeInterval(day)))
        XCTAssertFalse(store.hasStalled(for: first, network: "home", at: start.addingTimeInterval(-1)), "a clock set back")
        XCTAssertFalse(store.hasStalled(for: first, network: "office", at: start))
        XCTAssertFalse(store.hasStalled(for: second, network: "home", at: start))
        store.forget(for: first, network: "home", at: start)
        XCTAssertFalse(store.hasStalled(for: first, network: "home", at: start))
        // Removing the account removes what was noted for it.
        XCTAssertTrue(AccountScopedKeyAdoption.isKey(
            DirectStallStore.key(for: first), ofAccount: "local-1", onServer: "registry-1"))
    }

    func testTheRegularPathHasToBeTwiceAsFastAsASlowDirectOne() {
        XCTAssertTrue(Self.comparison(regular: 120_000, direct: 60_000).prefersRegular)
        XCTAssertFalse(Self.comparison(regular: 119_999, direct: 60_000).prefersRegular)
        XCTAssertTrue(Self.comparison(regular: 900_000, direct: 99_999).prefersRegular)
        XCTAssertFalse(Self.comparison(regular: 900_000, direct: 100_000).prefersRegular, "fast enough for any video")
        XCTAssertFalse(Self.comparison(regular: 900_000, direct: 60_000, lowerBound: true).prefersRegular,
                       "how fast the direct path is was never seen")
    }

    func testAComparisonStandsForADayWhenItChoseRegularAndAWeekOtherwise() {
        let measured = Date(timeIntervalSinceReferenceDate: 800_000_000), day: TimeInterval = 86_400
        let regular = Self.comparison(regular: 400_000, direct: 50_000, at: measured)
        XCTAssertTrue(regular.isCurrent(at: measured.addingTimeInterval(day - 1)))
        XCTAssertFalse(regular.isCurrent(at: measured.addingTimeInterval(day)))
        let direct = Self.comparison(regular: 100_000, direct: 100_000, at: measured)
        XCTAssertTrue(direct.isCurrent(at: measured.addingTimeInterval(7 * day - 1)))
        XCTAssertFalse(direct.isCurrent(at: measured.addingTimeInterval(7 * day)))
        XCTAssertFalse(direct.isCurrent(at: measured.addingTimeInterval(-1)), "a clock set back")
    }

    func testTheComparisonStoreKeepsTheNewestNetworksOfEachAccount() throws {
        let name = "DirectRouteComparisonStoreTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let store = DirectRouteComparisonStore(defaults: SharedDefaults(suite: suite, standard: suite))
        let first = pair().account, second = pair(local: "local-2").account
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        for index in 0...DirectRouteComparisonStore.networkLimit {
            store.set(Self.comparison(regular: 100_000 + index, direct: 100_000,
                                      at: start.addingTimeInterval(TimeInterval(index))),
                      for: first, network: "network-\(index)")
        }
        let now = start.addingTimeInterval(60)
        XCTAssertNil(store.comparison(for: first, network: "network-0", at: now), "the oldest made room")
        XCTAssertEqual(store.comparison(for: first, network: "network-1", at: now)?.regularKbps, 100_001)
        XCTAssertNil(store.comparison(for: second, network: "network-1", at: now))
        // Removing the account removes its comparisons.
        XCTAssertTrue(AccountScopedKeyAdoption.isKey(
            DirectRouteComparisonStore.key(for: first), ofAccount: "local-1", onServer: "registry-1"))
    }

    /// Nothing is saved, so a "Direct only" that an earlier build saved, or
    /// that a debug build set, is gone at the next launch.
    func testTheConnectionPathIsKeptPerAccountWhileTheAppRuns() {
        let store = DirectConnectionPathStore()
        let first = pair(local: "local-\(UUID().uuidString)").account, second = pair(local: "local-2").account
        addTeardownBlock { store.set(.automatic, for: first) }
        XCTAssertEqual(store.path(for: first), .automatic)
        store.set(.directOnly, for: first)
        XCTAssertEqual(store.path(for: first), .directOnly)
        XCTAssertEqual(store.path(for: second), .automatic)
    }
}

// MARK: - Plans

/// How the coordinator carries a playback plan: the transport a request
/// names, the open, the actions the engine raises for an open plan, the
/// regular sample, the background claim and the media authorization
/// (silo-direct contract v1, steps 6 to 8).
@MainActor
final class DirectConnectionsPlanTests: XCTestCase {
    private var log: CallLog!
    private var engine: FakeEngine!
    private var server: FakeServer!
    private var session: CapturedOrdinaryRequestAuth?
    private var sampled: [URLRequest] = []
    private var sample: DirectConnectionsSample.Result?
    /// What the player of a plan was told.
    private var told: [PlaybackPlanAction] = []
    private var naps = 0
    private var onNap: (() -> Void)?
    private var coordinator: DirectConnectionsCoordinator!

    override func setUp() async throws {
        log = CallLog()
        engine = FakeEngine(log: log)
        server = FakeServer(log: log)
        session = auth()
        sampled = []
        sample = nil
        told = []
        naps = 0
        onNap = nil
        coordinator = DirectConnectionsCoordinator(
            pair: pair(), engine: engine, server: server,
            currentAuth: { [unowned self] in self.session },
            sleep: { [unowned self] delay in try await self.nap(delay) },
            sample: { [unowned self] request, maxBytes, maxMilliseconds in
                await self.read(request, maxBytes: maxBytes, maxMilliseconds: maxMilliseconds)
            },
            startPathWait: .zero)
    }

    /// A short wait (the reopen's poll) passes at once and is counted; a
    /// long one never ends.
    private func nap(_ delay: Duration) async throws {
        guard delay < .seconds(1) else { return try await Task.sleep(for: .seconds(3_600)) }
        naps += 1
        onNap?()
        await Task.yield()
    }

    private func read(_ request: URLRequest, maxBytes: Int64, maxMilliseconds: Int64) -> DirectConnectionsSample.Result? {
        sampled.append(request)
        log.add("sample \(maxBytes) \(maxMilliseconds)")
        return sample
    }

    private func settled(_ condition: @escaping @MainActor () -> Bool, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let met = await eventually { await condition() }
        XCTAssertTrue(met, message, file: file, line: line)
    }

    /// The server enrolls the device, which is how the coordinator learns
    /// that it takes `media_transport`.
    private func enroll() async {
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.contains { $0.hasPrefix("ticket") } }, "the device enrolls")
    }

    private func open(_ id: String = "plan-1", gateway: Bool = true) async throws -> PlaybackPlanRoute {
        engine.routes = gateway ? (.gateway, .direct) : (.app, .regular)
        let opened = try await coordinator.openPlan(serverPlan(id))
        return try XCTUnwrap(opened).route
    }

    // MARK: The transport a request names

    func testNoTransportIsNamedUntilTheServerEnrolledTheDevice() async {
        let before = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(before, .unspecified, "a server that may not know the member is sent none")
        let fixedBefore = await coordinator.transportAdvice(.fixed(.regular))
        XCTAssertEqual(fixedBefore, .unspecified)

        await enroll()
        let after = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(after, .transport(.regular))
        let fixedAfter = await coordinator.transportAdvice(.fixed(.regular))
        XCTAssertEqual(fixedAfter, .transport(.regular))
    }

    func testAnAdvisedStartNamesWhatTheEngineAdvises() async {
        await enroll()
        engine.advice = #"{"media_transport":"direct","reason":"","stop":false}"#
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        // A start that never takes the direct path does not ask.
        let asked = engine.calls.filter { $0 == "transport" }.count
        let fixed = await coordinator.transportAdvice(.fixed(.regular))
        XCTAssertEqual(fixed, .transport(.regular))
        XCTAssertEqual(engine.calls.filter { $0 == "transport" }.count, asked)
    }

    func testADirectOnlyDeviceWithNoPathIsToldToStop() async {
        await enroll()
        engine.advice = #"{"media_transport":"regular","reason":"direct_unavailable","stop":true}"#
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .stop)
        // The same for a replan the viewer asks for while it plays.
        let replan = await coordinator.transportAdvice(.advisedNow, onlyDirect: true)
        XCTAssertEqual(replan, .stop)
    }

    /// A caller that walked away gets no transport to send: it checks for
    /// cancellation itself and sends nothing.
    func testACancelledWaitForAdviceNamesNothing() async {
        await enroll()
        engine.adviceError = CancellationError()
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .unspecified)
    }

    func testARecoveryNamesTheTransportAnActionAsksForItsPlan() async {
        await enroll()
        engine.publish(status(2, actions: [replanAction(plan: "plan-1", transport: "regular")]))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")

        let asked = await coordinator.transportAdvice(.recovery(planID: "plan-1", current: .direct))
        XCTAssertEqual(asked, .transport(.regular), "the action's transport, not the failed plan's")
        let other = await coordinator.transportAdvice(.recovery(planID: "plan-2", current: .direct))
        XCTAssertEqual(other, .transport(.direct), "no action names this plan: it keeps its own")
    }

    /// The player holds a slow path's replan while its buffer lasts, so the
    /// viewer can choose Direct only before it is answered.
    func testASlowPathsReplanNamesNoRegularPathWhereOnlyTheDirectPathMayPlay() async {
        await enroll()
        engine.raise(status(2, actions: [replanAction(plan: "plan-1", reason: "udp_slow")]))
        let recovery = PlaybackTransportChoice.recovery(planID: "plan-1", current: .direct)
        let automatic = await coordinator.transportAdvice(recovery)
        XCTAssertEqual(automatic, .transport(.regular))
        let directOnly = await coordinator.transportAdvice(recovery, onlyDirect: true)
        XCTAssertEqual(directOnly, .transport(.direct))
    }

    /// A call that fails raises its action in the engine at once; the status
    /// stream delivers it a turn later.
    func testARecoveryReadsTheEnginesStatusNotTheLastOneDelivered() async {
        await enroll()
        engine.raise(status(2, actions: [replanAction(plan: "plan-1", transport: "regular")]))
        let asked = await coordinator.transportAdvice(.recovery(planID: "plan-1", current: .direct))
        XCTAssertEqual(asked, .transport(.regular))
    }

    func testARecoveryOfAPlanThatIsToStopSendsNothing() async {
        await enroll()
        engine.raise(status(2, actions: [stopAction(plan: "plan-1")]))
        let asked = await coordinator.transportAdvice(.recovery(planID: "plan-1", current: .direct))
        XCTAssertEqual(asked, .stop)
    }

    /// Where only the direct path may play (a Direct-only device off its
    /// Local route), a regular plan has no regular path to be replaced on.
    func testARecoveryOfARegularPlanAsksAfreshWhereOnlyTheDirectPathMayPlay() async {
        await enroll()
        engine.advice = #"{"media_transport":"direct","reason":"","stop":false}"#
        let regular = PlaybackTransportChoice.recovery(planID: "plan-1", current: .regular)

        let elsewhere = await coordinator.transportAdvice(regular)
        XCTAssertEqual(elsewhere, .transport(.regular), "the plan's own transport")
        XCTAssertFalse(engine.calls.contains("transport"))

        let moved = await coordinator.transportAdvice(regular, onlyDirect: true)
        XCTAssertEqual(moved, .transport(.direct))

        engine.advice = #"{"media_transport":"regular","reason":"direct_unavailable","stop":true}"#
        let stopped = await coordinator.transportAdvice(regular, onlyDirect: true)
        XCTAssertEqual(stopped, .stop)

        // A Direct plan keeps its transport, and an action still decides.
        let asked = engine.calls.filter { $0 == "transport" }.count
        let direct = await coordinator.transportAdvice(.recovery(planID: "plan-2", current: .direct), onlyDirect: true)
        XCTAssertEqual(direct, .transport(.direct))
        engine.raise(status(2, actions: [replanAction(plan: "plan-1", transport: "regular")]))
        let actioned = await coordinator.transportAdvice(regular, onlyDirect: true)
        XCTAssertEqual(actioned, .transport(.regular))
        XCTAssertEqual(engine.calls.filter { $0 == "transport" }.count, asked)
    }

    /// Two tasks tell the engine of the Local route, and the first one's
    /// call is slow. The engine still ends with the state named last.
    func testTheEngineHearsOfTheLocalRouteInTheOrderItWasTold() async {
        let log = log!
        engine.duringLocalRoute = { active in
            guard active else { return }
            log.add("engine.slow")
            try? await Task.sleep(for: .milliseconds(100))
        }
        let coordinator = coordinator!
        let up = Task { await coordinator.setLocalRoute(true) }
        await settled({ self.engine.calls.contains("slow") }, "the first call is in the engine")
        await coordinator.setLocalRoute(false)
        await up.value
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("local") }, ["local true", "local false"])
    }

    // MARK: Direct only

    func testADirectOnlyDeviceWithoutAdviceIsToldToStop() async {
        await enroll()
        engine.adviceError = SiloDirectError.native(#"{"code":"internal"}"#)
        let automatic = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(automatic, .transport(.regular))

        await coordinator.setConnectionPath(.directOnly)
        let directOnly = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(directOnly, .stop)
    }

    /// Whether a regular plan may play is the player's to judge at its
    /// load, where it knows if the Local route carries the media.
    func testADirectOnlyDeviceStillOpensARegularPlan() async throws {
        await coordinator.setConnectionPath(.directOnly)
        let regular = try await open("plan-1", gateway: false)
        XCTAssertFalse(regular.usesGateway)
    }

    /// The server plans by the enrollment it holds. After a change of path
    /// the client asks to enroll again, and a start waits for that.
    func testAChangeOfPathIsWaitedForUntilTheDeviceIsEnrolledWithIt() async {
        await enroll()
        XCTAssertEqual(coordinator.enrolledPath, .automatic)
        await coordinator.setConnectionPath(.directOnly)
        naps = 0
        onNap = { [unowned self] in
            // The client asks during the second wait.
            guard self.naps == 2 else { return }
            self.engine.publish(status(2, actions: [enrollAction(id: "a-2", enrollID: "e-2", path: "direct_only")]))
        }
        let clock = ContinuousClock()
        let began = clock.now
        await coordinator.waitUntilEnrolled(with: .directOnly)
        XCTAssertEqual(coordinator.enrolledPath, .directOnly)
        XCTAssertGreaterThanOrEqual(naps, 2, "it waited for the enrollment")
        XCTAssertLessThan(clock.now - began, DirectConnectionsCoordinator.enrollmentWait - .seconds(1),
                          "and no longer")
    }

    func testAPathChosenBeforeTheDeviceEverEnrolledIsNotWaitedFor() async {
        await coordinator.setConnectionPath(.directOnly)
        naps = 0
        await coordinator.waitUntilEnrolled(with: .directOnly)
        XCTAssertEqual(naps, 0)
    }

    // MARK: Opening and closing

    func testAGatewayRouteCarriesItsTokenAndARegularRouteNone() async throws {
        let direct = try await open("plan-1", gateway: true)
        XCTAssertTrue(direct.usesGateway)
        XCTAssertEqual(direct.mediaTransport, .direct)
        XCTAssertEqual(direct.gatewayTokens, [String(repeating: "0", count: 31) + "1"])

        let regular = try await open("plan-2", gateway: false)
        XCTAssertFalse(regular.usesGateway)
        XCTAssertEqual(regular.mediaTransport, .regular)
        XCTAssertEqual(regular.gatewayTokens, [])
        XCTAssertEqual(engine.calls, ["open plan-1", "open plan-2"])
    }

    func testWithNoSessionOfTheAccountNothingIsOpened() async throws {
        session = nil
        let opened = try await coordinator.openPlan(serverPlan())
        XCTAssertNil(opened)
        XCTAssertEqual(engine.calls, [])
    }

    /// The action a failed open raises belongs to no route, and the caller
    /// does what it asks, so it is retired.
    func testAPlanTheDirectPathCannotCarryIsRefusedAndItsActionRetired() async throws {
        let held = try await open("plan-1")
        engine.openError = SiloDirectError.native(#"{"code":"plan_not_runnable"}"#)
        engine.duringOpen = { [engine] in
            engine?.raise(status(2, actions: [
                replanAction(id: "p-1", plan: "plan-1"), replanAction(id: "p-2", plan: "plan-2"),
                replanAction(id: "p-3", plan: "plan-3"),
            ]))
        }
        do {
            _ = try await coordinator.openPlan(serverPlan("plan-2"))
            XCTFail("expected the open to be refused")
        } catch {
            XCTAssertTrue(error is PlaybackPlanNotRunnable, "\(error)")
        }
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("dismiss") }, ["dismiss p-2 -"],
                       "only the action of the plan that did not open: an open plan's is for its player, "
                           + "and another plan's for whoever opens it")
        XCTAssertTrue(held.usesGateway)
    }

    /// The token can rotate between the read and the open; the route still
    /// ends up with the current one.
    func testATokenThatRotatesWhileAPlanOpensReachesItsRoute() async throws {
        engine.duringOpen = { [unowned self] in
            await MainActor.run { self.session = auth(token: "rotated") }
        }
        _ = try await open("plan-1")
        XCTAssertEqual(engine.bearers["handle-1"], ["token", "rotated"])
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("authorization") }, ["authorization handle-1"])
    }

    func testAPlanFinishingAfterCloseIsRefused() async {
        engine.duringOpen = { [weak coordinator] in await coordinator?.close() }
        do {
            _ = try await open()
            XCTFail("a closed gateway cannot serve this route")
        } catch {
            XCTAssertTrue(error is DirectConnectionsClosed, "\(error)")
        }
        XCTAssertEqual(engine.calls, ["open plan-1", "close"])
    }

    func testAPlanFinishingDuringSignOutIsRetiredBeforeWithdrawalEnds() async {
        let (wait, release) = AsyncStream.makeStream(of: Void.self)
        engine.duringOpen = { for await _ in wait {} }
        let opening = Task { try await self.open() }
        await settled({ self.engine.calls == ["open plan-1"] }, "the engine is opening the plan")
        // Own both gates here so a missed deadline still releases both tasks.
        let (withdrawal, finishWithdrawal) = AsyncStream.makeStream(of: Void.self)
        server.duringWithdrawal = { for await _ in withdrawal {} }
        let signOut = Task { await self.coordinator.signOut() }
        await settled({ self.server.calls.contains("withdraw") }, "withdrawal began with the open pending")
        release.finish()
        await settled({ self.engine.calls.contains("closePlan plan-1 handle-1") }, "the late route was retired")
        finishWithdrawal.finish()
        await signOut.value
        do {
            _ = try await opening.value
            XCTFail("a client signing out cannot offer a new route")
        } catch {
            XCTAssertTrue(error is DirectConnectionsClosed)
        }
        XCTAssertEqual(engine.calls, ["open plan-1", "closePlan plan-1 handle-1", "close"])
    }

    func testAPlanThatCannotRunOnADirectOnlyDeviceStops() async throws {
        engine.openError = SiloDirectError.native(#"{"code":"plan_not_runnable"}"#)
        engine.duringOpen = { [engine] in engine?.raise(status(2, actions: [stopAction(id: "s-1", plan: "plan-1")])) }
        do {
            _ = try await coordinator.openPlan(serverPlan("plan-1"))
            XCTFail("expected the open to be refused")
        } catch {
            XCTAssertTrue(error is DirectOnlyUnavailable, "\(error)")
        }
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("dismiss") }, ["dismiss s-1 -"])
    }

    func testClosingAPlanEndsThatOpenOnce() async throws {
        let first = try await open("plan-1")
        let second = try await open("plan-1")
        await coordinator.closePlan(first.id)
        await coordinator.closePlan(first.id)
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("closePlan") }, ["closePlan plan-1 handle-1"])
        await coordinator.closePlan(second.id)
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("closePlan") },
                       ["closePlan plan-1 handle-1", "closePlan plan-1 handle-2"])
    }

    /// After the app returns to the foreground the engine starts again, and
    /// its own wait for the path is short. A listed plan is opened once the
    /// path is up.
    func testAReopenWaitsForTheDirectPathBeforeItOpens() async throws {
        naps = 0
        onNap = { [unowned self] in
            // The path comes up during the third wait.
            if self.naps == 3 { self.engine.publish(directStatus(5)) }
        }
        engine.routes = (.gateway, .direct)
        let clock = ContinuousClock()
        let began = clock.now
        let opened = try await coordinator.reopenPlan(serverPlan())
        XCTAssertNotNil(opened)
        XCTAssertGreaterThanOrEqual(naps, 3, "it waited for the path")
        XCTAssertLessThan(clock.now - began, DirectConnectionsCoordinator.reopenPathWait - .seconds(1),
                          "and opened as soon as the path was up")
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("open") }, ["open plan-1"])
    }

    func testAReopenWithThePathAlreadyUpOpensAtOnce() async throws {
        engine.publish(directStatus(5))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        naps = 0
        engine.routes = (.gateway, .direct)
        _ = try await coordinator.reopenPlan(serverPlan())
        XCTAssertEqual(naps, 0)
    }

    func testNothingOpensOnceSignOutHasBegun() async throws {
        await coordinator.signOut()
        do {
            _ = try await coordinator.openPlan(serverPlan())
            XCTFail("expected the open to be refused")
        } catch {
            XCTAssertTrue(error is DirectConnectionsClosed, "\(error)")
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .unspecified)
    }

    // MARK: Actions for an open plan

    func testThePlayerOfAPlanIsToldOfEachActionOnce() async throws {
        let route = try await open("plan-1")
        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }

        engine.publish(status(2, actions: [replanAction(id: "p-1", plan: "plan-1")]))
        engine.publish(status(3, actions: [replanAction(id: "p-1", plan: "plan-1")]))
        await settled({ self.coordinator.status?.generation == 3 }, "both statuses are read")
        XCTAssertEqual(told, [.replan])

        engine.publish(status(4, actions: [stopAction(id: "s-1", plan: "plan-1")]))
        await settled({ self.told.count == 2 }, "a new action is delivered")
        XCTAssertEqual(told, [.replan, .stop])
    }

    /// A slow path still serves the plan. Every other reason, one that is not
    /// known yet too, means it may bring nothing more.
    func testOnlyUdpSlowAsksToLeaveASlowPath() async throws {
        let route = try await open("plan-1")
        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }
        let reasons = ["udp_slow", "path_lost", "direct_unavailable", "a_reason_of_a_later_bundle"]
        engine.publish(status(2, actions: reasons.map { replanAction(id: $0, plan: "plan-1", reason: $0) }))
        await settled({ self.told.count == reasons.count }, "every action is delivered")
        XCTAssertEqual(told, [.leaveSlowPath, .replan, .replan, .replan])
    }

    func testAnActionForAnotherPlanIsNotDeliveredToThisPlayer() async throws {
        let route = try await open("plan-1")
        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }
        engine.publish(status(2, actions: [replanAction(id: "p-2", plan: "plan-2")]))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")
        XCTAssertEqual(told, [])
    }

    func testAnActionThatCameBeforeThePlayerIsDeliveredWhenThePlayerIsNamed() async throws {
        let route = try await open("plan-1")
        engine.publish(status(2, actions: [replanAction(id: "p-1", plan: "plan-1")]))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")

        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }
        XCTAssertEqual(told, [.replan])
    }

    /// After the app returns to the foreground: a plan a player still holds
    /// is reopened by that player, and one nobody holds is declined.
    func testAReopenGoesToThePlayersOfHeldPlansAndIsDeclinedForTheRest() async throws {
        let route = try await open("plan-1")
        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }

        engine.publish(status(2, actions: [reopenAction(id: "o-1", plans: ["plan-1", "plan-9"])]))
        await settled({ self.engine.calls.contains("dismiss o-1 plan-9") }, "the plan nobody holds is declined")
        XCTAssertEqual(told, [.reopen])
        engine.publish(status(3, actions: [reopenAction(id: "o-1", plans: ["plan-1", "plan-9"])]))
        await settled({ self.coordinator.status?.generation == 3 }, "the status is read")
        XCTAssertEqual(told, [.reopen], "once")
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("dismiss") }, ["dismiss o-1 plan-9"], "once")
    }

    /// A player that was told to reopen and then closed its plan instead:
    /// the entry is declined, or it would stay in the action for good.
    func testAReopenIsDeclinedWhenItsPlanClosesAfterThePlayerWasTold() async throws {
        let route = try await open("plan-1")
        coordinator.setPlayer(of: route.id) { [unowned self] in self.told.append($0) }
        engine.publish(status(2, actions: [reopenAction(id: "o-1", plans: ["plan-1"])]))
        await settled({ self.told == [.reopen] }, "the player is told")
        XCTAssertFalse(engine.calls.contains { $0.hasPrefix("dismiss") })

        await coordinator.closePlan(route.id)
        await settled({ self.engine.calls.contains("dismiss o-1 plan-1") }, "the closed plan's entry is declined")
    }

    // MARK: The regular sample

    func testARegularSampleReadsThePlansMediaOnTheSavedAddressAndReportsIt() async throws {
        _ = try await open("plan-1")
        sample = DirectConnectionsSample.Result(
            bytes: 2_000_000, milliseconds: 500, startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            networkProtocol: "h3", endedAtTimeLimit: true)
        engine.publish(status(2, actions: [sampleAction(sample: "sample-1", plan: "plan-1")]))
        await settled({ self.engine.calls.contains { $0.hasPrefix("reading") } }, "the reading is given")

        XCTAssertEqual(engine.calls.last, "reading regular 32000kbps 2000000B 500ms lanes=1 sample h3 lower=true sample-1")
        XCTAssertTrue(log.all.contains("sample 8000000 4000"), "within the action's limits")
        let request = try XCTUnwrap(sampled.first)
        // The server's own URL on the saved address, never the gateway's.
        XCTAssertEqual(request.url?.absoluteString, "https://silo.example/api/v2/stream/session-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plan"), "plan-1", "with the plan's stream headers")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Silo-Device-Id"), AppleDeviceIdentity.current.id)
    }

    func testASampleThatMeasuredNothingIsReportedAsFailedNeverAsANumber() async throws {
        _ = try await open("plan-1")
        sample = nil
        engine.publish(status(2, actions: [sampleAction(sample: "sample-2", plan: "plan-1")]))
        await settled({ self.engine.calls.contains("sampleFailed sample-2") }, "the failure is given")
        XCTAssertFalse(engine.calls.contains { $0.hasPrefix("reading") })
    }

    func testASampleForAPlanThatIsNotOpenFailsWithoutARequest() async {
        engine.publish(status(2, actions: [sampleAction(sample: "sample-3", plan: "plan-7")]))
        await settled({ self.engine.calls.contains("sampleFailed sample-3") }, "the failure is given")
        XCTAssertTrue(sampled.isEmpty)
    }

    func testTheProtocolOfAReadingIsTheOneTheConnectionNegotiated() {
        XCTAssertEqual(DirectConnectionsCoordinator.httpProtocol("h3"), .h3)
        XCTAssertEqual(DirectConnectionsCoordinator.httpProtocol("h3-29"), .h3)
        XCTAssertEqual(DirectConnectionsCoordinator.httpProtocol("h2"), .h2)
        XCTAssertEqual(DirectConnectionsCoordinator.httpProtocol("http/1.1"), .h1)
        XCTAssertNil(DirectConnectionsCoordinator.httpProtocol(nil))
        XCTAssertNil(DirectConnectionsCoordinator.httpProtocol("spdy/3"))
    }

    /// The engine acts on the protocol of a reading, so one that is unknown
    /// is not reported as a guess.
    func testASampleWhoseProtocolIsUnknownIsReportedAsFailed() async throws {
        _ = try await open("plan-1")
        sample = DirectConnectionsSample.Result(
            bytes: 2_000_000, milliseconds: 500, startedAt: Date(), networkProtocol: nil, endedAtTimeLimit: false)
        engine.publish(status(2, actions: [sampleAction(sample: "sample-4", plan: "plan-1")]))
        await settled({ self.engine.calls.contains("sampleFailed sample-4") }, "the failure is given")
        XCTAssertFalse(engine.calls.contains { $0.hasPrefix("reading") })
    }

    // MARK: The speed test

    private func test(_ path: DirectSpeedTestReading.Path, manual: Bool = true,
                      networkProtocol: String? = "h2") -> DirectSpeedTestReading {
        DirectSpeedTestReading(
            path: path, kbps: 48_000, lowerBound: path == .direct, bytes: 18_000_000, durationMs: 3_000,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), manual: manual, networkProtocol: networkProtocol)
    }

    func testTheDirectProbeIsOpenedWithTheTestsSize() async throws {
        let url = try await coordinator.openSpeedProbe(bytes: 500_000_000)
        XCTAssertEqual(engine.calls, ["probe 500000000"])
        XCTAssertEqual(url.host, "127.0.0.1")
    }

    private var notReady: Error { SiloDirectError.native(#"{"code":"not_ready"}"#) }

    /// From a parked engine the engine's own wait ends just before the path
    /// comes up. The test waits for the path and asks once more.
    func testAProbeTheEngineWasNotReadyForIsAskedAgainOnceThePathIsUp() async throws {
        engine.probeErrors = [notReady]
        naps = 0
        onNap = { [unowned self] in
            if self.naps == 2 { self.engine.publish(directStatus(5)) }
        }
        let url = try await coordinator.openSpeedProbe(bytes: 500_000_000)
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(engine.calls, ["probe 500000000", "probe 500000000"])
        XCTAssertGreaterThanOrEqual(naps, 2, "it waited for the path")
    }

    /// `not_ready`, still so once the path was waited for: there is no
    /// direct path, and nothing is measured another way in its place.
    func testADirectProbeWithNoPathIsUnavailable() async {
        engine.publish(directStatus(5))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        engine.probeErrors = [notReady, notReady]
        do {
            _ = try await coordinator.openSpeedProbe(bytes: 500_000_000)
            XCTFail("expected the probe to be unavailable")
        } catch {
            XCTAssertTrue(error is DirectSpeedTestUnavailable, "\(error)")
        }
        XCTAssertTrue(engine.probeErrors.isEmpty, "every refusal was met")
    }

    /// A probe that could not be asked for never got as far as having or
    /// lacking a path: another refusal of the bundle's, no token to
    /// authorize the download with, a client that is closed.
    func testADirectProbeThatCouldNotBeAskedForSaysNothingOfThePath() async {
        engine.publish(directStatus(5))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        func notStarted(_ why: String, file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await coordinator.openSpeedProbe(bytes: 500_000_000)
                XCTFail("expected no probe: \(why)", file: file, line: line)
            } catch {
                XCTAssertTrue(error is DirectSpeedTestNotStarted, "\(why): \(error)", file: file, line: line)
            }
        }
        for code in ["internal", "closed", "stale", "invalid_argument"] {
            engine.probeErrors = [SiloDirectError.native(#"{"code":"\#(code)"}"#)]
            await notStarted(code)
            XCTAssertTrue(engine.probeErrors.isEmpty, "the refusal was met")
        }
        let asked = engine.calls.filter { $0.hasPrefix("probe") }.count
        session = nil
        await notStarted("no token")
        session = auth()
        await coordinator.close()
        await notStarted("a closed client")
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("probe") }.count, asked, "neither reached the bundle")
    }

    func testEveryFinishedSpeedTestIsGivenToTheEngine() async {
        await coordinator.record(test(.regular, manual: false))
        await coordinator.record(test(.regular))
        await coordinator.record(test(.direct, networkProtocol: "http/1.1"))
        XCTAssertEqual(engine.calls, [
            "reading regular 48000kbps 18000000B 3000ms lanes=1 quick h2 lower=false ",
            "reading regular 48000kbps 18000000B 3000ms lanes=1 manual h2 lower=false ",
            "reading direct 48000kbps 18000000B 3000ms lanes=1 manual h1 lower=true ",
        ])
    }

    /// The engine weighs a regular reading by its protocol, so a regular
    /// test whose protocol is unknown is not given as a guess. A direct test
    /// read the loopback gateway, which is HTTP/1.1 by construction.
    func testARegularSpeedTestWhoseProtocolIsUnknownIsNotGiven() async {
        await coordinator.record(test(.regular, networkProtocol: nil))
        XCTAssertEqual(engine.calls, [])
        await coordinator.record(test(.direct, networkProtocol: nil))
        XCTAssertEqual(engine.calls, ["reading direct 48000kbps 18000000B 3000ms lanes=1 manual h1 lower=true "])
    }

    func testOnlyAnAccountTheServerOffersDirectToMeasuresTheDirectPath() async {
        XCTAssertFalse(coordinator.measuresDirectSpeed, "no status yet")
        engine.publish(status(2, reason: "capability_unavailable"))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")
        XCTAssertFalse(coordinator.measuresDirectSpeed)
        engine.publish(status(3, reason: "not_enrolled"))
        await settled({ self.coordinator.status?.generation == 3 }, "the status is read")
        XCTAssertTrue(coordinator.measuresDirectSpeed)
        await coordinator.signOut()
        XCTAssertFalse(coordinator.measuresDirectSpeed)
    }

    // MARK: The background claim

    func testTheGatewayIsClaimedForTheBackgroundWhileAnyPlanPlaysThere() async throws {
        let first = try await open("plan-1")
        let second = try await open("plan-2")
        func claims() -> [String] { engine.calls.filter { $0.hasPrefix("background") } }

        await coordinator.moveBackgroundMedia(from: nil, to: first.id)
        XCTAssertEqual(claims(), ["background true"])
        // A replan in the background: the claim moves to the next plan and
        // is never dropped in between, which would close the gateway.
        await coordinator.moveBackgroundMedia(from: first.id, to: second.id)
        XCTAssertEqual(claims(), ["background true"])
        await coordinator.closePlan(first.id)
        XCTAssertEqual(claims(), ["background true"], "the other plan still plays")
        // Closing a plan gives up its claim.
        await coordinator.closePlan(second.id)
        XCTAssertEqual(claims(), ["background true", "background false"])
    }

    func testAPlanThatIsNotOpenClaimsNothing() async {
        await coordinator.moveBackgroundMedia(from: nil, to: UUID())
        XCTAssertEqual(engine.calls, [])
    }

    // MARK: The media authorization

    /// A playback session keeps the token it started with; the plan it opens
    /// later must not.
    func testAPlanOpensWithTheAccountsTokenAsItIsNow() async throws {
        session = auth(token: "rotated")
        _ = try await open("plan-1")
        // Told again of the token it already has, the gateway is not called.
        _ = await coordinator.refreshAuthorization()
        XCTAssertEqual(engine.bearers["handle-1"], ["rotated"])
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("authorization") }, [])
        XCTAssertEqual(coordinator.authorizationGeneration, 0)
    }

    func testARefreshedTokenGoesToEveryGatewayRouteAndCountsOnce() async throws {
        _ = try await open("plan-1")
        _ = try await open("plan-2")
        _ = try await open("plan-3", gateway: false)
        session = auth(token: "rotated")
        _ = await coordinator.refreshAuthorization()
        XCTAssertEqual(engine.bearers, ["handle-1": ["token", "rotated"], "handle-2": ["token", "rotated"]])
        XCTAssertEqual(Set(engine.calls.filter { $0.hasPrefix("authorization") }),
                       ["authorization handle-1", "authorization handle-2"], "a regular route holds no credential")
        XCTAssertEqual(coordinator.authorizationGeneration, 1)

        _ = await coordinator.refreshAuthorization()
        XCTAssertEqual(coordinator.authorizationGeneration, 1, "the same token again changes nothing")
    }

    func testOverlappingRefreshesReadTheLatestTokenAfterEarlierWritesFinish() async throws {
        _ = try await open("plan-1")
        _ = try await open("plan-2")
        let (wait, release) = AsyncStream.makeStream(of: Void.self)
        let log = log!
        engine.duringAuthorization = { bearer in
            guard bearer == "first" else { return }
            log.add("write started")
            for await _ in wait {}
        }
        let coordinator = coordinator!
        session = auth(token: "first")
        let first = Task { await coordinator.refreshAuthorization() }
        await settled({ log.all.contains("write started") }, "the first write has not landed yet")
        session = auth(token: "second")
        let queued = Answered()
        let second = Task {
            queued.isSet = true
            return await coordinator.refreshAuthorization()
        }
        await settled({ queued.isSet }, "a second refresh is waiting")
        // A further rotation overtakes the notification still in the queue.
        session = auth(token: "latest")
        release.finish()
        _ = await first.value
        let generation = await second.value
        XCTAssertEqual(generation, 2)
        let history = ["token", "first", "latest"]
        XCTAssertEqual(engine.bearers, ["handle-1": history, "handle-2": history])
    }

    func testAnOlderRefreshCannotDowngradeARouteOpenedDuringItsTokenRead() async throws {
        let (wait, release) = AsyncStream.makeStream(of: Void.self)
        let reading = Answered()
        let client = DirectConnectionsCoordinator(
            pair: pair(), engine: engine, server: server,
            currentAuth: { [unowned self] in
                let captured = self.session
                if captured?.accessToken == "first" {
                    reading.isSet = true
                    for await _ in wait {}
                }
                return captured
            })
        addTeardownBlock { await client.close() }
        engine.routes = (.gateway, .direct)
        _ = try await client.openPlan(serverPlan())
        session = auth(token: "first")
        let refresh = Task { await client.refreshAuthorization() }
        await settled({ reading.isSet }, "the account read has captured its token")
        session = auth(token: "latest")
        let opening = Task { try await client.openPlan(serverPlan("plan-2")) }
        await settled({ client.holdsPlanForTesting("plan-2") }, "the coordinator registered the new route")
        release.finish()
        _ = await refresh.value
        _ = try await opening.value
        XCTAssertEqual(engine.bearers["handle-1"], ["token", "first", "latest"])
        XCTAssertEqual(engine.bearers["handle-2"], ["latest"])
    }
}

// MARK: - Direct by default

/// The two clocks a test moves: the coordinator's polls for the path advance
/// both, and time the device sleeps through moves only the wall's.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = SuspendingClock().now
    private var wallInstant = ContinuousClock().now

    var now: SuspendingClock.Instant { lock.withLock { instant } }
    var wall: ContinuousClock.Instant { lock.withLock { wallInstant } }
    func advance(_ duration: Duration) {
        lock.withLock {
            instant += duration
            wallInstant += duration
        }
    }
    func sleepThrough(_ duration: Duration) { lock.withLock { wallInstant += duration } }
}

/// Automatic means the direct path whenever there is one: a start waits for
/// a path that is still coming up, and the engine is kept up so that it
/// seldom has to.
@MainActor
final class DirectConnectionsStartTests: XCTestCase {
    private static let wait: Duration = .seconds(8)

    private var log: CallLog!
    private var engine: FakeEngine!
    private var server: FakeServer!
    private var session: CapturedOrdinaryRequestAuth?
    private var clock: TestClock!
    /// The polls for the path a start made.
    private var naps = 0
    private var onNap: (() -> Void)?
    /// The keep-warm rounds that began to wait for their next turn, and
    /// what lets one take it.
    private var roundsWaiting = 0
    private var turns: AsyncStream<Void>!
    private var nextTurn: AsyncStream<Void>.Continuation!
    private var appIsActive = true
    private var inBackground = false
    private var prefersRegularPath = false
    private var coordinator: DirectConnectionsCoordinator!

    override func setUp() async throws {
        log = CallLog()
        engine = FakeEngine(log: log)
        server = FakeServer(log: log)
        session = auth()
        clock = TestClock()
        naps = 0
        onNap = nil
        roundsWaiting = 0
        (turns, nextTurn) = AsyncStream.makeStream(of: Void.self)
        appIsActive = true
        inBackground = false
        prefersRegularPath = false
        make()
    }

    override func tearDown() async throws {
        await coordinator.close()
    }

    private func make(keepsWarm: Bool = false) {
        let clock = clock!
        coordinator = DirectConnectionsCoordinator(
            pair: pair(), engine: engine, server: server,
            currentAuth: { [unowned self] in self.session },
            sleep: { [unowned self] delay in try await self.sleep(delay) },
            now: { clock.now },
            wallNow: { clock.wall },
            startPathWait: Self.wait,
            engineRenewal: keepsWarm ? DirectEngineLifetime.renewal : nil,
            appIsActive: { [unowned self] in self.appIsActive },
            appIsInBackground: { [unowned self] in self.inBackground },
            prefersRegularPath: { [unowned self] in self.prefersRegularPath })
    }

    /// A poll for the path passes at once and moves the clock. A keep-warm
    /// round waits until the test gives it a turn.
    private func sleep(_ delay: Duration) async throws {
        try Task.checkCancellation()
        guard delay < .seconds(1) else {
            roundsWaiting += 1
            for await _ in turns { break }
            return try Task.checkCancellation()
        }
        naps += 1
        clock.advance(delay)
        onNap?()
        await Task.yield()
    }

    private func settled(_ condition: @escaping @MainActor () -> Bool, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let met = await eventually { await condition() }
        XCTAssertTrue(met, message, file: file, line: line)
    }

    /// The device is enrolled, so a transport is named, and the engine
    /// looks for a path it has not found: what a start in the first seconds
    /// after the app opens meets.
    private func lookForThePath(_ generation: Int = 2) async {
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.contains { $0.hasPrefix("ticket") } }, "the device enrolls")
        engine.advice = regularAdvice()
        engine.publish(status(generation, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == Int64(generation) }, "the status is read")
    }

    private var asksAndWakes: [String] { engine.calls.filter { $0 == "transport" || $0.hasPrefix("intent") } }

    // MARK: The wait of a start

    func testAnAutomaticStartWaitsForThePathThatIsComingUp() async {
        await lookForThePath()
        onNap = { [unowned self] in
            // The path comes up during the third poll.
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(3))
        }
        let began = clock.now
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(clock.now - began, .milliseconds(300), "it went out as soon as the path was up")
        XCTAssertEqual(asksAndWakes, ["transport", "intent play", "transport"],
                       "asked, woke the engine for the play, and asked again once the path was up")
    }

    /// The device can move, during the wait, to a network whose regular path
    /// is much faster.
    func testAStartThatWaitedTakesTheRegularPathWhereThatIsMuchFasterNow() async {
        await lookForThePath()
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.prefersRegularPath = true
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(3))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
    }

    /// It does not wait for a path there that it would not take.
    func testAStartStopsWaitingWhereTheRegularPathIsMuchFasterNow() async {
        await lookForThePath()
        onNap = { [unowned self] in if self.naps == 3 { self.prefersRegularPath = true } }
        let began = clock.now
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(clock.now - began, .milliseconds(300))
    }

    /// Enrollment is part of coming up: a device the server has not
    /// enrolled yet is waited for too.
    func testAStartWaitsForADeviceThatIsStillEnrolling() async {
        onNap = { [unowned self] in
            guard self.naps == 5 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(2))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 5)
    }

    func testAStartThatFindsNoPathInTimeTakesTheRegularPathAndTheNextDoesNotWait() async {
        await lookForThePath()
        let began = clock.now
        let first = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(first, .transport(.regular))
        XCTAssertEqual(clock.now - began, Self.wait)

        naps = 0
        let second = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(second, .transport(.regular))
        XCTAssertEqual(naps, 0, "the engine has had its time: nothing is waited for again")
        XCTAssertEqual(engine.calls.filter { $0 == "intent play" }.count, 1)
    }

    /// The engine gets the wait once, from when it began to look. A start
    /// waits out what is left of it.
    func testTheWaitCountsFromWhenTheEngineBeganToLook() async {
        await lookForThePath()
        clock.advance(.seconds(5))
        let began = clock.now
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(clock.now - began, .seconds(3))
    }

    /// A parked engine has not begun to look. The start wakes it, and it
    /// gets the whole wait from then.
    func testAStartThatWakesAParkedEngineGivesItTheWholeWait() async {
        engine.advice = regularAdvice()
        engine.publish(status(2, reason: "path_unconfirmed", engine: "off"))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")
        clock.advance(.seconds(60))
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, Self.wait)
        XCTAssertEqual(asksAndWakes, ["transport", "intent play"])
    }

    /// The wait is for a path that is coming up. Where the advice is
    /// regular for a reason the wait would not change, the start goes out
    /// at once: the Local route, a server that does not offer Direct, a
    /// refused enrollment, and what the bundle learned of the network.
    func testAStartWaitsForNoPathTheWaitWouldNotBring() async {
        await lookForThePath()
        for reason in ["local_route", "capability_unavailable", "device_limit", "session_expired",
                       "udp_blocked", "udp_slow", "direct_unavailable", "a_reason_of_a_later_bundle"] {
            engine.advice = regularAdvice(reason)
            let advice = await coordinator.transportAdvice(.advised)
            XCTAssertEqual(advice, .transport(.regular), reason)
        }
        XCTAssertEqual(naps, 0)
        XCTAssertFalse(engine.calls.contains("intent play"))
    }

    /// The bundle finds that the network blocks UDP while a start waits:
    /// the wait ends there. Its finding outlasts the fact, which the bundle
    /// drops after five minutes.
    func testAStartStopsWaitingWhenTheBundleFindsTheNetworkBlocksUDP() async {
        await lookForThePath()
        let blocked = status(3, reason: "udp_blocked", engine: "off", facts: ["udp_blocked"])
        onNap = { [unowned self] in
            if self.naps == 2 { self.engine.raise(blocked) }
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 2)

        // The fact has expired and the engine looks again.
        onNap = nil
        engine.publish(blocked)
        engine.publish(status(4, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        naps = 0
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 0, "a network that blocked UDP is not waited on again")
    }

    /// A capability document is read at every return to the foreground. One
    /// that changes nothing does not give the engine its time again: on a
    /// network without a direct path a start after each return would wait.
    /// One after which the server offers Direct to the account does, and so
    /// does another profile coming into use.
    func testAFailedSearchStandsThroughACapabilityReadThatChangesNothing() async {
        await lookForThePath()
        _ = await coordinator.transportAdvice(.advised)
        naps = 0
        await coordinator.setCapability(Data("{}".utf8))
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 0, "the same answer as before the read")

        engine.publish(status(3, reason: "capability_unavailable", engine: "off"))
        engine.publish(status(4, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0, "Direct came to be offered: the engine gets its time")

        naps = 0
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 0, "and has had it again")
        coordinator.profileChanged()
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, Self.wait, "another profile came into use: the whole wait again")
    }

    func testANetworkChangeGivesTheEngineItsTimeAgain() async {
        await lookForThePath()
        _ = await coordinator.transportAdvice(.advised)
        coordinator.networkChanged()
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, Self.wait, "the whole wait, on the new network")
    }

    /// A path that showed and dropped is looked for again, and a start
    /// waits for it again.
    func testAPathThatShowedEndsAFailedSearch() async {
        await lookForThePath()
        _ = await coordinator.transportAdvice(.advised)
        engine.publish(directStatus(3))
        engine.publish(status(4, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        naps = 0
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0)
    }

    /// An engine that stopped after looking the whole wait found no path:
    /// its next start is not held, as on a device in Low Power Mode, where
    /// nothing keeps the engine up between plays.
    func testAnEngineThatStoppedAfterAFruitlessSearchIsNotWaitedOnAgain() async {
        await lookForThePath()
        clock.advance(Self.wait)
        engine.publish(status(3, reason: "path_unconfirmed", engine: "off"))
        await settled({ self.coordinator.status?.generation == 3 }, "the status is read")
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 0)
        XCTAssertFalse(engine.calls.contains("intent play"))
    }

    /// An engine that never got its ticket could not look for a path. Its
    /// stopping says nothing of the network.
    func testAnEngineThatCouldNotLookIsNotSaidToHaveFoundNothing() async {
        engine.advice = regularAdvice("not_enrolled")
        engine.publish(status(2, reason: "not_enrolled"))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")
        clock.advance(Self.wait)
        engine.publish(status(3, reason: "not_enrolled", engine: "off"))
        await settled({ self.coordinator.status?.generation == 3 }, "the status is read")
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0, "the next start gives the engine its time")
    }

    /// The path is up and the advice is still regular, as while a ticket
    /// that no longer counts is renewed. A start waits for that once. The
    /// path being there does not give every start its wait again.
    func testAPathThatIsUpWithoutItsTicketIsWaitedForOnce() async {
        await lookForThePath()
        engine.advice = regularAdvice("not_enrolled")
        engine.publish(status(3, reason: "not_enrolled", engine: "active", path: "direct"))
        await settled({ self.coordinator.status?.generation == 3 }, "the status is read")
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0)
        engine.publish(status(4, reason: "not_enrolled", engine: "active", path: "direct"))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        naps = 0
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 0)
    }

    /// With the app in the background the bundle runs no engine for a plan
    /// that does not play over it. A start made there, as an autoplay under
    /// Picture in Picture, waits for nothing, and says nothing of the search.
    func testAStartInTheBackgroundWaitsForNothing() async {
        await lookForThePath()
        inBackground = true
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0)
        XCTAssertFalse(engine.calls.contains("intent play"))

        inBackground = false
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0, "back in the foreground the engine still has its time")
    }

    /// The viewer left the app while a start waited: the wait ends, and the
    /// engine, which the bundle stopped, is not said to have found nothing.
    func testAWaitTheAppLeavesEndsWithoutAFinding() async {
        await lookForThePath()
        onNap = { [unowned self] in
            if self.naps == 2 { self.inBackground = true }
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 2)

        onNap = nil
        inBackground = false
        naps = 0
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0)
    }

    /// A replan the viewer asked for takes the direct path when it is up,
    /// and holds a playing stream for no path that is not.
    func testAReplanTheViewerAskedForDoesNotWait() async {
        await lookForThePath()
        let regular = await coordinator.transportAdvice(.advisedNow)
        XCTAssertEqual(regular, .transport(.regular))
        XCTAssertEqual(naps, 0)
        engine.advice = directAdvice
        let direct = await coordinator.transportAdvice(.advisedNow)
        XCTAssertEqual(direct, .transport(.direct), "a play that began on the regular path moves when it can")
    }

    /// The bundle waits for a Direct-only device itself, and answers with
    /// the stop where there is no path. Nothing is waited for on top.
    func testADirectOnlyStartIsLeftToTheBundlesOwnWait() async {
        await lookForThePath()
        await coordinator.setConnectionPath(.directOnly)
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0)
    }

    // MARK: How long a finding stands

    /// The viewer leaves the app, which stops the engine, and returns after
    /// `time`, when it starts again. Takes two generations.
    private func leaveTheApp(for time: Duration, _ generation: Int) async {
        engine.publish(status(generation, reason: "path_unconfirmed", engine: "off"))
        await settled({ self.coordinator.status?.generation == Int64(generation) }, "the status is read")
        clock.sleepThrough(time)
        engine.publish(status(generation + 1, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == Int64(generation + 1) }, "the status is read")
    }

    /// A search that found nothing is taken at its word for ten minutes by
    /// the wall's clock, asleep or awake. After that a start gives the
    /// engine its time again.
    func testAFindingIsForgottenAfterTenMinutes() async {
        await lookForThePath()
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 80)

        await leaveTheApp(for: .seconds(540), 3)
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 80, "nine minutes on the finding stands")

        await leaveTheApp(for: .seconds(61), 5)
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(naps, 160, "after ten minutes the engine has its time again")
    }

    /// Another network while a start waits gives the engine its time
    /// again, and the start waits no longer than it was going to. That it
    /// ran out says nothing of the new search: the next start waits for
    /// what that has left.
    func testANetworkChangeDuringAWaitLeavesTheNewSearchItsTime() async {
        await lookForThePath()
        onNap = { [unowned self] in
            if self.naps == 20 { self.coordinator.networkChanged() }
        }
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, Self.wait, "the start waits out its own time and no more")

        onNap = nil
        let again = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - again, .seconds(2), "the engine had six of its eight seconds on the new network")
    }

    /// On Automatic a path lost under a play is held unavailable by the
    /// bundle for a minute, and the engine looks on. A start after that
    /// minute does not wait: the search met the finding, and has had far
    /// more than its time.
    func testAnAutomaticSearchThatMetTheBundlesFindingIsNotWaitedOnAfterIt() async {
        await lookForThePath()
        engine.publish(directStatus(3))
        engine.publish(status(4, reason: "direct_unavailable", engine: "active", facts: ["direct_unavailable"]))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        clock.advance(.seconds(60))
        engine.publish(status(5, reason: "path_unconfirmed", engine: "active"))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        clock.advance(.seconds(5))

        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
    }

    /// The status stream keeps only the newest status, so a stop and the
    /// start after it can arrive as one. An engine seen active and then
    /// starting has begun a new search, with its whole time. When the old
    /// one stopped is not known, so however long ago it began it leaves no
    /// finding.
    func testAnEngineSeenStartingAgainHasBegunANewSearch() async {
        await lookForThePath()
        for (generation, away) in [(3, Duration.seconds(5)), (5, .seconds(70))] {
            engine.publish(status(generation, reason: "path_unconfirmed", engine: "active"))
            await settled({ self.coordinator.status?.generation == Int64(generation) }, "the status is read")
            clock.advance(away)
            engine.publish(status(generation + 1, reason: "path_unconfirmed"))
            await settled({ self.coordinator.status?.generation == Int64(generation + 1) }, "the status is read")
            clock.advance(.seconds(1))

            let began = clock.now
            engine.advice = regularAdvice()
            onNap = { [unowned self] in
                // The path comes up when the new search has had its time but for a tenth of a second.
                guard self.clock.now - began == .milliseconds(6900) else { return }
                self.engine.advice = directAdvice
                self.engine.raise(directStatus(100 + generation))
            }
            let advice = await coordinator.transportAdvice(.advised)
            XCTAssertEqual(advice, .transport(.direct), "\(away)")
            XCTAssertEqual(clock.now - began, .milliseconds(6900), "\(away)")
            onNap = nil
        }
    }

    /// While the bundle holds a path unfit the engine may have the path
    /// all along, as after a server's 421. An engine that stops then has
    /// not looked and found nothing, and the next start has its wait.
    func testAStopWhileThePathIsHeldUnfitLeavesNoFinding() async {
        await lookForThePath()
        engine.publish(directStatus(3))
        engine.publish(status(4, reason: "direct_unavailable", engine: "active", facts: ["direct_unavailable"],
                              path: "direct"))
        await settled({ self.coordinator.status?.generation == 4 }, "the status is read")
        clock.advance(.seconds(30))
        engine.publish(status(5, reason: "direct_unavailable", engine: "off", facts: ["direct_unavailable"]))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        clock.advance(.seconds(150))
        engine.publish(status(6, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 6 }, "the status is read")

        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(7))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    // MARK: Leaving Direct only

    /// The device takes the Automatic path. It enrolls again with it, and
    /// until that lands its status reads as a device that never enrolled.
    private func leaveDirectOnly(_ generation: Int, engine state: String = "active", facts: [String] = [],
                                 path: String = "regular") async {
        await coordinator.setConnectionPath(.automatic)
        engine.advice = regularAdvice("not_enrolled")
        engine.publish(status(generation, reason: "not_enrolled", engine: state, facts: facts, path: path))
        await settled({ self.coordinator.status?.generation == Int64(generation) }, "the status is read")
    }

    private func directOnly(_ status: SiloDirect.Status) async {
        if coordinator.connectionPath != .directOnly { await coordinator.setConnectionPath(.directOnly) }
        engine.publish(status)
        await settled({ self.coordinator.status?.generation == status.generation }, "the status is read")
    }

    /// A Direct-only device whose engine starts and finds no path: the
    /// search begins on Direct only. The device enrolls with that path
    /// first, unless `enrolls` is false. Takes two generations.
    private func searchOnDirectOnly(_ generation: Int, enrolls: Bool = true) async {
        let asks = enrolls ? [enrollAction(id: "a-2", enrollID: "e-2", path: "direct_only")] : []
        await directOnly(directOnlyStatus(generation, path: "regular", engine: "off", actions: asks))
        if enrolls {
            await settled({ self.coordinator.enrolledPath == .directOnly }, "the device enrolls as Direct only")
        }
        await directOnly(directOnlyStatus(generation + 1, path: "regular"))
    }

    /// A Direct-only start with no direct path is stopped, after the
    /// bundle's own wait, and the Switch to Automatic it offers starts the
    /// title again at once. The engine has had its time by then, so that
    /// start does not wait for the path that was just found missing.
    func testSwitchToAutomaticAfterAStoppedStartDoesNotWait() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        engine.advice = #"{"media_transport":"regular","reason":"path_unconfirmed","stop":true}"#
        // The bundle's wait, which the fake answers at once.
        clock.advance(.seconds(10))
        let stopped = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(stopped, .stop)

        await leaveDirectOnly(5)
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")

        // A path found gives the engine its time again when it is lost.
        engine.publish(directStatus(6))
        engine.publish(status(7, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 7 }, "the status is read")
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertGreaterThan(naps, 0)
    }

    /// The engine's time is counted from when it began to look, on Direct
    /// only as on Automatic. A device that leaves Direct only five seconds
    /// into the search waits out the three that are left.
    func testAStartAfterLeavingDirectOnlyWaitsOnlyForWhatIsLeftOfTheSearch() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        clock.advance(.seconds(5))

        await leaveDirectOnly(5)
        let began = clock.now
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(clock.now - began, .seconds(3))
    }

    /// The path is lost under a Direct-only play and the bundle stops the
    /// plan, with its own finding that the path is unavailable for now.
    /// Switch to Automatic two seconds later starts again at once: while
    /// the device enrolls again the advice does not name that finding, and
    /// the status still does.
    func testSwitchToAutomaticAfterAStopDuringAPlayDoesNotWait() async {
        await lookForThePath()
        await directOnly(directOnlyStatus(3, path: "direct"))
        await directOnly(directOnlyStatus(4, path: "regular", facts: ["direct_unavailable"], actions: [stopAction()]))
        clock.advance(.seconds(2))

        await leaveDirectOnly(5, facts: ["direct_unavailable"])
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
    }

    /// The bundle holds a lost path unavailable for a minute, and the
    /// engine looks on meanwhile. A viewer who taps Switch to Automatic
    /// after that minute has an engine that has had its time, counted from
    /// the loss and not from the end of the minute.
    func testSwitchToAutomaticLongAfterAStopDuringAPlayDoesNotWait() async {
        await lookForThePath()
        await directOnly(directOnlyStatus(3, path: "direct"))
        await directOnly(directOnlyStatus(4, path: "regular", facts: ["direct_unavailable"], actions: [stopAction()]))
        clock.advance(.seconds(65))
        await directOnly(directOnlyStatus(5, path: "regular"))

        await leaveDirectOnly(6)
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
    }

    /// The engine's tick can show the path gone a second before it lists
    /// the bundle's finding. The search that began at the loss meets the
    /// finding all the same.
    func testAFindingListedAfterThePathWasLostEndsTheWaitToo() async {
        await lookForThePath()
        await directOnly(directOnlyStatus(3, path: "direct"))
        await directOnly(directOnlyStatus(4, path: "regular"))
        clock.advance(.seconds(1))
        await directOnly(directOnlyStatus(5, path: "regular", facts: ["direct_unavailable"], actions: [stopAction()]))
        clock.advance(.seconds(2))

        await leaveDirectOnly(6, facts: ["direct_unavailable"])
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
        XCTAssertFalse(engine.calls.contains("intent play"), "and wakes nothing for it")
    }

    /// A path is lost under a Direct-only play. The viewer leaves the app
    /// three seconds later and returns before the bundle's minute is over,
    /// so the engine starts again with the path still held unavailable.
    /// The minute ends, and Switch to Automatic a second later starts at
    /// once: that search met the bundle's finding, and is not waited on
    /// though the finding is gone.
    func testASearchThatBeganUnderTheBundlesFindingIsNotWaitedOnAfterIt() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        await directOnly(directOnlyStatus(5, path: "direct"))
        await directOnly(directOnlyStatus(6, path: "regular", facts: ["direct_unavailable"], actions: [stopAction()]))
        clock.advance(.seconds(3))
        await directOnly(directOnlyStatus(7, path: "regular", engine: "off", facts: ["direct_unavailable"]))
        clock.advance(.seconds(52))
        await directOnly(directOnlyStatus(8, path: "regular", facts: ["direct_unavailable"]))
        clock.advance(.seconds(5))
        await directOnly(directOnlyStatus(9, path: "regular"))
        clock.advance(.seconds(1))

        await leaveDirectOnly(10)
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
    }

    /// The same, with the return after the bundle's minute: the engine
    /// starts on a search that never met the finding, and a start waits for
    /// what that search has left.
    func testASearchThatBeganAfterTheBundlesFindingHasItsTime() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        await directOnly(directOnlyStatus(5, path: "direct"))
        await directOnly(directOnlyStatus(6, path: "regular", facts: ["direct_unavailable"], actions: [stopAction()]))
        clock.advance(.seconds(3))
        await directOnly(directOnlyStatus(7, path: "regular", engine: "off", facts: ["direct_unavailable"]))
        clock.advance(.seconds(70))
        await directOnly(directOnlyStatus(8, path: "regular"))
        clock.advance(.seconds(6))

        await leaveDirectOnly(9)
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, .seconds(2))
    }

    /// A status that carries the engine's request for a ticket is one
    /// without a ticket already, before this client has begun to answer.
    func testAStatusThatAsksForATicketHoldsNone() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        clock.advance(.seconds(10))
        server.holdsEnrollments = true
        let asks = [enrollAction(id: "a-3", enrollID: "e-3", path: "direct_only")]
        await directOnly(directOnlyStatus(5, path: "regular", actions: asks))
        await directOnly(directOnlyStatus(6, path: "regular", engine: "off", actions: asks))

        await leaveDirectOnly(7, engine: "off")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(8))
        }
        let advice = await coordinator.transportAdvice(.advised)
        server.release()
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// In Low Power Mode nothing holds the engine up, and it stops half a
    /// minute after the stopped start; it stops as well when the viewer
    /// leaves the app. A search that had its time on Direct only found
    /// nothing, and that stands as it does on Automatic: Switch to
    /// Automatic, tapped later, starts at once.
    func testASearchOnDirectOnlyThatFoundNothingStandsWhenTheEngineStops() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        clock.advance(.seconds(10))
        await directOnly(directOnlyStatus(5, path: "regular", engine: "off"))
        clock.advance(.seconds(20))

        await leaveDirectOnly(6, engine: "off")
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0, "the start goes out at once")
    }

    /// A Direct-only client's status does not say whether it is enrolled.
    /// One that holds no ticket, as while its enrollment keeps failing,
    /// cannot look: when its engine stops it has found nothing out, and the
    /// start after the switch gives the engine its time.
    func testASearchOnDirectOnlyWithoutATicketLeavesNoFinding() async {
        await lookForThePath()
        await searchOnDirectOnly(3, enrolls: false)
        clock.advance(.seconds(10))
        await directOnly(directOnlyStatus(5, path: "regular", engine: "off"))
        clock.advance(.seconds(20))

        await leaveDirectOnly(6, engine: "off")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(7))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// The engine asks for another ticket and the server gives none. From
    /// the asking on the client holds none, so the search that follows
    /// leaves no finding.
    func testASearchOnDirectOnlyAfterAnEnrollmentThatBroughtNoTicketLeavesNoFinding() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        server.enrollment = .failure(URLError(.timedOut))
        await directOnly(directOnlyStatus(5, path: "regular", engine: "off",
                                          actions: [enrollAction(id: "a-3", enrollID: "e-3", path: "direct_only")]))
        await settled({ self.engine.calls.contains { $0.hasPrefix("failed e-3") } }, "the enrollment fails")
        await directOnly(directOnlyStatus(6, path: "regular"))
        clock.advance(.seconds(10))
        await directOnly(directOnlyStatus(7, path: "regular", engine: "off"))

        await leaveDirectOnly(8, engine: "off")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(9))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// Each change of the Connection path makes the engine drop its ticket.
    /// A device that goes to Automatic and back to Direct only holds none
    /// until it has enrolled again, whatever it held before.
    func testAChangeOfPathLeavesNoTicketUntilTheDeviceEnrollsAgain() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        await coordinator.setConnectionPath(.automatic)
        await directOnly(directOnlyStatus(5, path: "regular", engine: "off"))
        await directOnly(directOnlyStatus(6, path: "regular"))
        clock.advance(.seconds(10))
        await directOnly(directOnlyStatus(7, path: "regular", engine: "off"))

        await leaveDirectOnly(8, engine: "off")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(9))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// A status the engine raised before it heard of the change still reads
    /// as a Direct-only client's: advised the direct path without having
    /// one. It is no path found, and the engine's time does not begin again.
    func testAStatusFromBeforeTheChangeDoesNotBeginTheSearchAgain() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        clock.advance(.seconds(10))
        await coordinator.setConnectionPath(.automatic)
        engine.publish(directOnlyStatus(5, path: "regular"))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")

        await leaveDirectOnly(6)
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.regular))
        XCTAssertEqual(naps, 0)
    }

    /// Another network gives the engine its time again on Direct only as it
    /// does on Automatic: a device that leaves Direct only three seconds
    /// after the change waits out the five that are left.
    func testANetworkChangeOnDirectOnlyGivesTheEngineItsTimeAgain() async {
        await lookForThePath()
        await searchOnDirectOnly(3)
        clock.advance(.seconds(10))
        coordinator.networkChanged()
        clock.advance(.seconds(3))

        await leaveDirectOnly(5)
        let began = clock.now
        _ = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(clock.now - began, .seconds(5))
    }

    /// An engine that is off looks for nothing: in Low Power Mode it runs
    /// only around a start. The time a Direct-only device spent that way is
    /// no search, and the start after it left Direct only waits as any
    /// other does.
    func testTimeOnDirectOnlyWithTheEngineOffIsNoSearch() async {
        await lookForThePath()
        await directOnly(directOnlyStatus(3, path: "regular", engine: "off"))
        clock.advance(.seconds(30))

        await leaveDirectOnly(4, engine: "off")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(5))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// On the Local route the engine looks for no path, so the time a
    /// Direct-only device spent there is no search either.
    func testTimeOnDirectOnlyOnTheLocalRouteIsNoSearch() async {
        await lookForThePath()
        await directOnly(status(3, reason: "local_route", engine: "active", path: "local"))
        clock.advance(.seconds(30))

        // The route is gone by the time the title starts.
        await leaveDirectOnly(4)
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(5))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// With its path up, a device that leaves Direct only waits only for
    /// the enrollment its new setting takes, and plays over the path.
    func testAStartAfterLeavingDirectOnlyWithItsPathUpWaitsForTheTicket() async {
        await lookForThePath()
        await directOnly(directOnlyStatus(3, path: "direct"))
        clock.advance(.seconds(30))

        await leaveDirectOnly(4, path: "direct")
        onNap = { [unowned self] in
            guard self.naps == 3 else { return }
            self.engine.advice = directAdvice
            self.engine.raise(directStatus(5))
        }
        let advice = await coordinator.transportAdvice(.advised)
        XCTAssertEqual(advice, .transport(.direct))
        XCTAssertEqual(naps, 3)
    }

    /// A viewer who leaves while the start waits ends the wait. The caller
    /// checks for cancellation itself and sends nothing.
    func testAStartWhoseCallerWalkedAwayEndsItsWait() async {
        await lookForThePath()
        let coordinator = coordinator!
        var asked: Task<PlaybackTransportAdvice, Never>?
        onNap = { [unowned self] in
            if self.naps == 2 { asked?.cancel() }
        }
        asked = Task { await coordinator.transportAdvice(.advised) }
        let advice = await asked?.value
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(naps, 2)
    }

    // MARK: Keeping the engine up

    private func keepWarm() async {
        await coordinator.close()
        make(keepsWarm: true)
        await settled({ self.roundsWaiting == 1 }, "the first round found nothing to keep up and waits for the next")
    }

    /// Lets the next keep-warm round run, and returns once it waits again.
    private func passARound() async {
        let waiting = roundsWaiting
        nextTurn.yield()
        await settled({ self.roundsWaiting == waiting + 1 }, "the round ran")
    }

    private var wakes: [String] { engine.calls.filter { $0.hasPrefix("intent") } }

    /// The bundle parks its engine a minute after a detail page opened and
    /// ten seconds after a play ended. While Direct is usable the app tells
    /// it of both again each round, so a start finds the path ready.
    func testTheEngineIsKeptUpWhileDirectIsUsable() async {
        await keepWarm()
        engine.publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.wakes == ["intent detail", "intent play"] }, "it is woken as soon as Direct is usable")
        await passARound()
        XCTAssertEqual(wakes, ["intent detail", "intent play", "intent detail", "intent play"])
        engine.publish(directStatus(2))
        await passARound()
        XCTAssertEqual(wakes.count, 6, "and kept up once the path is there")
    }

    /// Nothing is kept up where the engine has no use or the bundle warms
    /// nothing itself: on the Local route, on a server that does not offer
    /// Direct, after a refused enrollment, and in Low Power Mode.
    func testNothingIsKeptUpWhereTheEngineHasNoUse() async {
        await keepWarm()
        var generation = 0
        for reason in ["local_route", "capability_unavailable", "device_limit", "session_expired"] {
            generation += 1
            engine.publish(status(generation, reason: reason))
            let published = Int64(generation)
            await settled({ self.coordinator.status?.generation == published }, "the status is read")
            await passARound()
        }
        engine.publish(status(5, reason: "path_unconfirmed", lowPower: true))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        await passARound()
        XCTAssertEqual(wakes, [])
    }

    /// A Mac app stays open behind other windows. Its engine is kept up
    /// only while it is the app in use.
    func testNothingIsKeptUpWhileTheAppIsNotInUse() async {
        await keepWarm()
        appIsActive = false
        engine.publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 1 }, "the status is read")
        await passARound()
        XCTAssertEqual(wakes, [])
        appIsActive = true
        await passARound()
        XCTAssertEqual(wakes, ["intent detail", "intent play"])
    }

    /// With no session of the account to call with, as when another account
    /// came into use, the client stays idle.
    func testNothingIsKeptUpWithoutASessionOfTheAccount() async {
        await keepWarm()
        session = nil
        engine.publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.coordinator.status?.generation == 1 }, "the status is read")
        await passARound()
        XCTAssertEqual(wakes, [])
    }

    /// The device left its Local route: the engine is woken then, not at
    /// the next round.
    func testTheEngineIsWokenWhenItsUseReturns() async {
        await keepWarm()
        engine.publish(status(1, reason: "local_route"))
        await settled({ self.coordinator.status?.generation == 1 }, "the status is read")
        XCTAssertEqual(wakes, [])
        engine.publish(status(2, reason: "path_unconfirmed"))
        await settled({ self.wakes == ["intent detail", "intent play"] }, "woken without a round passing")
    }

    /// A regular plan's open can end the engine's hold in the bundle. The
    /// hold is renewed at once, so a replan of that play, or the next
    /// start, still finds the path up.
    func testTheHoldIsRenewedWhenARegularPlanOpens() async throws {
        await keepWarm()
        engine.publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.wakes.count == 2 }, "the engine is woken")
        engine.routes = (.app, .regular)
        _ = try await coordinator.openPlan(serverPlan())
        XCTAssertEqual(wakes.count, 4)
        // A Direct plan holds the engine itself.
        engine.routes = (.gateway, .direct)
        _ = try await coordinator.openPlan(serverPlan("plan-2"))
        XCTAssertEqual(wakes.count, 4)
    }

    func testNothingIsKeptUpOnceTheClientHasClosed() async {
        await keepWarm()
        engine.publish(status(1, reason: "path_unconfirmed"))
        await settled({ self.wakes.count == 2 }, "the engine is woken")
        let waiting = roundsWaiting
        await coordinator.close()
        nextTurn.yield()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(wakes.count, 2)
        XCTAssertEqual(roundsWaiting, waiting, "the round ended with the client: it takes no further turn")
    }

    /// The round ends with its owner, whether or not it was told to.
    func testTheRoundEndsWhenItsOwnerIsGone() async {
        var lifetime: DirectEngineLifetime? = DirectEngineLifetime(
            engine: engine, every: DirectEngineLifetime.renewal,
            sleep: { [unowned self] delay in try await self.sleep(delay) }, isWanted: { true })
        await settled({ self.roundsWaiting == 1 }, "the first round reported and waits")
        XCTAssertEqual(wakes, ["intent detail", "intent play"])
        XCTAssertNotNil(lifetime)
        lifetime = nil
        nextTurn.yield()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(roundsWaiting, 1)
        XCTAssertEqual(wakes.count, 2)
    }

    /// A device the server refused is not held up. The bundle forgets a
    /// refusal at every capability document, and a client that woke its
    /// engine then would ask the server again each time the app returns.
    func testNothingIsKeptUpForADeviceTheServerRefused() async {
        await keepWarm()
        server.enrollment = .failure(problem("direct_device_limit"))
        engine.publish(status(1, reason: "capability_unavailable", actions: [enrollAction()], engine: "off"))
        await settled({ self.engine.calls.contains { $0.hasPrefix("failed") } }, "the enrollment is refused")
        // A capability document arrived, and the bundle's own refusal is gone.
        engine.publish(status(2, reason: "not_enrolled", engine: "off"))
        await settled({ self.coordinator.status?.generation == 2 }, "the status is read")
        await passARound()
        XCTAssertEqual(wakes, [], "the device is still refused as far as the app knows")

        // A detail page or a play has the bundle ask again, and this time
        // the server enrolls the device.
        server.enrollment = .success(
            APIv2DirectConnectionEnrollment(ticket: "ticket-2", expiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
        engine.publish(status(3, reason: "not_enrolled", actions: [enrollAction(id: "a-2", enrollID: "e-2")]))
        await settled({ self.engine.calls.contains { $0.hasPrefix("ticket e-2") } }, "the device enrolls")
        await passARound()
        XCTAssertEqual(wakes, ["intent detail", "intent play"])
    }
}

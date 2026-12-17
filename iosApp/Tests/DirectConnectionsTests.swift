@testable import Silo
@_spi(Testing) import SiloDirect
import XCTest

// MARK: - Fixtures

/// A status as the bundle publishes it, decoded from the contract's JSON.
private func status(_ generation: Int = 1, reason: String = "not_enrolled", actions: [String] = []) -> SiloDirect.Status {
    let json = """
    {"generation":\(generation),"engine":"starting","path":"regular","advice":"regular",\
    "advice_reason":"\(reason)","facts":[],"low_power":false,"actions":[\(actions.joined(separator: ","))]}
    """
    return try! JSONDecoder().decode(SiloDirect.Status.self, from: Data(json.utf8))
}

/// A status with the direct path up.
private func directStatus(_ generation: Int) -> SiloDirect.Status {
    let json = """
    {"generation":\(generation),"engine":"active","path":"direct","advice":"direct",\
    "advice_reason":"","facts":[],"low_power":false,"actions":[]}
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

private func replanAction(id: String = "p-1", plan: String = "plan-1", transport: String = "regular") -> String {
    """
    {"id":"\(id)","type":"replan","generation":1,"plan_id":"\(plan)","media_transport":"\(transport)",\
    "require_http11":false,"reason":"path_failed"}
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
    private var opens = 0

    func status() async throws -> SiloDirect.Status { lock.withLock { latest } ?? defaultStatus }

    var adviceError: Error?

    func mediaTransport() async throws -> SiloDirect.TransportAdvice {
        log.add("\(name).transport")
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
        return SiloDirect.PlanRoute(plan: opened, planID: planID, executor: executor, mediaTransport: transport,
                                    requireHTTP11: false, handle: "handle-\(n)")
    }

    func closePlan(_ route: SiloDirect.PlanRoute) async { log.add("\(name).closePlan \(route.planID) \(route.handle)") }

    func updateAuthorization(_ route: SiloDirect.PlanRoute, _ authorization: SiloDirect.MediaAuthorization) async throws {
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
            sleep: { [unowned self] delay in try await self.sleep(delay) })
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
        await coordinator.signOut()
        XCTAssertEqual(Array(log.all.suffix(2)), ["server.withdraw", "engine.close"])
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

    func testAnEnrollmentWhoseTicketWasDroppedIsStillWithdrawn() async {
        engine.failTickets(with: SiloDirectError.native(#"{"code":"stale"}"#))
        engine.publish(status(actions: [enrollAction()]))
        await settled({ self.engine.calls.count == 1 }, "the ticket is offered")
        await coordinator.signOut()
        XCTAssertEqual(Array(log.all.suffix(2)), ["server.withdraw", "engine.close"])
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
            localRouteActive: { [unowned self] registryServerID in self.localRoute && registryServerID == "registry-1" }
        )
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

    func testRemovingTheServerSignsOutWhicheverAccountIsInUse() async {
        await direct.refresh(reason: "session_hydrate")
        await direct.signOut(registryServerID: "registry-1", localAccountID: nil)
        XCTAssertEqual(engines[0].calls.last, "close")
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

    func testTheChoiceIsOfferedWhereTheServerOffersDirectOrTheAccountIsDirectOnly() async {
        XCTAssertFalse(direct.offersConnectionPath, "no client, no choice")
        await direct.refresh(reason: "test")
        engines[0].publish(status(2, reason: "capability_unavailable"))
        await settled({ self.direct.coordinator?.status?.generation == 2 }, "the status is read")
        XCTAssertFalse(direct.offersConnectionPath, "the server says Direct is unusable here")

        engines[0].publish(status(3, reason: "not_enrolled"))
        await settled({ self.direct.coordinator?.status?.generation == 3 }, "the status is read")
        XCTAssertTrue(direct.offersConnectionPath)

        // Set to Direct only, the choice stays reachable even after the
        // server stops offering Direct, so it can be set back.
        await direct.setConnectionPath(.directOnly)
        engines[0].publish(status(4, reason: "capability_unavailable"))
        await settled({ self.direct.coordinator?.status?.generation == 4 }, "the status is read")
        XCTAssertTrue(direct.offersConnectionPath)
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
        XCTAssertTrue(direct.offersConnectionPath, "so it can be set back")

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
        XCTAssertFalse(direct.offersConnectionPath)
    }

    /// A start without a transport is planned as regular. A Direct-only
    /// device asked before its first capability read returned waits for the
    /// client that read makes, and sends what the client advises.
    func testARequestOnADirectOnlyDeviceWaitsForTheClientBeingMade() async {
        storedPath = .directOnly
        engineAdvice = #"{"media_transport":"direct","reason":"","stop":false}"#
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
        engineAdvice = #"{"media_transport":"direct","reason":"","stop":false}"#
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

    func testAnAutomaticAccountWithoutAClientNamesNoTransportAndWaitsForNone() async {
        let advice = await direct.transportAdvice(for: auth(), choice: .advised)
        XCTAssertEqual(advice, .unspecified)
        XCTAssertEqual(server.calls, [])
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
        engineAdvice = #"{"media_transport":"direct","reason":"","stop":false}"#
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
        engineAdvice = #"{"media_transport":"direct","reason":"","stop":false}"#
        await direct.refresh(reason: "session_hydrate")
        let advice = await direct.transportAdvice(
            for: auth(), choice: .recovery(planID: "plan-1", current: .regular))
        XCTAssertEqual(advice, .unspecified)
        XCTAssertFalse(engines[0].calls.contains("transport"))
    }

    func testThePathStoreKeepsOneChoicePerSavedAccount() throws {
        let name = "DirectConnectionPathStoreTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let store = DirectConnectionPathStore(defaults: SharedDefaults(suite: suite, standard: suite))
        let first = pair().account, second = pair(local: "local-2").account
        XCTAssertEqual(store.path(for: first), .automatic)

        store.set(.directOnly, for: first)
        XCTAssertEqual(store.path(for: first), .directOnly)
        XCTAssertEqual(store.path(for: second), .automatic)
        // Another address of the same saved server is the same account.
        XCTAssertEqual(store.path(for: pair(url: "https://other.example").account), .directOnly)

        // The key is one of the account's own, so removing the account
        // removes the choice, and no other account's removal does.
        let key = DirectConnectionPathStore.key(for: first)
        XCTAssertTrue(AccountScopedKeyAdoption.isKey(key, ofAccount: "local-1", onServer: "registry-1"))
        XCTAssertFalse(AccountScopedKeyAdoption.isKey(key, ofAccount: "local-2", onServer: "registry-1"))

        store.set(.automatic, for: first)
        XCTAssertNil(suite.object(forKey: key), "Automatic stores nothing")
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
            })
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
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("authorization") }, ["authorization handle-1"])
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

    /// `not_ready` with the path up, or any other refusal: nothing is
    /// measured another way in its place.
    func testADirectProbeWithNoPathIsUnavailable() async {
        engine.publish(directStatus(5))
        await settled({ self.coordinator.status?.generation == 5 }, "the status is read")
        for refusals in [[notReady, notReady], [SiloDirectError.native(#"{"code":"internal"}"#)]] {
            engine.probeErrors = refusals
            do {
                _ = try await coordinator.openSpeedProbe(bytes: 500_000_000)
                XCTFail("expected the probe to be unavailable")
            } catch {
                XCTAssertTrue(error is DirectSpeedTestUnavailable, "\(error)")
            }
            XCTAssertTrue(engine.probeErrors.isEmpty, "every refusal was met")
        }
        session = nil
        do {
            _ = try await coordinator.openSpeedProbe(bytes: 500_000_000)
            XCTFail("expected no probe without a token")
        } catch {
            XCTAssertTrue(error is DirectSpeedTestUnavailable, "\(error)")
        }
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
        await coordinator.updateAuthorization(bearer: "rotated")
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("authorization") }, [])
        XCTAssertEqual(coordinator.authorizationGeneration, 0)
    }

    func testARefreshedTokenGoesToEveryGatewayRouteAndCountsOnce() async throws {
        _ = try await open("plan-1")
        _ = try await open("plan-2")
        _ = try await open("plan-3", gateway: false)
        await coordinator.updateAuthorization(bearer: "rotated")
        XCTAssertEqual(Set(engine.calls.filter { $0.hasPrefix("authorization") }),
                       ["authorization handle-1", "authorization handle-2"], "a regular route holds no credential")
        XCTAssertEqual(coordinator.authorizationGeneration, 1)

        await coordinator.updateAuthorization(bearer: "rotated")
        XCTAssertEqual(coordinator.authorizationGeneration, 1, "the same token again changes nothing")
    }

    /// What a player does after a media request was refused: it retries only
    /// when the number has risen since it loaded.
    func testRefreshingTheAuthorizationHandsOverTheCurrentTokenAndSaysWhetherItChanged() async throws {
        _ = try await open("plan-1")
        let unchanged = await coordinator.refreshAuthorization()
        XCTAssertEqual(unchanged, 0)
        session = auth(token: "rotated")
        let changed = await coordinator.refreshAuthorization()
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(engine.calls.filter { $0.hasPrefix("authorization") }, ["authorization handle-1"])
    }
}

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

private let nodeKey = "nodekey:" + String(repeating: "ab", count: 32)

private func enrollAction(id: String = "a-1", enrollID: String = "e-1", path: String = "automatic") -> String {
    """
    {"id":"\(id)","type":"enroll","generation":1,"enroll_id":"\(enrollID)","reason":"missing",\
    "node_key":"\(nodeKey)","connection_path":"\(path)"}
    """
}

private func refreshAction(id: String = "r-1") -> String {
    #"{"id":"\#(id)","type":"refresh_capability","generation":1,"operation":"netmap","status":409}"#
}

private func problem(_ code: String, status: Int = 409) -> APIv2Error {
    let json = #"{"type":"https://siloserver.org/problems/\#(code)","title":"t","status":\#(status),"detail":"d"}"#
    return .problem(try! HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
}

private func auth(server: String = "registry-1", account: String = "local-1") -> CapturedOrdinaryRequestAuth {
    CapturedOrdinaryRequestAuth(
        account: RefreshAccountIdentity(serverId: server, serverURL: "https://silo.example",
                                        credentialGenerationID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                                        localAccountId: account),
        credentialOwner: .persistentServer(serverId: server),
        accessToken: "token", profileId: "p-1", profileToken: nil)
}

private func pair(server: String = "server-1", account: String = "user-1", url: String = "https://silo.example",
                  registry: String = "registry-1", local: String = "local-1") -> DirectConnectionsCoordinator.Pair {
    DirectConnectionsCoordinator.Pair(serverID: server, accountID: account, baseURL: URL(string: url)!,
                                      registryServerID: registry, localAccountID: local)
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

    func publish(_ status: SiloDirect.Status) { lock.withLock { continuation }?.yield(status) }

    func statuses() -> AsyncStream<SiloDirect.Status> {
        let (stream, continuation) = AsyncStream.makeStream(of: SiloDirect.Status.self)
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func setCapability(_ document: String) async throws { log.add("\(name).capability \(document)") }
    func setConnectionPath(_ path: SiloDirect.ConnectionPath) async { log.add("\(name).path \(path.rawValue)") }
    func setLocalRoute(_ active: Bool) async { log.add("\(name).local \(active)") }

    func setTicket(enrollID: String, ticket: String, expiresAtUnixMs: Int64) async throws {
        log.add("\(name).ticket \(enrollID) \(ticket) \(expiresAtUnixMs)")
        if let error = lock.withLock({ ticketError }) { throw error }
    }

    func enrollFailed(enrollID: String, code: String) async throws { log.add("\(name).failed \(enrollID) [\(code)]") }
    func noteIntent(_ intent: SiloDirect.Intent) async { log.add("\(name).intent \(intent.rawValue)") }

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
            connectionPath: { .automatic },
            localRouteActive: { [unowned self] registryServerID in self.localRoute && registryServerID == "registry-1" }
        )
        direct = DirectConnections(environment: environment)
    }

    private func record(_ delay: Duration) { waits.append(delay) }

    private func makeEngine(_ description: String) throws -> FakeEngine {
        if refusesEngines { throw Refused() }
        made.append(description)
        let engine = FakeEngine(log: log, name: "engine\(engines.count + 1)")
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

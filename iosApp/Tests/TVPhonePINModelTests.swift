#if os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// The life of the request behind the TV prompt's QR code.
@MainActor
final class TVPhonePINModelTests: XCTestCase {
    private var api: FakeRequests!
    private var announcer: FakeAnnouncer!
    private var tokens: [String] = []
    private var takesToken = true
    private var running: Task<Void, Never>?

    override func setUp() async throws {
        api = FakeRequests()
        announcer = FakeAnnouncer()
        tokens = []
        takesToken = true
    }

    override func tearDown() async throws {
        running?.cancel()
        await running?.value
    }

    private func start(quiet: Duration = .milliseconds(30), restart: Duration = .milliseconds(30),
                       lifetime: Duration = .seconds(60)) -> TVPhonePINModel {
        let model = TVPhonePINModel(api: api, announcer: announcer, timing: .init(
            quiet: quiet, restart: restart, retry: .milliseconds(20), retryLimit: .milliseconds(40),
            poll: { _ in .milliseconds(10) }, lifetime: { _ in lifetime }))
        running = Task {
            await model.run(profileId: "p") { token in
                self.tokens.append(token)
                return self.takesToken
            }
        }
        return model
    }

    private func close() async {
        running?.cancel()
        await running?.value
    }

    func testApprovalOpensTheProfileOnce() async throws {
        let model = start()
        try await waitUntil("the code") { model.link != nil }
        XCTAssertEqual(model.link, "https://tv.example/unlock#secret-1")
        XCTAssertTrue(model.isOffered)
        api.answer(.success(.init(status: "approved", pollAfter: 2, profileToken: "profile-token")))
        await running?.value
        XCTAssertEqual(tokens, ["profile-token"])
        try await waitUntil("the request to be withdrawn") { self.api.canceled.values == ["r1"] }
        XCTAssertEqual(api.started.values, ["r1"])
        XCTAssertNil(announcer.current)
    }

    func testOlderOrClosedServerShowsNothing() async {
        api.available = false
        let model = start()
        await running?.value
        XCTAssertFalse(model.isOffered)
        XCTAssertNil(model.link)
        XCTAssertEqual(api.started.values, [])
    }

    func testARefusedStartFallsBackToTheKeypad() async {
        api.startError = APIv2Error.httpStatus(403)
        let model = start()
        await running?.value
        XCTAssertFalse(model.isOffered)
        XCTAssertNil(model.link)
    }

    func testAnEndedRequestIsReplacedAfterAPause() async throws {
        let model = start(restart: .milliseconds(200))
        for (answer, next) in [
            (Result<PINRequestState, any Error>.success(.init(status: "failed", pollAfter: 2, profileToken: nil)), "secret-2"),
            (.success(.init(status: "expired", pollAfter: 2, profileToken: nil)), "secret-3"),
            (.failure(APIv2Error.httpStatus(404)), "secret-4"),
        ] {
            try await waitUntil("a code") { model.link != nil }
            let before = api.started.values.count
            let clock = ContinuousClock.now
            api.answer(answer)
            try await waitUntil("the old code to go") { model.link == nil }
            XCTAssertTrue(model.isOffered, "the prompt keeps its room, so the keypad stays put")
            XCTAssertEqual(api.started.values.count, before)
            api.answer(.success(.init(status: "pending", pollAfter: 2, profileToken: nil)))
            try await waitUntil("a new code") { model.link?.hasSuffix(next) == true }
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - clock, .milliseconds(200), "never a fast loop")
        }
        XCTAssertEqual(tokens, [])
        XCTAssertEqual(api.canceled.values, ["r1", "r2"], "the server no longer has the third")
    }

    func testNetworkTroubleKeepsTheCodeUntilItExpires() async throws {
        let model = start(lifetime: .milliseconds(400))
        try await waitUntil("the code") { model.link != nil }
        api.answer(.failure(URLError(.notConnectedToInternet)))
        let polls = api.polls.values.count
        try await waitUntil("more polls") { self.api.polls.values.count > polls + 3 }
        XCTAssertEqual(model.link, "https://tv.example/unlock#secret-1")
        try await waitUntil("a replacement") { self.api.started.values.count == 2 }
    }

    /// The code runs out while the server leaves a poll unanswered.
    func testAHangingPollEndsWithTheCode() async throws {
        let gate = StubURLProtocol.Gate()
        api.lateApproval = (request: "r1", gate: gate)
        let model = start(lifetime: .milliseconds(400))
        try await waitUntil("the announcement") { self.announcer.current == "r1 srv-1" }
        try await waitUntil("a replacement") { model.link == "https://tv.example/unlock#secret-2" }
        XCTAssertNotEqual(announcer.current, "r1 srv-1")
        try await waitUntil("the withdrawal") { self.api.canceled.values.first == "r1" }
        // Only now does the server approve the first request.
        await gate.open()
        let polls = api.polls.values.count
        try await waitUntil("more polls") { self.api.polls.values.count > polls + 3 }
        XCTAssertEqual(tokens, [])
    }

    func testStartFailuresBackOffAndRecover() async throws {
        api.startError = URLError(.cannotConnectToHost)
        let model = start()
        try await waitUntil("a second try") { self.api.startAttempts.values.count >= 2 }
        XCTAssertNil(model.link)
        XCTAssertFalse(model.isOffered, "today's prompt alone until there is a code")
        api.startError = nil
        try await waitUntil("the code") { model.link != nil }
        XCTAssertTrue(model.isOffered)
    }

    func testClosingWithdrawsAndIgnoresALateApproval() async throws {
        let model = start()
        try await waitUntil("the code") { model.link != nil }
        let gate = StubURLProtocol.Gate()
        api.pollGate = gate
        api.answer(.success(.init(status: "approved", pollAfter: 2, profileToken: "late")))
        try await waitUntil("a poll under way") { await gate.waiterCount == 1 }
        running?.cancel()
        await gate.open()
        await running?.value
        XCTAssertEqual(tokens, [])
        XCTAssertNil(announcer.current)
        try await waitUntil("the withdrawal") { self.api.canceled.values == ["r1"] }
    }

    func testClosingDuringTheStartWithdrawsWhatTheServerMade() async throws {
        let gate = StubURLProtocol.Gate()
        api.startGate = gate
        let model = start()
        try await waitUntil("a start under way") { await gate.waiterCount == 1 }
        running?.cancel()
        await gate.open()
        await running?.value
        XCTAssertNil(model.link)
        XCTAssertNil(announcer.current)
        try await waitUntil("the withdrawal") { self.api.canceled.values == ["r1"] }
    }

    func testAnotherAccountInUseEndsIt() async throws {
        let model = start()
        try await waitUntil("the code") { model.link != nil }
        api.answer(.failure(HTTPError.requestIdentityChanged))
        await running?.value
        XCTAssertNil(model.link)
        XCTAssertFalse(model.isOffered)
        XCTAssertEqual(tokens, [])
    }

    /// A typed PIN still being checked: the approval counts if that one is wrong.
    func testApprovalWaitsForATypedCheck() async throws {
        takesToken = false
        _ = start()
        api.answer(.success(.init(status: "approved", pollAfter: 2, profileToken: "t")))
        try await waitUntil("offers of the token") { self.tokens.count >= 2 }
        takesToken = true
        await running?.value
        XCTAssertEqual(api.started.values, ["r1"])
    }

    func testAnnouncesOnlyWhileTheRemoteRests() async throws {
        let model = start(quiet: .milliseconds(150))
        try await waitUntil("the code") { model.link != nil }
        XCTAssertNil(announcer.current)
        for _ in 0..<5 {
            model.keyPressed()
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertNil(announcer.current)
        }
        try await waitUntil("the announcement") { self.announcer.current != nil }
        XCTAssertEqual(announcer.current, "r1 srv-1")
        model.keyPressed()
        XCTAssertNil(announcer.current)
        try await waitUntil("it to come back") { self.announcer.current != nil }
        await close()
        XCTAssertNil(announcer.current)
        model.keyPressed()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(announcer.current, "a closed prompt stays quiet")
    }

    func testNoAnnouncementUntilTheServerIsIdentified() async throws {
        api.identity = nil
        let model = start()
        try await waitUntil("the code") { model.link != nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(announcer.current)
        api.identity = "srv-1"
        try await waitUntil("the announcement") { self.announcer.current == "r1 srv-1" }
    }

    func testAnUnreachableServerIsAskedAgain() async throws {
        api.available = nil
        let model = start()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(model.isOffered)
        XCTAssertEqual(api.started.values, [])
        api.available = true
        try await waitUntil("the code") { model.link != nil }
    }

    /// The session may be renewed later, so the code stays.
    func testAFailedRenewalKeepsTheCode() async throws {
        let model = start()
        try await waitUntil("the code") { model.link != nil }
        api.answer(.failure(APIv2Error.httpStatus(401)))
        let polls = api.polls.values.count
        try await waitUntil("more polls") { self.api.polls.values.count > polls + 3 }
        XCTAssertEqual(model.link, "https://tv.example/unlock#secret-1")
        XCTAssertEqual(api.started.values, ["r1"])
    }

    // MARK: The real client

    private func liveAPI(_ stub: StubURLProtocol.Handler) async throws -> (LiveTVPhonePINAPI, TokenStore) {
        let name = "TVPhonePINModelTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl("https://tv.example")
        _ = await tokens.saveTokens(accessToken: "access-1", refreshToken: "refresh")
        let session = stub.makeSession()
        let client = APIv2Client(http: HTTPClient(session: session, tokenStore: tokens), tokenStore: tokens, isUpdateRequired: { false })
        return (LiveTVPhonePINAPI(client: client, phone: PhonePINAPI(session: session)), tokens)
    }

    /// A proxy's web page instead of the document: no server that takes PINs.
    func testACapabilityThatIsNotJSONMeansNotAvailable() async throws {
        for (body, expected) in [("<html></html>", false), (#"{"state":"available"}"#, true), (#"{"state":"disabled"}"#, false)] {
            let stub = StubURLProtocol.Handler()
            stub.route(StubURLProtocol.any) { _ in .json(body) }
            let available = try await liveAPI(stub).0.isAvailable()
            XCTAssertEqual(available, expected, body)
        }
    }

    /// A typed PIN opened the profile and the session was renewed meanwhile:
    /// the request is still withdrawn, with the account's newest token.
    func testWithdrawsWithTheAccountsNewestToken() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.method("POST", path: "/api/v2/pin-requests")) { _ in
            .json(#"{"id":"r1","code":"secret-code","verification_uri":"https://tv.example/unlock#secret-code","expires_at":"2026-01-01T00:00:00Z","expires_in":300,"poll_after":2}"#,
                  status: 201)
        }
        stub.route(StubURLProtocol.any) { _ in .json("", status: 204) }
        let (live, tokens) = try await liveAPI(stub)
        let request = try await live.start(profileId: "p")
        XCTAssertEqual(request.started.verificationUri, "https://tv.example/unlock#secret-code")
        let accountValue = await tokens.refreshAccountIdentity()
        let account = try XCTUnwrap(accountValue)
        let opened = await tokens.activateProfile(profileID: "p", profileToken: "proof", expectedAccount: account)
        XCTAssertTrue(opened)
        let refreshValue = await tokens.captureRefreshCredential(expected: account)
        let renewed = await tokens.saveRefreshedTokens("access-2", "refresh-2", replacing: try XCTUnwrap(refreshValue))
        XCTAssertTrue(renewed)
        await live.cancel(request)

        let withdrawal = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual("\(withdrawal.method) \(withdrawal.path)", "DELETE /api/v2/pin-requests/r1")
        XCTAssertEqual(withdrawal.header("Authorization"), "Bearer access-2")
    }

    /// The whole exchange with everything recorded, Debug Logging included.
    func testDiagnosticsHoldNoCodePINOrToken() async throws {
        let code = "SECRETcodeSECRETcodeSECRETcodeSECRETcode123", pin = "739146", proof = "SECRETprofileproof"
        let binding = DiagnosticsBinding(serverInstanceID: "tv-phone-pin-tests", accountUserID: "account")
        let consent = DiagnosticsConsentStore.shared
        let wasDebugLogging = consent.debugLoggingEnabled
        consent.debugLoggingEnabled = true
        consent.setMode(.ask, for: binding, noticeVersion: 1)
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(
            .init(binding: binding, noticeVersion: 1, isAvailable: true))
        DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(true)
        DiagnosticsCoordinator.resetCaptureGateCacheForTests()
        DiagLog.ring.clear()
        defer {
            DiagLog.ring.clear()
            consent.debugLoggingEnabled = wasDebugLogging
            consent.remove(binding: binding)
            DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil)
            DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(false)
            DiagnosticsCoordinator.resetCaptureGateCacheForTests()
        }
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.method("POST", path: "/api/v2/pin-requests")) { _ in
            .json(#"{"id":"r1","code":"\#(code)","verification_uri":"https://tv.example/unlock#\#(code)","expires_at":"2026-01-01T00:00:00Z","expires_in":300,"poll_after":2}"#,
                  status: 201)
        }
        stub.route(StubURLProtocol.method("GET", path: "/api/v2/pin-requests/r1")) { _ in
            .json(#"{"status":"approved","profile_token":"\#(proof)"}"#)
        }
        stub.route(StubURLProtocol.method("POST", path: "/api/v2/pin-requests/verify")) { _ in
            .json(#"{"valid":true,"status":"approved"}"#)
        }
        let live = try await liveAPI(stub).0
        let request = try await live.start(profileId: "p")
        let state = try await live.poll(request)
        let check = try await live.phone.verify(serverURL: "https://tv.example", target: .code(code), pin: pin)

        // The secrets did pass through.
        XCTAssertTrue(request.started.verificationUri.hasSuffix(code))
        XCTAssertEqual(state.profileToken, proof)
        XCTAssertTrue(check.valid)
        let sent = try XCTUnwrap(stub.requests.last?.bodyString)
        XCTAssertTrue(sent.contains(code) && sent.contains(pin))

        let lines = DiagLog.ring.snapshot().lines
        XCTAssertGreaterThanOrEqual(lines.filter { $0.contains("pin-requests") }.count, 2, "start and poll are recorded")
        for secret in [code, pin, proof] {
            XCTAssertFalse(lines.contains { $0.contains(secret) }, "\(secret) is in the diagnostics")
        }
    }

    func testPINRecordNamesNothingPrivate() {
        let record = TVPairingAdvertiser.record(state: .pin, name: "TV", deviceId: "d", sessionNonce: "n",
            serverIdentity: "srv-1", requestID: "r1")
        XCTAssertEqual(record, ["v": "1", "name": "TV", "id": "d", "sid": "n", "st": "pin", "srv": "srv-1", "req": "r1"])
        // Setup and sign-in announce what they always did.
        let login = TVPairingAdvertiser.record(state: .login, name: "TV", deviceId: "d", sessionNonce: "n",
            serverIdentity: "srv-1", requestID: "r1")
        XCTAssertEqual(login, ["v": "1", "name": "TV", "id": "d", "sid": "n", "st": "login", "srv": "srv-1", "acct": "1"])
    }
}

@MainActor
private final class FakeAnnouncer: PINRequestAnnouncing {
    private(set) var current: String?
    func announce(requestID: String, serverIdentity: String) { current = "\(requestID) \(serverIdentity)" }
    func stop() { current = nil }
}

private final class FakeRequests: TVPhonePINRequesting, @unchecked Sendable {
    var available: Bool? = true
    var identity: String? = "srv-1"
    var startError: (any Error)?
    var startGate: StubURLProtocol.Gate?
    var pollGate: StubURLProtocol.Gate?
    /// This request's poll hangs until the gate opens, then says approved.
    var lateApproval: (request: String, gate: StubURLProtocol.Gate)?
    let startAttempts = Recorder<String>()
    let started = Recorder<String>()
    let polls = Recorder<String>()
    let canceled = Recorder<String>()
    private static let owner = CapturedOrdinaryRequestAuth(
        account: RefreshAccountIdentity(serverId: "server", serverURL: "https://tv.example", credentialGenerationID: UUID()),
        credentialOwner: .persistentServer(serverId: "server"),
        accessToken: "token", profileId: nil, profileToken: nil)
    private let lock = NSLock()
    private var state: Result<PINRequestState, any Error> = .success(.init(status: "pending", pollAfter: 2, profileToken: nil))

    func answer(_ state: Result<PINRequestState, any Error>) { lock.withLock { self.state = state } }

    func isAvailable() async -> Bool? { available }
    func serverIdentity() async -> String? { identity }

    func start(profileId: String) async throws -> TVPhonePINRequest {
        startAttempts.add(profileId)
        await startGate?.wait()
        if let startError { throw startError }
        let number = started.values.count + 1
        started.add("r\(number)")
        return TVPhonePINRequest(
            started: .init(id: "r\(number)", verificationUri: "https://tv.example/unlock#secret-\(number)", expiresIn: 300, pollAfter: 2),
            owner: Self.owner)
    }

    func poll(_ request: TVPhonePINRequest) async throws -> PINRequestState {
        polls.add(request.started.id)
        await pollGate?.wait()
        if let lateApproval, lateApproval.request == request.started.id {
            await lateApproval.gate.wait()
            return .init(status: "approved", pollAfter: 2, profileToken: "late")
        }
        return try lock.withLock { try state.get() }
    }

    func cancel(_ request: TVPhonePINRequest) async { canceled.add(request.started.id) }
}
#endif

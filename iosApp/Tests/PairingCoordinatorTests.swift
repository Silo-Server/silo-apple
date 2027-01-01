import Network
import XCTest
@testable import Silo

/// State-machine tests for both pairing coordinators, driven through the
/// `PairingChannel` / `PairingDeviceAuthorizing` seams with scripted fakes —
/// no sockets, no servers. Each test guards a specific flow bug: the deaf
/// confirm pause, the consent gate, the clobbered failure screen, match-code
/// binding for auto-approved servers, and end-of-stream summaries.

// MARK: - Fakes

@MainActor
private final class FakePairingChannel: PairingChannel {
    private(set) var sent: [PairingMessage] = []

    let stream: AsyncThrowingStream<PairingMessage, Error>
    private let feed: AsyncThrowingStream<PairingMessage, Error>.Continuation

    init() {
        (stream, feed) = AsyncThrowingStream.makeStream()
    }

    func send(_ message: PairingMessage) async throws {
        sent.append(message)
    }

    func queue(_ message: PairingMessage) async {
        sent.append(message)
    }

    func close() async {
        feed.finish()
    }

    func closeGracefully(goodbye: PairingMessage) async {
        sent.append(goodbye)
        feed.finish()
    }

    // Test-side controls
    func deliver(_ message: PairingMessage) { feed.yield(message) }
    func dropConnection() { feed.finish() }

    var lastSent: PairingMessage? { sent.last }
}

private final class FakePairingAPI: PairingDeviceAuthorizing, @unchecked Sendable {
    // All mutation happens on the main actor (the coordinators are
    // @MainActor and their child tasks inherit it), hence @unchecked.
    var lookupMatchCode: String? = "ABCD"
    var lookupError: Error?
    var approveError: Error?
    var startError: Error?
    var pollResponse: APIv2DevicePoll?
    var pollResults: [Result<APIv2DevicePoll, Error>] = []

    private(set) var startedServers: [String] = []
    private(set) var approvedCodes: [String] = []
    private(set) var pollCount = 0
    /// Whether the capability says `session_binding`.
    var supportsBinding = false
    private(set) var startBindings: [String?] = []
    private(set) var pollSecrets: [String?] = []
    /// The binding each lookup reports, in order; none after.
    var lookupBindings: [String?] = []
    private(set) var lookupBearers: [String] = []
    private(set) var approveBearers: [String] = []

    func start(serverURL: String, deviceName: String, devicePlatform: String, binding: String?) async throws -> DeviceLoginStartResponse {
        if let startError { throw startError }
        startedServers.append(serverURL)
        startBindings.append(binding)
        return DeviceLoginStartResponse(
            deviceCode: "DEV-1",
            userCode: "USER-1",
            matchCode: "ABCD",
            verificationUri: "https://server/activate",
            verificationUriComplete: "https://server/activate?token=USER-1",
            expiresAt: Date().addingTimeInterval(300),
            expiresIn: 300,
            interval: 1,
            deviceName: deviceName,
            devicePlatform: devicePlatform
        )
    }

    func poll(serverURL: String, deviceCode: String, bindingSecret: String?) async throws -> APIv2DevicePoll {
        pollCount += 1
        pollSecrets.append(bindingSecret)
        if !pollResults.isEmpty {
            return try pollResults.removeFirst().get()
        }
        if let pollResponse { return pollResponse }
        throw APIv2Error.httpStatus(500)
    }

    func lookup(serverURL: String, bearer: String, userCode: String) async throws -> DeviceLookupResponse {
        if let lookupError { throw lookupError }
        lookupBearers.append(bearer)
        let binding = lookupBindings.isEmpty ? nil : lookupBindings.removeFirst()
        return DeviceLookupResponse(matchCode: lookupMatchCode, deviceName: nil, devicePlatform: nil, status: nil,
                                    binding: binding)
    }

    private(set) var verified: [SecondFactorAnswer] = []
    /// A right code clears `approveError`, as a proved step does on the server.
    func verifySecondFactor(serverURL: String, bearer: String, answer: SecondFactorAnswer) async throws {
        verified.append(answer)
        approveError = nil
    }

    private(set) var cancelledCodes: [String] = []
    /// Whether the server's capability offers `cancelDeviceLogin`.
    var supportsCancel = true

    func cancel(serverURL: String, deviceCode: String) async throws {
        cancelledCodes.append(deviceCode)
    }

    func capability(serverURL: String) async throws -> APIv2DeviceCapability {
        capabilityReads.append(serverURL)
        if let capabilityGate { await capabilityGate.wait() }
        if !capabilityErrors.isEmpty, let error = capabilityErrors.removeFirst() { throw error }
        return APIv2DeviceCapability(revision: "r", state: "available", remotePlaybackHandoff: false, protocolVersions: [2],
            allowed: nil, cancel: supportsCancel, openedSignal: true, sessionBinding: supportsBinding,
            nearbyApproval: nearbyApproval[serverURL])
    }

    /// What each server's capability says about `nearby_approval`.
    var nearbyApproval: [String: Bool] = [:]
    var capabilityErrors: [Error?] = []
    /// Parks each capability read until opened.
    var capabilityGate: StubURLProtocol.Gate?
    private(set) var capabilityReads: [String] = []
    /// Whether each approval, refused ones included, said `nearby`.
    private(set) var nearbyClaims: [Bool] = []

    private(set) var approveAttempts = 0
    /// Per-approval outcomes, in order; `approveError` after.
    var approveErrors: [Error?] = []
    /// Parks each approval's answer until opened.
    var approveGate: StubURLProtocol.Gate?

    func approve(serverURL: String, bearer: String, userCode: String, nearby: Bool) async throws {
        approveAttempts += 1
        nearbyClaims.append(nearby)
        if let approveGate { await approveGate.wait() }
        if !approveErrors.isEmpty, let error = approveErrors.removeFirst() { throw error }
        if let approveError { throw approveError }
        approvedCodes.append(userCode)
        approveBearers.append(bearer)
    }
}

// MARK: - Helpers

private func entry(_ id: String, name: String) -> ServerEntry {
    ServerEntry(id: id, url: "https://\(id).example", fetchedName: name, lastUsedAt: Date())
}

private func devicePoll(_ status: String, tokens: APIv2LoginTokens? = nil) -> APIv2DevicePoll {
    APIv2DevicePoll(status: status, pollAfter: 1, tokens: tokens, profileId: "", profileToken: "",
        temporary: false, sessionExpiresAt: nil)
}

private let approvedPoll = devicePoll("approved", tokens: APIv2LoginTokens(
    accessToken: "ACCESS", refreshToken: "REFRESH", expiresIn: 3600,
    user: APIv2Account(id: "account-1", username: "laura", email: "laura@example.test",
        role: .user, permissions: [], downloadAllowed: true, impersonation: nil)
))

private let pendingPoll = devicePoll("pending")

/// What a persist that saved `pairing` reports.
private func committed(_ pairing: ReceiverPairingCoordinator.PersistedPairing) -> ReceiverPairingCoordinator.CommittedAccount {
    ReceiverPairingCoordinator.CommittedAccount(serverId: ServerRegistry.serverId(for: pairing.url), localAccountId: pairing.accountID)
}

/// Each server's account in use, unnamed: what a phone without saved
/// account records lists.
private func inUse(_ servers: [ServerEntry]) -> Set<CompanionAccountChoice> {
    Set(servers.map { CompanionAccountChoice(serverId: $0.id, localAccountId: nil) })
}

private func problem(_ status: Int, _ type: String) -> APIv2Problem {
    APIv2Problem(type: "https://siloserver.org/problems/\(type)", title: type, status: status,
        detail: "", instance: nil, errors: nil)
}

private let expiredProblem = problem(404, "not_found")

// MARK: - Server session persistence

@MainActor
final class ServerSessionPersistenceTests: XCTestCase {
    func testRegistryMutationsRollBackWhenPersistenceFails() async throws {
        let suiteName = "ServerSessionPersistenceTests.suite.\(UUID().uuidString)"
        let standardName = "ServerSessionPersistenceTests.standard.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let standard = try XCTUnwrap(UserDefaults(suiteName: standardName))
        defer {
            suite.removePersistentDomain(forName: suiteName)
            standard.removePersistentDomain(forName: standardName)
        }
        var allowsPersistence = true
        let defaults = SharedDefaults(suite: suite, standard: standard)
        let registry = ServerRegistry(
            defaults: defaults,
            keychain: SharedKeychain(
                service: "ServerSessionPersistenceTests.\(UUID().uuidString)",
                accessGroup: nil
            ),
            launchPreferences: ProfileLaunchPreferences(defaults: defaults),
            persistenceOverride: { _, _ in allowsPersistence }
        )
        let first = ServerEntry(
            id: "first",
            url: "https://first.example",
            fetchedName: "First",
            lastUsedAt: Date()
        )
        let second = ServerEntry(
            id: "second",
            url: "https://second.example",
            fetchedName: "Second",
            lastUsedAt: Date()
        )
        XCTAssertNotNil(registry.addOrUpdate(first))

        allowsPersistence = false
        XCTAssertNil(registry.addOrUpdate(second))
        XCTAssertNil(registry.entry(with: second.id))
        let switched = await registry.switchTo(serverId: first.id)
        XCTAssertFalse(switched)
        XCTAssertNil(registry.activeServerId)
        let removed = await registry.remove(serverId: first.id)
        XCTAssertFalse(removed)
        XCTAssertEqual(registry.entry(with: first.id), first)
    }

    func testUpsertRefreshesServerName() {
        let suiteName = "ServerSessionPersistenceTests.suite.\(UUID().uuidString)"
        let standardName = "ServerSessionPersistenceTests.standard.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        let standard = UserDefaults(suiteName: standardName)!
        defer {
            suite.removePersistentDomain(forName: suiteName)
            standard.removePersistentDomain(forName: standardName)
        }

        let defaults = SharedDefaults(suite: suite, standard: standard)
        let launchPreferences = ProfileLaunchPreferences(defaults: defaults)
        let registry = ServerRegistry(
            defaults: defaults,
            keychain: SharedKeychain(service: "ServerSessionPersistenceTests.\(UUID().uuidString)", accessGroup: nil),
            launchPreferences: launchPreferences
        )
        let serverID = ServerRegistry.serverId(for: "https://home.example")
        registry.addOrUpdate(ServerEntry(
            id: serverID,
            url: "https://home.example",
            fetchedName: "Home",
            lastUsedAt: Date()
        ))

        registry.addOrUpdate(ServerEntry(
            id: serverID,
            url: "https://home.example",
            fetchedName: "Home Renamed",
            lastUsedAt: Date()
        ))

        XCTAssertEqual(registry.entry(with: serverID)?.fetchedName, "Home Renamed")
        XCTAssertEqual(registry.entry(with: serverID)?.displayName, "Home Renamed")
    }
}

// MARK: - Companion

@MainActor
final class CompanionPairingCoordinatorTests: XCTestCase {
    private func makeCoordinator(
        channel: FakePairingChannel,
        api: FakePairingAPI,
        servers: [ServerEntry],
        endpoints: [ServerEndpoint]? = nil,
        isRoku: Bool = false,
        acceptsSeveralAccounts: Bool = false,
        accountLimit: Int? = nil,
        accounts: (@MainActor (ServerEntry) async -> [CompanionAccountOption])? = nil,
        activeServerId: String? = nil,
        accountName: String? = "laura",
        beforeAccountName: @escaping @MainActor () async -> Void = {},
        secondFactor: SecondFactorGuard = SecondFactorGuard { _ in .left }
    ) -> CompanionPairingCoordinator {
        let coordinator = CompanionPairingCoordinator(
            channel: channel,
            stream: channel.stream,
            tvName: "Living Room",
            isRoku: isRoku,
            acceptsSeveralAccounts: acceptsSeveralAccounts,
            accountLimit: accountLimit,
            api: api,
            secondFactor: secondFactor,
            deviceModel: "iPhone",
            availableServers: { servers },
            accessToken: { _ in .token("token") },
            serverEndpoints: { _, _ in endpoints },
            accountName: { _, _ in
                await beforeAccountName()
                return accountName
            },
            accounts: accounts ?? { [.inUse(on: $0)] },
            // Each saved account's own bearer, named for it.
            accountAccessToken: { _, localAccountId in .token("bearer-\(localAccountId)") },
            activeServerId: { activeServerId }
        )
        coordinator.start()
        return coordinator
    }

    /// A server with a verified identity is pushed with that identity and
    /// the deployment's other addresses, and a typed TV failure reaches the
    /// summary. A server without one is pushed the legacy way.
    func testPushCarriesIdentityAndEndpointsAndSummarisesTypedFailure() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let identified = ServerEntry(
            id: "a", url: "https://a.example", fetchedName: "Home", lastUsedAt: Date(), verifiedServerId: "S"
        )
        let legacy = entry("b", name: "Legacy")
        let endpoints = [ServerEndpoint(url: "https://public.example", kind: .public)]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [identified, legacy], endpoints: endpoints)

        channel.deliver(.hello(tvName: "Living Room", tvDeviceId: "tv", state: .setup, supportedVersions: [1]))
        await expectEventually("picker") {
            if case .pickAccounts = coordinator.state { return true }
            return false
        }
        await coordinator.pushSelected(inUse([identified, legacy]))
        await expectEventually("first push") {
            channel.sent.contains {
                if case .pushServer("https://a.example", "Home", "S", endpoints, nil) = $0 { return true }
                return false
            }
        }
        channel.deliver(.serverResult(serverURL: "https://a.example", status: .failed, error: "unreachable"))
        await expectEventually("legacy push") {
            channel.sent.contains {
                if case .pushServer("https://b.example", "Legacy", nil, nil, nil) = $0 { return true }
                return false
            }
        }
        channel.deliver(.serverResult(serverURL: "https://b.example", status: .failed, error: nil))
        await expectEventually("summary") {
            if case .finished(let ok, let bad) = coordinator.state {
                return ok.isEmpty && bad.map(\.code) == [.unreachable, .authFailed]
            }
            return false
        }
        if case .finished(_, let bad) = coordinator.state {
            XCTAssertTrue(bad[0].summary.contains("couldn't reach"))
        }
    }

    private func hello() -> PairingMessage {
        .hello(tvName: "Living Room", tvDeviceId: "tv-1", state: .setup, supportedVersions: [PairingProtocol.version])
    }

    private func pushSavedAccounts(
        _ channel: FakePairingChannel,
        _ coordinator: CompanionPairingCoordinator
    ) async -> ServerEntry? {
        channel.deliver(hello())
        await expectEventually("picker") {
            if case .pickAccounts = coordinator.state { return true }
            return false
        }
        guard case let .pickAccounts(_, sections) = coordinator.state, let first = sections.first else {
            XCTFail("expected a nonempty account picker, got \(coordinator.state)")
            return nil
        }
        await coordinator.pushSelected(inUse(sections.map(\.server)))
        return first.server
    }

    func testUnsupportedVersionEndsWithError() async {
        let channel = FakePairingChannel()
        let coordinator = makeCoordinator(channel: channel, api: FakePairingAPI(), servers: [entry("a", name: "Home")])
        channel.deliver(.hello(tvName: "TV", tvDeviceId: "tv-1", state: .setup, supportedVersions: [99]))
        await expectEventually("version error") {
            if case .error = coordinator.state { return true }
            return false
        }
        XCTAssertEqual(channel.lastSent, .cancel(reason: "version_unsupported"))
    }

    /// Regression: while paused on the match-code confirm, the coordinator
    /// must still hear a TV-side cancel (the old pull-based design went deaf).
    func testCancelFromTVWhileConfirmingSurfacesError() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")])
        guard await pushSavedAccounts(channel, coordinator) != nil else { return }
        channel.deliver(.deviceStarted(serverURL: "https://a.example", userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("confirm step") {
            // People compare the TV's sign-in code, not the match words.
            if case .confirmMatch(_, _, _, _, let code, _, _) = coordinator.state { return code == "USER-1" }
            return false
        }
        channel.deliver(.cancel(reason: "receiver_cancelled"))
        await expectEventually("cancelled error") {
            if case .error(let message) = coordinator.state { return message.contains("cancelled") }
            return false
        }
        XCTAssertTrue(api.approvedCodes.isEmpty, "must not approve a session the TV abandoned")
    }

    /// A Roku keeps one server: however many the chooser hands over, one is
    /// pushed, and the confirm step shows the code alone (a Roku always
    /// shows its user code).
    func testARokuIsPushedOneServerAndShownItsCodeAlone() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupMatchCode = "warm pony"
        let coordinator = makeCoordinator(channel: channel, api: api,
            servers: [entry("a", name: "Home"), entry("b", name: "Cabin")], isRoku: true)
        guard await pushSavedAccounts(channel, coordinator) != nil else { return }
        channel.deliver(.deviceStarted(serverURL: "https://a.example", userCode: "4821-7730", matchCode: "warm pony"))
        await expectEventually("the code to compare") {
            coordinator.state == .confirmMatch(tvName: "Living Room", serverName: "Home", serverHost: "a.example",
                                               accountName: "laura", code: "4821-7730", matchWords: nil)
        }
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: "https://a.example", status: .signedIn, error: nil))
        await expectEventually("finished after one server") {
            coordinator.state == .finished(signedIn: ["Home"], failed: [])
        }
        let pushes = channel.sent.filter {
            if case .pushServer = $0 { return true }
            return false
        }
        XCTAssertEqual(pushes.count, 1)
    }


    /// Regression: servers after the first are auto-approved, so the code the
    /// TV displayed must be verified against the server's authoritative one.
    func testAutoApproveRefusesMismatchedMatchCode() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let servers = [entry("a", name: "Home"), entry("b", name: "Remote")]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: servers)
        channel.deliver(hello())
        await expectEventually("picker") {
            if case .pickAccounts = coordinator.state { return true }
            return false
        }
        await coordinator.pushSelected(inUse(servers))

        // First server: codes agree; the user confirms.
        channel.deliver(.deviceStarted(serverURL: servers[0].url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("confirm step") {
            if case .confirmMatch = coordinator.state { return true }
            return false
        }
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: servers[0].url, status: .signedIn, error: nil))

        // Second server: the TV shows ZZZZ but the server says ABCD — splice.
        await expectEventually("second push") {
            channel.sent.contains { if case .pushServer(let url, _, _, _, _) = $0 { return url == servers[1].url } else { return false } }
        }
        channel.deliver(.deviceStarted(serverURL: servers[1].url, userCode: "USER-2", matchCode: "ZZZZ"))

        await expectEventually("summary") {
            if case .finished(let ok, let bad) = coordinator.state { return ok == ["Home"] && bad.map(\.name) == ["Remote"] }
            return false
        }
        XCTAssertEqual(api.approvedCodes, ["USER-1"], "the spliced server must never be approved")
    }

    /// Regression: a dropped connection mid-flow must read as a connection
    /// error, not a success-shaped summary full of "failed" servers.
    func testConnectionDropMidFlowShowsError() async {
        let channel = FakePairingChannel()
        let coordinator = makeCoordinator(channel: channel, api: FakePairingAPI(), servers: [entry("a", name: "Home")])
        guard await pushSavedAccounts(channel, coordinator) != nil else { return }
        channel.dropConnection()
        await expectEventually("connection lost") {
            if case .error(let message) = coordinator.state { return message.contains("lost") }
            return false
        }
    }

    /// The match code is the trust anchor: a server that omits it, or whose
    /// code differs from the one the TV relayed, hard-fails and the request is
    /// never shown.
    func testMissingOrDisownedMatchCodeFailsTheFirstServer() async {
        for lookupMatchCode in [nil, "ZZZZ"] as [String?] {
            let label = lookupMatchCode ?? "missing"
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.lookupMatchCode = lookupMatchCode
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")])
            guard let home = await pushSavedAccounts(channel, coordinator) else { return }
            channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
            await expectEventually("zero-success summary: \(label)") {
                if case .finished(let ok, let bad) = coordinator.state { return ok.isEmpty && bad.map(\.name) == ["Home"] }
                return false
            }
            XCTAssertTrue(api.approvedCodes.isEmpty, label)
        }
    }

    /// A v1-only server fails its lookup with the typed update code, so the
    /// summary says what to update instead of a generic TV failure.
    func testLookupOnV1OnlyServerSummarisesUpdateRequired() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupError = APIv2Error.serverUpdateRequired
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")])
        guard let home = await pushSavedAccounts(channel, coordinator) else { return }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("update summary") {
            if case .finished(let ok, let bad) = coordinator.state { return ok.isEmpty && bad.map(\.code) == [.updateRequired] }
            return false
        }
        XCTAssertTrue(api.approvedCodes.isEmpty)
    }

    /// A 409 means the request was already decided elsewhere, possibly
    /// approved. The approval is not sent again, the message says what
    /// happened instead of blaming the phone's connection, and the session
    /// stops, since the outcome is unknown.
    func testAlreadyDecidedApprovalEndsWithoutRetrying() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.approveError = APIv2Error.problem(problem(409, "conflict"))
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")])
        guard let home = await pushSavedAccounts(channel, coordinator) else { return }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("confirm prompt") {
            if case .confirmMatch = coordinator.state { return true }
            return false
        }
        await coordinator.confirmMatch()
        await expectEventually("approve failure shown") {
            if case .error(let message) = coordinator.state {
                return message.contains("already approved or declined")
            }
            return false
        }
        XCTAssertEqual(api.approveAttempts, 1)
        XCTAssertEqual(channel.lastSent, .cancel(reason: "approve_failed"))
    }

    // MARK: Nearby approval

    private func compareAndApprove(_ channel: FakePairingChannel, _ coordinator: CompanionPairingCoordinator) async {
        guard let server = await pushSavedAccounts(channel, coordinator) else { return }
        channel.deliver(.deviceStarted(serverURL: server.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("confirm prompt") {
            if case .confirmMatch = coordinator.state { return true }
            return false
        }
        await coordinator.confirmMatch()
    }

    /// Only a server that says it takes the member gets it. One that says no,
    /// predates it or can't be read gets the approval it always got.
    func testOnlyAServerThatTakesItIsToldTheTVIsNearby() async {
        let home = entry("a", name: "Home")
        for (answer, error, expected) in [(true, nil, true), (false, nil, false), (nil, nil, false),
                                          (true, URLError(.timedOut), false)] as [(Bool?, Error?, Bool)] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.nearbyApproval[home.url] = answer
            api.capabilityErrors = [error]
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home])
            await compareAndApprove(channel, coordinator)
            XCTAssertEqual(api.nearbyClaims, [expected])
            XCTAssertEqual(api.approvedCodes, ["USER-1"])
            await coordinator.cancel()
        }
    }

    /// A capability that doesn't answer holds the tap up for a second at most.
    func testAHungCapabilityDoesNotHoldTheApprovalUp() async {
        let home = entry("a", name: "Home")
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.nearbyApproval[home.url] = true
        let gate = StubURLProtocol.Gate()
        api.capabilityGate = gate
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home])
        let started = ContinuousClock.now
        await compareAndApprove(channel, coordinator)
        XCTAssertLessThan(started.duration(to: .now), .seconds(10), "far from a request's own timeout")
        XCTAssertEqual(api.nearbyClaims, [false])
        XCTAssertEqual(api.approvedCodes, ["USER-1"])
        await gate.open()
        await coordinator.cancel()
    }

    /// The server still wants a code: the step asks for it, and the approval
    /// goes out once more.
    func testANearbyApprovalThatNeedsACodeAsksForIt() async {
        let home = entry("a", name: "Home")
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.nearbyApproval[home.url] = true
        api.approveError = APIv2Error.recentSecondFactorRequired
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home], secondFactor: SecondFactorGuard { step in
            step.enter("123456")
            step.submit()
            return await step.result()
        })
        await compareAndApprove(channel, coordinator)
        XCTAssertEqual(api.verified.count, 1)
        XCTAssertEqual(api.nearbyClaims, [true, true])
        XCTAssertEqual(api.approvedCodes, ["USER-1"])
        await coordinator.cancel()
    }

    /// An older node of a server being updated refuses the member: the approval
    /// goes out once without it, and what that answers counts as always. Any
    /// other refused member is a failure, never sent again.
    func testAnOlderNodeGetsTheApprovalWithoutTheMember() async {
        func refusal(of location: String, _ code: String = "unknown_field") -> APIv2Error {
            .problem(APIv2Problem(type: "problems/validation_failed", title: "t", status: 422, detail: "", instance: nil,
                errors: [APIv2ProblemError(location: location, code: code, detail: "")]))
        }
        let home = entry("a", name: "Home")
        for (errors, claims, codes) in [
            ([refusal(of: "body.nearby")], [true, false], 0),
            ([refusal(of: "body.nearby"), .recentSecondFactorRequired], [true, false, false], 1),
            ([refusal(of: "body.code")], [true], 0),
            ([refusal(of: "body.nearby", "invalid")], [true], 0),
        ] as [([APIv2Error], [Bool], Int)] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.nearbyApproval[home.url] = true
            api.approveErrors = errors.map { $0 }
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home], secondFactor: SecondFactorGuard { step in
                step.enter("123456")
                step.submit()
                return await step.result()
            })
            await compareAndApprove(channel, coordinator)
            XCTAssertEqual(api.nearbyClaims, claims)
            XCTAssertEqual(api.verified.count, codes)
            XCTAssertEqual(api.approvedCodes, claims.count > 1 ? ["USER-1"] : [])
            await coordinator.cancel()
        }
    }

    /// The refusal comes after the TV gave up, its connection broke, the person
    /// cancelled or the TV asked anew: the approval is not repeated.
    func testALateRefusalOfTheMemberIsNotRepeated() async {
        for ending in ["cancel", "drop", "person", "newer request"] {
            let home = entry("a", name: "Home")
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.nearbyApproval[home.url] = true
            api.approveErrors = [APIv2Error.problem(APIv2Problem(type: "problems/validation_failed", title: "t", status: 422,
                detail: "", instance: nil,
                errors: [APIv2ProblemError(location: "body.nearby", code: "unknown_field", detail: "")]))]
            let gate = StubURLProtocol.Gate()
            api.approveGate = gate
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home])
            let approving = Task { await compareAndApprove(channel, coordinator) }
            await expectEventually("the approval is sent") { api.approveAttempts == 1 }
            switch ending {
            case "cancel": channel.deliver(.cancel(reason: "user_cancelled"))
            case "drop": channel.dropConnection()
            case "person": await coordinator.cancel()
            default: channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-2", matchCode: "ABCD"))
            }
            await expectEventually("the phone hears it") {
                switch (ending, coordinator.state) {
                case ("person", _), ("cancel", .error), ("drop", .error): true
                case ("newer request", .confirmMatch(_, _, _, _, let code, _, _)): code == "USER-2"
                default: false
                }
            }
            await gate.open()
            await approving.value
            XCTAssertEqual(api.approveAttempts, 1, ending)
            XCTAssertEqual(api.approvedCodes, [], ending)
            await coordinator.cancel()
        }
    }

    /// Closing the code step brings the comparison back with a neutral note,
    /// and the pairing goes on: the next press asks again and approves once.
    func testClosingTheCodeStepKeepsThePairingOpen() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.approveError = APIv2Error.recentSecondFactorRequired
        var enters = false
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")],
            secondFactor: SecondFactorGuard { step in
                if enters { step.enter("123456"); step.submit() } else { step.leave() }
                return await step.result()
            })
        guard let home = await pushSavedAccounts(channel, coordinator) else { return }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("confirm prompt") {
            if case .confirmMatch = coordinator.state { return true }
            return false
        }
        await coordinator.confirmMatch()
        guard case .confirmMatch = coordinator.state else { return XCTFail("\(coordinator.state)") }
        XCTAssertEqual(coordinator.note, "Nothing was changed, because no code was entered.")
        XCTAssertTrue(api.verified.isEmpty)
        XCTAssertTrue(api.approvedCodes.isEmpty)

        enters = true
        await coordinator.confirmMatch()
        XCTAssertNil(coordinator.note)
        XCTAssertEqual(api.verified, [SecondFactorAnswer(method: .totp, code: "123456")])
        XCTAssertEqual(api.approvedCodes, ["USER-1"])
        await coordinator.cancel()
    }

    /// The TV sends a newer request while the screen still shows the code of
    /// the one before: pressing "Yes" approves neither. The person compared the
    /// first code, and the second is not on the screen yet.
    func testConfirmingAReplacedRequestApprovesNothing() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupBindings = ["B1", "B2"]
        let gate = StubURLProtocol.Gate()
        var names = 0
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")],
            beforeAccountName: {
                names += 1
                if names == 2 { await gate.wait() }
            })
        func shows(_ expected: String) -> Bool {
            if case .confirmMatch(_, _, _, _, expected, _, _) = coordinator.state { return true }
            return false
        }
        guard let home = await pushSavedAccounts(channel, coordinator) else { return }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("the first code") { shows("USER-1") }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-2", matchCode: "ABCD"))
        await expectEventually("the second request was looked up") { names == 2 }
        XCTAssertTrue(shows("USER-1"))
        await coordinator.confirmMatch()
        XCTAssertEqual(api.approvedCodes, [])

        await gate.open()
        await expectEventually("the second code") { shows("USER-2") }
        // A press on the first code's screen that arrives only now.
        await coordinator.confirmMatch(code: "USER-1")
        XCTAssertEqual(api.approvedCodes, [])
        await coordinator.confirmMatch(code: "USER-2")
        XCTAssertEqual(api.approvedCodes, ["USER-2"])
        await coordinator.cancel()
    }

    /// The TV gave up, or its connection broke, while the phone asks for the
    /// code: the step closes and nothing is approved.
    func testCodeStepClosesWhenTheTVLeaves() async {
        for drops in [false, true] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.approveError = APIv2Error.recentSecondFactorRequired
            var step: SecondFactorStep?
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [entry("a", name: "Home")],
                secondFactor: SecondFactorGuard {
                    step = $0
                    return await $0.result()
                })
            guard let home = await pushSavedAccounts(channel, coordinator) else { return }
            channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
            await expectEventually("confirm prompt") {
                if case .confirmMatch = coordinator.state { return true }
                return false
            }
            let confirming = Task { await coordinator.confirmMatch() }
            await expectEventually("code step") { step != nil }
            XCTAssertEqual(step?.subject, "laura · Home")
            if drops { channel.dropConnection() } else { channel.deliver(.cancel(reason: "user_cancelled")) }
            await expectEventually("the step closes") { step?.isOpen == false }
            step?.leave()
            await confirming.value
            guard case .error = coordinator.state else { return XCTFail("\(coordinator.state)") }
            XCTAssertTrue(api.verified.isEmpty)
            XCTAssertTrue(api.approvedCodes.isEmpty)
        }
    }
}

// MARK: - Receiver

@MainActor
final class ReceiverPairingCoordinatorTests: XCTestCase {
    private struct Persisted: Equatable {
        let url: String
        let access: String
    }

    private final class PersistRecorder: @unchecked Sendable {
        var persisted: [Persisted] = []
        var verifiedIds: [String?] = []
    }

    @MainActor
    private final class PersistGate {
        var started = false
        var cancelled = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation {
                    continuation = $0
                    started = true
                }
            } onCancel: {
                Task { @MainActor in self.cancelled = true }
            }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func makeCoordinator(
        api: FakePairingAPI,
        recorder: PersistRecorder,
        identities: [String: ServerIdentityProbeResult] = [:],
        probeLog: ProbeLog? = nil
    ) -> ReceiverPairingCoordinator {
        ReceiverPairingCoordinator(
            api: api,
            identityProbe: { url in
                probeLog?.record(url)
                return identities[ServerRegistry.normalize(url: url)] ?? .unreachable
            }
        ) { pairing in
            recorder.persisted.append(Persisted(url: pairing.url, access: pairing.accessToken))
            recorder.verifiedIds.append(pairing.verifiedServerId)
            return committed(pairing)
        }
    }

    private func allowPush(_ channel: FakePairingChannel, _ coordinator: ReceiverPairingCoordinator) async {
        channel.deliver(.pushServer(serverURL: "https://home.example", serverName: "Home"))
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
    }

    /// A v1-only server answers the v2 start with Go's plain 404. The TV
    /// explains the update instead of a generic sign-in failure, and tells
    /// the phone with the typed code.
    func testUpdateRequiredOnStartShowsTheUpdateMessage() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.startError = APIv2Error.serverUpdateRequired
        let coordinator = makeCoordinator(api: api, recorder: PersistRecorder())
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("update-required failure") {
            coordinator.state == .failed(serverName: "Home", code: .updateRequired, help: UpdateRequirement.serverMessage)
        }
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult("https://home.example", .failed, "update_required") = $0 { return true }
            return false
        })
        channel.deliver(.done)
        await runTask.value
    }

    /// A 410 `client_upgrade_required` on a poll ends the attempt with the
    /// app-update message instead of polling until the code expires.
    func testClientUpgradeRequiredOnPollStopsPolling() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResults = [.failure(APIv2Error.problem(problem(410, "client_upgrade_required")))]
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("update-required failure") {
            coordinator.state == .failed(serverName: "Home", code: .updateRequired, help: UpdateRequirement.appMessage)
        }
        XCTAssertEqual(api.pollCount, 1)
        XCTAssertTrue(recorder.persisted.isEmpty)
        channel.deliver(.done)
        await runTask.value
    }

    private final class ProbeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        func record(_ url: String) { lock.withLock { urls.append(url) } }
        var probed: [String] { lock.withLock { urls } }
    }

    private static let identity = "96c1bd08-b839-4d47-980e-57d4e7a44cfa"
    private static let pushedURL = "https://silo.overlay.example"
    private static let publicURL = "https://silo.example"
    private static let endpoints = [
        ServerEndpoint(url: publicURL, kind: .public),
        ServerEndpoint(url: pushedURL, kind: .provider, provider: "tailscale", displayName: "Tailscale"),
    ]

    private func pushWithIdentity() -> PairingMessage {
        .pushServer(serverURL: Self.pushedURL, serverName: "Home", serverIdentity: Self.identity, endpoints: Self.endpoints)
    }

    /// The pushed (plugin) address is unreachable from the TV, and the public
    /// address answers with the same identity: the TV must OFFER it, name
    /// the provider in its help, and only switch when the user chooses. The
    /// frames back to the phone keep naming the pushed address; the TV
    /// persists the address that worked, with the verified identity.
    func testUnreachablePushOffersVerifiedAlternateAndPersistsWorkingAddress() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let probes = ProbeLog()
        let coordinator = makeCoordinator(
            api: api, recorder: recorder,
            identities: [Self.publicURL: .identity(Self.identity)],
            probeLog: probes
        )
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(pushWithIdentity())
        await expectEventually("consent prompt") {
            if case .consentRequested(let name, _) = coordinator.state { return name == "Home" }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("unreachable with alternate") {
            if case .unreachable(let name, let help, let alternate) = coordinator.state {
                return name == "Home" && help.contains("Tailscale") && alternate?.url == Self.publicURL
            }
            return false
        }
        XCTAssertTrue(api.startedServers.isEmpty, "no device login until the user chooses an address")
        XCTAssertEqual(probes.probed, [Self.pushedURL, Self.publicURL])

        coordinator.useAlternateAddress()
        await expectEventually("signed in") {
            if case .signedIn(let count) = coordinator.state { return count == 1 }
            return false
        }
        XCTAssertEqual(api.startedServers, [Self.publicURL])
        XCTAssertEqual(recorder.persisted.map(\.url), [Self.publicURL])
        XCTAssertEqual(recorder.verifiedIds, [Self.identity])
        let started = channel.sent.compactMap { message -> String? in
            if case .deviceStarted(let url, _, _) = message { return url } else { return nil }
        }
        let results = channel.sent.compactMap { message -> String? in
            if case .serverResult(let url, .signedIn, _) = message { return url } else { return nil }
        }
        XCTAssertEqual(started, [Self.pushedURL], "deviceStarted echoes the pushed address")
        XCTAssertEqual(results, [Self.pushedURL], "serverResult echoes the pushed address")

        channel.deliver(.done)
        await runTask.value
    }

    /// Retry after the user set the provider up: the pushed address is
    /// probed again and, once it answers with the right identity, used.
    func testRetryAfterProviderSetupUsesThePushedAddress() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let answers = ProbeAnswers([.unreachable, .identity(Self.identity)])
        let coordinator = ReceiverPairingCoordinator(
            api: api,
            identityProbe: { _ in answers.next() }
        ) { pairing in
            recorder.persisted.append(Persisted(url: pairing.url, access: pairing.accessToken))
            return committed(pairing)
        }
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(.pushServer(serverURL: Self.pushedURL, serverName: "Home", serverIdentity: Self.identity, endpoints: nil))
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("unreachable without alternate") {
            if case .unreachable(_, _, let alternate) = coordinator.state { return alternate == nil }
            return false
        }
        coordinator.retryPushedAddress()
        await expectEventually("signed in") {
            if case .signedIn = coordinator.state { return true }
            return false
        }
        XCTAssertEqual(api.startedServers, [Self.pushedURL])
        XCTAssertEqual(recorder.persisted.map(\.url), [Self.pushedURL])
        channel.deliver(.done)
        await runTask.value
    }

    private final class ProbeAnswers: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [ServerIdentityProbeResult]
        init(_ queue: [ServerIdentityProbeResult]) { self.queue = queue }
        func next() -> ServerIdentityProbeResult {
            lock.withLock { queue.isEmpty ? .unreachable : queue.removeFirst() }
        }
    }

    /// An address that answers as a different deployment is refused, never
    /// used, and the phone learns why.
    func testIdentityMismatchFailsWithoutDeviceLogin() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(
            api: api, recorder: recorder,
            identities: [Self.pushedURL: .identity("someone-else")]
        )
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(pushWithIdentity())
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("identity mismatch failure") {
            if case .failed("Home", .identityMismatch, _) = coordinator.state { return true }
            return false
        }
        XCTAssertTrue(api.startedServers.isEmpty)
        XCTAssertTrue(recorder.persisted.isEmpty)
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult(Self.pushedURL, .failed, "identity_mismatch") = $0 { return true }
            return false
        })
        channel.deliver(.done)
        await runTask.value
    }

    /// Cancelling from the unreachable screen ends the attempt cleanly, with
    /// nothing persisted and the receiver back at idle.
    func testCancelWhileUnreachableReturnsToIdle() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(pushWithIdentity())
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("unreachable") {
            if case .unreachable = coordinator.state { return true }
            return false
        }
        await coordinator.cancel()
        await runTask.value
        guard case .idle = coordinator.state else {
            return XCTFail("expected idle, got \(coordinator.state)")
        }
        XCTAssertTrue(api.startedServers.isEmpty)
        XCTAssertTrue(recorder.persisted.isEmpty)
    }

    /// A push from an older phone carries no identity: the pushed address is
    /// used exactly, no probe runs, and a denied approval reports `denied`.
    func testLegacyPushSkipsProbingAndReportsTypedFailure() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = devicePoll("denied")
        let recorder = PersistRecorder()
        let probes = ProbeLog()
        let coordinator = makeCoordinator(api: api, recorder: recorder, probeLog: probes)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("denied failure") {
            if case .failed("Home", .denied, nil) = coordinator.state { return true }
            return false
        }
        XCTAssertTrue(probes.probed.isEmpty)
        XCTAssertEqual(api.startedServers, ["https://home.example"])
        XCTAssertEqual(recorder.verifiedIds, [])
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult("https://home.example", .failed, "denied") = $0 { return true }
            return false
        })
        channel.deliver(.done)
        await runTask.value
    }

    /// The consent gate: nothing touches the pushed URL until the TV user
    /// allows it, and denying ends the session back at idle.
    func testPushRequiresConsentBeforeAnyNetworkCall() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(.pushServer(serverURL: "https://home.example", serverName: "Home"))
        await expectEventually("consent prompt") {
            if case .consentRequested(let name, _) = coordinator.state { return name == "Home" }
            return false
        }
        XCTAssertTrue(api.startedServers.isEmpty, "no device/start before the user allows it")

        coordinator.allowPendingServer()
        await expectEventually("signed in") {
            if case .signedIn(let count) = coordinator.state { return count == 1 }
            return false
        }
        XCTAssertEqual(api.startedServers.count, 1)
        XCTAssertEqual(recorder.persisted.map(\.access), ["ACCESS"])
        XCTAssertTrue(channel.sent.contains { if case .serverResult(_, .signedIn, _) = $0 { return true } else { return false } })

        channel.deliver(.done)
        await expectEventually("completed") {
            if case .completed(let names) = coordinator.state { return names == ["Home"] }
            return false
        }
        await runTask.value
    }

    func testDenyConsentEndsSessionAtIdle() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(api: api, recorder: PersistRecorder())
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(.pushServer(serverURL: "https://home.example", serverName: "Home"))
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        await coordinator.denyPendingServer()
        await runTask.value
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(channel.lastSent, .cancel(reason: "consent_denied"))
        XCTAssertTrue(api.startedServers.isEmpty)
    }

    /// Regression: the server can restart or a reverse proxy can briefly
    /// return an error while a valid device-login request is pending. Keep
    /// polling the same request instead of making the whole companion setup
    /// terminal after that single transient response.
    func testTransientPollFailureRetriesAndEventuallySignsIn() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResults = [
            .failure(APIv2Error.httpStatus(502)),
            .success(approvedPoll),
        ]
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("signed in after retry") {
            if case .signedIn(let count) = coordinator.state { return count == 1 }
            return false
        }

        XCTAssertEqual(api.pollCount, 2)
        XCTAssertEqual(recorder.persisted.map(\.access), ["ACCESS"])
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult(_, .signedIn, _) = $0 { return true }
            return false
        })

        channel.deliver(.done)
        await runTask.value
    }

    func testMissingPollRequestFailsWithoutRetrying() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResults = [.failure(APIv2Error.problem(expiredProblem))]
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("missing request failure") {
            if case .failed(let name, _, _) = coordinator.state { return name == "Home" }
            return false
        }

        XCTAssertEqual(api.pollCount, 1)
        XCTAssertTrue(recorder.persisted.isEmpty)
        channel.deliver(.done)
        await runTask.value
    }

    /// A status outside the poll contract ends the attempt the way every
    /// device-code flow ends it (and the way wire validation already
    /// refuses it), rather than being polled as if it were pending.
    func testUnknownPollStatusFailsWithoutPollingAgain() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResults = [.success(devicePoll("slow_down"))]
        api.pollResponse = pendingPoll
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("unknown status failure") {
            coordinator.state == .failed(serverName: "Home", code: .authFailed, help: nil)
        }

        XCTAssertEqual(api.pollCount, 1)
        XCTAssertTrue(recorder.persisted.isEmpty)
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult("https://home.example", .failed, "auth_failed") = $0 { return true }
            return false
        })
        channel.deliver(.done)
        await runTask.value
    }

    func testCancellationDuringTransientPollBackoffDoesNotPublishFailure() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResults = [.failure(APIv2Error.httpStatus(502))]
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("first transient poll failure") { api.pollCount == 1 }

        channel.deliver(.cancel(reason: "test_cancel"))
        await runTask.value
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(recorder.persisted.isEmpty)
        XCTAssertFalse(channel.sent.contains {
            if case .serverResult(_, .failed, _) = $0 { return true }
            return false
        })
    }

    /// Regression: leaving the setup screen can race the non-cancellable
    /// persistence boundary. A committed sign-in result must reach the phone
    /// before the TV sends its teardown cancellation.
    func testCancellationAfterPersistenceStartsPublishesSuccessFirst() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let gate = PersistGate()
        let coordinator = ReceiverPairingCoordinator(api: api, persist: { pairing in
            await gate.wait()
            recorder.persisted.append(Persisted(url: pairing.url, access: pairing.accessToken))
            return committed(pairing)
        })
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("persistence started") { gate.started }

        let cancelTask = Task { await coordinator.cancel() }
        await expectEventually("attempt cancelled at persistence boundary") { gate.cancelled }
        gate.release()
        await cancelTask.value

        let resultIndex = channel.sent.firstIndex {
            if case .serverResult(_, .signedIn, _) = $0 { return true }
            return false
        }
        let cancelIndex = channel.sent.firstIndex(of: .cancel(reason: "receiver_cancelled"))
        XCTAssertNotNil(resultIndex)
        XCTAssertNotNil(cancelIndex)
        if let resultIndex, let cancelIndex {
            XCTAssertLessThan(resultIndex, cancelIndex)
        }
        XCTAssertEqual(recorder.persisted.map(\.access), ["ACCESS"])
        await runTask.value
    }

    /// A phone-side timeout at the same boundary must not return the TV to
    /// setup after its credentials have already committed.
    func testPeerCancellationAfterPersistenceStartsPreservesCommittedSignIn() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let gate = PersistGate()
        let coordinator = ReceiverPairingCoordinator(api: api, persist: { pairing in
            await gate.wait()
            recorder.persisted.append(Persisted(url: pairing.url, access: pairing.accessToken))
            return committed(pairing)
        })
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("persistence started") { gate.started }

        channel.deliver(.cancel(reason: "phone_timeout"))
        await expectEventually("attempt cancelled at persistence boundary") { gate.cancelled }
        gate.release()
        await runTask.value

        XCTAssertEqual(coordinator.state, .completed(serverNames: ["Home"]))
        XCTAssertEqual(recorder.persisted.map(\.access), ["ACCESS"])
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult(_, .signedIn, _) = $0 { return true }
            return false
        })
    }

    /// Regression: the phone's `done` after a failed-only session must not
    /// clobber the failure explanation back to the idle chooser.
    func testDoneWithZeroSignInsKeepsFailureOnScreen() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.startError = APIv2Error.httpStatus(500)
        let coordinator = makeCoordinator(api: api, recorder: PersistRecorder())
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("failed state") {
            if case .failed(let name, _, _) = coordinator.state { return name == "Home" }
            return false
        }
        channel.deliver(.done)
        await runTask.value
        guard case .failed = coordinator.state else {
            return XCTFail("failure screen was clobbered; state is \(coordinator.state)")
        }
    }

    /// Regression: the TV's "verifying automatically" copy must key off a
    /// COMMITTED sign-in, not attempt order — after a pre-confirm failure on
    /// the first server, the phone still asks the user to compare codes for
    /// the second, so the TV must not claim the phone is auto-approving.
    func testSecondAttemptAfterFailureIsNotAutomatic() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.startError = APIv2Error.httpStatus(500)
        let coordinator = makeCoordinator(api: api, recorder: PersistRecorder())
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        channel.deliver(.pushServer(serverURL: "https://one.example", serverName: "One"))
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("first attempt failed") {
            if case .failed = coordinator.state { return true }
            return false
        }

        api.startError = nil
        api.pollResponse = pendingPoll // hold the attempt at awaitingApproval
        channel.deliver(.pushServer(serverURL: "https://two.example", serverName: "Two"))
        await expectEventually("manual-confirmation copy") {
            if case let .awaitingApproval(_, _, _, _, automatic) = coordinator.state { return !automatic }
            return false
        }
        channel.dropConnection()
        await runTask.value
    }

    /// Regression: tokens are committed before the confirmation frame, so a
    /// connection that dies right after must still land on the summary.
    func testConnectionDropAfterSuccessStillCompletes() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let coordinator = makeCoordinator(api: api, recorder: recorder)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        await expectEventually("signed in") {
            if case .signedIn = coordinator.state { return true }
            return false
        }
        channel.dropConnection()
        await runTask.value
        guard case let .completed(names) = coordinator.state else {
            return XCTFail("expected completed after EOF-with-success; state is \(coordinator.state)")
        }
        XCTAssertEqual(names, ["Home"])
        XCTAssertEqual(recorder.persisted.map(\.url), ["https://home.example"])
    }

    /// A peer cancellation can arrive while the persistence transaction is
    /// queued behind another identity transition. If the lease is never
    /// acquired, the coordinator must not publish a sign-in that did not
    /// commit or include it in the completion summary.
    func testCancelledQueuedPersistDoesNotPublishSignedIn() async {
        let http = HTTPClient()
        guard let blockingLease = await http.beginIdentityTransition() else {
            return XCTFail("blocking transition was unexpectedly cancelled")
        }
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let recorder = PersistRecorder()
        let coordinator = ReceiverPairingCoordinator(api: api, persist: { pairing in
            guard let lease = await http.beginIdentityTransition() else {
                return nil
            }
            recorder.persisted.append(Persisted(url: pairing.url, access: pairing.accessToken))
            await http.endIdentityTransition(lease)
            return committed(pairing)
        })
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await allowPush(channel, coordinator)
        guard await waitForIdentityTransitionWaiter(http) else {
            await http.endIdentityTransition(blockingLease)
            channel.dropConnection()
            await runTask.value
            return XCTFail("pairing persistence did not queue behind the active transition")
        }

        channel.deliver(.cancel(reason: "test_cancel"))
        await runTask.value
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(recorder.persisted.isEmpty)
        XCTAssertFalse(channel.sent.contains {
            if case .serverResult(_, .signedIn, _) = $0 { return true }
            return false
        })

        await http.endIdentityTransition(blockingLease)
    }
}

private func waitForIdentityTransitionWaiter(_ http: HTTPClient) async -> Bool {
    await eventually(timeout: .seconds(2)) { await http.pendingIdentityTransitionCount() > 0 }
}

// MARK: - TV sign-in (st=login) and setup failures

/// A sign-in screen lending its displayed code to the receiver.
@MainActor
private final class FakeSignInCodeSource: NearbySignInCodeSource {
    var code: DeviceLoginStartResponse? = DeviceLoginStartResponse(
        deviceCode: "SCREEN-DEV", userCode: "4821-7730", matchCode: "warm pony",
        verificationUri: "https://home.example/activate",
        verificationUriComplete: "https://home.example/activate?code=48217730",
        expiresAt: Date().addingTimeInterval(900), expiresIn: 900, interval: 5,
        deviceName: "Living Room", devicePlatform: "tvos")
    var outcome: NearbySignInOutcome = .signedIn
    private(set) var awaitedDeviceCodes: [String] = []

    func codeForNearbyApproval() async -> DeviceLoginStartResponse? { code }

    func nearbyApprovalOutcome(deviceCode: String) async -> NearbySignInOutcome {
        awaitedDeviceCodes.append(deviceCode)
        return outcome
    }
}

@MainActor
final class TVSignInPairingTests: XCTestCase {
    private func consent(_ channel: FakePairingChannel, _ coordinator: ReceiverPairingCoordinator,
                         identity: String?) async {
        channel.deliver(.pushServer(serverURL: "https://home.example", serverName: "Home", serverIdentity: identity))
        await expectEventually("consent prompt") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
    }

    /// #554: approved but not saved. The TV says so and tells the phone
    /// instead of idling until the peer times out. The wire carries
    /// `auth_failed`: Android has no `save_failed` yet.
    func testSaveFailureAfterApprovalIsReportedToTheTVAndThePhone() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let coordinator = ReceiverPairingCoordinator(api: api, identityProbe: { _ in .unreachable }) { _ in nil }
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await consent(channel, coordinator, identity: nil)
        await expectEventually("save failure") {
            if case .failed(_, .saveFailed, _) = coordinator.state { return true }
            return false
        }
        XCTAssertTrue(channel.sent.contains {
            if case .serverResult("https://home.example", .failed, "auth_failed") = $0 { return true }
            return false
        })
        XCTAssertEqual(PairingFailureCode(wire: "save_failed"), .saveFailed, "a TV that sends it later still reads right")
        channel.deliver(.done)
        await runTask.value
    }

    /// A setup attempt abandoned while waiting for approval withdraws its
    /// request, so the code can't be approved after the TV stopped waiting,
    /// but only on a server whose capability offers cancel (the policy the
    /// sign-in screen follows too).
    func testAbandonedSetupAttemptWithdrawsItsRequest() async throws {
        for supportsCancel in [true, false] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.supportsCancel = supportsCancel
            api.pollResponse = pendingPoll
            let coordinator = ReceiverPairingCoordinator(api: api, identityProbe: { _ in .unreachable }) { committed($0) }
            let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

            await consent(channel, coordinator, identity: nil)
            await expectEventually("awaiting approval") {
                if case .awaitingApproval(_, _, let code, _, _) = coordinator.state { return code == "USER-1" }
                return false
            }
            await coordinator.cancel()
            await runTask.value
            if supportsCancel {
                await expectEventually("request withdrawn") { api.cancelledCodes == ["DEV-1"] }
            } else {
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(api.cancelledCodes.isEmpty, "an older server has no cancel route")
            }
        }
    }

    /// Rollout fallback, TV side: a phone released before user codes shows
    /// the match words, so the TV names them next to its code.
    func testTVNamesTheMatchWordsForOlderPhones() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = pendingPoll
        let coordinator = ReceiverPairingCoordinator(api: api, identityProbe: { _ in .unreachable }) { committed($0) }
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        // An older phone: a legacy push with no identity or endpoints.
        await consent(channel, coordinator, identity: nil)
        await expectEventually("both codes on screen") {
            coordinator.state == .awaitingApproval(serverName: "Home", code: "USER-1", matchWords: "ABCD", automatic: false)
        }
        XCTAssertTrue(channel.sent.contains(.deviceStarted(serverURL: "https://home.example", userCode: "USER-1", matchCode: "ABCD")),
            "the match code stays on the wire for the older phone to compare")
        await coordinator.cancel()
        await runTask.value
    }

    /// A signed-out TV answers the phone with the code its sign-in screen
    /// already shows; it opens no second request, and relays the screen's
    /// outcome to the phone.
    func testSignInModeRelaysTheDisplayedCodeAndOutcome() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let source = FakeSignInCodeSource()
        let coordinator = ReceiverPairingCoordinator(api: api, identityProbe: { _ in .unreachable }) { committed($0) }
        coordinator.mode = .login(serverIdentity: "srv-1", source: source)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await expectEventually("hello") { !channel.sent.isEmpty }
        guard case .hello(_, _, .login, _) = channel.sent.first else {
            return XCTFail("a sign-in TV says hello as login: \(String(describing: channel.sent.first))")
        }
        await consent(channel, coordinator, identity: "srv-1")
        await expectEventually("signed in") {
            if case .signedIn = coordinator.state { return true }
            return false
        }
        XCTAssertTrue(channel.sent.contains(.deviceStarted(serverURL: "https://home.example", userCode: "4821-7730", matchCode: "warm pony")))
        XCTAssertTrue(channel.sent.contains(.serverResult(serverURL: "https://home.example", status: .signedIn, error: nil)))
        XCTAssertEqual(source.awaitedDeviceCodes, ["SCREEN-DEV"])
        XCTAssertTrue(api.startedServers.isEmpty, "no second device request")
        channel.deliver(.done)
        await runTask.value
    }

    /// A sign-in TV accepts only the server it is signed out of.
    func testSignInModeRefusesAnotherServer() async {
        let channel = FakePairingChannel()
        let source = FakeSignInCodeSource()
        let coordinator = ReceiverPairingCoordinator(api: FakePairingAPI(), identityProbe: { _ in .unreachable }) { committed($0) }
        coordinator.mode = .login(serverIdentity: "srv-1", source: source)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await consent(channel, coordinator, identity: "someone-else")
        await expectEventually("identity mismatch") {
            if case .failed(_, .identityMismatch, _) = coordinator.state { return true }
            return false
        }
        XCTAssertFalse(channel.sent.contains { if case .deviceStarted = $0 { return true } else { return false } })
        XCTAssertTrue(source.awaitedDeviceCodes.isEmpty)
        channel.deliver(.done)
        await runTask.value
    }

    /// The sign-in screen's own failure shows on the TV and reaches the phone
    /// as a code both platforms know.
    func testSignInModeRelaysAFailedSave() async {
        let channel = FakePairingChannel()
        let source = FakeSignInCodeSource()
        source.outcome = .failed(.saveFailed)
        let coordinator = ReceiverPairingCoordinator(api: FakePairingAPI(), identityProbe: { _ in .unreachable }) { committed($0) }
        coordinator.mode = .login(serverIdentity: "srv-1", source: source)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await consent(channel, coordinator, identity: "srv-1")
        await expectEventually("typed failure to the phone") {
            channel.sent.contains(.serverResult(serverURL: "https://home.example", status: .failed, error: "auth_failed"))
        }
        if case .failed(_, .saveFailed, _) = coordinator.state {} else {
            XCTFail("the TV explains the save failure: \(coordinator.state)")
        }
        channel.deliver(.done)
        await runTask.value
    }

    /// A phone that predates sign-in TVs pushes no identity. The TV asks for
    /// a phone update instead of calling it a different server.
    func testSignInModeAsksAnOlderPhoneToUpdate() async {
        let channel = FakePairingChannel()
        let source = FakeSignInCodeSource()
        let coordinator = ReceiverPairingCoordinator(api: FakePairingAPI(), identityProbe: { _ in .unreachable }) { committed($0) }
        coordinator.mode = .login(serverIdentity: "srv-1", source: source)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        await consent(channel, coordinator, identity: nil)
        await expectEventually("update required") {
            if case .failed(_, .updateRequired, let help?) = coordinator.state { return help.contains("phone or tablet") }
            return false
        }
        XCTAssertTrue(channel.sent.contains(.serverResult(serverURL: "https://home.example", status: .failed, error: "update_required")))
        XCTAssertTrue(source.awaitedDeviceCodes.isEmpty)
        channel.deliver(.done)
        await runTask.value
    }

    /// The phone side of a sign-in TV: no chooser, only the TV's server is
    /// pushed without alternate addresses (the TV ignores them in sign-in
    /// mode), and the person compares the TV's own code. No older-TV match
    /// words: only TVs that show user codes advertise their sign-in screen.
    func testPhonePushesOnlyTheSignInTVsServer() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupMatchCode = "ABCD"
        let home = ServerEntry(id: "a", url: "https://a.example", fetchedName: "Home", lastUsedAt: Date(), verifiedServerId: "srv-1")
        let coordinator = CompanionPairingCoordinator(
            channel: channel, stream: channel.stream, tvName: "Living Room", fixedServer: home, api: api,
            deviceModel: "iPhone", availableServers: { XCTFail("no chooser for a sign-in TV"); return [] },
            accessToken: { _ in .token("token") },
            serverEndpoints: { _, _ in XCTFail("a sign-in TV gets no alternate addresses"); return nil },
            accountName: { _, _ in "laura" },
            accounts: { [.inUse(on: $0)] }, activeServerId: { nil })
        coordinator.start()
        channel.deliver(.hello(tvName: "Living Room", tvDeviceId: "tv-1", state: .login, supportedVersions: [PairingProtocol.version]))
        await expectEventually("pushed its server") {
            channel.sent.contains {
                if case .pushServer(let url, _, let identity, let endpoints, _) = $0 {
                    return url == home.url && identity == "srv-1" && endpoints == nil
                }
                return false
            }
        }
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("compare the TV's code") {
            // The TV's code to compare, with who approving signs it in as.
            if case .confirmMatch(_, "Home", "a.example", "laura", "USER-1", nil, nil) = coordinator.state { return true }
            return false
        }
        XCTAssertEqual(channel.sent.filter { if case .pushServer = $0 { return true } else { return false } }.count, 1)
        await coordinator.cancel()
    }

    /// A phone without a usable token by approval time sends no approval and
    /// says why. Only a refused renewal asks the person to sign in again; one
    /// the sign-in provider could not confirm, or that could not reach the
    /// server, keeps the session.
    func testApprovalWithoutAUsableTokenSaysWhyAndSendsNothing() async {
        let cases: [(ApproverBearer, String)] = [
            (.rejected, "Sign in to Home on this iPhone again, then try again."),
            (.providerUnavailable, ExternalSignInError.reasonText("provider_unavailable")),
            (.unreachable, "Couldn’t reach Home to approve the sign-in. Check this iPhone’s connection and try again."),
        ]
        for (failure, expected) in cases {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            var calls = 0
            let coordinator = CompanionPairingCoordinator(
                channel: channel, stream: channel.stream, tvName: "Living Room", api: api, deviceModel: "iPhone",
                availableServers: { [ServerEntry(id: "a", url: "https://a.example", fetchedName: "Home", lastUsedAt: Date())] },
                accessToken: { _ in calls += 1; return calls == 1 ? .token("token") : failure },
                serverEndpoints: { _, _ in nil }, accountName: { _, _ in nil },
            accounts: { [.inUse(on: $0)] }, activeServerId: { nil })
            coordinator.start()
            channel.deliver(.hello(tvName: "Living Room", tvDeviceId: "tv-1", state: .setup, supportedVersions: [PairingProtocol.version]))
            await expectEventually("picker") {
                if case .pickAccounts = coordinator.state { return true }
                return false
            }
            guard case let .pickAccounts(_, sections) = coordinator.state else { return XCTFail() }
            let servers = sections.map(\.server)
            await coordinator.pushSelected(inUse(servers))
            channel.deliver(.deviceStarted(serverURL: servers[0].url, userCode: "USER-1", matchCode: "ABCD"))
            await expectEventually("confirm") {
                if case .confirmMatch = coordinator.state { return true }
                return false
            }
            await coordinator.confirmMatch()
            await expectEventually("\(failure)") {
                if case .finished(_, let bad) = coordinator.state { return bad.first?.summary == "Home: \(expected)" }
                return false
            }
            XCTAssertEqual(api.approveAttempts, 0)
        }
    }
}

// MARK: - Several servers and accounts (contract §B–C)

private func option(_ server: ServerEntry, _ id: String, _ name: String,
                    inUse: Bool = false, needsSignIn: Bool = false) -> CompanionAccountOption {
    CompanionAccountOption(serverId: server.id, localAccountId: id, username: name,
                           needsSignIn: needsSignIn, isInUse: inUse)
}

private func approvedPoll(accountID: String, username: String) -> APIv2DevicePoll {
    devicePoll("approved", tokens: APIv2LoginTokens(
        accessToken: "ACCESS-\(accountID)", refreshToken: "REFRESH", expiresIn: 3600,
        user: APIv2Account(id: accountID, username: username, email: "\(username)@example.test",
            role: .user, permissions: [], downloadAllowed: true, impersonation: nil)
    ))
}

/// The chooser's rules on their own: default selection, how many accounts
/// each kind of TV takes, `lim`, and sending order.
@MainActor
final class CompanionAccountChooserTests: XCTestCase {
    private let home = entry("a", name: "Home")
    private let lake = entry("b", name: "Lake House")
    private let work = entry("c", name: "Work")

    private var sections: [CompanionServerSection] {
        [
            CompanionServerSection(server: home, accounts: [option(home, "alex", "alex", inUse: true), option(home, "sam", "sam")]),
            CompanionServerSection(server: lake, accounts: [option(lake, "alex-2", "alex", inUse: true)]),
            CompanionServerSection(server: work, accounts: [option(work, "wkim", "wkim", inUse: true, needsSignIn: true)]),
        ]
    }

    private func choice(_ server: ServerEntry, _ id: String) -> CompanionAccountChoice {
        CompanionAccountChoice(serverId: server.id, localAccountId: id)
    }

    /// Only the account in use on the active server starts ticked; none when
    /// that account must sign in again.
    func testDefaultSelectionIsTheAccountInUseOnTheActiveServer() {
        XCTAssertEqual(CompanionAccountChooser.defaultSelection(sections, activeServerId: "a"), [choice(home, "alex")])
        XCTAssertEqual(CompanionAccountChooser.defaultSelection(sections, activeServerId: "b"), [choice(lake, "alex-2")])
        XCTAssertEqual(CompanionAccountChooser.defaultSelection(sections, activeServerId: "c"), [])
        XCTAssertEqual(CompanionAccountChooser.defaultSelection(sections, activeServerId: nil), [])
    }

    /// `acct=1` takes any accounts; without it one per server; an older Roku
    /// one in all. An account that must sign in again can't be ticked.
    func testHowManyAccountsEachTVTakes() {
        let all = sections.flatMap(\.accounts)
        let sam = all[1], lakeAlex = all[2], wkim = all[3]
        let start: Set = [choice(home, "alex")]

        let several = CompanionAccountChooser(isRoku: false, acceptsSeveralAccounts: true)
        XCTAssertEqual(several.mode, .several)
        XCTAssertEqual(several.toggling(sam, in: start), [choice(home, "alex"), choice(home, "sam")])

        let perServer = CompanionAccountChooser(isRoku: false, acceptsSeveralAccounts: false)
        XCTAssertEqual(perServer.mode, .onePerServer)
        XCTAssertEqual(perServer.toggling(sam, in: start), [choice(home, "sam")])
        XCTAssertEqual(perServer.toggling(lakeAlex, in: start), [choice(home, "alex"), choice(lake, "alex-2")])

        let oldRoku = CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: false)
        XCTAssertEqual(oldRoku.mode, .one)
        XCTAssertEqual(oldRoku.toggling(lakeAlex, in: start), [choice(lake, "alex-2")])
        XCTAssertEqual(CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: true).mode, .several)

        XCTAssertEqual(several.unavailable(wkim, in: start), .needsSignIn)
        XCTAssertEqual(several.toggling(wkim, in: start), start)
        XCTAssertEqual(several.toggling(all[0], in: start), [], "tapping a ticked row clears it")
    }

    /// `lim` disables further rows once reached, with the reason; clearing
    /// one frees a place, and swapping within a server stays allowed.
    func testLimitDisablesFurtherRows() {
        let all = sections.flatMap(\.accounts)
        let limited = CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: true, limit: 2)
        let full: Set = [choice(home, "alex"), choice(home, "sam")]
        XCTAssertEqual(limited.unavailable(all[2], in: full), .limitReached(2))
        XCTAssertEqual(limited.toggling(all[2], in: full), full)
        XCTAssertNil(limited.unavailable(all[0], in: full), "a ticked row can still be cleared")
        XCTAssertNil(limited.unavailable(all[2], in: [choice(home, "alex")]))

        let onePerServer = CompanionAccountChooser(isRoku: false, acceptsSeveralAccounts: false, limit: 1)
        XCTAssertNil(onePerServer.unavailable(all[1], in: [choice(home, "alex")]), "a swap adds nothing")
        XCTAssertEqual(CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: true, limit: 0).limit, nil)
    }

    /// The phone's active account goes first, then list order, trimmed to
    /// what the TV takes. Accounts that must sign in again never go.
    func testSendingOrderLeadsWithTheActiveAccount() {
        let selection: Set = [choice(home, "sam"), choice(lake, "alex-2"), choice(home, "alex"), choice(work, "wkim")]
        func order(_ chooser: CompanionAccountChooser, active: String?) -> [String] {
            chooser.sendingOrder(selection, in: sections, activeServerId: active).map { "\($0.server.id)/\($0.account.username ?? "")" }
        }
        let several = CompanionAccountChooser(isRoku: false, acceptsSeveralAccounts: true)
        XCTAssertEqual(order(several, active: "b"), ["b/alex", "a/alex", "a/sam"])
        XCTAssertEqual(order(several, active: "a"), ["a/alex", "a/sam", "b/alex"])
        XCTAssertEqual(order(CompanionAccountChooser(isRoku: false, acceptsSeveralAccounts: false), active: "b"), ["b/alex", "a/alex"])
        XCTAssertEqual(order(CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: false), active: "b"), ["b/alex"])
        XCTAssertEqual(order(CompanionAccountChooser(isRoku: true, acceptsSeveralAccounts: true, limit: 2), active: "a"), ["a/alex", "a/sam"])
    }

    /// The summary names each server once with its accounts.
    func testSummaryGroupsAccountsByServer() {
        typealias Target = CompanionPairingCoordinator.PairingTarget
        let lines = CompanionPairingCoordinator.summaryLines([
            Target(server: home, localAccountId: "alex", username: "alex"),
            Target(server: lake, localAccountId: "alex-2", username: "alex"),
            Target(server: home, localAccountId: "sam", username: "sam"),
            Target(server: work),
        ])
        XCTAssertEqual(lines, ["Home — alex, sam", "Lake House — alex", "Work"])
        XCTAssertEqual(CompanionPairingCard.continueTitle(count: 3), "Continue — 3 accounts")
        XCTAssertEqual(CompanionPairingCard.continueTitle(count: 1), "Continue — 1 account")
    }
}

@MainActor
final class CompanionMultiAccountTests: XCTestCase {
    private let home = entry("a", name: "Home")
    private let cabin = entry("b", name: "Cabin")
    private let lake = entry("c", name: "Lake")

    private func makeCoordinator(
        channel: FakePairingChannel,
        api: FakePairingAPI,
        servers: [ServerEntry],
        accounts: [String: [CompanionAccountOption]],
        isRoku: Bool = false,
        acceptsSeveralAccounts: Bool = true,
        accountLimit: Int? = nil,
        secondFactor: SecondFactorGuard = SecondFactorGuard { _ in .left }
    ) -> CompanionPairingCoordinator {
        let coordinator = CompanionPairingCoordinator(
            channel: channel, stream: channel.stream, tvName: "Living Room",
            isRoku: isRoku, acceptsSeveralAccounts: acceptsSeveralAccounts, accountLimit: accountLimit,
            api: api, secondFactor: secondFactor, deviceModel: "iPhone",
            availableServers: { servers },
            accessToken: { _ in XCTFail("every target names its account"); return .token("token") },
            serverEndpoints: { _, _ in nil },
            accountName: { _, _ in nil },
            accounts: { accounts[$0.id] ?? [] },
            accountAccessToken: { _, localAccountId in .token("bearer-\(localAccountId)") },
            activeServerId: { "a" }
        )
        coordinator.start()
        return coordinator
    }

    private func pushes(_ channel: FakePairingChannel) -> [(url: String, account: String?)] {
        channel.sent.compactMap {
            if case let .pushServer(url, _, _, _, account) = $0 { return (url, account) }
            return nil
        }
    }

    private func openChooser(_ channel: FakePairingChannel, _ coordinator: CompanionPairingCoordinator) async {
        channel.deliver(.hello(tvName: "Living Room", tvDeviceId: "tv-1", state: .setup, supportedVersions: [PairingProtocol.version]))
        await expectEventually("chooser") {
            if case .pickAccounts = coordinator.state { return true }
            return false
        }
    }

    private func waitForPush(_ count: Int, _ channel: FakePairingChannel) async {
        await expectEventually("push \(count)") { pushes(channel).count == count }
    }

    private func waitForConfirm(_ coordinator: CompanionPairingCoordinator) async {
        await expectEventually("comparison") {
            if case .confirmMatch = coordinator.state { return true }
            return false
        }
    }

    /// Two accounts on one server: the active one goes first, each push names
    /// its account, each approval uses that account's bearer, a later target
    /// without a binding is compared on its own (naming it), and the summary
    /// groups them under the server.
    func testEachAccountIsSentNamedAndApprovedWithItsOwnBearer() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home],
            accounts: ["a": [option(home, "alex", "alex", inUse: true), option(home, "sam", "sam")]])
        await openChooser(channel, coordinator)
        XCTAssertEqual(coordinator.defaultSelection, [CompanionAccountChoice(serverId: "a", localAccountId: "alex")],
                       "only the account in use starts ticked")

        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "sam"),
                                        CompanionAccountChoice(serverId: "a", localAccountId: "alex")])
        await waitForPush(1, channel)
        XCTAssertEqual(pushes(channel).first?.account, "alex")
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await expectEventually("first comparison") {
            coordinator.state == .confirmMatch(tvName: "Living Room", serverName: "Home", serverHost: "a.example",
                                               accountName: "alex", code: "USER-1", matchWords: "ABCD", step: "1 of 2")
        }
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))

        await waitForPush(2, channel)
        XCTAssertEqual(pushes(channel).last?.account, "sam")
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-2", matchCode: "ABCD"))
        await expectEventually("second comparison, naming sam") {
            coordinator.state == .confirmMatch(tvName: "Living Room", serverName: "Home", serverHost: "a.example",
                                               accountName: "sam", code: "USER-2", matchWords: "ABCD", step: "2 of 2")
        }
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))

        await expectEventually("summary") {
            coordinator.state == .finished(signedIn: ["Home — alex, sam"], failed: [])
        }
        XCTAssertEqual(api.lookupBearers, ["bearer-alex", "bearer-sam"])
        XCTAssertEqual(api.approveBearers, ["bearer-alex", "bearer-sam"])
        XCTAssertEqual(channel.lastSent, .done)
    }

    /// The compared request's binding approves a later request showing it
    /// without asking again; another binding is refused, recorded, and the
    /// session goes on to the next target.
    func testBindingSkipsTheComparisonAndRefusesAnotherSession() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupBindings = ["B1", "B2", "B1"]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin, lake], accounts: [
            "a": [option(home, "alex", "alex", inUse: true)],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
            "c": [option(lake, "alex-c", "alex", inUse: true)],
        ])
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b"),
                                        CompanionAccountChoice(serverId: "c", localAccountId: "alex-c")])
        await waitForPush(1, channel)
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await waitForConfirm(coordinator)
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))

        // Cabin's request carries another session's binding.
        await waitForPush(2, channel)
        channel.deliver(.deviceStarted(serverURL: cabin.url, userCode: "USER-2", matchCode: "ABCD"))
        await waitForPush(3, channel)
        XCTAssertEqual(api.approvedCodes, ["USER-1"], "a request bound to another session is never approved")

        // Lake's request carries the compared binding: approved, no comparison.
        channel.deliver(.deviceStarted(serverURL: lake.url, userCode: "USER-3", matchCode: "ABCD"))
        await expectEventually("approved without asking") { api.approvedCodes == ["USER-1", "USER-3"] }
        if case .confirmMatch = coordinator.state { XCTFail("must not ask to compare a trusted binding") }
        channel.deliver(.serverResult(serverURL: lake.url, status: .signedIn, error: nil))

        await expectEventually("summary") {
            if case .finished(let ok, let bad) = coordinator.state {
                return ok == ["Home — alex", "Lake — alex"] && bad.map(\.name) == ["Cabin — alex"] && bad.map(\.code) == [.authFailed]
            }
            return false
        }
        XCTAssertEqual(channel.lastSent, .done)
    }

    /// Every account says `nearby` for its own server only, compared or not. A
    /// server whose capability could not be read is read again for its next account.
    func testEachServerDecidesAboutNearbyForItself() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupBindings = ["B1", "B1", "B1"]
        api.nearbyApproval = [home.url: true]
        api.capabilityErrors = [URLError(.timedOut)]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin], accounts: [
            "a": [option(home, "alex", "alex", inUse: true), option(home, "sam", "sam")],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
        ])
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "a", localAccountId: "sam"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b")])
        let servers = [home, home, cabin]
        for (index, server) in servers.enumerated() {
            await waitForPush(index + 1, channel)
            channel.deliver(.deviceStarted(serverURL: server.url, userCode: "USER-\(index + 1)", matchCode: "ABCD"))
            if index == 0 {
                await waitForConfirm(coordinator)
                await coordinator.confirmMatch()
            }
            await expectEventually("approval \(index + 1)") { api.approvedCodes.count == index + 1 }
            channel.deliver(.serverResult(serverURL: server.url, status: .signedIn, error: nil))
        }
        XCTAssertEqual(api.nearbyClaims, [false, true, false])
        XCTAssertEqual(api.capabilityReads, servers.map(\.url))
        await coordinator.cancel()
    }

    /// The TV goes on, fails or gives up while a code is entered for a request
    /// that needed no comparison: the phone hears it, that step closes, and the
    /// next account gets its own.
    func testATrustedRequestThatEndsClosesItsCodeStep() async {
        for givesUp in [false, true] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.lookupBindings = ["B1", "B1", "B1"]
            var steps: [SecondFactorStep] = []
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin, lake], accounts: [
                "a": [option(home, "alex", "alex", inUse: true)],
                "b": [option(cabin, "alex-b", "alex", inUse: true)],
                "c": [option(lake, "alex-c", "alex", inUse: true)],
            ], secondFactor: SecondFactorGuard { step in
                steps.append(step)
                return await step.result()
            })
            await openChooser(channel, coordinator)
            await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                            CompanionAccountChoice(serverId: "b", localAccountId: "alex-b"),
                                            CompanionAccountChoice(serverId: "c", localAccountId: "alex-c")])
            let servers = [home, cabin, lake]
            await waitForPush(1, channel)
            channel.deliver(.deviceStarted(serverURL: servers[0].url, userCode: "USER-1", matchCode: "ABCD"))
            await waitForConfirm(coordinator)
            await coordinator.confirmMatch()
            channel.deliver(.serverResult(serverURL: servers[0].url, status: .signedIn, error: nil))
            await waitForPush(2, channel)
            api.approveError = APIv2Error.recentSecondFactorRequired
            channel.deliver(.deviceStarted(serverURL: servers[1].url, userCode: "USER-2", matchCode: "ABCD"))
            await expectEventually("the second account's step") { steps.count == 1 }

            if givesUp {
                channel.deliver(.cancel(reason: "user_cancelled"))
                await expectEventually("the phone hears it") {
                    if case .error = coordinator.state { return true }
                    return false
                }
            } else {
                channel.deliver(.serverResult(serverURL: servers[1].url, status: .failed, error: "expired"))
                await waitForPush(3, channel)
                channel.deliver(.deviceStarted(serverURL: servers[2].url, userCode: "USER-3", matchCode: "ABCD"))
                await expectEventually("the third account's step") { steps.count == 2 }
                XCTAssertEqual(steps.last?.subject, "alex · Lake")
                XCTAssertEqual(steps.last?.isOpen, true)
            }
            XCTAssertEqual(steps.first?.isOpen, false)
            XCTAssertTrue(api.verified.isEmpty)
            XCTAssertEqual(api.approvedCodes, ["USER-1"])
            steps.forEach { $0.leave() }
            await coordinator.cancel()
        }
    }

    /// Closing the code step of an account approved without a comparison is no
    /// failure: its comparison appears with the note, and it can still go on.
    func testClosingTheCodeStepOfATrustedRequestIsNoFailure() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupBindings = ["B1", "B1"]
        var enters = false
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, lake], accounts: [
            "a": [option(home, "alex", "alex", inUse: true)],
            "c": [option(lake, "alex-c", "alex", inUse: true)],
        ], secondFactor: SecondFactorGuard { step in
            XCTAssertEqual(step.subject, "alex · Lake")
            if enters { step.enter("123456"); step.submit() } else { step.leave() }
            return await step.result()
        })
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "c", localAccountId: "alex-c")])
        await waitForPush(1, channel)
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await waitForConfirm(coordinator)
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))

        await waitForPush(2, channel)
        api.approveError = APIv2Error.recentSecondFactorRequired
        channel.deliver(.deviceStarted(serverURL: lake.url, userCode: "USER-2", matchCode: "ABCD"))
        await expectEventually("comparison with the note") {
            coordinator.state == .confirmMatch(tvName: "Living Room", serverName: "Lake",
                                               serverHost: TVSignInPresentation.host(of: self.lake.url),
                                               accountName: "alex", code: "USER-2", matchWords: "ABCD", step: "2 of 2")
        }
        XCTAssertEqual(coordinator.note, "Nothing was changed, because no code was entered.")
        XCTAssertEqual(api.approvedCodes, ["USER-1"])

        enters = true
        await coordinator.confirmMatch()
        XCTAssertEqual(api.approvedCodes, ["USER-1", "USER-2"])
        channel.deliver(.serverResult(serverURL: lake.url, status: .signedIn, error: nil))
        await expectEventually("summary") {
            coordinator.state == .finished(signedIn: ["Home — alex", "Lake — alex"], failed: [])
        }
    }

    /// A first server without binding gives nothing to trust: the next
    /// request is compared too, and its binding is trusted once confirmed.
    func testWithoutAFirstBindingTheNextRequestIsComparedAndTrusted() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.lookupBindings = [nil, "B1", "B1"]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin, lake], accounts: [
            "a": [option(home, "alex", "alex", inUse: true)],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
            "c": [option(lake, "alex-c", "alex", inUse: true)],
        ])
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b"),
                                        CompanionAccountChoice(serverId: "c", localAccountId: "alex-c")])
        for (index, server) in [home, cabin].enumerated() {
            await waitForPush(index + 1, channel)
            channel.deliver(.deviceStarted(serverURL: server.url, userCode: "USER-\(index + 1)", matchCode: "ABCD"))
            await waitForConfirm(coordinator)
            await coordinator.confirmMatch()
            channel.deliver(.serverResult(serverURL: server.url, status: .signedIn, error: nil))
        }
        await waitForPush(3, channel)
        channel.deliver(.deviceStarted(serverURL: lake.url, userCode: "USER-3", matchCode: "ABCD"))
        await expectEventually("third approved without asking") { api.approvedCodes == ["USER-1", "USER-2", "USER-3"] }
        channel.deliver(.serverResult(serverURL: lake.url, status: .signedIn, error: nil))
        await expectEventually("summary") {
            coordinator.state == .finished(signedIn: ["Home — alex", "Cabin — alex", "Lake — alex"], failed: [])
        }
    }

    /// A refused approval fails its target with the phone's reason; the
    /// next target still goes, and the session ends with `done`. A TV's
    /// `limit_reached` reads as its own failure.
    func testAFailedTargetNeverEndsTheSession() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.approveErrors = [APIv2Error.problem(problem(410, "device_login_expired")), nil]
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin, lake], accounts: [
            "a": [option(home, "alex", "alex", inUse: true)],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
            "c": [option(lake, "alex-c", "alex", inUse: true)],
        ])
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b"),
                                        CompanionAccountChoice(serverId: "c", localAccountId: "alex-c")])
        await waitForPush(1, channel)
        channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
        await waitForConfirm(coordinator)
        await coordinator.confirmMatch()

        await waitForPush(2, channel)
        channel.deliver(.serverResult(serverURL: cabin.url, status: .failed, error: "limit_reached"))

        await waitForPush(3, channel)
        channel.deliver(.deviceStarted(serverURL: lake.url, userCode: "USER-3", matchCode: "ABCD"))
        await waitForConfirm(coordinator)
        await coordinator.confirmMatch()
        channel.deliver(.serverResult(serverURL: lake.url, status: .signedIn, error: nil))

        await expectEventually("summary") {
            if case .finished(let ok, let bad) = coordinator.state {
                return ok == ["Lake — alex"] && bad.map(\.code) == [.authFailed, .limitReached]
            }
            return false
        }
        if case .finished(_, let bad) = coordinator.state {
            XCTAssertTrue(bad[0].summary.hasPrefix("Home — alex: The code expired before it was approved"))
            XCTAssertEqual(bad[1].summary, "Cabin — alex: the TV can't keep any more accounts.")
        }
        XCTAssertEqual(channel.lastSent, .done)
        XCTAssertFalse(channel.sent.contains(.cancel(reason: "approve_failed")))
    }

    /// An approval whose answer was lost (transport error, 5xx) or that
    /// conflicts with one already made (409) may have gone through, so the
    /// session ends instead of moving on: the TV's late result could
    /// otherwise be credited to the next account on the same server. The
    /// message keeps the earlier sign-in.
    func testAnUnknownApprovalOutcomeEndsTheSession() async {
        let errors: [Error] = [URLError(.timedOut), APIv2Error.httpStatus(503), APIv2Error.problem(problem(500, "internal")),
                               APIv2Error.problem(problem(409, "conflict"))]
        for error in errors {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            api.approveErrors = [nil, error]
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home],
                accounts: ["a": [option(home, "alex", "alex", inUse: true), option(home, "sam", "sam")]])
            await openChooser(channel, coordinator)
            await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                            CompanionAccountChoice(serverId: "a", localAccountId: "sam")])
            await waitForPush(1, channel)
            channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
            await waitForConfirm(coordinator)
            await coordinator.confirmMatch()
            channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))
            await waitForPush(2, channel)
            channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-2", matchCode: "ABCD"))
            await waitForConfirm(coordinator)
            await coordinator.confirmMatch()

            await expectEventually("session ended for \(error)") {
                if case .error(let message) = coordinator.state {
                    return message.hasSuffix("Accounts already signed in stay on the TV.")
                }
                return false
            }
            XCTAssertEqual(channel.lastSent, .cancel(reason: "approve_failed"))
            XCTAssertEqual(api.approveAttempts, 2, "the approval is never re-sent")
            XCTAssertEqual(pushes(channel).count, 2)
        }
    }

    /// A result naming another server is late or stray: it is ignored, not
    /// credited to the current target.
    func testAResultForAnotherServerIsIgnored() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin], accounts: [
            "a": [option(home, "alex", "alex", inUse: true)],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
        ])
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b")])
        await waitForPush(1, channel)
        channel.deliver(.serverResult(serverURL: cabin.url, status: .signedIn, error: nil))
        channel.deliver(.serverResult(serverURL: home.url + "/", status: .failed, error: "denied"))
        await waitForPush(2, channel)
        // Home's result again, now stray while Cabin is current.
        channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))
        channel.deliver(.serverResult(serverURL: cabin.url, status: .failed, error: "expired"))
        await expectEventually("summary") {
            if case .finished(let ok, let bad) = coordinator.state {
                return ok.isEmpty && bad.map(\.name) == ["Home — alex", "Cabin — alex"] && bad.map(\.code) == [.denied, .expired]
            }
            return false
        }
    }

    /// Declining a later comparison stops setup and says the accounts
    /// already signed in stay; declining the first keeps the old wording.
    func testDecliningAComparisonSaysWhatStays() async {
        for later in [false, true] {
            let channel = FakePairingChannel()
            let api = FakePairingAPI()
            let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin], accounts: [
                "a": [option(home, "alex", "alex", inUse: true)],
                "b": [option(cabin, "alex-b", "alex", inUse: true)],
            ])
            await openChooser(channel, coordinator)
            await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                            CompanionAccountChoice(serverId: "b", localAccountId: "alex-b")])
            await waitForPush(1, channel)
            channel.deliver(.deviceStarted(serverURL: home.url, userCode: "USER-1", matchCode: "ABCD"))
            await waitForConfirm(coordinator)
            if later {
                await coordinator.confirmMatch()
                channel.deliver(.serverResult(serverURL: home.url, status: .signedIn, error: nil))
                await waitForPush(2, channel)
                channel.deliver(.deviceStarted(serverURL: cabin.url, userCode: "USER-2", matchCode: "ABCD"))
                await expectEventually("second comparison") {
                    if case .confirmMatch(_, "Cabin", _, _, _, _, _) = coordinator.state { return true }
                    return false
                }
            }
            await coordinator.declineMatch()
            XCTAssertEqual(coordinator.state, .error(later
                ? "The codes didn’t match, so setup stopped. Accounts already signed in stay on the TV."
                : "The codes didn’t match, so setup was cancelled."))
            XCTAssertEqual(channel.lastSent, .cancel(reason: "match_declined"))
        }
    }

    /// A Roku that advertises `acct=1` and `lim=2` gets at most two
    /// accounts, whatever the chooser handed over.
    func testARokuLimitCapsTheTargets() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(channel: channel, api: api, servers: [home, cabin], accounts: [
            "a": [option(home, "alex", "alex", inUse: true), option(home, "sam", "sam")],
            "b": [option(cabin, "alex-b", "alex", inUse: true)],
        ], isRoku: true, acceptsSeveralAccounts: true, accountLimit: 2)
        await openChooser(channel, coordinator)
        await coordinator.pushSelected([CompanionAccountChoice(serverId: "a", localAccountId: "alex"),
                                        CompanionAccountChoice(serverId: "a", localAccountId: "sam"),
                                        CompanionAccountChoice(serverId: "b", localAccountId: "alex-b")])
        await waitForPush(1, channel)
        channel.deliver(.serverResult(serverURL: home.url, status: .failed, error: nil))
        await waitForPush(2, channel)
        channel.deliver(.serverResult(serverURL: home.url, status: .failed, error: nil))
        await expectEventually("finished after two") {
            if case .finished(_, let bad) = coordinator.state { return bad.count == 2 }
            return false
        }
        XCTAssertEqual(pushes(channel).map(\.account), ["alex", "sam"])
    }

    /// A sign-in TV is sent the account chosen on the card: its push names
    /// it, and that account's bearer looks the code up and approves it.
    func testASignInTVIsSignedInAsTheChosenAccount() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let server = ServerEntry(id: "a", url: "https://a.example", fetchedName: "Home", lastUsedAt: Date(), verifiedServerId: "srv-1")
        let coordinator = CompanionPairingCoordinator(
            channel: channel, stream: channel.stream, tvName: "Living Room", fixedServer: server,
            fixedAccount: option(server, "sam", "sam"), api: api, deviceModel: "iPhone",
            availableServers: { XCTFail("no chooser for a sign-in TV"); return [] },
            accessToken: { _ in XCTFail("the chosen account approves"); return .token("token") },
            serverEndpoints: { _, _ in nil }, accountName: { _, _ in "sam" },
            accounts: { _ in [] },
            accountAccessToken: { _, localAccountId in .token("bearer-\(localAccountId)") })
        coordinator.start()
        channel.deliver(.hello(tvName: "Living Room", tvDeviceId: "tv-1", state: .login, supportedVersions: [PairingProtocol.version]))
        await waitForPush(1, channel)
        XCTAssertEqual(pushes(channel).first?.account, "sam")
        channel.deliver(.deviceStarted(serverURL: server.url, userCode: "USER-1", matchCode: "ABCD"))
        await waitForConfirm(coordinator)
        await coordinator.confirmMatch()
        XCTAssertEqual(api.approveBearers, ["bearer-sam"])
        await coordinator.cancel()
    }
}

/// The TV side: the session binding, the code for every push, and which
/// accounts a session signed in.
@MainActor
final class ReceiverMultiAccountTests: XCTestCase {
    private nonisolated static let binding = PairingSessionBinding(secretBytes: Data(0..<32))

    private func makeCoordinator(api: FakePairingAPI, saved: @escaping (ReceiverPairingCoordinator.PersistedPairing) -> Void = { _ in })
        -> ReceiverPairingCoordinator {
        ReceiverPairingCoordinator(api: api, makeBinding: { Self.binding }, identityProbe: { _ in .unreachable }) { pairing in
            saved(pairing)
            return committed(pairing)
        }
    }

    private func push(_ channel: FakePairingChannel, account: String?) {
        channel.deliver(.pushServer(serverURL: "https://home.example", serverName: "Home", accountName: account))
    }

    /// A server that supports binding gets the session's binding on start
    /// and its secret on every poll; the same secret for each push. The
    /// second bound request reads as approved automatically, and every push
    /// shows its own code and the account the phone named.
    func testBindingGoesOnlyToServersThatSupportIt() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.supportsBinding = true
        api.pollResults = [.success(pendingPoll), .success(approvedPoll(accountID: "u-alex", username: "alex"))]
        let coordinator = makeCoordinator(api: api)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }

        push(channel, account: "alex")
        await expectEventually("consent naming the account") {
            coordinator.state == .consentRequested(serverName: "Home", accountName: "alex")
        }
        coordinator.allowPendingServer()
        await expectEventually("first code") {
            coordinator.state == .awaitingApproval(serverName: "Home", accountName: "alex", code: "USER-1",
                                                   matchWords: "ABCD", automatic: false)
        }
        await expectEventually("first sign-in") { coordinator.committedAccounts.count == 1 }

        api.pollResults = [.success(pendingPoll), .success(approvedPoll(accountID: "u-sam", username: "sam"))]
        push(channel, account: "sam")
        await expectEventually("second code, approved by the binding") {
            coordinator.state == .awaitingApproval(serverName: "Home", accountName: "sam", code: "USER-1",
                                                   matchWords: "ABCD", automatic: true)
        }
        await expectEventually("second sign-in") { coordinator.committedAccounts.count == 2 }
        XCTAssertEqual(api.startBindings, [Self.binding.binding, Self.binding.binding])
        XCTAssertFalse(api.pollSecrets.isEmpty)
        XCTAssertTrue(api.pollSecrets.allSatisfy { $0 == Self.binding.secret })

        channel.deliver(.done)
        await runTask.value
    }

    /// Without `session_binding` the TV sends neither value, and a later push
    /// asks the person to compare its code (the phone has no binding to
    /// trust).
    func testNoBindingForServersWithoutIt() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.pollResponse = approvedPoll
        let coordinator = makeCoordinator(api: api)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }
        push(channel, account: nil)
        await expectEventually("consent") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("first sign-in") { coordinator.committedAccounts.count == 1 }
        api.pollResponse = pendingPoll
        push(channel, account: "sam")
        await expectEventually("second code, compared") {
            if case let .awaitingApproval(_, account, _, _, automatic) = coordinator.state { return account == "sam" && !automatic }
            return false
        }
        XCTAssertEqual(api.startBindings, [nil, nil])
        XCTAssertTrue(api.pollSecrets.allSatisfy { $0 == nil })
        await coordinator.cancel()
        await runTask.value
    }

    /// A plain-HTTP server gets neither the binding nor its secret, even when
    /// its capability says `session_binding`: an on-path attacker could read
    /// the secret there.
    func testNoBindingForPlainHTTPServers() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        api.supportsBinding = true
        api.pollResponse = approvedPoll
        let coordinator = makeCoordinator(api: api)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }
        channel.deliver(.pushServer(serverURL: "http://home.example", serverName: "Home", accountName: "alex"))
        await expectEventually("consent") {
            if case .consentRequested = coordinator.state { return true }
            return false
        }
        coordinator.allowPendingServer()
        await expectEventually("sign-in") { coordinator.committedAccounts.count == 1 }
        XCTAssertEqual(api.startedServers, ["http://home.example"])
        XCTAssertEqual(api.startBindings, [nil])
        XCTAssertFalse(api.pollSecrets.isEmpty)
        XCTAssertTrue(api.pollSecrets.allSatisfy { $0 == nil })
        channel.deliver(.done)
        await runTask.value
    }

    /// The same account twice is one account; distinct accounts keep the
    /// order they signed in.
    func testCommittedAccountsAreDistinctAndInOrder() async {
        let channel = FakePairingChannel()
        let api = FakePairingAPI()
        let coordinator = makeCoordinator(api: api)
        let runTask = Task { await coordinator.run(session: channel, stream: channel.stream) }
        let users = [("u-alex", "alex"), ("u-sam", "sam"), ("u-alex", "alex")]
        for (index, user) in users.enumerated() {
            api.pollResponse = approvedPoll(accountID: user.0, username: user.1)
            push(channel, account: user.1)
            if index == 0 {
                await expectEventually("consent") {
                    if case .consentRequested = coordinator.state { return true }
                    return false
                }
                coordinator.allowPendingServer()
            }
            await expectEventually("sign-in \(index + 1)") {
                channel.sent.filter { if case .serverResult(_, .signedIn, _) = $0 { return true } else { return false } }.count == index + 1
            }
        }
        let serverId = ServerRegistry.serverId(for: "https://home.example")
        XCTAssertEqual(coordinator.committedAccounts, [
            .init(serverId: serverId, localAccountId: "u-alex"),
            .init(serverId: serverId, localAccountId: "u-sam"),
        ])
        channel.deliver(.done)
        await runTask.value
    }

    /// Contract §B.7: one account opens its picker; several open Change
    /// Account on the first one; none leaves things as they are.
    func testSessionEndRule() {
        let alex = ReceiverPairingCoordinator.CommittedAccount(serverId: "home", localAccountId: "alex")
        let sam = ReceiverPairingCoordinator.CommittedAccount(serverId: "lake", localAccountId: "sam")
        XCTAssertEqual(PairingSessionEnd(committed: []), .nothingSignedIn)
        XCTAssertEqual(PairingSessionEnd(committed: [alex]), .openPicker(alex))
        XCTAssertEqual(PairingSessionEnd(committed: [alex, alex]), .openPicker(alex))
        XCTAssertEqual(PairingSessionEnd(committed: [sam, alex]), .changeAccount(first: sam))
    }
}

/// The phone's nearby card must not keep offering what a TV no longer
/// advertises (found on simulators: a "Sign in <TV>?" card stayed up after
/// the TV had moved to its setup screen).
final class CompanionOfferWithdrawalTests: XCTestCase {
    private func tv(_ state: String, sid: String?, srv: String? = nil) -> DiscoveredTV {
        var txt = ["id": "tv-1", "name": "Living Room", "st": state]
        if let sid { txt["sid"] = sid }
        if let srv { txt["srv"] = srv }
        return TVPairingBrowser.makeTV(txt: txt, endpoint: .hostPort(host: "tv.local", port: 1))!
    }

    func testOfferStaysWhileTheTVAdvertisesTheSameSession() {
        let offered = tv("login", sid: "a", srv: "srv-1")
        XCTAssertEqual(CompanionPairingCardModifier.advertStatus(of: offered, in: [tv("login", sid: "a", srv: "srv-1")]), .same)
    }

    func testOfferIsWithdrawnWhenTheTVChangesStateOrSession() {
        let offered = tv("login", sid: "a", srv: "srv-1")
        XCTAssertEqual(CompanionPairingCardModifier.advertStatus(of: offered, in: [tv("setup", sid: "b")]), .changed)
        XCTAssertEqual(CompanionPairingCardModifier.advertStatus(of: offered, in: [tv("login", sid: "c", srv: "srv-1")]), .changed)
    }

    func testAVanishedTVIsReportedGone() {
        XCTAssertEqual(CompanionPairingCardModifier.advertStatus(of: tv("setup", sid: "a"), in: []), .gone)
    }
}

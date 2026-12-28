import Foundation
import XCTest
@testable import Silo

/// The phone's side of a TV's PIN request: the link, the wire, the keypad's
/// states, and which nearby TV gets a card.
@MainActor
final class PhonePINTests: XCTestCase {
    nonisolated private static let code = String(repeating: "aB3_-", count: 8) + "xyz"
    nonisolated private static let requestID = "0b9c1c9e-6a77-4d0a-9d55-1d2f3a4b5c6d"

    // MARK: Link

    private func link(_ string: String) -> PhonePINLink? { URL(string: string).flatMap(PhonePINLink.init) }

    func testLinkReadsTheServerPagesAddress() throws {
        let code = Self.code
        let link = try XCTUnwrap(link("silo://pin?server=srv-1&url=https%3A%2F%2Ftv.example%3A8443&code=\(code)"))
        XCTAssertEqual(link.serverId, "srv-1")
        XCTAssertEqual(link.serverURL, "https://tv.example:8443")
        XCTAssertEqual(link.code, code)
        XCTAssertEqual(link.webPage?.absoluteString, "https://tv.example:8443/unlock#\(code)")
        XCTAssertNil(self.link("silo://pin?url=https%3A%2F%2Ftv.example&code=\(code)")?.serverId)
    }

    func testLinkRefusesAnythingElse() {
        let code = Self.code
        for bad in [
            "silo://device?url=https://tv.example&code=\(code)",
            "https://pin?url=https://tv.example&code=\(code)",
            "silo://pin?code=\(code)",
            "silo://pin?url=https://tv.example",
            "silo://pin?url=https://tv.example&code=\(code.dropLast())",
            "silo://pin?url=https://tv.example&code=\(code)A",
            "silo://pin?url=https://tv.example&code=\(code.dropLast())%2F",
            "silo://pin?url=https://tv.example&code=\(code.dropLast())%0A",
            "silo://pin?url=https://tv.example&code=\(code)&code=\(code)",
            "silo://pin?url=https://tv.example&url=https://other.example&code=\(code)",
            "silo://pin?url=https://user:pass@tv.example&code=\(code)",
            "silo://pin?url=ftp://tv.example&code=\(code)",
            "silo://pin?url=tv.example&code=\(code)",
            "silo://pin?url=https://tv.example/path&code=\(code)",
            "silo://pin?url=https%3A%2F%2Ftv.example%23x&code=\(code)",
            "silo://user@pin?url=https://tv.example&code=\(code)",
        ] {
            XCTAssertNil(link(bad), bad)
        }
    }

    private func server(_ url: String, identity: String?) -> ServerEntry {
        ServerEntry(id: url, url: url, fetchedName: nil, lastUsedAt: .distantPast, verifiedServerId: identity)
    }

    func testLinkFindsTheSavedServerWithoutContactingItsOwnAddress() async throws {
        let link = try XCTUnwrap(link("silo://pin?server=srv-1&url=https://tv.example&code=\(Self.code)"))
        let probed = Recorder<String>()
        func found(_ saved: [ServerEntry], _ answer: ServerIdentityProbeResult = .unreachable) async -> String? {
            await link.savedServer(among: saved) { probed.add($0); return answer }?.url
        }
        // Another address of the same deployment.
        var match = await found([server("https://tv.example", identity: "srv-2"), server("http://lan.example", identity: "srv-1")])
        XCTAssertEqual(match, "http://lan.example")
        XCTAssertEqual(probed.values, [])
        // Not saved, or the address now belongs to another deployment.
        match = await found([server("https://tv.example", identity: "srv-2")])
        XCTAssertNil(match)
        match = await found([])
        XCTAssertNil(match)
        XCTAssertEqual(probed.values, [], "an unsaved server is never contacted")
        // An older entry without a recorded identity.
        match = await found([server("http://old.example", identity: nil)], .identity("srv-1"))
        XCTAssertEqual(match, "http://old.example")
        match = await found([server("https://tv.example", identity: nil)], .identity("srv-2"))
        XCTAssertNil(match)
        match = await found([server("https://tv.example", identity: nil)])
        XCTAssertEqual(match, "https://tv.example")
        XCTAssertEqual(Set(probed.values), ["http://old.example", "https://tv.example"])
    }

    // MARK: Wire

    private let account = CompanionAccountChoice(serverId: "s", localAccountId: "a")

    private func api(_ stub: StubURLProtocol.Handler) -> PhonePINAPI {
        PhonePINAPI(session: stub.makeSession()) { .token("token-\($0.localAccountId ?? "")") }
    }

    func testCardAndLinkRequests() async throws {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.pathSuffix("verify")) { _ in .json(#"{"valid":true,"status":"approved"}"#) }
        stub.route(StubURLProtocol.any) { _ in
            .json(#"{"status":"pending","profile_name":"Alex","device_name":"TV","server_name":"Home","expires_at":"2026-01-01T00:00:00Z"}"#)
        }
        let api = api(stub)
        // A request id goes back in the server's own spelling.
        let card = PhonePINTarget.request(id: Self.requestID, account: account)
        let summary = try await api.summary(serverURL: "https://tv.example", target: card)
        XCTAssertEqual(summary, PINRequestSummary(status: "pending", profileName: "Alex", deviceName: "TV"))
        _ = try await api.verify(serverURL: "https://tv.example", target: card, pin: "1234")
        _ = try await api.summary(serverURL: "https://tv.example", target: .code(Self.code))
        let check = try await api.verify(serverURL: "https://tv.example", target: .code(Self.code), pin: "1234")
        XCTAssertEqual(check, PINRequestCheck(valid: true, status: "approved"))

        let root = "/api/v2/pin-requests"
        XCTAssertEqual(stub.requests.map { "\($0.method) \($0.path)" }, [
            "GET \(root)/\(Self.requestID)/summary", "POST \(root)/\(Self.requestID)/verify",
            "POST \(root)/lookup", "POST \(root)/verify",
        ])
        XCTAssertEqual(stub.requests.map { $0.header("Authorization") }, ["Bearer token-a", "Bearer token-a", nil, nil])
        XCTAssertFalse(stub.requests.contains { $0.url?.absoluteString.contains(Self.code) == true })
        let bodies = try stub.requests.map { try $0.body.map { try JSONDecoder().decode([String: String].self, from: $0) } }
        XCTAssertEqual(bodies, [nil, ["pin": "1234"], ["code": Self.code], ["code": Self.code, "pin": "1234"]])
    }

    func testRefusalsAndNoSecondAttempt() async {
        for (status, headers, expected) in [
            (404, [:], PhonePINAPI.Failure.ended),
            (422, [:], .ended),
            (429, ["Retry-After": "90"], .limited(retryAfter: 90)),
            (429, [:], .limited(retryAfter: nil)),
            (401, [:], .signedOut),
            (403, [:], .signedOut),
            (503, [:], .unavailable),
        ] as [(Int, [String: String], PhonePINAPI.Failure)] {
            let stub = StubURLProtocol.Handler()
            stub.route(StubURLProtocol.any) { _ in .json("{}", status: status, headers: headers) }
            do {
                _ = try await api(stub).verify(serverURL: "https://tv.example", target: .code(Self.code), pin: "1234")
                XCTFail("\(status) is not an answer")
            } catch {
                XCTAssertEqual(error as? PhonePINAPI.Failure, expected, "\(status)")
            }
            XCTAssertEqual(stub.requests.count, 1, "a check counts, so it is sent once")
        }
    }

    func testNothingIsSentWithoutARenewedSession() async {
        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.any) { _ in .json(#"{"valid":true,"status":"approved"}"#) }
        for (bearer, expected) in [
            (.unreachable, .unavailable), (.rejected, .signedOut),
        ] as [(ApproverBearer, PhonePINAPI.Failure)] {
            let api = PhonePINAPI(session: stub.makeSession()) { _ in bearer }
            do {
                _ = try await api.verify(serverURL: "https://tv.example", target: .request(id: Self.requestID, account: account), pin: "1234")
                XCTFail("there is no session to ask with")
            } catch {
                XCTAssertEqual(error as? PhonePINAPI.Failure, expected)
            }
        }
        XCTAssertEqual(stub.requests.count, 0)
    }

    /// A PIN sent over HTTPS must not follow a redirect onto plain HTTP.
    func testItsOwnSessionRefusesInsecureRedirects() {
        XCTAssertTrue(PhonePINAPI().session.delegate is InsecureRedirectRefusingDelegate)
    }

    func testEveryMutationIsClassifiedAndSentOnce() throws {
        for (method, path) in [
            ("POST", ""), ("POST", "/lookup"), ("POST", "/verify"), ("POST", "/r1/verify"), ("DELETE", "/r1"),
        ] {
            let operation = try XCTUnwrap(APIv2MutationCatalog.operation(method: method, path: "/api/v2/pin-requests" + path), path)
            XCTAssertFalse(operation.replaysAfterRefresh, path)
        }
    }

    #if os(iOS)
    // MARK: Keypad

    private func entry(_ api: FakePhonePINAPI, now: @escaping () -> Date = { Date() }) async -> PhonePINEntryModel {
        let model = PhonePINEntryModel(serverURL: "https://tv.example", target: .code(Self.code), api: api, now: now)
        await model.load()
        return model
    }

    func testWrongThenRightPIN() async {
        let api = FakePhonePINAPI()
        let model = await entry(api)
        XCTAssertEqual(model.phase, .entry(FakePhonePINAPI.pending))
        api.checks = [.success(.init(valid: false, status: "pending")), .success(.init(valid: true, status: "approved"))]
        await model.submit("0000")
        XCTAssertEqual(model.message, .wrong)
        XCTAssertEqual(model.errorCount, 1)
        await model.submit("1234")
        XCTAssertEqual(model.phase, .done)
        await model.submit("1234")
        XCTAssertEqual(api.pins.values, ["0000", "1234"], "nothing is sent once it is done")
    }

    func testFifthWrongPINAndAnEndedRequest() async {
        let api = FakePhonePINAPI()
        var model = await entry(api)
        api.checks = [.success(.init(valid: false, status: "failed"))]
        await model.submit("0000")
        XCTAssertEqual(model.phase, .failed)

        model = await entry(api)
        api.checks = [.failure(PhonePINAPI.Failure.ended)]
        await model.submit("0000")
        XCTAssertEqual(model.phase, .ended)

        api.summary = .success(.init(status: "expired", profileName: "Alex", deviceName: "TV"))
        model = await entry(api)
        XCTAssertEqual(model.phase, .ended)
    }

    func testALostAnswerIsNotSentAgain() async {
        let api = FakePhonePINAPI()
        let model = await entry(api)
        api.checks = [.failure(URLError(.timedOut))]
        await model.submit("1234")
        XCTAssertEqual(model.message, .noAnswer)
        XCTAssertEqual(model.phase, .entry(FakePhonePINAPI.pending))
        XCTAssertEqual(api.pins.values, ["1234"])
    }

    func testOfflineTriesAgainOnRequest() async {
        let api = FakePhonePINAPI()
        api.summary = .failure(URLError(.notConnectedToInternet))
        let model = await entry(api)
        XCTAssertEqual(model.phase, .offline)
        api.summary = .success(FakePhonePINAPI.pending)
        await model.load()
        XCTAssertEqual(model.phase, .entry(FakePhonePINAPI.pending))
    }

    func testLimitLocksTheKeypadAndCountsDown() async throws {
        let api = FakePhonePINAPI()
        let clock = Recorder<Date>()
        clock.add(Date(timeIntervalSince1970: 1_000))
        let model = await entry(api) { clock.values.last! }
        api.checks = [.failure(PhonePINAPI.Failure.limited(retryAfter: 90))]
        await model.submit("0000")
        XCTAssertTrue(model.isLocked)
        XCTAssertEqual(model.message, .limited(minutes: 2))
        await model.submit("1234")
        XCTAssertEqual(api.pins.values, ["0000"], "the keypad is off while it waits")

        clock.add(Date(timeIntervalSince1970: 1_035))
        try await waitUntil("the next minute") { model.message == .limited(minutes: 1) }
        clock.add(Date(timeIntervalSince1970: 1_091))
        try await waitUntil("the end of the wait") { !model.isLocked && model.phase == .entry(FakePhonePINAPI.pending) }
        XCTAssertNil(model.message)

        // Without a time the keypad stays usable.
        api.checks = [.failure(PhonePINAPI.Failure.limited(retryAfter: nil))]
        await model.submit("0000")
        XCTAssertEqual(model.message, .limited(minutes: nil))
        XCTAssertFalse(model.isLocked)
    }

    // MARK: Card

    private func tv(_ id: String = requestID, identity: String? = "srv-1", state: PairingReceiverState = .pin) -> DiscoveredTV {
        DiscoveredTV(id: "tv-\(id)", name: "Claimed name", state: state, endpoint: .hostPort(host: "tv.local", port: 9),
            sid: nil, serverIdentity: identity, requestID: state == .pin ? id : nil)
    }

    private func option(_ name: String, _ needsSignIn: Bool) -> CompanionAccountOption {
        CompanionAccountOption(serverId: "s", localAccountId: name, username: name, needsSignIn: needsSignIn, isInUse: false)
    }

    private func offers(_ api: FakePhonePINAPI, retryLimit: Duration = .milliseconds(20), lifetime: Duration = .seconds(300),
                        identify: @escaping (String) async -> ServerIdentityProbeResult = { _ in .unreachable }) -> PhonePINOfferModel {
        PhonePINOfferModel(api: api, identify: identify,
            timing: .init(recheck: .milliseconds(20), retryLimit: retryLimit, lifetime: lifetime))
    }

    private func candidates(_ servers: [ServerEntry], _ accounts: String...) -> [PhonePINCandidate] {
        servers.map { PhonePINCandidate(server: $0, accounts: accounts.map { .init(serverId: "s", localAccountId: $0) }) }
    }

    /// Whichever account a server's requests use, any signed-in one counts.
    func testCandidatesAreServersWithAnyUsableAccount() async {
        let saved = [server("https://a.example", identity: nil), server("https://b.example", identity: nil), server("https://c.example", identity: nil)]
        let found = await PhonePINCandidate.among(saved) { [option = self.option] in
            switch $0.url {
            case "https://a.example": [option("recent", true), option("older", false)]
            case "https://b.example": [option("out", true)]
            default: []
            }
        }
        XCTAssertEqual(found, candidates([saved[0]], "older"))
    }

    func testCardComesFromTheAccountTheServerConfirms() async throws {
        let api = FakePhonePINAPI()
        api.owner = "b"
        let model = offers(api)
        let servers = [server("https://other.example", identity: "srv-2"), server("https://tv.example", identity: "srv-1")]
        let following = Task { await model.follow([tv()], candidates: candidates(servers, "a", "b")) }
        defer { following.cancel() }
        try await waitUntil("the card") { model.offer != nil }
        let offer = try XCTUnwrap(model.offer)
        XCTAssertEqual(offer.account.localAccountId, "b")
        XCTAssertEqual(offer.serverURL, "https://tv.example")
        XCTAssertEqual(offer.summary.deviceName, "TV", "the server's name, not the announcement's")
        XCTAssertEqual(Array(api.asked.values.prefix(2)), ["https://tv.example a", "https://tv.example b"])

        // It goes when the TV's request ends.
        api.summary = .failure(URLError(.timedOut))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNotNil(model.offer, "a lost answer is not an end")
        api.summary = .success(.init(status: "canceled", profileName: "Alex", deviceName: "TV"))
        try await waitUntil("the card to go") { model.offer == nil }
    }

    func testNoCardWithoutAConfirmedPendingRequest() async {
        let servers = [server("https://tv.example", identity: "srv-1")]
        let api = FakePhonePINAPI()
        api.owner = "someone else"
        var model = offers(api)
        await model.follow([tv()], candidates: candidates(servers, "a"))
        XCTAssertNil(model.offer)
        await model.follow([tv()], candidates: candidates(servers, "a"))
        XCTAssertEqual(api.asked.values.count, 1, "the server's no is not asked for again")

        api.owner = nil
        api.summary = .success(.init(status: "approved", profileName: "Alex", deviceName: "TV"))
        model = offers(api)
        await model.follow([tv()], candidates: candidates(servers, "a"))
        XCTAssertNil(model.offer)

        // Another deployment, none named, or a TV that signs in.
        let quiet = FakePhonePINAPI()
        model = offers(quiet)
        await model.follow([tv(identity: "srv-9"), tv(identity: nil), tv(state: .login)], candidates: candidates(servers, "a"))
        XCTAssertNil(model.offer)
        XCTAssertEqual(quiet.asked.values, [])
    }

    func testNotNowHidesThatRequestOnly() async throws {
        let api = FakePhonePINAPI()
        let model = offers(api)
        let servers = [server("https://tv.example", identity: "srv-1")]
        var following = Task { await model.follow([tv()], candidates: candidates(servers, "a")) }
        try await waitUntil("the card") { model.offer != nil }
        model.dismiss(try XCTUnwrap(model.offer))
        XCTAssertNil(model.offer)
        following.cancel()
        await following.value
        await model.follow([tv()], candidates: candidates(servers, "a"))
        XCTAssertNil(model.offer)

        let next = "1b9c1c9e-6a77-4d0a-9d55-1d2f3a4b5c6d"
        following = Task { await model.follow([tv(), tv(next)], candidates: candidates(servers, "a")) }
        try await waitUntil("the next request's card") { model.offer?.requestID == next }
        // The announcement disappears.
        following.cancel()
        await following.value
        await model.follow([], candidates: candidates(servers, "a"))
        XCTAssertNil(model.offer)
    }

    /// No answer isn't a no: the server or the session may come back.
    func testUnknownAnswersAreAskedForAgain() async throws {
        let api = FakePhonePINAPI()
        api.summary = .failure(PhonePINAPI.Failure.unavailable)
        let identities = Recorder<ServerIdentityProbeResult>()
        identities.add(.unreachable)
        let probes = Recorder<String>()
        let model = offers(api) { probes.add($0); return identities.values.last! }
        let following = Task { await model.follow([tv()], candidates: candidates([server("https://tv.example", identity: nil)], "a")) }
        defer { following.cancel() }
        try await waitUntil("a second probe") { probes.values.count >= 2 }
        XCTAssertEqual(api.asked.values, [])
        identities.add(.identity("srv-1"))
        try await waitUntil("a second summary") { api.asked.values.count >= 2 }
        XCTAssertNil(model.offer)
        api.summary = .success(FakePhonePINAPI.pending)
        try await waitUntil("the card") { model.offer != nil }
    }

    /// The card's account signs out: another one may still answer the TV.
    func testASignedOutAccountsCardGoesToTheNextAccount() async throws {
        let api = FakePhonePINAPI()
        let model = offers(api)
        let servers = [server("https://tv.example", identity: "srv-1")]
        let following = Task { await model.follow([tv()], candidates: candidates(servers, "a", "b")) }
        try await waitUntil("the card") { model.offer?.account.localAccountId == "a" }
        api.signedOut = "a"
        try await waitUntil("the other account's card") { model.offer?.account.localAccountId == "b" }
        api.signedOut = "b"
        try await waitUntil("the first account's card") { model.offer?.account.localAccountId == "a" }
        following.cancel()
        await following.value
        // Its account left the device: gone at once, before any answer.
        await model.follow([tv()], candidates: [])
        XCTAssertNil(model.offer)
    }

    func testLookupsWithoutAnAnswerBackOff() async throws {
        let api = FakePhonePINAPI()
        api.summary = .failure(PhonePINAPI.Failure.unavailable)
        let model = offers(api, retryLimit: .seconds(60))
        let servers = [server("https://tv.example", identity: "srv-1")]
        let following = Task { await model.follow([tv()], candidates: candidates(servers, "a")) }
        defer { following.cancel() }
        // 20, 40, 80, 160 and 320 ms apart, where a steady 20 ms asks 30 times.
        try await Task.sleep(for: .milliseconds(620))
        XCTAssertGreaterThanOrEqual(api.asked.values.count, 2)
        XCTAssertLessThanOrEqual(api.asked.values.count, 6)
    }

    func testARefusalIsForgottenOnceItsAnnouncementIsLongGone() async throws {
        let api = FakePhonePINAPI()
        api.owner = "someone else"
        let model = offers(api, lifetime: .milliseconds(100))
        let known = candidates([server("https://tv.example", identity: "srv-1")], "a")
        await model.follow([tv()], candidates: known)
        try await Task.sleep(for: .milliseconds(150))
        // Announced all along, however long ago it was refused.
        await model.follow([tv()], candidates: known)
        XCTAssertEqual(api.asked.values.count, 1)
        await model.follow([], candidates: known)
        await model.follow([tv()], candidates: known)
        XCTAssertEqual(api.asked.values.count, 1, "a short absence changes nothing")
        await model.follow([], candidates: known)
        try await Task.sleep(for: .milliseconds(150))
        await model.follow([], candidates: known)
        await model.follow([tv()], candidates: known)
        XCTAssertEqual(api.asked.values.count, 2)
    }

    /// The announcement is what holds the card up, whatever else is asked.
    func testCardGoesWithItsAnnouncementWhileAnotherLookupHangs() async throws {
        let api = FakePhonePINAPI()
        let model = offers(api)
        let servers = [server("https://tv.example", identity: "srv-1")]
        let following = Task { await model.follow([tv()], candidates: candidates(servers, "a")) }
        try await waitUntil("the card") { model.offer != nil }
        following.cancel()
        await following.value
        let gate = StubURLProtocol.Gate()
        api.gate = gate
        let next = Task { await model.follow([tv("1b9c1c9e-6a77-4d0a-9d55-1d2f3a4b5c6d")], candidates: candidates(servers, "a")) }
        try await waitUntil("the other lookup") { await gate.waiterCount == 1 }
        XCTAssertNil(model.offer)
        next.cancel()
        await gate.open()
        await next.value
        XCTAssertNil(model.offer)
    }
    #endif
}

/// Values recorded from any thread.
final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Value] = []
    var values: [Value] { lock.withLock { recorded } }
    func add(_ value: Value) { lock.withLock { recorded.append(value) } }
}

#if os(iOS)
private final class FakePhonePINAPI: PhonePINChecking, @unchecked Sendable {
    static let pending = PINRequestSummary(status: "pending", profileName: "Alex", deviceName: "TV")
    var summary: Result<PINRequestSummary, any Error> = .success(pending)
    var checks: [Result<PINRequestCheck, any Error>] = []
    /// The only account the request belongs to; nil for any.
    var owner: String?
    /// An account that has to sign in again.
    var signedOut: String?
    var gate: StubURLProtocol.Gate?
    let pins = Recorder<String>()
    let asked = Recorder<String>()

    func summary(serverURL: String, target: PhonePINTarget) async throws -> PINRequestSummary {
        if case .request(_, let account) = target {
            asked.add("\(serverURL) \(account.localAccountId ?? "")")
            await gate?.wait()
            if let signedOut, signedOut == account.localAccountId { throw PhonePINAPI.Failure.signedOut }
            if let owner, owner != account.localAccountId { throw PhonePINAPI.Failure.ended }
        }
        return try summary.get()
    }

    func verify(serverURL: String, target: PhonePINTarget, pin: String) async throws -> PINRequestCheck {
        pins.add(pin)
        return try checks.removeFirst().get()
    }
}
#endif

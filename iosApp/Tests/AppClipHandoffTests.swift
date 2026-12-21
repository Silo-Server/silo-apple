@testable import Silo
import XCTest

/// The setup link (setup-signin-spec.md, "Setup links"):
/// `https://connect.siloserver.org/setup#v1.<base64url address>.<code>`, read
/// strictly, as the server reads the `siloserver.org/join#v1.` link.
final class SetupLinkTests: XCTestCase {
    private let code = "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"
    /// base64url("https://media.example.com"), unpadded.
    private let media = "aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbQ"

    private func link(_ text: String) -> SetupLink? { SetupLink(text: text) }

    func testReadsServerAndCode() {
        let parsed = link("https://connect.siloserver.org/setup#v1.\(media).\(code)")
        XCTAssertEqual(parsed?.server, "https://media.example.com")
        XCTAssertEqual(parsed?.code, code)
        XCTAssertEqual(SetupLink(URL(string: "https://connect.siloserver.org/setup#v1.\(media).\(code)")!)?.server,
                       "https://media.example.com")
        // A local address with a port, and a server behind a path prefix.
        XCTAssertEqual(link("https://connect.siloserver.org/setup#v1.aHR0cDovLzE5Mi4xNjguMS4yMDo4MDkw.\(code)")?.server,
                       "http://192.168.1.20:8090")
        XCTAssertEqual(link("https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbS9zaWxv.\(code)")?.server,
                       "https://media.example.com/silo")
        XCTAssertEqual(link("https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9bZmQwMDo6MV06ODQ0Mw.\(code)")?.server,
                       "https://[fd00::1]:8443")
        // The builder writes what the server writes.
        XCTAssertEqual(SetupLink.make(server: "https://media.example.com", code: code),
                       "https://connect.siloserver.org/setup#v1.\(media).\(code)")
    }

    func testRefusesAnythingElse() {
        for text in [
            // Host, scheme, path and query.
            "https://connect.siloserver.org.evil.example/setup#v1.\(media).\(code)",
            "https://Connect.siloserver.org/setup#v1.\(media).\(code)",
            "http://connect.siloserver.org/setup#v1.\(media).\(code)",
            "https://user@connect.siloserver.org/setup#v1.\(media).\(code)",
            "https://connect.siloserver.org:443/setup#v1.\(media).\(code)",
            "https://connect.siloserver.org/join#v1.\(media).\(code)",
            "https://connect.siloserver.org/setup/#v1.\(media).\(code)",
            "https://connect.siloserver.org/setup?x=1#v1.\(media).\(code)",
            "https://siloserver.org/join#v1.\(media).\(code)",
            // The old form, which never shipped.
            "https://connect.siloserver.org/setup?server=https%3A%2F%2Fmedia.example.com#code=\(code)",
            // Version and parts.
            "https://connect.siloserver.org/setup#v2.\(media).\(code)",
            "https://connect.siloserver.org/setup#v1.\(media)",
            "https://connect.siloserver.org/setup#v1.\(media).\(code).extra",
            "https://connect.siloserver.org/setup#",
            // An address that isn't in its one spelling.
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9NZWRpYS5leGFtcGxlLmNvbQ.\(code)",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbS8.\(code)",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbTo0NDM.\(code)",
            // Strict base64url: padding, a line break, unused bits set, another alphabet.
            "https://connect.siloserver.org/setup#v1.\(media)==.\(code)",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRp\nYS5leGFtcGxlLmNvbQ.\(code)",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbR.\(code)",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbQ.2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0p",
            "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbQ.2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o+",
            // An address longer than the link site reads.
            SetupLink.make(server: "https://example.com/" + String(repeating: "a", count: 2100), code: code),
            // A code that isn't 32 bytes.
            "https://connect.siloserver.org/setup#v1.\(media).short",
            "https://connect.siloserver.org/setup#v1.\(media).",
        ] {
            XCTAssertNil(link(text), text)
        }
    }

    func testTheScannerAndPasteReadIt() {
        let text = "https://connect.siloserver.org/setup#v1.\(media).\(code)"
        XCTAssertEqual(SetupInput.scanned(text), .server(address: "https://media.example.com", appCode: code))
        XCTAssertEqual(SetupInput.pasted("  \(text)\n"), .server(address: "https://media.example.com", appCode: code))
        // A malformed setup link is refused, never read as an address.
        XCTAssertEqual(SetupInput.pasted("https://connect.siloserver.org/setup#v1.\(media).short"), .refusedLink)
        XCTAssertEqual(SetupInput.scanned("https://connect.siloserver.org/setup#v1.\(media).short"), .notSilo)
    }
}

final class SetupHandoffStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private let code = String(repeating: "A", count: 43)

    override func setUp() {
        suite = "SetupHandoffStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func opened(at now: Date, code: String? = nil, server: String = "https://media.example.com") -> SetupHandoff {
        SetupHandoff.opened(server: server, code: code, now: now)
    }

    private var storedBytes: Data? { defaults.data(forKey: SetupHandoffStore.handoffKey) }

    func testServerAndCodeAreOneRecordWithOneExpiry() throws {
        let now = Date()
        let saved = opened(at: now, code: code)
        SetupHandoffStore.save(saved, defaults: defaults)
        let read = try XCTUnwrap(SetupHandoffStore.current(now: now, defaults: defaults))
        XCTAssertEqual(read, saved)
        XCTAssertEqual(read.usableCode(now: now), code)
        XCTAssertEqual(read.codeExpires, now.addingTimeInterval(10 * 60))
        XCTAssertNotNil(read.linkID)
    }

    func testIgnoresAndRemovesAStaleLink() {
        let now = Date()
        SetupHandoffStore.save(opened(at: now.addingTimeInterval(-8 * 24 * 3600)), defaults: defaults)
        XCTAssertNil(SetupHandoffStore.current(now: now, defaults: defaults))
        XCTAssertNil(storedBytes)
    }

    /// An expired code doesn't come out, and its bytes are gone from
    /// storage; the server still does.
    func testAnExpiredCodeIsRemovedFromStorage() throws {
        let now = Date()
        SetupHandoffStore.save(opened(at: now, code: code), defaults: defaults)
        let later = now.addingTimeInterval(11 * 60)
        let read = try XCTUnwrap(SetupHandoffStore.current(now: later, defaults: defaults))
        XCTAssertEqual(read.server, "https://media.example.com")
        XCTAssertNil(read.usableCode(now: later))
        let bytes = try XCTUnwrap(storedBytes)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(code), "the code's bytes are gone")
    }

    /// Finishing a link removes only that link: a newer one, even for the
    /// same server, stays with its code.
    func testFinishingALinkLeavesANewerOne() throws {
        let now = Date()
        let older = opened(at: now, code: code)
        SetupHandoffStore.save(older, defaults: defaults)
        let newer = opened(at: now, code: String(repeating: "B", count: 43))
        SetupHandoffStore.save(newer, defaults: defaults)
        XCTAssertNotEqual(older.id, newer.id)
        XCTAssertFalse(SetupHandoffStore.discard(linkID: older.id, defaults: defaults))
        XCTAssertEqual(SetupHandoffStore.current(now: now, defaults: defaults), newer)
        XCTAssertTrue(SetupHandoffStore.discard(linkID: newer.id, defaults: defaults))
        XCTAssertNil(storedBytes)
    }

    /// The Clip's check upgrades the record it made, keeping its code; a
    /// newer link's record is left alone.
    func testAnUpdateKeepsTheCodeAndOnlyTouchesItsOwnLink() throws {
        let now = Date()
        let link = opened(at: now, code: code)
        SetupHandoffStore.save(link, defaults: defaults)
        let verified = SetupHandoff(server: link.server, serverID: "server-1", serverName: "Sam's Cinema",
                                    savedAt: now, state: .verified, linkID: link.linkID)
        XCTAssertTrue(SetupHandoffStore.update(linkID: link.id, to: verified, defaults: defaults))
        let read = try XCTUnwrap(SetupHandoffStore.current(now: now, defaults: defaults))
        XCTAssertEqual(read.serverID, "server-1")
        XCTAssertEqual(read.usableCode(now: now), code)
        XCTAssertEqual(read.codeExpires, link.codeExpires, "the expiry doesn't restart")

        SetupHandoffStore.save(opened(at: now), defaults: defaults)
        XCTAssertFalse(SetupHandoffStore.update(linkID: link.id, to: verified, defaults: defaults))
    }

}

@MainActor
final class ClipSetupModelTests: XCTestCase {
    private let url = URL(string: SetupLink.make(server: "http://192.168.1.20:8090",
                                                 code: "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"))!
    private let code = "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "ClipSetupModelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private final class Responses: @unchecked Sendable {
        var failuresBeforeAnswer: Int
        var identityStatus = 200
        var identityCalls = 0
        /// Holds the identity answer until released, like a slow connection.
        var gate: AsyncStream<Void>?
        init(failuresBeforeAnswer: Int = 0) { self.failuresBeforeAnswer = failuresBeforeAnswer }
    }

    private func model(_ responses: Responses, slowAfter: Duration = .seconds(60),
                       linkWait: Duration = .seconds(60)) -> ClipSetupModel {
        ClipSetupModel(
            fetch: { url in
                if url.path.hasSuffix("/system/identity") {
                    responses.identityCalls += 1
                    if let gate = responses.gate { for await _ in gate { break } }
                    if responses.failuresBeforeAnswer > 0 {
                        responses.failuresBeforeAnswer -= 1
                        // What the first local request gets while the Local Network prompt is up.
                        throw URLError(.notConnectedToInternet)
                    }
                    return (Data(#"{"server_id":"server-1"}"#.utf8), responses.identityStatus)
                }
                return (Data(#"{"server_name":"Sam's Cinema"}"#.utf8), 200)
            },
            defaults: defaults,
            retryDelays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)],
            linkWait: linkWait,
            slowAfter: slowAfter
        )
    }

    private var saved: SetupHandoff? {
        defaults.data(forKey: SetupHandoffStore.handoffKey).flatMap { try? JSONDecoder().decode(SetupHandoff.self, from: $0) }
    }

    private var hasCode: Bool { saved?.code != nil }

    func testVerifiedServerIsSavedWithItsNameAndCode() async {
        let model = model(Responses())
        await model.handle(url)
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"))
        XCTAssertEqual(saved?.state, .verified)
        XCTAssertEqual(saved?.serverID, "server-1")
        XCTAssertEqual(saved?.serverName, "Sam's Cinema")
        XCTAssertEqual(saved?.server, "http://192.168.1.20:8090")
        XCTAssertEqual(saved?.usableCode(), code, "the check kept the code with the server")
    }

    /// Someone who leaves during a slow check (iOS's "Powered by Silo"
    /// banner) still hands the server and code to the app.
    func testTheServerAndCodeAreSavedBeforeTheCheck() async {
        let responses = Responses()
        let (gate, open) = AsyncStream<Void>.makeStream()
        responses.gate = gate
        let model = model(responses)
        let check = Task { await model.handle(url) }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.phase, .checking(host: "192.168.1.20:8090", slow: false))
        XCTAssertEqual(saved?.state, .pending)
        XCTAssertEqual(saved?.server, "http://192.168.1.20:8090")
        XCTAssertTrue(hasCode)
        open.yield()
        open.finish()
        await check.value
        XCTAssertEqual(saved?.state, .verified, "the check upgrades it")
    }

    /// A slow check says so instead of looking stuck.
    func testASlowCheckSaysSo() async {
        let responses = Responses()
        let (gate, open) = AsyncStream<Void>.makeStream()
        responses.gate = gate
        let model = model(responses, slowAfter: .milliseconds(50))
        let check = Task { await model.handle(url) }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(model.phase, .checking(host: "192.168.1.20:8090", slow: true))
        open.yield()
        open.finish()
        await check.value
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"))
    }

    /// Loading first; "Open the setup link" only if no link comes.
    func testOpeningThenWaitingWithoutALink() async {
        let model = model(Responses(), linkWait: .milliseconds(20))
        XCTAssertEqual(model.phase, .opening)
        await model.waitForLink()
        XCTAssertEqual(model.phase, .waiting)

        let linked = self.model(Responses(), linkWait: .milliseconds(20))
        await linked.handle(url)
        await linked.waitForLink()
        XCTAssertEqual(linked.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"), "a link that came stays")
    }

    /// The first local request fails while iOS asks for Local Network access.
    func testRetriesAfterTheLocalNetworkPrompt() async {
        let responses = Responses(failuresBeforeAnswer: 2)
        let model = model(responses)
        await model.handle(url)
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"))
        XCTAssertEqual(responses.identityCalls, 3)
        XCTAssertEqual(saved?.state, .verified)
    }

    func testUnreachableServerStaysPending() async {
        let model = model(Responses(failuresBeforeAnswer: 10))
        await model.handle(url)
        XCTAssertEqual(model.phase, .pending(host: "192.168.1.20:8090"))
        XCTAssertEqual(saved?.state, .pending)
        XCTAssertNil(saved?.serverID)
        XCTAssertTrue(hasCode)
    }

    /// A proxy answering 502 while Silo restarts is retried, not "not Silo".
    func testServerErrorsAreRetried() async {
        let responses = Responses()
        responses.identityStatus = 502
        let model = model(responses)
        await model.handle(url)
        XCTAssertEqual(model.phase, .pending(host: "192.168.1.20:8090"))
        XCTAssertEqual(responses.identityCalls, 4)
        XCTAssertEqual(saved?.state, .pending)
    }

    /// A slow check for an older link, finishing last, never overwrites or
    /// removes a newer one.
    func testANewerLinkWins() async {
        let model = ClipSetupModel(
            fetch: { url in
                if url.host == "192.168.1.20" {
                    try await Task.sleep(for: .milliseconds(300))
                    return (Data("<html>".utf8), 404)
                }
                if url.path.hasSuffix("/system/identity") { return (Data(#"{"server_id":"server-2"}"#.utf8), 200) }
                return (Data(#"{"server_name":"Sam's Cinema"}"#.utf8), 200)
            },
            defaults: defaults,
            retryDelays: []
        )
        let older = Task { await model.handle(url) }
        try? await Task.sleep(for: .milliseconds(50))
        await model.handle(URL(string: SetupLink.make(server: "https://media.example.com",
                                                      code: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"))!)
        XCTAssertEqual(saved?.server, "https://media.example.com")
        await older.value
        XCTAssertEqual(saved?.server, "https://media.example.com", "the older not-Silo result removed nothing")
        XCTAssertEqual(saved?.state, .verified)
        XCTAssertEqual(saved?.usableCode(), "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "the newer link's code")
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "media.example.com"))
    }

    /// The app finished with the link while the check ran: a late result
    /// puts nothing back.
    func testALateResultDoesNotRestoreWhatTheAppTook() async {
        let responses = Responses()
        let (gate, open) = AsyncStream<Void>.makeStream()
        responses.gate = gate
        let model = model(responses)
        let check = Task { await model.handle(url) }
        try? await Task.sleep(for: .milliseconds(100))
        let taken = SetupHandoffStore.current(defaults: defaults)
        XCTAssertNotNil(taken)
        if let taken { SetupHandoffStore.discard(linkID: taken.id, defaults: defaults) }
        open.yield()
        open.finish()
        await check.value
        XCTAssertNil(saved)
        XCTAssertFalse(hasCode)
    }

    /// A redirect the Clip won't follow (an `http://` server moving to
    /// HTTPS) leaves the link pending for the app to verify, not deleted.
    func testARedirectedServerStaysPendingForTheApp() async {
        let responses = Responses()
        responses.identityStatus = 301
        let model = model(responses)
        await model.handle(url)
        XCTAssertEqual(model.phase, .pending(host: "192.168.1.20:8090"))
        XCTAssertEqual(saved?.state, .pending)
        XCTAssertTrue(hasCode)
    }

    func testNotASiloServerRemovesWhatWasSaved() async {
        let responses = Responses()
        responses.identityStatus = 404
        let model = model(responses)
        await model.handle(url)
        XCTAssertEqual(model.phase, .invalid)
        XCTAssertNil(saved)
        XCTAssertFalse(hasCode)
    }

    func testAnotherLinkIsInvalid() async {
        let model = model(Responses())
        await model.handle(URL(string: "https://connect.siloserver.org/menu")!)
        XCTAssertEqual(model.phase, .invalid)
        XCTAssertNil(saved)
    }

    func testVoiceOverHearsTheCheckFinish() {
        XCTAssertNotNil(ClipSetupModel.Phase.ready(name: "Sam's Cinema", host: "x").announcement)
        XCTAssertNotNil(ClipSetupModel.Phase.checking(host: "x", slow: true).announcement)
        XCTAssertNil(ClipSetupModel.Phase.checking(host: "x", slow: false).announcement)
        XCTAssertNil(ClipSetupModel.Phase.opening.announcement)
    }
}

/// A fresh setup link wins (setup-signin-spec.md, 21 Dec), and only accounts
/// Change Account can show count as somewhere to go back to.
@MainActor
final class SetupLinkRoutingTests: XCTestCase {
    /// The link site's "Already have Silo? Open it": a server, never a code.
    func testSiloConnectNamesOnlyAServer() {
        XCTAssertEqual(SetupLinkRouting.connectServer(URL(string: "silo://connect?server=https%3A%2F%2Fmedia.example.com")!),
                       "https://media.example.com")
        XCTAssertEqual(SetupLinkRouting.connectServer(URL(string: "silo://connect?server=http%3A%2F%2F%5Bfd00%3A%3A1%5D%3A8090&code=x&v=1")!),
                       "http://[fd00::1]:8090", "other parameters are ignored")
        XCTAssertEqual(SetupLinkRouting.connectServer(URL(string: "silo://connect?server=https%3A%2F%2Fexample.com%2Fsilo")!),
                       "https://example.com/silo")
        for text in ["silo://connect", "silo://connect?server=", "silo://connect?server=media.example.com",
                     "silo://connect?server=https%3A%2F%2Fmedia.example.com%2F", "silo://connect?server=https%3A%2F%2FMEDIA.example.com",
                     "silo://connect?server=javascript%3Aalert(1)", "silo://join?server=https%3A%2F%2Fmedia.example.com",
                     "https://connect?server=https%3A%2F%2Fmedia.example.com"] {
            XCTAssertNil(SetupLinkRouting.connectServer(URL(string: text)!), text)
        }
    }

    /// Both link forms start an attempt: the setup link with its code,
    /// `silo://connect` with the server alone.
    func testBothLinkFormsStartAnAttempt() throws {
        let suite = "SetupLinkRoutingTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let attempts = SetupAttempt(defaults: UserDefaults(suiteName: suite))
        let code = String(repeating: "A", count: 43)
        XCTAssertTrue(SetupLinkRouting.receive(URL(string: SetupLink.make(server: "https://media.example.com", code: code))!,
                                               attempts: attempts))
        XCTAssertEqual(attempts.current?.usableCode(), code)
        XCTAssertTrue(SetupLinkRouting.receive(URL(string: "silo://connect?server=https%3A%2F%2Fother.example.com")!,
                                               attempts: attempts))
        XCTAssertEqual(attempts.current?.server, "https://other.example.com")
        XCTAssertNil(attempts.current?.code, "the newer link carries none of the earlier one's code")
        XCTAssertEqual(attempts.arrivals, 2)
    }

    func testOnlySetupLinksAreTaken() {
        let suite = "SetupLinkRoutingTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let attempts = SetupAttempt(defaults: UserDefaults(suiteName: suite))
        XCTAssertFalse(SetupLinkRouting.receive(URL(string: "https://silo.example/activate?code=12345678")!, attempts: attempts))
        XCTAssertFalse(SetupLinkRouting.receive(URL(string: "silo://play/abc")!, attempts: attempts))
        XCTAssertNil(attempts.current)
    }

    /// After deleting and reinstalling the app, the Keychain still holds
    /// accounts whose servers are gone. They can't be chosen in Change
    /// Account, so they don't count.
    func testAnAccountWhoseServerIsGoneDoesNotCount() {
        func account(_ id: String, server: String, expired: Bool = false) -> SavedAccountSummary {
            SavedAccountSummary(Account(localAccountId: id, serverId: server, origin: "https://example.com",
                                        username: "Alex", accessToken: "test", refreshToken: nil, epoch: UUID(),
                                        cachedProfiles: [], needsSignIn: expired))
        }
        let known: Set<String> = ["East"]
        XCTAssertFalse(AccountDirectory.hasSignedInAccount([account("a", server: "Gone")]) { known.contains($0) })
        XCTAssertFalse(AccountDirectory.hasSignedInAccount([account("a", server: "East", expired: true)]) { known.contains($0) })
        XCTAssertTrue(AccountDirectory.hasSignedInAccount([account("a", server: "Gone"), account("b", server: "East")]) {
            known.contains($0)
        })
    }
}

/// The address the Clip and "Continue as …" show (setup-signin-spec.md).
@MainActor
final class SetupAddressTests: XCTestCase {
    func testShowsTheHostAndAPortThatIsntTheDefault() {
        XCTAssertEqual(SetupAddress.label("https://media.example.com"), "media.example.com")
        XCTAssertEqual(SetupAddress.label("https://silo.example.net:9106"), "silo.example.net:9106")
        XCTAssertEqual(SetupAddress.label("https://media.example.com:443"), "media.example.com")
        XCTAssertEqual(SetupAddress.label("http://192.168.1.20:80"), "192.168.1.20")
        XCTAssertEqual(SetupAddress.label("http://192.168.1.20:8096"), "192.168.1.20:8096")
        XCTAssertEqual(SetupAddress.label("https://user:secret@media.example.com"), "media.example.com")
        // A server behind a reverse proxy keeps its path, so two on one host differ.
        XCTAssertEqual(SetupAddress.label("https://example.com/silo"), "example.com/silo")
        XCTAssertEqual(SetupAddress.label("https://example.com:8443/silo/"), "example.com:8443/silo")
        XCTAssertNotEqual(SetupAddress.label("https://example.com/silo"), SetupAddress.label("https://example.com/other"))
        XCTAssertEqual(SetupAddress.label("https://[fd00::1]:8443"), "[fd00::1]:8443")
        XCTAssertEqual(ClipSetupModel.hostLabel("https://silo.example.net:9106"), SetupAddress.label("https://silo.example.net:9106"))
    }
}

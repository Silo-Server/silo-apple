@testable import Silo
import XCTest

/// The App Clip's setup link, its handoff to the full app, and its check of
/// the server (contract C1: `https://<link host>/setup?server=<origin>#code=<code>`).
final class SetupLinkTests: XCTestCase {
    private let code = "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"

    private func link(_ text: String) -> SetupLink? { SetupLink(URL(string: text)!) }

    func testReadsServerAndCode() {
        let parsed = link("https://connect.example.org/setup?server=https%3A%2F%2Fmedia.example.com#code=\(code)")
        XCTAssertEqual(parsed?.server, "https://media.example.com")
        XCTAssertEqual(parsed?.code, code)
        XCTAssertEqual(link("https://connect.example.org/setup?server=http://192.168.1.20:8090")?.server,
                       "http://192.168.1.20:8090")
        XCTAssertNil(link("https://connect.example.org/setup?server=http://192.168.1.20:8090")?.code)
    }

    func testRefusesAnythingMore() {
        for text in [
            "http://connect.example.org/setup?server=https://media.example.com",
            "https://user@connect.example.org/setup?server=https://media.example.com",
            "https://connect.example.org/join?server=https://media.example.com",
            "https://connect.example.org/setup?server=https://media.example.com&next=/admin",
            "https://connect.example.org/setup?server=https://media.example.com/silo",
            "https://connect.example.org/setup?server=https://user@media.example.com",
            "https://connect.example.org/setup?server=ftp://media.example.com",
            "https://connect.example.org/setup?server=https://media.example.com#token=\(code)",
            "https://connect.example.org/setup?server=https://media.example.com#code=short",
            "https://connect.example.org/setup",
        ] {
            XCTAssertNil(link(text), text)
        }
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
        let read = try XCTUnwrap(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, now: later, defaults: defaults))
        XCTAssertEqual(read.server, "https://media.example.com")
        XCTAssertNil(read.usableCode(now: later))
        let bytes = try XCTUnwrap(storedBytes)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(code), "the code's bytes are gone")
    }

    /// Builds before the one record kept the code under its own key; it is
    /// removed on the first read.
    func testALegacyCodeIsRemoved() {
        defaults.set(Data("old".utf8), forKey: SetupHandoffStore.legacyCodeKey)
        _ = SetupHandoffStore.current(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: SetupHandoffStore.legacyCodeKey))
    }

    /// A server the person brought to setup another way wins over a
    /// waiting link, which is removed with its code.
    func testAPrefillRemovesTheWaitingLink() {
        SetupHandoffStore.save(opened(at: Date(), code: code), defaults: defaults)
        XCTAssertNil(SetupHandoffStore.peekForFirstLaunch(hasPrefill: true, defaults: defaults))
        XCTAssertNil(storedBytes)
    }

    /// Setup reads the waiting link without taking it, so a launch that
    /// re-routes before sign-in finishes brings setup back.
    func testSetupReadsTheLinkWithoutTakingIt() throws {
        let now = Date()
        SetupHandoffStore.save(opened(at: now, code: code), defaults: defaults)
        let first = try XCTUnwrap(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, now: now, defaults: defaults))
        let again = try XCTUnwrap(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, now: now, defaults: defaults))
        XCTAssertEqual(first, again)
        XCTAssertTrue(SetupHandoffStore.hasFresh(now: now, defaults: defaults))
    }

    /// A link stops reopening setup ten minutes after it was saved, though
    /// setup still offers its server for a while (a Clip handoff can wait
    /// for the app's install).
    func testALinkStopsReopeningSetupAfterTenMinutes() {
        let now = Date()
        SetupHandoffStore.save(opened(at: now.addingTimeInterval(-11 * 60)), defaults: defaults)
        XCTAssertFalse(SetupHandoffStore.hasFresh(now: now, defaults: defaults))
        XCTAssertNotNil(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, now: now, defaults: defaults))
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

    /// A setup link opened in the installed app is kept as the Clip keeps
    /// one; a later link without a code carries none of the earlier one's.
    func testALinkOpenedInTheAppIsKeptLikeTheClipsHandoff() throws {
        let link = try XCTUnwrap(SetupLink(URL(string: "https://silo.example/setup?server=https://media.example.com#code=\(code)")!))
        SetupHandoffStore.save(link, defaults: defaults)
        let taken = try XCTUnwrap(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, defaults: defaults))
        XCTAssertEqual(taken.server, "https://media.example.com")
        XCTAssertEqual(taken.usableCode(), code)

        SetupHandoffStore.save(try XCTUnwrap(SetupLink(URL(string: "https://silo.example/setup?server=https://other.example.com")!)),
                               defaults: defaults)
        let second = try XCTUnwrap(SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, defaults: defaults))
        XCTAssertEqual(second.server, "https://other.example.com")
        XCTAssertNil(second.code)
    }

    /// The same link opened twice is a new link each time, so the second tap
    /// opens setup again rather than being taken for the one already followed.
    func testTheSameLinkTwiceIsTwoLinks() throws {
        let link = try XCTUnwrap(SetupLink(URL(string: "https://silo.example/setup?server=https://media.example.com#code=\(code)")!))
        let first = SetupHandoffStore.save(link, defaults: defaults)
        let second = SetupHandoffStore.save(link, defaults: defaults)
        XCTAssertNotEqual(first.id, second.id)
    }
}

@MainActor
final class ClipSetupModelTests: XCTestCase {
    private let url = URL(string: "https://connect.example.org/setup?server=http://192.168.1.20:8090#code=2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o")!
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
        await model.handle(URL(string: "https://connect.example.org/setup?server=https://media.example.com")!)
        XCTAssertEqual(saved?.server, "https://media.example.com")
        await older.value
        XCTAssertEqual(saved?.server, "https://media.example.com", "the older not-Silo result removed nothing")
        XCTAssertEqual(saved?.state, .verified)
        XCTAssertFalse(hasCode)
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
        let taken = SetupHandoffStore.peekForFirstLaunch(hasPrefill: false, defaults: defaults)
        XCTAssertNotNil(taken)
        if let taken { SetupHandoffStore.discard(linkID: taken.id, defaults: defaults) }
        open.yield()
        open.finish()
        await check.value
        XCTAssertNil(saved)
        XCTAssertFalse(hasCode)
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
        await model.handle(URL(string: "https://connect.example.org/menu")!)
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
    func testAFreshLinkOpensSetupOnceLaunchHasDecided() {
        XCTAssertTrue(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .authenticated))
        XCTAssertTrue(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .needsLogin),
                      "sign-in for another server gives way to a new link")
        XCTAssertFalse(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .needsLogin,
                                                         signInIsForLink: true),
                       "sign-in for the link's server is where the link leads")
        // A late re-route away from that sign-in opens setup again.
        XCTAssertTrue(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .needsProfile,
                                                        signInIsForLink: true))
        XCTAssertTrue(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .needsProfile))
        // Still launching: wait. Setup already showing: it takes the link.
        XCTAssertFalse(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .loading))
        XCTAssertFalse(SetupLinkRouting.opensServerSetup(hasFreshHandoff: true, authState: .needsServerSetup))
        XCTAssertFalse(SetupLinkRouting.opensServerSetup(hasFreshHandoff: false, authState: .authenticated))
    }

    /// Sign-in counts as the link's only when setup took that very link
    /// and connected it to the server sign-in is on. A newer link, even for
    /// the same server, opens setup for itself.
    func testSignInIsForTheLinkSetupIsFollowing() {
        let link = SetupHandoff.opened(server: "https://silo.example.com", code: nil)
        let followed = SetupLinkRouting.Followed(id: link.id, server: "https://silo.example.com")
        XCTAssertTrue(SetupLinkRouting.signInIsFor(link, following: followed, activeServer: "https://silo.example.com/"))
        let newer = SetupHandoff.opened(server: "https://silo.example.com", code: nil)
        XCTAssertFalse(SetupLinkRouting.signInIsFor(newer, following: followed, activeServer: "https://silo.example.com"),
                       "a second code for the same server isn't ignored")
        XCTAssertFalse(SetupLinkRouting.signInIsFor(link, following: followed, activeServer: "https://other.example.com"))
        XCTAssertFalse(SetupLinkRouting.signInIsFor(link, following: nil, activeServer: "https://silo.example.com"),
                       "sign-in the person reached another way gives way to the link")
        XCTAssertFalse(SetupLinkRouting.signInIsFor(nil, following: followed, activeServer: "https://silo.example.com"))
        // An `http://` link that connecting upgraded follows the saved address.
        let upgraded = SetupLinkRouting.Followed(id: link.id, server: "https://silo.example.com")
        XCTAssertFalse(SetupLinkRouting.signInIsFor(link, following: upgraded, activeServer: "http://silo.example.com"))
    }

    func testOnlySetupLinksAreTaken() {
        XCTAssertFalse(SetupLinkRouting.shared.receive(URL(string: "https://silo.example/activate?code=12345678")!))
        XCTAssertFalse(SetupLinkRouting.shared.receive(URL(string: "silo://play/abc")!))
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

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

    override func setUp() {
        suite = "SetupHandoffStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        SetupHandoffStore.deleteCode(defaults: defaults)
    }

    private func handoff(savedAt: Date) -> SetupHandoff {
        SetupHandoff(server: "https://media.example.com", serverID: "server-1", serverName: "Sam's Cinema",
                     savedAt: savedAt, state: .verified)
    }

    func testIsReadOnce() {
        let saved = handoff(savedAt: Date())
        SetupHandoffStore.save(saved, defaults: defaults)
        XCTAssertEqual(SetupHandoffStore.take(defaults: defaults), saved)
        XCTAssertNil(SetupHandoffStore.take(defaults: defaults))
    }

    func testIgnoresAStaleHandoff() {
        let now = Date()
        SetupHandoffStore.save(handoff(savedAt: now.addingTimeInterval(-8 * 24 * 3600)), defaults: defaults)
        XCTAssertNil(SetupHandoffStore.take(now: now, defaults: defaults))
        XCTAssertNil(defaults.data(forKey: SetupHandoffStore.handoffKey))
    }

    /// The server and its code come out once; the stored code is gone after.
    func testFirstLaunchTakesTheServerAndItsCodeOnce() {
        SetupHandoffStore.save(handoff(savedAt: Date()), defaults: defaults)
        SetupHandoffStore.saveCode("code", server: "https://media.example.com", defaults: defaults)
        let taken = SetupHandoffStore.takeForFirstLaunch(hasPrefill: false, defaults: defaults)
        XCTAssertEqual(taken?.server, "https://media.example.com")
        XCTAssertEqual(taken?.code, "code")
        XCTAssertNil(defaults.data(forKey: SetupHandoffStore.codeKey))
        XCTAssertNil(SetupHandoffStore.takeForFirstLaunch(hasPrefill: false, defaults: defaults))
    }

    /// An expired code doesn't come out; the server still does.
    func testFirstLaunchDropsAnExpiredCode() {
        let now = Date()
        SetupHandoffStore.save(handoff(savedAt: now), defaults: defaults)
        SetupHandoffStore.saveCode("code", server: "https://media.example.com", now: now, defaults: defaults)
        let taken = SetupHandoffStore.takeForFirstLaunch(hasPrefill: false, now: now.addingTimeInterval(11 * 60),
                                                         defaults: defaults)
        XCTAssertEqual(taken?.server, "https://media.example.com")
        XCTAssertNil(taken?.code)
    }

    /// A link opened in the app wins over the Clip's handoff, which is dropped.
    func testALinkOpenedInTheAppWins() {
        SetupHandoffStore.save(handoff(savedAt: Date()), defaults: defaults)
        SetupHandoffStore.saveCode("code", server: "https://media.example.com", defaults: defaults)
        XCTAssertNil(SetupHandoffStore.takeForFirstLaunch(hasPrefill: true, defaults: defaults))
        XCTAssertNil(defaults.data(forKey: SetupHandoffStore.handoffKey))
        XCTAssertNil(defaults.data(forKey: SetupHandoffStore.codeKey))
    }

    func testCodeIsReadOnceForItsServerBeforeItExpires() {
        let now = Date()
        SetupHandoffStore.saveCode("code-1", server: "https://media.example.com", now: now, defaults: defaults)
        XCTAssertNil(SetupHandoffStore.takeCode(for: "https://other.example.com", now: now, defaults: defaults))
        // A read for another server still removes it.
        XCTAssertNil(SetupHandoffStore.takeCode(for: "https://media.example.com", now: now, defaults: defaults))

        SetupHandoffStore.saveCode("code-2", server: "https://media.example.com", now: now, defaults: defaults)
        XCTAssertEqual(SetupHandoffStore.takeCode(for: "https://media.example.com", now: now, defaults: defaults), "code-2")
        XCTAssertNil(SetupHandoffStore.takeCode(for: "https://media.example.com", now: now, defaults: defaults))

        SetupHandoffStore.saveCode("code-3", server: "https://media.example.com", now: now, defaults: defaults)
        XCTAssertNil(SetupHandoffStore.takeCode(for: "https://media.example.com",
                                                now: now.addingTimeInterval(11 * 60), defaults: defaults))
    }
}

@MainActor
final class ClipSetupModelTests: XCTestCase {
    private let url = URL(string: "https://connect.example.org/setup?server=http://192.168.1.20:8090#code=2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o")!

    private final class Saved: @unchecked Sendable {
        var handoff: SetupHandoff?
        var code: String?
    }

    private final class Responses: @unchecked Sendable {
        var failuresBeforeAnswer: Int
        var identityStatus = 200
        var identityCalls = 0
        init(failuresBeforeAnswer: Int = 0) { self.failuresBeforeAnswer = failuresBeforeAnswer }
    }

    private func model(_ responses: Responses, saved: Saved) -> ClipSetupModel {
        ClipSetupModel(
            fetch: { url in
                if url.path.hasSuffix("/system/identity") {
                    responses.identityCalls += 1
                    if responses.failuresBeforeAnswer > 0 {
                        responses.failuresBeforeAnswer -= 1
                        // What the first local request gets while the Local Network prompt is up.
                        throw URLError(.notConnectedToInternet)
                    }
                    return (Data(#"{"server_id":"server-1"}"#.utf8), responses.identityStatus)
                }
                return (Data(#"{"server_name":"Sam's Cinema"}"#.utf8), 200)
            },
            save: { handoff, code in
                saved.handoff = handoff
                saved.code = code
            },
            retryDelays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)]
        )
    }

    func testVerifiedServerIsSavedWithItsNameAndCode() async {
        let saved = Saved()
        let model = model(Responses(), saved: saved)
        await model.handle(url)
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"))
        XCTAssertEqual(saved.handoff?.state, .verified)
        XCTAssertEqual(saved.handoff?.serverID, "server-1")
        XCTAssertEqual(saved.handoff?.server, "http://192.168.1.20:8090")
        XCTAssertEqual(saved.code, "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o")
    }

    /// The first local request fails while iOS asks for Local Network access.
    func testRetriesAfterTheLocalNetworkPrompt() async {
        let saved = Saved()
        let responses = Responses(failuresBeforeAnswer: 2)
        let model = model(responses, saved: saved)
        await model.handle(url)
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "192.168.1.20:8090"))
        XCTAssertEqual(responses.identityCalls, 3)
        XCTAssertEqual(saved.handoff?.state, .verified)
    }

    func testUnreachableServerIsSavedAsPending() async {
        let saved = Saved()
        let model = model(Responses(failuresBeforeAnswer: 10), saved: saved)
        await model.handle(url)
        XCTAssertEqual(model.phase, .pending(host: "192.168.1.20:8090"))
        XCTAssertEqual(saved.handoff?.state, .pending)
        XCTAssertNil(saved.handoff?.serverID)
        XCTAssertEqual(saved.handoff?.server, "http://192.168.1.20:8090")
    }

    /// A proxy answering 502 while Silo restarts is retried, not "not Silo".
    func testServerErrorsAreRetried() async {
        let saved = Saved()
        let responses = Responses()
        responses.identityStatus = 502
        let model = model(responses, saved: saved)
        await model.handle(url)
        XCTAssertEqual(model.phase, .pending(host: "192.168.1.20:8090"))
        XCTAssertEqual(responses.identityCalls, 4)
        XCTAssertEqual(saved.handoff?.state, .pending)
    }

    /// A slow check for an older link, finishing last, never overwrites a newer one.
    func testANewerLinkWins() async {
        let saved = Saved()
        let model = ClipSetupModel(
            fetch: { url in
                if url.host == "192.168.1.20" {
                    try await Task.sleep(for: .milliseconds(300))
                    throw URLError(.timedOut)
                }
                if url.path.hasSuffix("/system/identity") { return (Data(#"{"server_id":"server-2"}"#.utf8), 200) }
                return (Data(#"{"server_name":"Sam's Cinema"}"#.utf8), 200)
            },
            save: { handoff, code in
                saved.handoff = handoff
                saved.code = code
            },
            retryDelays: []
        )
        let older = Task { await model.handle(url) }
        try? await Task.sleep(for: .milliseconds(50))
        await model.handle(URL(string: "https://connect.example.org/setup?server=https://media.example.com")!)
        XCTAssertEqual(saved.handoff?.server, "https://media.example.com")
        await older.value
        XCTAssertEqual(saved.handoff?.server, "https://media.example.com")
        XCTAssertNil(saved.code)
        XCTAssertEqual(model.phase, .ready(name: "Sam's Cinema", host: "media.example.com"))
    }

    func testNotASiloServerSavesNothing() async {
        let saved = Saved()
        let responses = Responses()
        responses.identityStatus = 404
        let model = model(responses, saved: saved)
        await model.handle(url)
        XCTAssertEqual(model.phase, .invalid)
        XCTAssertNil(saved.handoff)
    }

    func testAnotherLinkIsInvalid() async {
        let saved = Saved()
        let model = model(Responses(), saved: saved)
        await model.handle(URL(string: "https://connect.example.org/menu")!)
        XCTAssertEqual(model.phase, .invalid)
        XCTAssertNil(saved.handoff)
    }
}

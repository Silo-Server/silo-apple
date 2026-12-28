import Foundation
import XCTest
@testable import Silo

/// Watch Companion: what may be sent and when, and what may stay on screen.
@MainActor
final class WatchCompanionTests: XCTestCase {
    private var stub = APIv2TestStub()

    private static let companion = "/api/v2/watch/episode:s1e4/companion"
    private static let recaps = "/api/v2/watch/episode:s1e4/companion/recaps"
    private static let lines = "/api/v2/watch/episode:s1e4/dialogue/lines"
    private static let playback = PlayerCompanionModel.Playback(
        contentId: "episode:s1e4", fileId: 48, attemptId: "attempt-1", isMovie: false
    )
    private static let allRecaps = WatchCompanionCapability(justSaid: true, recaps: true)

    override func setUp() {
        super.setUp()
        stub = APIv2TestStub()
    }

    private func client() async throws -> (APIv2Client, TokenStore) {
        let name = "WatchCompanionTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://companion.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        return (APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false }), tokens)
    }

    /// A companion read. Previously is ready unless told otherwise.
    private func read(
        previously: String = #"{"state":"ready","language":"en","bullets":[{"text":"Mara finds a ticket.","episode":{"id":"e1","season":1,"number":1},"line":{"text":"This was in his coat.","start_seconds":492}}]}"#,
        lastSeason: String = #"{"state":"empty","reason":"not_a_premiere"}"#,
        soFar: String? = nil
    ) -> String {
        #"{"chip_hidden":false,"earlier_available":false,"previously":\#(previously),"last_season":\#(lastSeason)"#
            + (soFar.map { #","so_far":\#($0)"# } ?? "") + "}"
    }

    private func soFar(upTo: Int, text: String, exact: Bool = true) -> String {
        #"{"state":"\#(exact ? "ready" : "preparing")","up_to_seconds":\#(upTo),"exact":\#(exact),"events":[{"text":"\#(text)","line":{"text":"North Star.","start_seconds":712}}]}"#
    }

    private var posts: Int { stub.methods.filter { $0 == "POST" }.count }

    /// A player at `position`, open on nothing yet, whose library has recaps.
    private func player(
        at position: @escaping @MainActor () -> Double = { 766 }, isPaused: Bool = true
    ) async throws -> PlayerCompanionModel {
        let (api, _) = try await client()
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: position(), isPaused: isPaused) }, reportProgress: { position() }
        )
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the library's answer") { model.offer != .none }
        return model
    }

    // MARK: Capability

    func testAServerWithoutTheFeatureOffersNothing() async throws {
        let (api, _) = try await client()
        stub.reply(404, #"{"type":"https://siloserver.org/docs/api/v2/problems/not_found","title":"T","status":404,"detail":"d"}"#)
        let old = try await api.watchCompanionCapability()
        XCTAssertEqual(old, .unavailable)
        stub.reply(200, #"{"state":"disabled","revision":"r","allowed":true,"just_said":false,"recaps":false,"text_provider":"none"}"#)
        let disabled = try await api.watchCompanionCapability()
        XCTAssertEqual(disabled, .unavailable)
        // A server that can't answer now has not said no.
        stub.reply(503, #"{"type":"https://siloserver.org/docs/api/v2/problems/dependency_unavailable","title":"T","status":503,"detail":"d"}"#)
        do { _ = try await api.watchCompanionCapability(); XCTFail("503 reported a capability") } catch {}
    }

    // MARK: Spending

    func testPlayingAndOpeningTheLinesAskForNoRecap() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
        stub.reply(path: Self.lines, 200, #"{"state":"ready","lines":[{"text":"Who's on the radio?","start_seconds":761,"end_seconds":763}],"fallback":false}"#)
        let model = try await player(isPaused: false)

        model.open()

        XCTAssertEqual(model.section, .justSaid)
        try await waitUntil("the lines") { model.justSaid != .loading }
        XCTAssertEqual(posts, 0)
    }

    func testOpeningASectionReadsAndThenAsksOnce() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
        stub.reply(path: Self.recaps, 202, #"{"state":"preparing"}"#)
        let model = try await player(at: { 40 })
        let before = stub.requests.count

        model.open()

        XCTAssertEqual(model.section, .previously)
        try await waitUntil("the request") { self.posts == 1 }
        XCTAssertEqual(stub.methods.dropFirst(before).prefix(2), ["GET", "POST"])
        let body = try XCTUnwrap(stub.requests.last { $0.method == "POST" }?.body)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(sent["kind"] as? String, "previously")
        XCTAssertEqual(sent["playback_attempt_id"] as? String, "attempt-1")
        XCTAssertNil(sent["at_seconds"])
        // Accepted, and still not being written when read again: its writer is
        // gone. That is a failure to show, not a reason to spend again.
        try await waitUntil("the lost writer", timeout: .seconds(8)) {
            model.recap?.status(.previously) == .failed(canRetry: true)
        }
        XCTAssertEqual(posts, 1)
    }

    func testAFailedRecapWaitsForTheServerAndForTheViewer() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"failed","retry_after_seconds":1}"#))
        stub.reply(path: Self.recaps, 202, #"{"state":"preparing"}"#)
        let model = try await player(at: { 40 })
        model.open()
        try await waitUntil("the failure") { model.recap?.status(.previously) == .failed(canRetry: false) }
        try await waitUntil("the cooldown") { model.recap?.status(.previously) == .failed(canRetry: true) }
        XCTAssertEqual(posts, 0)

        model.recap?.retry(.previously)

        try await waitUntil("the viewer's request") { self.posts == 1 }
    }

    /// A broken server's numbers must not crash the app.
    func testNumbersNoVideoHasAreHeldToOnesTheAppCanUse() async throws {
        stub.reply(path: Self.companion, 200, read())
        stub.reply(path: Self.lines, 200, Self.oneLine)
        XCTAssertNil(WatchCompanionNumber.wait(.infinity))
        XCTAssertNil(WatchCompanionNumber.wait(.nan))
        XCTAssertEqual(WatchCompanionNumber.wait(1e300), 3_600)
        XCTAssertEqual(WatchCompanionNumber.position(-5), 0)

        let decoder = JSONDecoder()
        let line = try decoder.decode(WatchRecapLine.self, from: Data(#"{"text":"a","startSeconds":1e300}"#.utf8))
        XCTAssertEqual(line.startSeconds, 1_000_000)
        let target = try decoder.decode(
            WatchCompanionRead.Target.self,
            from: Data(#"{"contentId":"m","fileId":"1","resumeSeconds":1e300}"#.utf8)
        )
        XCTAssertEqual(target.resumeSeconds, 1_000_000)
        let model = try await player(at: { 1e30 })
        model.open()
        XCTAssertEqual(model.justSaidPoint, 0)
        model.select(.justSaid)
        XCTAssertEqual(model.justSaidPoint, 1_000_000)

        let locale = Locale(identifier: "en")
        XCTAssertEqual(CompanionText.time(Double(Int.max), locale), CompanionText.time(1_000_000, locale))
    }

    /// However a request fails, only the viewer sends another.
    func testARefusedRequestIsNeverSentAgainByItself() async throws {
        let problem = #"{"type":"https://siloserver.org/docs/api/v2/problems/x","title":"T","status":0,"detail":"d"}"#
        let refusals: [APIv2TestStub.Reply] = [
            .json(429, problem, headers: ["Retry-After": "2"]), .json(503, problem, headers: ["Retry-After": "2"]),
            .json(422, problem), .json(500, problem), .failure(URLError(.networkConnectionLost)),
        ]
        for refusal in refusals {
            stub = APIv2TestStub()
            stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
            stub.reply(path: Self.recaps, refusal)
            let model = try await player(at: { 40 })
            model.open()
            try await waitUntil("the refusal \(refusal)") {
                if case .failed = model.recap?.status(.previously) { true } else { false }
            }
            model.suspend()
            model.resume()
            try await waitUntil("Try again") { model.recap?.status(.previously) == .failed(canRetry: true) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(posts, 1, "\(refusal)")
            model.close()
        }
    }

    func testClosingLastSeasonWithdrawsIt() async throws {
        stub.reply(path: Self.companion, 200, read(
            previously: #"{"state":"empty","reason":"nothing_earlier"}"#, lastSeason: #"{"state":"not_started"}"#
        ))
        let model = try await player(at: { 40 })
        model.open()
        try await waitUntil("the closed group") { model.recap?.sections[.lastSeason] != nil }
        XCTAssertEqual(posts, 0)
        model.toggleLastSeason()
        model.toggleLastSeason()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(posts, 0)
    }

    func testSoFarAsksForTheReportedPosition() async throws {
        stub.reply(path: Self.companion, 200, read(soFar: #"{"state":"not_started"}"#))
        stub.reply(path: Self.recaps, 202, #"{"state":"preparing"}"#)
        let model = try await player()
        model.open()
        XCTAssertEqual(model.section, .soFar)
        try await waitUntil("the request") { self.posts == 1 }
        let body = try XCTUnwrap(stub.requests.last { $0.method == "POST" }?.body)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(sent["at_seconds"] as? Int, 766)
        model.close()
    }

    func testAClosedPanelStopsReading() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"preparing"}"#))
        let model = try await player(at: { 40 })
        model.open()
        try await waitUntil("the first read") { model.recap?.status(.previously) == .writing }
        model.close()
        let sent = stub.requests.count
        try await Task.sleep(for: .seconds(3.5))
        XCTAssertEqual(stub.requests.count, sent)
        XCTAssertNil(model.recap)
    }

    // MARK: Whose text

    func testAnotherProfileNeverGetsTheAnswer() async throws {
        let (api, tokens) = try await client()
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"preparing"}"#))
        let recap = RecapModel(source: .titlePage(contentId: "episode:s1e4", fileId: 48), api: api)
        recap.want([.previously])
        try await waitUntil("the first read") { recap.status(.previously) == .writing }
        let sent = stub.requests.count

        await tokens.setProfileId("profile-two")
        stub.reply(path: Self.companion, 200, read())

        try await waitUntil("the refusal", timeout: .seconds(6)) { recap.isDenied }
        XCTAssertEqual(stub.requests.count, sent)
        XCTAssertTrue(recap.sentences(.previously).isEmpty)
    }

    func testMovingBackDropsWhatIsPastTheNewPosition() async throws {
        var position = 766.0
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Jon hears the signal.")))
        stub.reply(path: Self.lines, 200, #"{"state":"ready","lines":[],"fallback":false}"#)
        let model = try await player(at: { position })
        model.open()
        try await waitUntil("the recap") { model.recap?.sentences(.soFar).isEmpty == false }

        position = 800
        model.positionChanged(to: position)
        XCTAssertTrue(model.isOpen)
        position = 600
        model.positionChanged(to: position)
        XCTAssertFalse(model.isOpen)
        XCTAssertNil(model.recap)

        model.open()
        model.select(.justSaid)
        XCTAssertEqual(model.justSaidPoint, 600)
        position = 300
        model.positionChanged(to: position)
        XCTAssertTrue(model.isOpen)
        XCTAssertEqual(model.justSaidPoint, 300)
    }

    func testMovingBackWhileThePositionIsReportedAsksForTheNewOne() async throws {
        var position = 766.0
        var waiting: CheckedContinuation<Void, Never>?
        let (api, _) = try await client()
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 270, text: "Early.")))
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: position, isPaused: true) },
            reportProgress: {
                let reported = position
                if reported == 766 { await withCheckedContinuation { waiting = $0 } }
                return reported
            }
        )
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the library's answer") { model.offer != .none }
        model.open()
        try await waitUntil("the report") { waiting != nil }

        position = 290
        model.positionChanged(to: position)
        waiting?.resume()

        try await waitUntil("the recap") { model.recap?.sentences(.soFar).isEmpty == false }
        XCTAssertEqual(model.recap?.point, 290)
        XCTAssertFalse(stub.requests.contains { $0.url?.query?.contains("at=766") == true })
    }

    /// The server answers a library turned off with a read like any other.
    func testTurningRecapsOffTakesTheTextEvenWhileItIsRead() async throws {
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 690, text: "Older.", exact: false)))
        let model = try await player()
        model.open()
        let recap = try XCTUnwrap(model.recap)
        try await waitUntil("the recap") { !recap.sentences(.soFar).isEmpty }
        recap.setReading(.soFar, true)
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"off"}"#, lastSeason: #"{"state":"off"}"#))
        try await waitUntil("the panel to close") { !model.isOpen }
        XCTAssertTrue(recap.sentences(.soFar).isEmpty)
        XCTAssertEqual(model.offer, .justSaid)
    }

    private static func problem(_ status: Int, _ code: String) -> String {
        #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(code)","title":"T","status":\#(status),"detail":"d"}"#
    }

    /// The admin can turn the feature off, and a title can go, while the viewer
    /// waits. The web once waited on forever for a title that was removed.
    func testARecapThatCanNoLongerComeEndsTheWait() async throws {
        for (status, code, offer) in [(409, "capability_disabled", PlayerCompanionModel.Offer.justSaid), (404, "not_found", .none)] {
            stub = APIv2TestStub()
            let (api, _) = try await client()
            stub.reply(path: Self.companion, 200, read(previously: #"{"state":"preparing"}"#))
            var rechecks = 0
            let model = PlayerCompanionModel(
                api: api, moment: { .init(position: 40, isPaused: true) }, reportProgress: { 40 }, recheck: { rechecks += 1 }
            )
            model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
            try await waitUntil("the library's answer") { model.offer != .none }
            model.open()
            try await waitUntil("the wait") { model.recap?.status(.previously) == .writing }

            stub.reply(path: Self.companion, status, Self.problem(status, code))
            try await waitUntil("the panel to close") { !model.isOpen }
            XCTAssertEqual(model.offer, offer)
            let reads = stub.requests.count
            try await Task.sleep(for: .seconds(4))
            XCTAssertEqual(stub.requests.count, reads, "It went on reading after \(status)")
            XCTAssertEqual(posts, 0)
            // The lines may still be there, which only the capability tells.
            XCTAssertEqual(rechecks, status == 409 ? 1 : 0)
            // VoiceOver hears why the panel closed.
            XCTAssertEqual(model.loss.count, 1)
        }
    }

    /// The capability can say so before the next read does.
    func testTheCapabilityTurningOffClosesThePanelAndSaysWhy() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"preparing"}"#))
        let model = try await player(at: { 40 })
        model.open()
        try await waitUntil("the wait") { model.recap?.status(.previously) == .writing }
        model.playbackChanged(to: Self.playback, capability: .unavailable)
        XCTAssertFalse(model.isOpen)
        XCTAssertEqual(model.offer, .none)
        XCTAssertEqual(model.loss.count, 1)

        // The film ending takes nothing away.
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the library's answer") { model.offer != .none }
        model.open()
        model.playbackChanged(to: nil, capability: Self.allRecaps)
        XCTAssertFalse(model.isOpen)
        XCTAssertEqual(model.loss.count, 1)
    }

    /// On a title page the panel stays and says it. Once the feature is on
    /// again the panel reads, but what was given up waits for the viewer.
    func testATitlePageSaysThatRecapsWereTurnedOff() async throws {
        let (api, _) = try await client()
        let page = #"{"target":{"content_id":"episode:s1e4","file_id":"48","resume_seconds":0},"previously":{"state":"%@"},"last_season":{"state":"empty"}}"#
        stub.reply(path: Self.companion, 200, String(format: page, "preparing"))
        let model = CatchMeUpModel(subject: .init(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 4), api: api)
        model.open()
        try await waitUntil("the wait") { model.previouslyStatus == .writing }
        stub.reply(path: Self.companion, 409, Self.problem(409, "capability_disabled"))
        try await waitUntil("the end of the wait") { model.previouslyStatus == .off }
        let reads = stub.requests.count
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(stub.requests.count, reads)

        stub.reply(path: Self.companion, 200, String(format: page, "not_started"))
        model.suspend()
        model.resume()
        try await waitUntil("a new answer") { model.previouslyStatus == .failed(canRetry: true) }
        XCTAssertEqual(posts, 0)

        // Known to be off, stored text goes without another read.
        stub.reply(path: Self.companion, 200, String(format: page, "failed"))
        model.recap.turnOff()
        XCTAssertEqual(model.previouslyStatus, .off)
        XCTAssertFalse(model.hasText)
        model.close()
    }

    /// Two recaps that end alike are told once.
    func testTheSameEndOfTwoWaitsIsAnnouncedOnce() {
        var news = RecapWaitNews()
        func waits(_ line: String?, _ notice: String?) -> [RecapWait] {
            ["previously", "soFar"].map { RecapWait(id: $0, title: $0, line: line, notice: notice) }
        }
        _ = news.began(waits("Writing…", nil))
        XCTAssertEqual(news.ended(waits(nil, "Off.")), ["Off."])
    }

    /// The admin's switch applies at once, so a page or player that opens asks.
    func testTheCapabilityIsReadAgainAndTheNewestAnswerCounts() async throws {
        let (api, _) = try await client()
        let path = "/api/v2/capabilities/watch-companion"
        let capabilities = AICapabilities(api: SiloAI(v2: api))
        stub.reply(path: path, 200, #"{"state":"disabled","just_said":false,"recaps":false}"#)
        await capabilities.refreshWatchCompanion()
        XCTAssertEqual(capabilities.watchCompanion, .unavailable)
        stub.reply(path: path, 200, #"{"state":"available","just_said":true,"recaps":true}"#)
        await capabilities.refreshWatchCompanion()
        XCTAssertEqual(capabilities.watchCompanion, Self.allRecaps)
        // A failed read says nothing of the switch.
        stub.reply(path: path, .failure(URLError(.networkConnectionLost)))
        await capabilities.refreshWatchCompanion()
        XCTAssertEqual(capabilities.watchCompanion, Self.allRecaps)

        // An answer that was slow says nothing of it any more.
        stub.reply(path: path, 200, #"{"state":"disabled","just_said":false,"recaps":false}"#)
        stub.hold(path: path)
        let slow = Task { await capabilities.refreshWatchCompanion() }
        await stub.waitUntilHeld()
        stub.reply(path: path, 200, #"{"state":"available","just_said":true,"recaps":false}"#)
        await capabilities.refreshWatchCompanion()
        stub.release()
        await slow.value
        XCTAssertEqual(capabilities.watchCompanion, .init(justSaid: true, recaps: false))
    }

    /// The panel closes as the lines go, which must not cut off the question
    /// what the server still offers.
    func testLosingTheLinesAsksWhatIsLeft() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, 200, read())
        stub.reply(path: Self.lines, 200, #"{"state":"preparing","lines":[],"language":"en","fallback":false}"#)
        var wasCancelled: Bool?
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: 300, isPaused: false) }, reportProgress: { 300 },
            recheck: { wasCancelled = Task.isCancelled }
        )
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the library's answer") { model.offer != .none }
        model.open()
        try await waitUntil("the first read") { self.stub.requests.contains { $0.path == Self.lines } }
        stub.reply(path: Self.lines, 409, Self.problem(409, "capability_disabled"))
        try await waitUntil("the question") { wasCancelled != nil }
        XCTAssertEqual(wasCancelled, false)
        XCTAssertFalse(model.isOpen)
        XCTAssertEqual(model.offer, .none)
        XCTAssertEqual(model.loss.count, 1)
    }

    /// A page that was told recaps are off offers them once they are on again.
    func testMoreOffersRecapsThatWereTurnedOnAgain() async throws {
        let (api, _) = try await client()
        var capability = Self.allRecaps
        let offers = CatchMeUpOffers(api: api, capability: { capability }, recheck: { capability = .unavailable })
        let title = CatchMeUpOffers.Title(contentId: "episode:s1e4", fileId: 48)
        stub.reply(path: Self.companion, 409, Self.problem(409, "capability_disabled"))
        await offers.read(offers.titleToRead(title))
        XCTAssertNil(offers.titleToRead(title))
        try await waitUntil("the question what is left") { capability == .unavailable }
        offers.capabilityChanged()

        capability = Self.allRecaps
        offers.capabilityChanged()
        stub.reply(path: Self.companion, 200, read())
        await offers.read(try XCTUnwrap(offers.titleToRead(title)))
        XCTAssertTrue(offers.offersInMore(title))
    }

    /// The film can move from the Lock Screen while nobody looks at the panel.
    func testLinesAreNotReadWhileTheAppIsAway() async throws {
        stub.reply(path: Self.companion, 200, read())
        stub.reply(path: Self.lines, 200, #"{"state":"ready","lines":[],"language":"en","fallback":false}"#)
        let model = try await player(at: { 300 }, isPaused: false)
        model.open()
        try await waitUntil("the lines") { model.justSaid == .lines([]) }
        func reads() -> Int { stub.requests.filter { $0.path == Self.lines }.count }
        model.suspend()
        model.positionChanged(to: 200)
        XCTAssertEqual(model.justSaid, .loading)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(reads(), 1)
        model.resume()
        try await waitUntil("the lines for the new point") { model.justSaid == .lines([]) }
        XCTAssertEqual(reads(), 2)
        model.close()
    }

    /// The player still tries for the recaps when the lines say that the title
    /// is gone. The older read must not bring the button back.
    func testAnOlderReadBringsNothingBackAfterALoss() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        stub.reply(path: Self.lines, 200, #"{"state":"preparing","lines":[],"language":"en","fallback":false}"#)
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: 300, isPaused: false) }, reportProgress: { 300 }
        )
        model.offerRetryStep = 0.05
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the lines alone") { model.offer == .justSaid }
        model.open()
        stub.reply(path: Self.lines, 404, Self.problem(404, "not_found"))
        try await waitUntil("the loss", timeout: .seconds(8)) { model.offer == .none }
        stub.reply(path: Self.companion, 200, read())
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(model.offer, .none)
    }

    /// Last season's rows are listed among Previously on's. An open one holds
    /// its own text.
    func testAnOpenRowBelongsToItsOwnRecap() async throws {
        stub.reply(path: Self.companion, 200, read())
        let model = try await player(at: { 40 })
        model.open()
        XCTAssertEqual(model.section, .previously)
        XCTAssertNil(model.openRowKind)
        model.toggleRow("previously-0")
        XCTAssertEqual(model.openRowKind, .previously)
        model.toggleRow("\(PlayerCompanionModel.lastSeasonRow)-0")
        XCTAssertEqual(model.openRowKind, .lastSeason)
        model.close()
    }

    // MARK: Waiting

    /// VoiceOver hears a wait begin once, and what came of it.
    func testVoiceOverHearsAWaitBeginAndEnd() async throws {
        let locale = Locale(identifier: "en")
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"preparing"}"#))
        let model = try await player(at: { 40 })
        model.open()
        var news = RecapWaitNews()
        try await waitUntil("the wait") { model.recap?.status(.previously) == .writing }
        let waiting = model.waits(locale)
        let line = try XCTUnwrap(waiting.first?.line)
        XCTAssertEqual(news.began(waiting), [line])
        XCTAssertEqual(news.began(waiting), [], "The next read said it again")
        XCTAssertEqual(news.ended(waiting), [])

        stub.reply(path: Self.companion, 200, read())
        try await waitUntil("the recap") { model.recap?.status(.previously) == .ready }
        let heard = news.ended(model.waits(locale))
        XCTAssertEqual(heard.count, 1)
        XCTAssertTrue(heard.first?.contains("Mara finds a ticket.") == true)
        XCTAssertEqual(news.ended(model.waits(locale)), [])

        // A failure is heard as what the screen says of it.
        _ = news.began(waiting)
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"failed"}"#))
        model.recap?.refresh()
        try await waitUntil("the failure") { model.recap?.status(.previously) == .failed(canRetry: true) }
        XCTAssertEqual(news.ended(model.waits(locale)), [AppLanguage.string(.watchCompanionStateFailed, locale: locale)])
        model.close()
    }

    /// New text waits while the viewer is on the old. VoiceOver hears of it
    /// when it shows, not the old text again.
    func testTextThatIsHeldBackIsAnnouncedWhenItShows() async throws {
        let locale = Locale(identifier: "en")
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 690, text: "Older.", exact: false)))
        let model = try await player()
        model.open()
        let recap = try XCTUnwrap(model.recap)
        try await waitUntil("the older recap") { recap.writesSoFarUpTo != nil }
        var news = RecapWaitNews()
        XCTAssertEqual(news.began(model.waits(locale)).count, 1)
        recap.setReading(.soFar, true)
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Newer.")))
        try await waitUntil("the newer recap") { recap.sections[.soFar]?.exact == true }
        XCTAssertEqual(recap.sentences(.soFar).map(\.text), ["Older."])
        XCTAssertEqual(news.ended(model.waits(locale)), [])
        recap.setReading(.soFar, false)
        let heard = news.ended(model.waits(locale))
        XCTAssertEqual(heard.count, 1)
        XCTAssertTrue(heard.first?.hasSuffix("Newer.") == true)
        model.close()
    }

    /// The next page of earlier episodes is told by its own first line.
    func testTheNextPageIsAnnouncedByItsOwnText() async throws {
        let locale = Locale(identifier: "en")
        stub.reply(path: Self.companion, 200, read())
        let earlier = "/api/v2/watch/episode:s1e4/companion/earlier"
        func page(_ id: String, more: Bool) -> String {
            #"{"items":[{"episode":{"id":"\#(id)","season":1,"number":1},"synopsis":"About \#(id)."}],"page":{"has_more":\#(more),"next_cursor":"c"}}"#
        }
        stub.sequence(path: earlier, [.json(200, page("a", more: true)), .json(200, page("b", more: false))])
        let model = try await player(at: { 40 })
        model.open()
        model.showEarlier()
        try await waitUntil("the first page") { model.earlier?.episodes.count == 1 }
        model.showMoreEarlier()
        var news = RecapWaitNews()
        _ = news.began(model.waits(locale))
        try await waitUntil("the second page") { model.earlier?.episodes.count == 2 }
        XCTAssertTrue(news.ended(model.waits(locale)).first?.hasSuffix("About b.") == true)

        // The rest can be gone by the time it is asked for.
        stub.sequence(path: earlier, [.json(200, page("a", more: true)), .json(200, #"{"items":[],"page":{"has_more":false}}"#)])
        model.showEarlier()
        try await waitUntil("the first page again") { model.earlier?.episodes.count == 1 }
        model.showMoreEarlier()
        _ = news.began(model.waits(locale))
        try await waitUntil("the empty page") { model.earlier?.isLoading == false }
        XCTAssertEqual(
            news.ended(model.waits(locale)), [AppLanguage.string(.watchCompanionPreviouslyEarlierEmpty, locale: locale)]
        )
        model.close()
    }

    /// A part of a recap must fit on an Apple TV screen whatever it is written in.
    func testALongRecapIsSplitIntoPartsThatFit() {
        func parts(_ summary: [String]) -> [String] {
            CatchMeUpStop(id: "e1", kind: .episode, summary: summary).summaryParts
        }
        let latin = String(repeating: "abcd ", count: 60)
        XCTAssertEqual(parts(["One.", "Two."]), ["One. Two."])
        XCTAssertEqual(parts(Array(repeating: "One of many.", count: 6)).count, 2)
        XCTAssertEqual(parts(Array(repeating: latin, count: 6)).count, 3)
        XCTAssertEqual(parts(Array(repeating: String(repeating: "話", count: 300), count: 3)).count, 3)
        XCTAssertEqual(parts([]), [])
    }

    /// Stored text that is simply there has no wait to tell of.
    func testTextThatNobodyWaitedForIsNotAnnounced() {
        var news = RecapWaitNews()
        XCTAssertEqual(news.ended([RecapWait(id: "previously", title: "Previously on", texts: ["Stored."])]), [])
        // Nor does anyone wait for a section that was left.
        _ = news.began([RecapWait(id: "so-far", title: "So far", line: "Writing…")])
        XCTAssertEqual(news.ended([RecapWait(id: "previously", title: "Previously on", texts: ["Stored."])]), [])
        XCTAssertEqual(news.ended([RecapWait(id: "so-far", title: "So far", texts: ["Late."])]), [])
    }

    func testAPositionPlaybackHasLeftIsNotRecapped() async throws {
        var position = 120.0
        let (api, _) = try await client()
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 120, text: "Too far.")))
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: position, isPaused: true) },
            // The viewer steps back a second while the server takes the report.
            reportProgress: { defer { position = 119 }; return position }
        )
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the library's answer") { model.offer != .none }
        model.open()
        try await waitUntil("the new position") { model.recap?.status(.soFar) == .tooEarly }
        XCTAssertTrue(model.recap?.sentences(.soFar).isEmpty == true)
    }

    func testLosingTheTitleWhilePagingClosesThePanel() async throws {
        stub.reply(path: Self.companion, 200, read())
        let earlier = "/api/v2/watch/episode:s1e4/companion/earlier"
        stub.sequence(path: earlier, [.json(200, #"{"items":[{"episode":{"id":"e0","season":1,"number":0},"synopsis":"S."}],"page":{"has_more":true,"next_cursor":"c"}}"#)])
        stub.reply(path: earlier, 404, #"{"type":"https://siloserver.org/docs/api/v2/problems/not_found","title":"T","status":404,"detail":"d"}"#)
        let model = try await player(at: { 40 })
        model.open()
        model.showEarlier()
        try await waitUntil("the first page") { model.earlier?.episodes.count == 1 }
        model.showMoreEarlier()
        try await waitUntil("the panel to close") { !model.isOpen }
        XCTAssertNil(model.earlier)
        XCTAssertEqual(model.offer, .none)
    }

    func testAnotherFileForgetsTheText() async throws {
        stub.reply(path: Self.companion, 200, read())
        let model = try await player(at: { 40 })
        model.open()
        try await waitUntil("the recap") { model.recap?.sentences(.previously).isEmpty == false }
        model.playbackChanged(
            to: .init(contentId: "episode:s1e4", fileId: 49, attemptId: "attempt-2", isMovie: false),
            capability: Self.allRecaps
        )
        XCTAssertFalse(model.isOpen)
        XCTAssertNil(model.recap)
        XCTAssertEqual(model.offer, .none)
    }

    func testNewTextWaitsWhileTheViewerReads() async throws {
        stub.sequence(path: Self.companion, [
            .json(200, read(soFar: soFar(upTo: 690, text: "Older.", exact: false))),
            .json(200, read(soFar: soFar(upTo: 690, text: "Older.", exact: false))),
        ])
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Newer.")))
        let model = try await player()
        model.open()
        let recap = try XCTUnwrap(model.recap)
        try await waitUntil("the older recap") { recap.sentences(.soFar).first?.text == "Older." }
        XCTAssertEqual(recap.writesSoFarUpTo, 750)
        recap.setReading(.soFar, true)
        try await waitUntil("the newer recap") { recap.sections[.soFar]?.exact == true }
        XCTAssertEqual(recap.sentences(.soFar).first?.text, "Older.")
        // Leaving the section with a line still open ends the reading too.
        model.select(.justSaid)
        XCTAssertEqual(recap.sentences(.soFar).first?.text, "Newer.")
    }

    // MARK: Focus on Apple TV

    private static let oneLine = #"{"state":"ready","lines":[{"text":"Who's on the radio?","start_seconds":761,"end_seconds":763}],"fallback":false}"#

    /// A player whose text may take a few seconds, as a busy test Mac needs, or
    /// none at all.
    private func reader(at position: Double = 766, isPaused: Bool = true, waits: Bool = true) async throws -> PlayerCompanionModel {
        let model = try await player(at: { position }, isPaused: isPaused)
        model.textLimit = waits ? .seconds(5) : .milliseconds(60)
        return model
    }

    private func assertFocus(
        entersText: Bool, _ model: PlayerCompanionModel, _ message: String = "", line: UInt = #line
    ) async {
        let enters = await model.textComesAtOnce()
        XCTAssertEqual(enters, entersText, message, line: line)
    }

    func testFocusGoesIntoTextThatComesAtOnce() async throws {
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Stored.")))
        stub.reply(path: Self.lines, 200, Self.oneLine)
        let model = try await reader()
        XCTAssertEqual(PlayerCompanionModel(moment: { .init(position: 0, isPaused: true) }, reportProgress: { nil }).textLimit,
            .milliseconds(450))

        model.open()
        XCTAssertEqual(model.section, .soFar)
        await assertFocus(entersText: true, model)
        await assertFocus(entersText: false, model, "Focus is the viewer's afterwards")
        for section in [PlayerCompanionModel.Section.justSaid, .previously] {
            model.select(section)
            await assertFocus(entersText: true, model, "\(section)")
        }
        // Choosing the recap that shows goes back into its text, for free.
        let sent = stub.requests.count
        model.select(.previously)
        await assertFocus(entersText: true, model)
        XCTAssertEqual(stub.requests.count, sent)
        XCTAssertEqual(posts, 0)
    }

    func testFocusStaysOnThePillWhenTheTextIsWaitedFor() async throws {
        stub.reply(path: Self.companion, 200, read())
        stub.reply(path: Self.lines, 200, Self.oneLine)
        let model = try await reader(isPaused: false, waits: false)
        stub.hold(path: Self.lines)

        model.open()
        await assertFocus(entersText: false, model)
        stub.release()
        try await waitUntil("the lines") { model.justSaid != .loading }
        await assertFocus(entersText: false, model, "Late text moved focus")

        // The time runs from the opening, not from when the screen looks.
        model.select(.justSaid)
        try await waitUntil("the lines") { model.justSaid != .loading }
        try await Task.sleep(for: .milliseconds(80))
        await assertFocus(entersText: false, model, "The time was up")
    }

    func testAKeyOrLeavingTheAppKeepsFocusWhereItIs() async throws {
        stub.reply(path: Self.companion, 200, read())
        stub.reply(path: Self.lines, 200, Self.oneLine)
        let model = try await reader(isPaused: false)
        model.open()
        for leavesApp in [false, true] {
            model.select(.justSaid)
            try await waitUntil("the lines") { model.justSaid != .loading }
            if leavesApp {
                model.suspend()
                model.resume()
            } else {
                model.viewerPressedKey()
            }
            await assertFocus(entersText: false, model, leavesApp ? "Leaving the app" : "A key")
        }
    }

    /// With focus on it, the text on screen would hold back the one to come.
    func testFocusStaysOnThePillWhileNewerTextIsOnItsWay() async throws {
        let translating = #"{"state":"ready","language":"de","bullets":[{"text":"Alt."}],"translation":{"language":"en","state":"preparing"}}"#
        stub.reply(path: Self.companion, 200, read(
            previously: translating, soFar: soFar(upTo: 690, text: "Older.", exact: false)
        ))
        let model = try await reader()

        model.open()
        model.textLimit = .milliseconds(60)
        try await waitUntil("the older recap") { model.recap?.sentences(.soFar).isEmpty == false }
        model.select(.soFar)
        await assertFocus(entersText: false, model, "So far")
        model.select(.previously)
        try await waitUntil("the original") { model.recap?.sentences(.previously).isEmpty == false }
        model.select(.previously)
        await assertFocus(entersText: false, model, "Previously on")
    }

    /// So far keeps what it had while the server is asked about the position
    /// now. Focus on that would freeze an outdated recap.
    func testFocusWaitsForTheServersAnswerWhenSoFarIsOpenedAgain() async throws {
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Before.")))
        stub.reply(path: Self.lines, 200, Self.oneLine)
        var position = 766.0
        let model = try await player(at: { position })
        model.textLimit = .seconds(5)
        model.open()
        await assertFocus(entersText: true, model)

        // Paused, the position is the same. The recap may still be newer.
        for next in [position, 800] {
            model.select(.justSaid)
            await assertFocus(entersText: true, model)
            position = next
            model.textLimit = .milliseconds(200)
            stub.hold(path: Self.companion)
            model.select(.soFar)
            XCTAssertEqual(model.recap?.sentences(.soFar).first?.text, "Before.")
            await assertFocus(entersText: false, model, "At \(next)")
            stub.release()
            model.textLimit = .seconds(5)
        }
    }

    func testFocusGoesToLastSeasonOnASeasonsFirstEpisode() async throws {
        stub.reply(path: Self.companion, 200, read(
            previously: #"{"state":"empty"}"#,
            lastSeason: #"{"state":"ready","range":{"season":1,"first_episode":1,"last_episode":8}}"#
        ))
        let model = try await reader(at: 40)
        model.open()
        XCTAssertEqual(model.section, .previously)
        await assertFocus(entersText: true, model)
        XCTAssertEqual(posts, 0)
    }

    // MARK: What shows

    func testALibraryWithRecapsOffKeepsTheLines() async throws {
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"off"}"#, lastSeason: #"{"state":"off"}"#))
        let model = try await player(at: { 40 })
        XCTAssertEqual(model.offer, .justSaid)
        XCTAssertEqual(model.sections, [.justSaid])
    }

    /// A server that restarts as the film starts must not cost the viewer the
    /// recaps for all of it.
    func testRecapsAppearOnceTheServerAnswersAgain() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        let model = PlayerCompanionModel(
            api: api, moment: { .init(position: 40, isPaused: true) }, reportProgress: { 40 }
        )
        model.offerRetryStep = 0.05
        model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
        try await waitUntil("the lines alone") { model.offer == .justSaid }
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
        try await waitUntil("the recaps") { model.offer == .recaps(hasEarlier: true) }
        XCTAssertEqual(posts, 0)
    }

    /// Nobody reads on for a player that closed or a viewer who may not ask.
    func testReadingForTheOfferEnds() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        func failing() async throws -> PlayerCompanionModel {
            let model = PlayerCompanionModel(
                api: api, moment: { .init(position: 40, isPaused: true) }, reportProgress: { 40 }
            )
            model.offerRetryStep = 0.05
            model.playbackChanged(to: Self.playback, capability: Self.allRecaps)
            try await waitUntil("the lines alone") { model.offer == .justSaid }
            return model
        }
        func reads(after moment: () -> Void) async throws -> Int {
            moment()
            // One may be on its way.
            try await Task.sleep(for: .milliseconds(200))
            let count = stub.requests.count
            try await Task.sleep(for: .milliseconds(900))
            return stub.requests.count - count
        }
        let withdrawn = try await failing()
        let afterWithdrawal = try await reads {
            withdrawn.playbackChanged(to: Self.playback, capability: .init(justSaid: true, recaps: false))
        }
        XCTAssertEqual(afterWithdrawal, 0)
        XCTAssertEqual(withdrawn.offer, .justSaid)

        var closed: PlayerCompanionModel? = try await failing()
        XCTAssertNotNil(closed)
        let afterClosing = try await reads { closed = nil }
        XCTAssertEqual(afterClosing, 0)
    }

    func testTheTitlePageReadsAgainAfterAFailedRead() async throws {
        let (api, _) = try await client()
        let offers = CatchMeUpOffers(api: api, capability: { Self.allRecaps })
        offers.retryStep = 0.05
        let title = CatchMeUpOffers.Title(contentId: "episode:s1e4", fileId: 48)
        stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        let reading = Task { await offers.read(title) }
        try await waitUntil("a failed read") { self.stub.requests.count >= 2 }
        XCTAssertFalse(offers.offersInMore(title))
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
        await reading.value
        XCTAssertTrue(offers.offersInMore(title))
    }

    /// A movie whose subtitles can't be read has nothing to offer, and says why
    /// where it was opened before that was known.
    func testAMovieWithoutSubtitlesOffersNothingAndSaysWhy() async throws {
        let (api, _) = try await client()
        let empty = #"{"state":"empty","reason":"not_an_episode"}"#
        stub.reply(path: Self.companion, 200, read(
            previously: empty, lastSeason: empty, soFar: #"{"state":"empty","reason":"no_subtitles","language":"en"}"#
        ))
        let offers = CatchMeUpOffers(api: api, capability: { Self.allRecaps })
        let title = CatchMeUpOffers.Title(contentId: "episode:s1e4", fileId: 48, position: 766)
        await offers.read(title)
        XCTAssertFalse(offers.offersInMore(title))

        let model = CatchMeUpModel(subject: .init(contentId: "episode:s1e4", fileId: 48, title: "The Kestrel"), api: api)
        model.open()
        try await waitUntil("the answer") { model.recap.status(.soFar) == .noSubtitles }
        // A menu that offered it before learns that from the panel.
        let older = CatchMeUpOffers(api: api, capability: { Self.allRecaps })
        stub.reply(path: Self.companion, 200, read(previously: empty, soFar: #"{"state":"not_started","language":"en"}"#))
        await older.read(title)
        XCTAssertTrue(older.offersInMore(title))
        older.learn(from: model, for: title)
        XCTAssertFalse(older.offersInMore(title))
        // Also when its own read was sent before and answers after.
        let slower = CatchMeUpOffers(api: api, capability: { Self.allRecaps })
        stub.hold(path: Self.companion)
        let reading = Task { await slower.read(title) }
        await stub.waitUntilHeld()
        slower.learn(from: model, for: title)
        stub.release()
        await reading.value
        XCTAssertFalse(slower.offersInMore(title))
        stub.reply(path: Self.companion, 200, read(
            previously: empty, lastSeason: empty, soFar: #"{"state":"empty","reason":"no_subtitles","language":"en"}"#
        ))
        XCTAssertTrue(model.stops.isEmpty)
        // A season's first episode says it too, over having nothing earlier.
        let first = CatchMeUpModel(
            subject: .init(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 1, code: "S01E01"), api: api
        )
        first.open()
        try await waitUntil("the episode's answer") { first.recap.status(.soFar) == .noSubtitles }
        XCTAssertNil(first.previouslyStatus)
        XCTAssertEqual(
            RecapNotice(model.recap.status(.soFar), kind: .soFar)?.title, .watchCompanionJustSaidNoSubtitles
        )
        XCTAssertEqual(posts, 0)
    }

    /// One part of a title page's recap can be translated while another waits.
    func testEachStateOfATranslationIsSaid() async throws {
        let (api, _) = try await client()
        func part(_ field: String, _ state: String) -> String {
            #"{"state":"ready","language":"en","\#(field)":[{"text":"T."}],"translation":{"language":"de","state":"\#(state)"}}"#
        }
        stub.reply(path: Self.companion, 200, read(previously: part("bullets", "ready"), soFar: part("events", "preparing")))
        let recap = RecapModel(source: .titlePage(contentId: "episode:s1e4", fileId: 48), api: api)
        recap.want([.previously, .soFar])
        try await waitUntil("both") { recap.translatedKinds == [.soFar, .previously] }
        stub.reply(path: Self.companion, 200, read(previously: part("bullets", "ready"), soFar: part("events", "ready")))
        try await waitUntil("one row", timeout: .seconds(6)) { recap.translatedKinds == [.previously] }
        recap.stop()
    }

    func testWhatOpensFirst() {
        func first(_ position: Double, paused: Bool, earlier: Bool = true) -> PlayerCompanionModel.Section {
            PlayerCompanionModel.firstSection(
                .init(position: position, isPaused: paused), offer: .recaps(hasEarlier: earlier)
            )
        }
        XCTAssertEqual(first(119, paused: false), .previously)
        XCTAssertEqual(first(119, paused: true), .previously)
        XCTAssertEqual(first(120, paused: true), .soFar)
        XCTAssertEqual(first(120, paused: false), .justSaid)
        XCTAssertEqual(first(30, paused: true, earlier: false), .justSaid)
    }

    func testTheTitlePageOffersOnlyWhatCanBeRecapped() async throws {
        let (api, _) = try await client()
        let offers = CatchMeUpOffers(api: api, capability: { Self.allRecaps })
        let title = CatchMeUpOffers.Title(contentId: "episode:s1e4", fileId: 48)
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"empty","reason":"nothing_earlier"}"#))
        await offers.read(title)
        XCTAssertFalse(offers.offersInMore(title))

        var started = title
        started.position = 766
        stub.reply(path: Self.companion, 200, read(previously: #"{"state":"not_started"}"#))
        await offers.read(started)
        XCTAssertTrue(offers.offersInMore(started))
        XCTAssertEqual(posts, 0)

        var special = started
        special.isEligible = false
        XCTAssertNil(offers.titleToRead(special))
        XCTAssertFalse(offers.offersInMore(special))
    }

    /// The profile's position was saved on another cut, which Play doesn't resume.
    func testAnotherEditionIsNotRecappedUpToThePosition() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, 200, read(soFar: soFar(upTo: 750, text: "Unseen.")))
        var subject = CatchMeUpSubject(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 4, code: "S01E04")
        subject.savedPositionApplies = false
        let model = CatchMeUpModel(subject: subject, api: api)
        model.open()
        try await waitUntil("the timeline") { model.stops.count == 1 }
        XCTAssertFalse(model.stops.contains { $0.kind == .current })
        XCTAssertNil(model.resumePosition)
        XCTAssertTrue(model.recap.sentences(.soFar).isEmpty)
    }

    func testTheTimelineRunsFromTheOldestEpisodeToWhereTheViewerStopped() async throws {
        let (api, _) = try await client()
        stub.reply(path: Self.companion, 200, read(
            previously: #"{"state":"ready","bullets":[{"text":"Third.","episode":{"id":"e3","season":1,"number":3}},{"text":"First.","episode":{"id":"e1","season":1,"number":1}}]}"#,
            soFar: soFar(upTo: 750, text: "Now.")
        ))
        stub.reply(path: "/api/v2/watch/episode:s1e4/companion/earlier", 200, #"{"items":[{"episode":{"id":"e3","season":1,"number":3,"title":"Who Cut the Line"},"events":[{"text":"A."},{"text":"B."}]},{"episode":{"id":"e2","season":1,"number":2,"title":"Low Water"},"synopsis":"S."}],"page":{"has_more":false}}"#)
        let model = CatchMeUpModel(
            subject: .init(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 4, code: "S01E04"), api: api
        )
        model.open()
        try await waitUntil("the timeline") { model.stops.count == 4 }
        XCTAssertEqual(model.stops.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(model.stops.map(\.kind), [.episode, .episode, .episode, .current])
        XCTAssertEqual(model.stops[2].sentences.map(\.text), ["A.", "B."])
        XCTAssertEqual(posts, 0)
    }
}

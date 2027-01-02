#if os(iOS) || os(tvOS)
import XCTest
@testable import Silo

/// The server moves, shares and changes the channel on this screen, and goes by
/// what the screen reports and answers.
@MainActor
final class SiloRemoteChannelTests: XCTestCase {
    private let clock = LiveTVManualScheduler()
    private let picture = LiveTVPictureStub()
    private var soon: ContinuousClock.Instant { .now + .seconds(60) }

    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready(), "Timed out", file: file, line: line)
    }

    private func screen(
        full: Set<String> = [], missing: Set<String> = [],
        find: @escaping @MainActor @Sendable (String) async -> Void = { _ in },
        start: @escaping @MainActor @Sendable (String) async -> Void = { _ in },
        stop: @escaping @MainActor @Sendable (String) async throws -> Void = { _ in }
    ) -> SiloRemoteChannel {
        let channel = SiloRemoteChannel(
            store: LiveTVFixtures.quietStore(clock: clock, missing: missing, find: find),
            stream: LiveTVFixtures.player(picture, clock: clock, full: full, start: start, stop: stop), owner: { nil }
        )
        channel.observe()
        addTeardownBlock { @MainActor in channel.stream.reset() }
        return channel
    }

    /// The picture of what opens, in a player that is on the screen.
    private func show(on screen: SiloRemoteChannel) {
        #if os(iOS)
        screen.stream.coverPresented = true
        #else
        screen.stream.coverAppeared()
        #endif
        picture.show()
    }

    /// Starts `id` as the server's `session`, up to its first picture.
    private func play(_ id: String, as session: String, on screen: SiloRemoteChannel) async throws {
        let start = Task { await screen.start(id, as: session, until: soon) }
        try await waitUntil { screen.stream.isOpen }
        XCTAssertNil(screen.reported, "Nothing is reported before its picture")
        show(on: screen)
        let outcome = await start.value
        XCTAssertEqual(outcome, .started)
        try await waitUntil { screen.reported == .init(session: session, channel: id) }
    }

    func testAStartKeepsTheServersViewingAndCountsUntilItsStopIsAnswered() async throws {
        var answer: CheckedContinuation<Void, Never>?
        let screen = screen(stop: { _ in await withCheckedContinuation { answer = $0 } })
        try await play("one", as: "first", on: screen)
        XCTAssertTrue(screen.isOn("first"))

        let stop = Task { await screen.stop("first", until: soon) }
        try await waitUntil { answer != nil }
        XCTAssertNil(screen.stream.channel)
        XCTAssertEqual(screen.reported?.session, "first", "The server has not answered yet")
        answer?.resume()
        let isOver = await stop.value
        XCTAssertTrue(isOver)
        XCTAssertNil(screen.reported)
    }

    /// The server still counts the stream of a stop that did not get there.
    func testAFailedStopIsNotAnEnd() async throws {
        var stops = 0
        let screen = screen(stop: { _ in
            stops += 1
            if stops == 1 { throw URLError(.timedOut) }
        })
        try await play("one", as: "first", on: screen)
        screen.stream.stop()
        try await waitUntil { stops == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(screen.reported?.session, "first")
        clock.advance(by: LiveTVOpenSessions.stopsAgain[0])
        try await waitUntil { screen.reported == nil }
        XCTAssertEqual(stops, 2)
    }

    /// Nor is the next channel reported while the one before is not over.
    func testAViewersChangeEndsTheChannelBefore() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        screen.stream.tune(LiveTVFixtures.liveChannel("two"))
        let second = try XCTUnwrap(screen.stream.viewing?.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(screen.reported?.session, "first", "It ends when the next one starts")
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { screen.stream.isOpen }
        picture.show()
        try await waitUntil { screen.reported?.session == second }
    }

    /// There and back before the next channel was ready. The session never
    /// ended, and the viewing that goes on with it is reported.
    func testBackAtOnceTheNewViewingTakesOverTheSession() async throws {
        let screen = screen(), stream = screen.stream
        try await play("one", as: "first", on: screen)
        stream.tune(LiveTVFixtures.liveChannel("two"))
        stream.tune(LiveTVFixtures.liveChannel("one"))
        let back = try XCTUnwrap(stream.viewing?.id)
        XCTAssertNotEqual(back, "first")
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { stream.isOpen }
        picture.show()
        try await waitUntil { screen.reported?.session == back }
        let isOver = await screen.stop(back, until: .now + .seconds(2))
        XCTAssertTrue(isOver)
    }

    /// The channel passed by is ready only when the one after it was picked.
    /// That ended the first one all the same.
    func testALateStartEndsTheChannelItReplaced() async throws {
        var answer: CheckedContinuation<Void, Never>?
        let screen = screen(start: { id in if id == "two" { await withCheckedContinuation { answer = $0 } } }), stream = screen.stream
        try await play("one", as: "first", on: screen)
        stream.tune(LiveTVFixtures.liveChannel("two"))
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { answer != nil }
        stream.tune(LiveTVFixtures.liveChannel("three"))
        let third = try XCTUnwrap(stream.viewing?.id)
        answer?.resume()
        try await Task.sleep(for: .milliseconds(100))
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { stream.isOpen && stream.channel?.id == "three" }
        picture.show()
        try await waitUntil { screen.reported?.session == third }
        let isOver = await screen.stop(third, until: .now + .seconds(2))
        XCTAssertTrue(isOver)
    }

    /// The rooms are not kept from a channel that is on by a stop that the
    /// server does not confirm. What happens here meanwhile still counts.
    func testAStartIsAnsweredWithoutTheOldChannelsEnd() async throws {
        for staysWanted in [true, false] {
            let screen = screen(stop: { if $0 == "one" { throw URLError(.timedOut) } })
            screen.longestEnd = .milliseconds(400)
            try await play("one", as: "first", on: screen)
            screen.stream.stop()
            #if os(tvOS)
            screen.stream.coverDismissed()
            #endif
            var isWanted = true
            let start = Task { await screen.start("two", as: "second", until: soon) { isWanted } }
            try await waitUntil { screen.stream.isOpen }
            show(on: screen)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(screen.reported?.session, "first")
            isWanted = staysWanted
            let outcome = await start.value
            XCTAssertEqual(outcome, staysWanted ? .started : .failed(reason: nil))
            if staysWanted { XCTAssertEqual(screen.reported?.session, "second") }
        }
    }

    /// An administrator stopped it. The card stays, and the viewing does not.
    func testAViewingThatFailedIsNoLongerReported() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        picture.motion = .waiting
        picture.onChange()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(screen.reported?.session, "first", "A stall is no end")
        screen.stream.ended(id: "one", reason: "stopped_by_admin")
        try await waitUntil { screen.stream.controlFailure != nil }
        XCTAssertNotNil(screen.stream.channel)
        try await waitUntil { screen.reported == nil }
    }

    /// The player cannot come up over the page that is open.
    func testAStartOnlyCountsOnTheScreen() async throws {
        let screen = screen()
        let start = Task { await screen.start("one", as: "first", until: .now + .seconds(1)) }
        try await waitUntil { screen.stream.isOpen }
        picture.show()
        let outcome = await start.value
        XCTAssertEqual(outcome, .failed(reason: nil))
        XCTAssertNil(screen.reported)
    }

    /// The server has taken the start back while the channel was looked up.
    func testAStartIsNotCarriedOutOnceNobodyWantsIt() async throws {
        var finding: CheckedContinuation<Void, Never>?, isWanted = true
        let screen = screen(find: { _ in await withCheckedContinuation { finding = $0 } })
        let start = Task { await screen.start("one", as: "first", until: soon) { isWanted } }
        try await waitUntil { finding != nil }
        isWanted = false
        finding?.resume()
        let outcome = await start.value
        XCTAssertEqual(outcome, .failed(reason: nil))
        XCTAssertNil(screen.stream.channel)
    }

    /// The app left while every room changed, and nothing opens later.
    func testAChangeThatIsNotWantedAnyMoreOpensNothing() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        var isWanted = false
        let refused = await screen.change(from: "first", to: "two", as: "second", until: soon) { isWanted }
        XCTAssertEqual(refused.outcome, .failed(reason: nil))
        XCTAssertEqual(refused.session, "first", "It plays on in the small window")
        XCTAssertTrue(screen.isOn("first"))

        isWanted = true
        let change = Task { await screen.change(from: "first", to: "two", as: "second", until: soon) { isWanted } }
        try await waitUntil { screen.isOn("second") }
        isWanted = false
        let (outcome, session) = await change.value
        XCTAssertEqual(outcome, .failed(reason: nil))
        XCTAssertNil(session)
        XCTAssertNil(screen.stream.channel)
    }

    /// What the viewer has picked since is not what the server means.
    func testALateStopLeavesTheViewersOwnPickAlone() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        let change = Task { await screen.change(from: "first", to: "two", as: "second", until: soon) }
        try await waitUntil { screen.isOn("second") }
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { screen.stream.isOpen }
        picture.show()
        let outcome = await change.value.outcome
        XCTAssertEqual(outcome, .started)
        screen.stream.tune(LiveTVFixtures.liveChannel("mine"))
        _ = await screen.stop("first", until: .now + .milliseconds(200))
        XCTAssertEqual(screen.stream.channel?.id, "mine")
    }

    /// A pause here is told at once, and not with the next poll.
    func testAPauseHereIsToldAtOnce() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        var told = 0
        screen.onChange = { told += 1 }
        screen.stream.setPaused(true)
        try await waitUntil { told == 1 }
        screen.stream.setPaused(false)
        try await waitUntil { told == 2 }
    }

    /// Play after a pause, before the next program.
    func testPlayForEveryRoomEndsAPauseInAGap() async throws {
        let screen = screen(), stream = screen.stream
        stream.tune(LiveTVChannel(id: "movies", number: "1", name: "Movies"), store: LiveTVFixtures.quietStore(clock: clock))
        try await waitUntil { stream.scheduled?.session.phase == .nothingPlaying(between: false) }
        stream.share { _ in }
        stream.apply(plays: false)
        XCTAssertEqual(stream.scheduled?.model.liveChannelWaitsForPlay, true)
        stream.apply(plays: true)
        XCTAssertEqual(stream.scheduled?.model.liveChannelWaitsForPlay, false)
    }

    func testAStartThatCannotPlaySaysWhy() async throws {
        let screen = screen(full: ["full"], missing: ["gone"])
        let gone = await screen.start("gone", as: "first", until: soon)
        XCTAssertEqual(gone, .failed(reason: "channel_unavailable"))
        let full = await screen.start("full", as: "second", until: soon)
        XCTAssertEqual(full, .failed(reason: "stream_limit_reached"))
        let isOver = await screen.stop("second", until: soon)
        XCTAssertTrue(isOver)
        XCTAssertNil(screen.stream.channel, "Nothing starts later")
        XCTAssertNil(screen.reported)
    }

    /// A Stop can name a viewing that is still opening.
    func testAStopEndsAnOpening() async throws {
        let screen = screen()
        let start = Task { await screen.start("one", as: "first", until: soon) }
        try await waitUntil { screen.stream.isOpen }
        let isOver = await screen.stop("first", until: soon)
        XCTAssertTrue(isOver)
        XCTAssertNil(screen.stream.channel)
        let outcome = await start.value
        XCTAssertNotEqual(outcome, .started)
    }

    func testARefusedChangeAnswersWithTheViewingItWentBackTo() async throws {
        let screen = screen(full: ["full"])
        try await play("one", as: "first", on: screen)
        let change = Task { await screen.change(from: "first", to: "full", as: "second", until: soon) }
        try await waitUntil { screen.isOn("second") }
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { screen.isOn("first") && screen.stream.isOpen }
        picture.show()
        let (outcome, session) = await change.value
        XCTAssertEqual(outcome, .failed(reason: "stream_limit_reached"))
        XCTAssertEqual(session, "first")
    }

    /// After two quick changes the server still names the viewing it last heard of.
    func testANewerChangeAndAStopNameTheViewingBeforeTheChange() async throws {
        let screen = screen()
        try await play("one", as: "first", on: screen)
        let older = Task { await screen.change(from: "first", to: "two", as: "second", until: soon) }
        try await waitUntil { screen.isOn("second") }
        older.cancel()
        let newer = Task { await screen.change(from: "first", to: "three", as: "third", until: soon) }
        try await waitUntil { screen.isOn("third") }
        let withdrawn = await older.value
        XCTAssertEqual(withdrawn.outcome, .withdrawn)
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { screen.stream.isOpen }
        picture.show()
        let (outcome, session) = await newer.value
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(session, "third")
        XCTAssertEqual(screen.stream.channel?.id, "three")

        // The answer to that was lost.
        let isOver = await screen.stop("first", until: soon)
        XCTAssertTrue(isOver)
        XCTAssertNil(screen.stream.channel)

        let stray = await screen.change(from: "unknown", to: "two", as: "fourth", until: soon)
        XCTAssertEqual(stray.outcome, .failed(reason: nil))
        XCTAssertNil(stray.session)
        XCTAssertNil(screen.stream.channel)
    }

    /// Several rooms pause together, play on at the live point, and never rewind.
    func testRoomsShareOnlyPlayAndPauseAndStayLive() async throws {
        let screen = screen(), stream = screen.stream
        screen.catchUpInterval = .milliseconds(50)
        try await play("one", as: "first", on: screen)
        clock.advance(by: 1)
        XCTAssertTrue(stream.canSeek)
        var sent: [Bool] = []
        stream.share { sent.append($0) }
        XCTAssertFalse(stream.canSeek)
        XCTAssertTrue(stream.offersPause)
        stream.skip(by: -10)
        XCTAssertEqual(picture.sought, [])

        stream.togglePause()
        XCTAssertEqual(sent, [false])
        XCTAssertFalse(stream.paused, "The server tells every room, this one too")
        stream.apply(plays: false)
        XCTAssertTrue(stream.paused)
        stream.setPaused(false)
        XCTAssertEqual(sent, [false, true])
        stream.apply(plays: true)
        XCTAssertFalse(stream.paused)
        try await waitUntil { !self.picture.sought.isEmpty }

        // A stall leaves it behind. Nobody has to press anything.
        let sought = picture.sought.count
        picture.show(at: 1780, live: 1850)
        clock.advance(by: 1)
        try await waitUntil { self.picture.sought.count > sought }

        // Where that does not help, it stops trying.
        for _ in 0..<12 {
            clock.advance(by: 1)
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertLessThanOrEqual(picture.sought.count, sought + 3)

        // Whoever changes channel here is on their own again.
        stream.tune(LiveTVFixtures.liveChannel("two"))
        XCTAssertFalse(stream.isShared)
    }

    /// Everything a sync with a channel must leave out gets a 422.
    func testTheWireForChannels() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        func keys(_ value: some Encodable) throws -> Set<String> {
            Set(try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any]).keys)
        }
        var sync = SiloRemoteSync(sessionId: "viewing", paused: false, channelId: "ch-5")
        sync.features = SiloRemoteSync.features(channels: true)
        XCTAssertEqual(try keys(sync), ["name", "platform", "session_id", "paused", "channel_id", "features", "revision", "wait_ms"])
        XCTAssertTrue(sync.features?.contains("channels") == true)
        XCTAssertFalse(SiloRemoteSync.features(channels: false)?.contains("channels") == true)
        XCTAssertEqual(try keys(SiloRemoteOperation(action: "tune", sourceId: "a", sessionId: "s", channelId: "ch-5")),
                       ["id", "action", "source_id", "session_id", "channel_id"])

        let snapshot = try HTTPClient.makeJSONDecoder().decode(SiloRemoteSnapshot.self, from: Data("""
        {"self_id":"a","revision":1,"server_ms":1800000000000,"groups":[],"commands":[],"operations":[],"devices":[
         {"id":"a","name":"Office","platform":"tvos","leader":false,"channels":true,"channel_name":"News","channel_number":"5",
          "session_id":"viewing","channel_id":"ch-5","position":0,"paused":false},
         {"id":"b","name":"Den","platform":"tvos","leader":false,"channels":true,"channel_name":"Movies",
          "session_id":"other","channel_id":"ch-6","position":0,"paused":false}]}
        """.utf8))
        let office = try XCTUnwrap(snapshot.local), den = snapshot.devices[1]
        XCTAssertFalse(office.isIdle)
        XCTAssertEqual(office.channelTitle, "5 News")
        XCTAssertEqual(den.channelTitle, "Movies")
        // Two different channels have no title in common.
        var selection = snapshot.selection(for: office)
        XCTAssertTrue(selection.isPlayed(by: office))
        XCTAssertFalse(selection.isPlayed(by: den))
        selection = .init(id: "x", contentId: nil, fileId: nil, destinations: [])
        XCTAssertFalse(selection.isPlayed(by: office))
        XCTAssertEqual(SiloRemoteRooms.Problem(reason: "channel_unavailable"), .noChannel)
        XCTAssertEqual(SiloRemoteRooms.Problem(reason: "stream_limit_reached"), .noStreams)
    }
}
#endif

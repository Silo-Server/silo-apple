import XCTest
@testable import Silo

/// The session turns what the tuner says into what the player does. What can
/// go wrong here is a program started twice, an old session left running
/// under a new one, or a retry storm on a channel that cannot play.
@MainActor
final class LiveChannelSessionTests: XCTestCase {
    private final class PlayerSpy: LiveChannelPlayer {
        enum Call: Hashable {
            case start(playKey: String, contentId: String, fileId: Int)
            case update(playKey: String)
            case stop(beforeAnother: Bool)
        }

        var calls: [Call] = []
        var prepared: LiveTVProgram?
        func preloadChannelProgram(_ program: LiveTVProgram?) { prepared = program }

        var starts: [Call] {
            calls.filter { if case .start = $0 { return true } else { return false } }
        }

        func startLiveChannelPlay(_ play: LiveChannelPlay) {
            calls.append(.start(playKey: play.playKey, contentId: play.contentId, fileId: play.tune.fileId))
        }

        func updateLiveChannelTune(_ tune: LiveTVOnAir, playKey: String) {
            calls.append(.update(playKey: playKey))
        }

        func stopLiveChannelPlay(beforeAnother: Bool) {
            calls.append(.stop(beforeAnother: beforeAnother))
        }
    }

    private var scheduler: LiveTVManualScheduler!
    private var player: PlayerSpy!
    private var remembered: [String] = []
    private var storedLastChannel: String?
    private let channels = [
        LiveTVChannel(id: "one", number: "1", name: "One"),
        LiveTVChannel(id: "two", number: "2", name: "Two"),
        LiveTVChannel(id: "three", number: "3", name: "Three"),
    ]

    override func setUp() async throws {
        scheduler = LiveTVManualScheduler()
        player = PlayerSpy()
        remembered = []
        storedLastChannel = nil
    }

    private var t0: Date { LiveTVManualScheduler.epoch }

    private func session(
        _ stub: LiveTVTuneStub, channelId: String = "one",
        next: LiveTVProgram? = nil, onSelect: ((LiveTVChannel) -> Void)? = nil
    ) -> LiveChannelSession {
        let channels = self.channels
        let session = LiveChannelSession(
            channelId: channelId,
            dependencies: LiveChannelSession.Dependencies(
                tune: stub.tune,
                isNotFound: { LiveTVRefusal($0) == .notFound },
                channel: { id in channels.first { $0.id == id } },
                neighbour: { id, step in
                    guard let index = channels.firstIndex(where: { $0.id == id }) else { return channels.first }
                    return channels[(index + step + channels.count) % channels.count]
                },
                onSelect: onSelect,
                storedLastChannelId: { [unowned self] in self.storedLastChannel },
                rememberChannel: { [unowned self] in self.remembered.append($0) },
                noteAnswer: { _ in },
                nextProgram: { _ in next },
                scheduler: scheduler
            )
        )
        session.player = player
        return session
    }

    private func onAir(_ program: String, _ file: String, end: Date) -> Result<LiveTVTune, Error> {
        .success(LiveTVFixtures.onAir(program, fileId: file, slotEnd: end, position: 0, scheduler: scheduler))
    }

    /// A channel whose programs are `slot` seconds long, named by their index.
    private func rollingChannel(slot: TimeInterval) -> LiveTVTuneStub {
        LiveTVTuneStub([{
            let index = Int(self.scheduler.now.timeIntervalSince(self.t0) / slot)
            return self.onAir("p\(index)", String(5000 + index), end: self.t0.addingTimeInterval(Double(index + 1) * slot))
        }])
    }

    // MARK: On-screen logo

    func testTheLogosShowingForComingToAChannelIsOnePerVisit() {
        let session = session(rollingChannel(slot: 10))
        session.start()
        scheduler.advance(by: 4)
        XCTAssertEqual(session.beginTuneLogo(for: 20), 20, "It begins when it can be seen")
        // Through the next program, and hidden or not.
        scheduler.advance(by: 15)
        XCTAssertEqual(session.beginTuneLogo(for: 20), 5, accuracy: 0.01)
        scheduler.advance(by: 30)
        XCTAssertEqual(session.beginTuneLogo(for: 20), 0)
        session.switchTo(channelId: "two")
        session.switchTo(channelId: "one")
        XCTAssertEqual(session.beginTuneLogo(for: 20), 20, "Coming back is a new visit")
    }

    // MARK: Programs

    func testPreloadKeepsOneSessionAndIsDroppedWhenChangingChannel() {
        let end = t0.addingTimeInterval(60)
        var next = LiveTVFixtures.program("p1", channelId: "one", start: end, end: end.addingTimeInterval(60))
        next.mediaItemId = "item-p1"
        let session = session(rollingChannel(slot: 60), next: next)
        session.start()
        scheduler.advance(by: 50)
        XCTAssertNil(player.prepared)
        scheduler.advance(by: 5)
        XCTAssertEqual(player.prepared, next)
        XCTAssertEqual(player.starts.count, 1)
        session.switchTo(channelId: "two")
        XCTAssertNil(player.prepared)
        scheduler.advance(by: 2)
        XCTAssertNil(player.prepared)
    }

    func testAProgramStartsOnceWithItsCatalogItemAndTunedFile() {
        let session = session(LiveTVTuneStub([{ self.onAir("p", "4217", end: self.t0.addingTimeInterval(1800)) }]))

        session.start()
        session.verify()
        session.verify()

        XCTAssertEqual(player.starts, [.start(playKey: "tv:one:p:1", contentId: "item-p", fileId: 4217)])
        XCTAssertEqual(session.phase, .playing)
    }

    func testFifteenRolloversStartEachProgramOnceWithNoGapWhateverEndsFirst() {
        let session = session(rollingChannel(slot: 10))
        session.start()
        scheduler.advance(by: 1)

        for boundary in 1...15 {
            let endingKey = session.play?.playKey ?? ""
            // The outgoing file's end and the slot's end, in every order.
            let fileEndsAt = [-0.3, 0.1, 0.5][boundary % 3]
            scheduler.advance(by: 9 + fileEndsAt)
            session.playerEnded(playKey: endingKey)
            scheduler.advance(by: 1 - fileEndsAt)
            XCTAssertEqual(session.phase, .playing, "boundary \(boundary)")
            XCTAssertEqual(session.play?.tune.fileId, 5000 + boundary)
        }

        XCTAssertEqual(player.starts.count, 16)
        XCTAssertEqual(Set(player.starts).count, 16, "a program was started twice")
        // The player stops the session before it itself; the session never
        // blanks the channel between two programs.
        XCTAssertFalse(player.calls.contains { if case .stop = $0 { return true } else { return false } })
    }

    func testALateEndFromTheProgramBeforeChangesNothing() {
        let session = session(rollingChannel(slot: 60))
        session.start()
        let first = session.play?.playKey ?? ""
        scheduler.advance(by: 61)
        XCTAssertEqual(player.starts.count, 2)

        session.playerEnded(playKey: first)
        scheduler.advance(by: 5)

        XCTAssertEqual(player.starts.count, 2)
        XCTAssertEqual(session.phase, .playing)
    }

    // MARK: Channels

    func testListAndRemoteUseTheOwnerForModeChangesFromAGap() {
        let stub = LiveTVTuneStub([{ .success(LiveTVFixtures.unavailable(retryAfter: 45, scheduler: self.scheduler)) }])
        var selected: [String] = []
        let session = session(stub) { selected.append($0.id) }
        session.start()
        XCTAssertEqual(session.phase, .nothingPlaying(between: false))
        var stream = LiveTVChannel(id: "live", name: "Live")
        stream.mode = "live"
        session.select(stream)
        session.channelUp()
        session.channelDown()
        XCTAssertEqual(selected, ["live", "two", "three"])
        XCTAssertEqual(stub.calls, ["one"])
    }

    func testChangingChannelStopsTheOldPlayBeforeTheNewOneStarts() {
        let end = t0.addingTimeInterval(1800)
        let stub = LiveTVTuneStub([{ self.onAir("a", "4200", end: end) }, { nil }])
        let session = session(stub)
        session.start()

        session.channelUp()
        XCTAssertEqual(session.channelId, "two")
        XCTAssertEqual(session.phase, .tuning)
        XCTAssertEqual(player.calls.last, .stop(beforeAnother: true))

        stub.settle(with: onAir("b", "4300", end: end))

        XCTAssertEqual(player.calls, [
            .start(playKey: "tv:one:a:1", contentId: "item-a", fileId: 4200),
            .stop(beforeAnother: true),
            .start(playKey: "tv:two:b:2", contentId: "item-b", fileId: 4300),
        ])
    }

    func testQuickStepsStartOnlyTheFirstAndTheLastChannel() {
        let stub = LiveTVTuneStub([{ self.onAir("p", "1", end: self.t0.addingTimeInterval(1800)) }])
        let session = session(stub)
        session.start()
        scheduler.advance(by: 5)

        for _ in 0..<5 {
            session.channelUp()
            scheduler.advance(by: 0.2)
        }
        XCTAssertEqual(session.channelId, "three")
        XCTAssertEqual(stub.calls, ["one", "two"])
        scheduler.advance(by: LiveChannelSession.settle)
        XCTAssertEqual(stub.calls, ["one", "two", "three"])
        XCTAssertEqual(player.starts.count, 3)

        session.channelUp()
        session.channelUp()
        session.stop()
        scheduler.advance(by: 5)
        XCTAssertEqual(stub.calls.count, 4, "Leaving takes back a channel that was still to come")
    }

    func testSteppingBackToAChannelWhoseTuneIsStillOutStartsItOnce() {
        let end = t0.addingTimeInterval(1800)
        let stub = LiveTVTuneStub([{ self.onAir("a", "1", end: end) }, { nil }, { self.onAir("b", "2", end: end) }])
        let session = session(stub)
        session.start()
        scheduler.advance(by: 5)

        session.channelUp()
        scheduler.advance(by: 0.1)
        session.channelUp()
        scheduler.advance(by: 0.1)
        session.channelDown()
        XCTAssertEqual(session.channelId, "two")
        stub.settle(with: onAir("b", "2", end: end))
        scheduler.advance(by: 5)

        XCTAssertEqual(stub.calls, ["one", "two"])
        XCTAssertEqual(player.starts.count, 2, "Each channel once")
        XCTAssertEqual(session.phase, .playing)
    }

    func testALateAnswerForTheChannelBeforeNeverWins() {
        let end = t0.addingTimeInterval(1800)
        let stub = LiveTVTuneStub([{ nil }, { nil }])
        let session = session(stub)
        session.start()
        session.channelUp()

        // The second channel answers first, then the first channel's tune.
        stub.settle(1, with: onAir("b", "4300", end: end))
        stub.settle(0, with: onAir("a", "4200", end: end))

        XCTAssertEqual(player.starts, [.start(playKey: "tv:two:b:1", contentId: "item-b", fileId: 4300)])
        XCTAssertEqual(session.channelId, "two")
    }

    func testChannelDownFromTheFirstChannelWrapsToTheLast() {
        let session = session(LiveTVTuneStub([{ self.onAir("p", "1", end: self.t0.addingTimeInterval(1800)) }]))
        session.start()

        session.channelDown()

        XCTAssertEqual(session.channelId, "three")
    }

    func testAChannelThatIsGoneIsNotReplaced() {
        let stub = LiveTVTuneStub([{ .failure(LiveTVFixtures.notFound) }])
        let session = session(stub, channelId: "removed")

        session.start()

        XCTAssertEqual(stub.calls, ["removed"])
        XCTAssertEqual(session.phase, .channelGone)
    }

    // MARK: Nothing to play

    func testAnUnavailableChannelStopsThePlayerAndComesBackByItself() {
        var onAirNow = true
        let stub = LiveTVTuneStub([{
            onAirNow
                ? self.onAir("p", "4217", end: self.scheduler.now.addingTimeInterval(10))
                : .success(LiveTVFixtures.unavailable(retryAfter: 45, scheduler: self.scheduler))
        }])
        let session = session(stub)
        session.start()
        onAirNow = false
        scheduler.advance(by: 11)

        XCTAssertEqual(session.phase, .nothingPlaying(between: false))
        XCTAssertEqual(player.calls.last, .stop(beforeAnother: false))

        onAirNow = true
        scheduler.advance(by: 46)
        XCTAssertEqual(session.phase, .playing)
        XCTAssertEqual(player.starts.count, 2)
    }

    /// A change keeps the TV's picture mode and the sound for the next play.
    /// When none comes, they are given back, once.
    func testAChangeToAChannelWithNothingToPlayStopsThePlayerForGood() {
        let end = t0.addingTimeInterval(1800)
        let answers: [(String, Result<LiveTVTune, Error>)] = [
            ("nothing scheduled", .success(LiveTVFixtures.unavailable(retryAfter: 45, scheduler: scheduler))),
            ("gone", .failure(LiveTVFixtures.notFound)),
        ]
        for (reason, answer) in answers {
            player = PlayerSpy()
            let stub = LiveTVTuneStub([{ self.onAir("a", "4200", end: end) }, { answer }])
            let session = session(stub)
            session.start()
            session.channelUp()
            XCTAssertEqual(player.calls.dropFirst(), [.stop(beforeAnother: true), .stop(beforeAnother: false)], reason)
        }
    }

    // MARK: A start that fails

    func testAPassingFailureRetriesTheSameProgramWithALongerWaitEachTime() {
        let session = session(LiveTVTuneStub([{ self.onAir("p", "4217", end: self.t0.addingTimeInterval(7200)) }]))
        session.start()
        let key = session.play?.playKey ?? ""

        session.playerFailed(playKey: key, transient: true)
        XCTAssertEqual(session.phase, .startFailed(transient: true))
        scheduler.advance(by: 4.9)
        XCTAssertEqual(player.starts.count, 1)
        scheduler.advance(by: 0.2)
        XCTAssertEqual(player.starts.count, 2)
        XCTAssertEqual(session.phase, .playing)

        session.playerFailed(playKey: key, transient: true)
        scheduler.advance(by: 14.9)
        XCTAssertEqual(player.starts.count, 2)
        scheduler.advance(by: 0.2)
        XCTAssertEqual(player.starts.count, 3)

        // A picture resets the wait.
        session.playerStarted(playKey: key)
        session.playerFailed(playKey: key, transient: true)
        scheduler.advance(by: 5.1)
        XCTAssertEqual(player.starts.count, 4)
    }

    func testARetryOfTheProgramBeforeNeverStartsOnceTheTunerMovedOn() {
        // The first fails two seconds before its slot ends; its retry would
        // come due three seconds into the next one.
        let session = session(rollingChannel(slot: 60))
        session.start()
        scheduler.advance(by: 58)
        session.playerFailed(playKey: "tv:one:p0:1", transient: true)

        scheduler.advance(by: 4)
        XCTAssertEqual(player.starts.count, 1)
        scheduler.advance(by: 10)
        XCTAssertEqual(player.starts.last, .start(playKey: "tv:one:p1:2", contentId: "item-p1", fileId: 5001))
        XCTAssertEqual(player.starts.count, 2)
    }

    func testARefusalWaitsForTheNextProgramAndNeverSoonerThanItsDelay() {
        // Programs of two seconds: the next one is on before the delay is over.
        let session = session(rollingChannel(slot: 2))
        session.start()
        let key = session.play?.playKey ?? ""

        session.playerFailed(playKey: key, transient: false, reason: "Only in 4K")
        XCTAssertEqual(session.phase, .startFailed(transient: false, reason: "Only in 4K"))
        scheduler.advance(by: 4.5)
        XCTAssertEqual(player.starts.count, 1, "the next program started before the delay was over")
        XCTAssertEqual(session.phase, .tuning, "the next program was not refused")

        scheduler.advance(by: 1)

        XCTAssertEqual(player.starts.count, 2)
        XCTAssertEqual(session.phase, .playing)
    }

    func testAFailureOfAnEarlierPlayIsIgnored() {
        let session = session(rollingChannel(slot: 60))
        session.start()
        let first = session.play?.playKey ?? ""
        scheduler.advance(by: 61)

        session.playerFailed(playKey: first, transient: true)

        XCTAssertEqual(session.phase, .playing)
    }

    // MARK: Last channel

    func testTheChannelIsRememberedAfterFiveSecondsOnIt() {
        let session = session(LiveTVTuneStub([{ self.onAir("p", "4217", end: self.t0.addingTimeInterval(1800)) }]))
        session.start()

        scheduler.advance(by: 4.9)
        XCTAssertEqual(remembered, [])
        scheduler.advance(by: 0.2)

        XCTAssertEqual(remembered, ["one"])
    }

    func testGoingThroughTheLineupWritesOnlyTheChannelTheViewerStaysOn() {
        let session = session(LiveTVTuneStub([{ self.onAir("p", "4217", end: self.t0.addingTimeInterval(1800)) }]))
        session.start()

        scheduler.advance(by: 3)
        session.channelUp()
        scheduler.advance(by: 3)
        session.channelUp()
        scheduler.advance(by: 6)

        XCTAssertEqual(remembered, ["three"])
    }

    func testAChannelTheDeviceAlreadyHoldsIsNotWrittenAgain() {
        storedLastChannel = "one"
        let session = session(LiveTVTuneStub([{ self.onAir("p", "4217", end: self.t0.addingTimeInterval(1800)) }]))
        session.start()

        scheduler.advance(by: 30)

        XCTAssertEqual(remembered, [])
    }

    func testAChannelWithNothingOnAirIsNotRemembered() {
        let session = session(LiveTVTuneStub([{
            .success(LiveTVFixtures.unavailable(retryAfter: 300, scheduler: self.scheduler))
        }]))
        session.start()

        scheduler.advance(by: 30)

        XCTAssertEqual(remembered, [])
    }
}

import XCTest
@testable import Silo

/// The tuner is where one program follows another. Its orderings (slot end,
/// file end, tune answer, channel change) are what blank a channel or start a
/// program twice when they go wrong, and none of them shows in a build.
@MainActor
final class ChannelTunerTests: XCTestCase {
    private var scheduler: LiveTVManualScheduler!
    private var states: [ChannelTunerState] = []

    override func setUp() async throws {
        scheduler = LiveTVManualScheduler()
        states = []
    }

    private var t0: Date { LiveTVManualScheduler.epoch }

    private func tuner(_ stub: LiveTVTuneStub) -> ChannelTuner {
        ChannelTuner(
            tune: stub.tune,
            isNotFound: { LiveTVRefusal($0) == .notFound },
            scheduler: scheduler
        ) { [unowned self] state in
            self.states.append(state)
        }
    }

    private func onAir(_ program: String, _ file: String, end: Date, position: Double = 2045) -> Result<LiveTVTune, Error> {
        .success(LiveTVFixtures.onAir(program, fileId: file, slotEnd: end, position: position, scheduler: scheduler))
    }

    private func unavailable(_ seconds: Int) -> Result<LiveTVTune, Error> {
        .success(LiveTVFixtures.unavailable(retryAfter: seconds, scheduler: scheduler))
    }

    private var last: ChannelTunerState { states[states.count - 1] }

    /// How many different plays the player was handed.
    private var plays: Int { Set(states.compactMap(\.playKey)).count }

    private var sawUnavailable: Bool {
        states.contains { if case .unavailable = $0 { return true } else { return false } }
    }

    private func fileId(_ state: ChannelTunerState) -> Int? { state.onAir?.fileId }

    // MARK: A program boundary

    // The slot is as long as its file, so the slot's end and the file's end
    // arrive within moments of each other, in any order.

    func testSlotEndThenAnswerThenTheOldFilesEndChangesNothing() throws {
        let slotEnd = t0.addingTimeInterval(60)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)

        scheduler.advance(by: 61)
        let secondKey = try XCTUnwrap(last.playKey)
        XCTAssertNotEqual(secondKey, firstKey)
        // The outgoing player reports its end after the next program is set.
        tuner.programEnded(playKey: firstKey)
        scheduler.advance(by: 5)

        XCTAssertEqual(last.playKey, secondKey)
        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 2)
        XCTAssertFalse(sawUnavailable)
    }

    func testSlotEndThenTheOldFilesEndThenAnswerIsStillOneTuneAndOneNewPlay() throws {
        let slotEnd = t0.addingTimeInterval(60)
        let stub = LiveTVTuneStub([{ self.onAir("first", "4217", end: slotEnd) }, { nil }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)

        scheduler.advance(by: 61)
        XCTAssertEqual(stub.calls.count, 2)
        tuner.programEnded(playKey: firstKey)
        // The tune in flight decides; the end asks for nothing more.
        XCTAssertEqual(stub.calls.count, 2)

        stub.settle(with: onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0))
        scheduler.advance(by: 5)

        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 2)
        XCTAssertFalse(sawUnavailable)
    }

    func testFileEndJustBeforeTheSlotEndHoldsThePictureThenTunesOnce() throws {
        let slotEnd = t0.addingTimeInterval(60)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)

        // A version 5 seconds shorter than the slot fills it too.
        scheduler.advance(by: 55)
        tuner.programEnded(playKey: firstKey)
        // No "nothing playing" card for the moment before the next program.
        XCTAssertEqual(last.playKey, firstKey)
        XCTAssertEqual(stub.calls.count, 1)

        scheduler.advance(by: 6)

        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 2)
        XCTAssertFalse(sawUnavailable)
    }

    func testFileEndAfterTheSlotEndBeforeAnyTuneWasDueAsksOnce() throws {
        // The device slept past the boundary, so its timer has not run.
        let slotEnd = t0.addingTimeInterval(60)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)
        scheduler.sleep(for: 62)

        tuner.programEnded(playKey: firstKey)
        tuner.programEnded(playKey: firstKey)

        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 2)
    }

    func testAnAnswerThatStillNamesTheEndedProgramWaitsAndDoesNotLoop() throws {
        // The server's clock has not crossed the boundary this device's has.
        let slotEnd = t0.addingTimeInterval(60)
        var answers = 0
        let stub = LiveTVTuneStub([{
            answers += 1
            // Every answer carries this device's time as the server's, so
            // the offset stays zero; only the schedule lags.
            return answers <= 3
                ? self.onAir("first", "4217", end: slotEnd)
                : self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0)
        }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)

        scheduler.advance(by: 60.45)
        XCTAssertEqual(last.playKey, firstKey)
        tuner.programEnded(playKey: firstKey)
        // The file is over and the schedule still names it: replaying it
        // would start the program again.
        XCTAssertEqual(stub.calls.count, 3)
        guard case .unavailable(_, .between, _) = last else { return XCTFail("expected between, got \(last)") }

        scheduler.advance(by: 0.9)
        XCTAssertEqual(stub.calls.count, 3)
        scheduler.advance(by: 0.2)

        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 4)
        XCTAssertEqual(plays, 2)
    }

    func testAFileShorterThanItsSlotShowsNothingPlayingUntilTheSlotEnds() throws {
        let slotEnd = t0.addingTimeInterval(60)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let firstKey = try XCTUnwrap(last.playKey)

        scheduler.advance(by: 20)
        tuner.programEnded(playKey: firstKey)
        guard case .unavailable(_, .between, _) = last else { return XCTFail("expected between, got \(last)") }
        // Nothing is asked: the slot's end is already known.
        XCTAssertEqual(stub.calls.count, 1)

        scheduler.advance(by: 41)

        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 2)
    }

    func testThirtyBoundariesTakeOneTuneAndOneNewPlayEachWhateverTheOrder() throws {
        let slot: TimeInterval = 10
        let stub = LiveTVTuneStub([{
            let index = Int(self.scheduler.now.timeIntervalSince(self.t0) / slot)
            return self.onAir(
                "p\(index)", String(5000 + index),
                end: self.t0.addingTimeInterval(Double(index + 1) * slot), position: 0
            )
        }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        scheduler.advance(by: 1)

        // Each pass starts one second into a slot and ends one second into the next.
        for boundary in 1...30 {
            let endingKey = try XCTUnwrap(last.playKey)
            // When the outgoing file ends, measured from the end of its slot:
            // before it, after it but before the tune, and after the tune's answer.
            let fileEndsAt = [-0.3, 0.1, 0.5][boundary % 3]
            scheduler.advance(by: slot - 1 + fileEndsAt)
            tuner.programEnded(playKey: endingKey)
            scheduler.advance(by: 1 - fileEndsAt)

            XCTAssertEqual(fileId(last), 5000 + boundary, "boundary \(boundary)")
        }

        XCTAssertEqual(plays, 31)
        XCTAssertEqual(stub.calls.count, 31)
        XCTAssertFalse(sawUnavailable)
    }

    // MARK: One channel

    func testAsksNothingBeforeTheSlotIsOver() {
        let stub = LiveTVTuneStub([{ self.onAir("first", "4217", end: self.t0.addingTimeInterval(60)) }])
        let tuner = tuner(stub)

        tuner.start(channelId: "ch")
        scheduler.advance(by: 59)

        XCTAssertEqual(stub.calls.count, 1)
    }

    func testTheAnswerForTheChannelBeforeIsDropped() {
        let end = t0.addingTimeInterval(1800)
        let stub = LiveTVTuneStub([{ nil }, { self.onAir("on-b", "4300", end: end) }])
        let tuner = tuner(stub)

        tuner.start(channelId: "a")
        tuner.start(channelId: "b")
        stub.settle(with: onAir("on-a", "4200", end: end))

        XCTAssertEqual(last.channelId, "b")
        XCTAssertEqual(fileId(last), 4300)
        XCTAssertFalse(states.contains { $0.channelId == "a" && $0.onAir != nil })
    }

    func testSaysNothingAfterItWasStopped() {
        let stub = LiveTVTuneStub([{ nil }])
        let tuner = tuner(stub)

        tuner.start(channelId: "ch")
        tuner.stop()
        stub.settle(with: onAir("late", "4217", end: t0.addingTimeInterval(1800)))
        scheduler.advance(by: 600)

        XCTAssertEqual(states, [.tuning(channelId: "ch")])
    }

    func testAnUnavailableChannelWaitsAsLongAsTheServerSaidThenTunesAgain() {
        let stub = LiveTVTuneStub([
            { self.unavailable(45) },
            { self.onAir("back", "4217", end: self.scheduler.now.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)

        tuner.start(channelId: "ch")
        guard case .unavailable(_, .noProgram, _) = last else { return XCTFail("expected unavailable, got \(last)") }

        scheduler.advance(by: 44)
        XCTAssertEqual(stub.calls.count, 1)
        scheduler.advance(by: 1.5)
        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(fileId(last), 4217)
    }

    func testNotFoundDiscardsBothQueuedAndScheduledRetunes() {
        for delay in [0.0, 1.0] {
            let stub = LiveTVTuneStub([{ nil }])
            let tuner = tuner(stub)
            tuner.start(channelId: "gone")
            tuner.scheduleMayHaveChanged(lineupChanged: true)
            scheduler.advance(by: delay)
            stub.settle(with: .failure(LiveTVFixtures.notFound))
            scheduler.advance(by: 60)
            XCTAssertEqual(stub.calls, ["gone"])
            XCTAssertEqual(last, .notFound(channelId: "gone"))
        }
    }

    func testAChannelOutsideTheLineupIsReportedAndNotAskedAgain() {
        let stub = LiveTVTuneStub([{ .failure(LiveTVFixtures.notFound) }])
        let tuner = tuner(stub)

        tuner.start(channelId: "gone")
        XCTAssertEqual(last, .notFound(channelId: "gone"))

        tuner.verify()
        tuner.scheduleMayHaveChanged(lineupChanged: true)
        scheduler.advance(by: 600)
        XCTAssertEqual(stub.calls.count, 1)
    }

    func testAFailedCheckLeavesTheStreamAloneAndAsksAgain() {
        var fail = false
        let stub = LiveTVTuneStub([{
            fail ? .failure(LiveTVFixtures.unreachable)
                : self.onAir("same", "4217", end: self.t0.addingTimeInterval(1800))
        }])
        let tuner = tuner(stub)

        tuner.start(channelId: "ch")
        fail = true
        tuner.verify()
        fail = false
        scheduler.advance(by: 2.5)

        XCTAssertEqual(stub.calls.count, 3)
        XCTAssertFalse(states.contains { if case .error = $0 { return true } else { return false } })
        XCTAssertEqual(plays, 1)
    }

    func testAFirstTuneThatFailsSaysUnreachableAndKeepsTryingMoreSlowly() {
        var fail = true
        let stub = LiveTVTuneStub([{
            fail ? .failure(LiveTVFixtures.unreachable)
                : self.onAir("up", "4217", end: self.t0.addingTimeInterval(1800))
        }])
        let tuner = tuner(stub)

        tuner.start(channelId: "ch")
        guard case .error = last else { return XCTFail("expected error, got \(last)") }
        // Each failure waits longer than the one before.
        scheduler.advance(by: 2.1)
        XCTAssertEqual(stub.calls.count, 2)
        scheduler.advance(by: 4)
        XCTAssertEqual(stub.calls.count, 2)
        fail = false
        scheduler.advance(by: 1.1)

        XCTAssertEqual(fileId(last), 4217)
    }

    // MARK: While the viewer is away

    func testAPausedViewersPlayIsKeptWhileTheProgramIsStillOn() throws {
        let stub = LiveTVTuneStub([{ self.onAir("long", "4217", end: self.t0.addingTimeInterval(7200)) }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let key = try XCTUnwrap(last.playKey)

        // In the background timers run late or not at all; the clock moves on.
        scheduler.sleep(for: 600)
        tuner.verify()

        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(last.playKey, key)
        XCTAssertEqual(plays, 1)
    }

    func testComingBackMovesOnOnlyWhenTheProgramHasEnded() throws {
        let slotEnd = t0.addingTimeInterval(300)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 300) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        let key = try XCTUnwrap(last.playKey)

        scheduler.sleep(for: 600)
        tuner.verify()

        XCTAssertNotEqual(last.playKey, key)
        XCTAssertEqual(fileId(last), 4218)
        XCTAssertEqual(last.onAir?.startPositionSeconds, 300)
    }

    func testASlotThatEndedWhileTheDeviceSleptIsNoticedByTheWallClock() {
        let slotEnd = t0.addingTimeInterval(300)
        let stub = LiveTVTuneStub([
            { self.onAir("first", "4217", end: slotEnd) },
            { self.onAir("second", "4218", end: slotEnd.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")

        // Timers stand still while a device sleeps; the clock does not.
        scheduler.sleep(for: 1200)
        scheduler.advance(by: 30)

        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(fileId(last), 4218)
    }

    // MARK: Schedule events

    func testAScheduleChangeWhileAProgramPlaysAsksNothing() {
        let stub = LiveTVTuneStub([{ self.onAir("same", "4217", end: self.t0.addingTimeInterval(1800)) }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")

        for _ in 0..<20 {
            tuner.scheduleMayHaveChanged(lineupChanged: false)
            scheduler.advance(by: 1)
        }

        XCTAssertEqual(stub.calls.count, 1)
    }

    func testABurstOfLineupChangesTakesOneTuneAndKeepsThePlayItNames() {
        let stub = LiveTVTuneStub([{ self.onAir("same", "4217", end: self.t0.addingTimeInterval(1800)) }])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")

        for _ in 0..<5 { tuner.scheduleMayHaveChanged(lineupChanged: true) }
        scheduler.advance(by: 2)

        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(plays, 1)
    }

    func testAScheduleChangeWithNothingPlayingAsks() {
        let stub = LiveTVTuneStub([
            { self.unavailable(300) },
            { self.onAir("filled", "4217", end: self.t0.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")

        tuner.scheduleMayHaveChanged(lineupChanged: false)
        scheduler.advance(by: 2)

        XCTAssertEqual(stub.calls.count, 2)
        XCTAssertEqual(fileId(last), 4217)
    }

    func testATuneInFlightIsNeverCutShortAndIsFollowedByOneMore() {
        let stub = LiveTVTuneStub([
            { self.unavailable(300) },
            { nil },
            { self.onAir("filled", "4217", end: self.t0.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")
        tuner.verify()
        XCTAssertEqual(stub.calls.count, 2)

        // Events keep arriving while the tune is on its way.
        for _ in 0..<4 {
            tuner.scheduleMayHaveChanged(lineupChanged: true)
            tuner.verify()
            scheduler.advance(by: 1)
        }
        XCTAssertEqual(stub.calls.count, 2)

        stub.settle(with: unavailable(300))

        XCTAssertEqual(stub.calls.count, 3)
        XCTAssertEqual(fileId(last), 4217)
    }

    // MARK: The clocks

    func testASlotEndIsTimedByTheServersClockNotTheDevices() {
        // The device's clock runs five minutes ahead of the server's.
        let serverNow = t0.addingTimeInterval(-300)
        let slotEnd = serverNow.addingTimeInterval(60)
        let stub = LiveTVTuneStub([
            {
                .success(LiveTVTune(
                    status: "on_air", serverTime: serverNow, lineupRevision: "rev", fileId: "4217", mediaItemId: "item",
                    startPositionSeconds: 0, slotEndAt: slotEnd,
                    program: LiveTVFixtures.program("first", start: serverNow, end: slotEnd)
                ))
            },
            { self.onAir("second", "4218", end: self.scheduler.now.addingTimeInterval(1800), position: 0) },
        ])
        let tuner = tuner(stub)
        tuner.start(channelId: "ch")

        // By the device's clock the slot ended minutes ago; nothing is asked.
        scheduler.advance(by: 59)
        XCTAssertEqual(stub.calls.count, 1)
        scheduler.advance(by: 2)
        XCTAssertEqual(stub.calls.count, 2)
    }

    func testTheLivePositionIsTheTunedPositionPlusTheTimeSinceTheAnswer() throws {
        let tune = try XCTUnwrap(LiveTVOnAir(
            answer: LiveTVFixtures.onAir("p", fileId: "4217", slotEnd: t0.addingTimeInterval(3600), scheduler: scheduler),
            receivedAt: t0
        ))

        XCTAssertEqual(tune.livePosition(at: t0), 2045)
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(12.5)), 2057.5)
        // A clock that stepped back never puts the channel before its tune.
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(-30)), 2045)
    }

    /// Every version ends with the slot. The server starts them that way.
    func testTheLivePositionFollowsTheVersionThatPlays() throws {
        let versions = try HTTPClient.makeJSONDecoder().decode([FileVersion].self, from: Data("""
        [
          { "file_id": 4217, "duration": 5000 }, { "file_id": 2, "duration": 5100 },
          { "file_id": 3, "duration": 2900 }, { "file_id": 4 }
        ]
        """.utf8))
        var tune = try XCTUnwrap(LiveTVOnAir(
            answer: LiveTVFixtures.onAir("p", fileId: "4217", slotEnd: t0.addingTimeInterval(2955), scheduler: scheduler),
            receivedAt: t0
        ))
        tune.play(versions[1], of: versions, at: t0)
        XCTAssertEqual(tune.livePosition(at: t0), 2145, "A longer version joins further in")
        tune.play(versions[0], of: [versions[0]], at: t0)
        XCTAssertEqual(tune.livePosition(at: t0), 2045, "Also when the longer one is gone from the title")

        // 2100 seconds shorter, so not due for another 55: it starts at once
        // and the channel stays ahead with it, also when its stream reloads.
        tune.play(versions[2], of: versions, at: t0)
        XCTAssertEqual(tune.livePosition(at: t0), 0)
        tune.play(versions[2], of: versions, at: t0.addingTimeInterval(100))
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(100)), 100)
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(-30)), 0)
        // The server moves the place by the difference in length, so the
        // channel stays ahead in the next version too.
        tune.play(versions[0], of: versions, at: t0.addingTimeInterval(100))
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(100)), 2200)
        tune.play(versions[3], of: versions, at: t0.addingTimeInterval(100))
        XCTAssertEqual(tune.livePosition(at: t0.addingTimeInterval(100)), 2200, "Without its length nothing is known to differ")
    }
}

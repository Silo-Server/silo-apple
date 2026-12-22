@testable import Silo
import XCTest

/// A follower against a leader, on a clock the test turns by hand.
final class SiloRemoteTimingTests: XCTestCase {
    /// A player that starts when it is told to, off by `lateness`, and takes
    /// `load` seconds for every seek.
    private struct Player {
        var position: Double
        /// Nil while parked.
        var offset: Double?
        var readyAt = 0.0
        var startsAt: Double?
        var rate = 1.0
        var load = 0.5
        var lateness = 0.0
        var buffered = 30.0
        /// Can start no other frame than the one it is parked on.
        var isFixed = false
        var starts: [Double] = []
        var parks: [Double] = []
        var rates: [Double] = []

        func at(_ now: Double) -> Double { offset.map { now + $0 } ?? position }
    }

    private let start = 1_000.0

    /// Runs `player` for `seconds` against a leader at `line`, a step every
    /// 60 ms and a report every 240 ms. Returns how far behind it ends up.
    private func follow(_ player: inout Player, _ following: inout SiloRemoteFollowing, line: Double = 0, seconds: Double,
                        from: Double? = nil, duration: Double = 5_000, phone: Bool = false,
                        leader: ((Double) -> Double)? = nil) -> Double {
        var now = from ?? start, reports = SiloRemoteLine(), nextReport = now, sent = 0
        let leader = leader ?? { $0 + line }
        let end = now + seconds
        while now < end {
            if let when = player.startsAt, now >= when {
                player.offset = player.position - when - player.lateness
                player.startsAt = nil
            }
            if now >= nextReport {
                // No two reports are quite the same.
                sent += 1
                reports.add(leader(now) - now + (sent.isMultiple(of: 2) ? 0.0001 : 0), at: now)
                nextReport += 0.24
            }
            let position = player.at(now)
            var screen = SiloRemoteFollowing.Screen(
                position: position, isRolling: player.offset != nil, isReady: now >= player.readyAt,
                onHand: position - 1...position + player.buffered, rate: player.rate)
            if player.isFixed {
                screen.isFixed = true
                screen.onHand = position - 0.002...position + 0.002
                screen.lead = 0.33
            }
            switch following.step(line: reports, screen: screen, duration: duration, correctsByRate: phone, at: now) {
            case .wait: break
            case .start(let position, let when):
                let notice = screen.isRolling ? SiloRemoteFollowing.rollingLead : screen.lead
                XCTAssertGreaterThanOrEqual(when, now + notice - 0.001, "a start needs its notice")
                XCTAssertGreaterThanOrEqual(position, screen.position, "a player does not go back without a seek")
                player.position = position
                player.offset = nil
                player.rate = 1
                player.startsAt = when
                player.starts.append(position)
            case .park(let position):
                player.position = position
                player.offset = nil
                player.readyAt = now + player.load
                player.parks.append(position)
            case .rate(let rate):
                player.rate = rate
                player.rates.append(rate)
            }
            now += 0.06
            if let offset = player.offset { player.offset = offset + (player.rate - 1) * 0.06 }
        }
        return leader(now) - player.at(now)
    }

    func testItStartsOnceTheLeaderPlaysNotWhileItStillLands() {
        // The leader says 100 until its picture moves, 1.3 seconds later.
        var player = Player(position: 100.7), following = SiloRemoteFollowing()
        following.cued()
        let start = start
        let drift = follow(&player, &following, seconds: 10) { 100 + max(0, $0 - start - 1.3) }
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertEqual(player.starts.count, 1, "an early start needs a visible stop to put right")
        XCTAssertEqual(player.parks, [])
    }

    /// Telling a leader that plays from one that loads takes two reports. A
    /// screen that parked for a group seek must be in time for its frame,
    /// however those fall.
    func testAScreenIsInTimeForItsFrameAfterAGroupSeek() {
        for delay in stride(from: 1.0, to: 1.24, by: 0.04) {
            let frame = 100 + SiloRemoteFollowing.groupMargin(isFixed: false)
            var player = Player(position: frame), following = SiloRemoteFollowing()
            following.cued()
            let start = start
            let drift = follow(&player, &following, seconds: 4) { 100 + max(0, $0 - start - delay) }
            XCTAssertEqual(player.starts, [frame], "\(delay)")
            XCTAssertEqual(drift, 0, accuracy: 0.001)
        }
    }

    func testAJoiningScreenStartsItsFrameAsTheLeaderReachesIt() {
        var player = Player(position: 105), following = SiloRemoteFollowing()
        following.cued()
        // The leader is at 100 and gets to 105 in five seconds.
        let drift = follow(&player, &following, line: 100 - start, seconds: 20)
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertEqual(player.starts, [105], "started once, on the frame it showed")
        XCTAssertEqual(player.parks, [])
        XCTAssertTrue(following.isSettled)
    }

    func testAScreenThatLoadedTooLateStartsFurtherAlongInsteadOfSeekingAgain() {
        var player = Player(position: 100), following = SiloRemoteFollowing()
        following.cued()
        let drift = follow(&player, &following, line: 104 - start, seconds: 10)
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertEqual(player.starts.count, 1)
        XCTAssertEqual(player.parks, [])
    }

    func testWithoutTheMediaItParksWhereItsLastSeekSaysItWillBeWaiting() {
        var player = Player(position: 100, load: 4, buffered: 1), following = SiloRemoteFollowing()
        following.cued()
        let drift = follow(&player, &following, line: 110 - start, seconds: 40)
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(player.parks.count, 2, "one to learn how long it takes")
        // Never past the end, where the title would finish here first.
        player = Player(position: 100, buffered: 1)
        following.cued()
        _ = follow(&player, &following, line: 596 - start, seconds: 2, duration: 600)
        XCTAssertEqual(player.parks.first.map { $0 <= 599 }, true)
        // Too late to be in step for. It plays the end it has.
        player = Player(position: 595)
        following = SiloRemoteFollowing()
        following.cued()
        _ = follow(&player, &following, line: 599 - start, seconds: 1, duration: 600)
        XCTAssertEqual(player.starts, [595])
    }

    func testItWaitsForMediaThatIsAboutToArriveInsteadOfSeekingPastIt() {
        // Ten seconds behind with one loaded, and five more every second.
        var following = SiloRemoteFollowing(), now = start, step = SiloRemoteFollowing.Step.wait, line = SiloRemoteLine()
        following.cued()
        for now in [start - 1, start] { line.add(110 - start, at: now) }
        while step == .wait, now < start + 10 {
            now += 0.06
            let screen = SiloRemoteFollowing.Screen(position: 100, isRolling: false, isReady: true,
                                                    onHand: 99...101 + 5 * (now - start))
            step = following.step(line: line, screen: screen, duration: 5_000, correctsByRate: false, at: now)
        }
        guard case .start(let position, let when) = step else { return XCTFail("sought instead: \(step)") }
        XCTAssertEqual(position, 110 - start + when, accuracy: 0.001)
        XCTAssertLessThan(now, start + 4)
    }

    func testATVPutsDriftRightOnceAndThenLeavesItAloneForAWhile() {
        // Within a frame or so there is nothing to gain.
        var player = Player(position: 0, offset: 100 - start), following = SiloRemoteFollowing()
        _ = follow(&player, &following, line: 100.03 - start, seconds: 30)
        XCTAssertEqual(player.starts, [])
        for ahead in [0.3, -0.3, 1.5, -1.5] {
            player = Player(position: 0, offset: 100 + ahead - start)
            following = SiloRemoteFollowing()
            XCTAssertEqual(follow(&player, &following, line: 100 - start, seconds: 30), 0, accuracy: 0.001)
            XCTAssertEqual(player.starts.count, 1)
            XCTAssertEqual(player.parks, [])
        }
        // One that always lands late must not stop over and over.
        player = Player(position: 0, offset: 100 - start, lateness: 0.2)
        following = SiloRemoteFollowing()
        _ = follow(&player, &following, line: 101 - start, seconds: 600)
        XCTAssertLessThanOrEqual(player.starts.count, 4)
    }

    func testAFreshStartGetsOneFinerCorrectionOnceReportsHaveSettled() {
        // It starts 30 ms off, which would not be worth a stop later on.
        var player = Player(position: 105, lateness: 0.03), following = SiloRemoteFollowing()
        following.cued()
        _ = follow(&player, &following, line: 100 - start, seconds: 5.5)
        XCTAssertEqual(player.starts.count, 1)
        player.lateness = 0
        let drift = follow(&player, &following, line: 100 - start, seconds: 40, from: start + 5.5)
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertEqual(player.starts.count, 2)
    }

    func testAPhoneClosesSmallDriftBySpeedAndStopsForMore() {
        for behind in [0.1, -0.1] {
            var player = Player(position: 0, offset: 100 - start), following = SiloRemoteFollowing()
            XCTAssertEqual(follow(&player, &following, line: 100 + behind - start, seconds: 30, phone: true), 0, accuracy: 0.02)
            XCTAssertEqual(player.starts, [])
            XCTAssertEqual(player.rate, 1, "back to normal speed")
        }
        var player = Player(position: 0, offset: 100 - start), following = SiloRemoteFollowing()
        XCTAssertEqual(follow(&player, &following, line: 102 - start, seconds: 10, phone: true), 0, accuracy: 0.02)
        XCTAssertEqual(player.starts.count, 1)
    }

    func testAPhoneDoesNotChaseALeaderThatStillWaitsForItsOwnStart() {
        var player = Player(position: 100, offset: 100 - start), following = SiloRemoteFollowing()
        // It stands on the frame that is due in 0.7 s, and says that it plays.
        let drift = follow(&player, &following, seconds: 5, phone: true, leader: { [start] in 100 + max(0.7, $0 - start) })
        XCTAssertEqual(drift, 0, accuracy: 0.001)
        XCTAssertEqual(player.rates, [])
        XCTAssertEqual(player.starts, [])
    }

    func testANudgeCutShortBySomethingElseStartsOver() {
        var player = Player(position: 0, offset: 100 - start), following = SiloRemoteFollowing()
        _ = follow(&player, &following, line: 100.3 - start, seconds: 1, phone: true)
        XCTAssertGreaterThan(player.rate, 1)
        // A Pause, a seek or a new leader puts the speed back to normal.
        player.rate = 1
        XCTAssertEqual(follow(&player, &following, line: 100.3 - start, seconds: 30, from: start + 1, phone: true), 0, accuracy: 0.02)
        XCTAssertEqual(player.starts, [])
    }

    func testAHoldNeedsItsLeaderAndNeverLasts() {
        var hold = SiloRemoteHold(at: 100)
        XCTAssertFalse(hold.isOver(at: 100.9))
        XCTAssertTrue(hold.isOver(at: 101.1), "nobody asked for it again")
        for now in stride(from: 100.0, through: 111.5, by: 0.5) { hold.renew(at: now) }
        XCTAssertFalse(hold.isOver(at: 111.9))
        hold.renew(at: 112.5)
        XCTAssertTrue(hold.isOver(at: 112.5), "the leader takes too long")
    }

    /// The engine's own renderer. Every correction costs it a seek.
    func testAHoldDoesNotRunOutWhileItsOwnScreenLoads() {
        var hold = SiloRemoteHold(at: 0)
        for now in stride(from: 0.0, through: 10, by: 0.5) { hold.renew(at: now, isLoading: true) }
        for now in stride(from: 10.5, through: 21.5, by: 0.5) { hold.renew(at: now) }
        XCTAssertFalse(hold.isOver(at: 21.5))
        hold.renew(at: 22.5)
        XCTAssertTrue(hold.isOver(at: 22.5), "the leader has its time from then on")
    }

    func testAHoldEndsWhenItsOwnSeekNeverLands() {
        var hold = SiloRemoteHold(at: 0)
        for now in stride(from: 0.0, through: 24.5, by: 0.5) { hold.renew(at: now, isLoading: true) }
        XCTAssertFalse(hold.isOver(at: 24.9))
        hold.renew(at: 25.5, isLoading: true)
        XCTAssertTrue(hold.isOver(at: 25.5))
    }

    func testAScreenThatOnlyStartsItsParkedFrameGetsThereAndStaysThere() {
        for (lateness, seeks) in [(0, 1), (0.03, 1), (0.08, 3)] {
            // It stopped where the leader was a moment ago.
            var player = Player(position: 100, load: 0.65, lateness: lateness, isFixed: true), following = SiloRemoteFollowing()
            following.cued()
            let drift = follow(&player, &following, line: 100.4 - start, seconds: 600)
            XCTAssertEqual(drift, lateness, accuracy: 0.001)
            XCTAssertLessThanOrEqual(player.parks.count, seeks)
            XCTAssertEqual(player.starts.count, player.parks.count, "each one ends in a start")
        }
    }

    func testTheFastestTripsTellTheServersClockEvenMinutesLater() {
        var clock = SiloRemoteClock()
        XCTAssertFalse(clock.isKnown)
        // Idle: 20 ms each way. The server is 5 s ahead.
        for i in 0..<3 { clock.record(sent: Double(i), server: Double(i) + 5.02, received: Double(i) + 0.04) }
        XCTAssertEqual(clock.offset, 5, accuracy: 0.0001)
        // Loading video, answers take five times as long to arrive.
        for i in 10..<100 { clock.record(sent: Double(i), server: Double(i) + 5.02, received: Double(i) + 0.12) }
        XCTAssertEqual(clock.offset, 5, accuracy: 0.0001)
        // Another server answers now, an hour behind.
        clock.record(sent: 100, server: -3_494.98, received: 100.04)
        XCTAssertEqual(clock.offset, -3_595, accuracy: 0.0001)
    }

    func testASlowConnectionIsNotAskedForTheTimeAgainAndAgain() {
        var clock = SiloRemoteClock()
        XCTAssertTrue(clock.isStale(at: 0))
        clock.record(sent: 0, server: 7, received: 8)
        XCTAssertFalse(clock.isStale(at: 9))
        XCTAssertFalse(clock.isKnown, "too slow to tell")
        clock.record(sent: 10, server: 16, received: 12)
        XCTAssertEqual(clock.offset, 5, accuracy: 0.0001)
        XCTAssertTrue(clock.isStale(at: 133))
    }

    func testTheNewestReportIsTheLineAndAMovingOneIsNotSteady() {
        var line = SiloRemoteLine()
        XCTAssertFalse(line.isSteady)
        // The first came just before the leader's picture moved.
        for (offset, now) in [(9.96, 1), (10, 1.2), (10, 1.4)] { line.add(offset, at: now) }
        XCTAssertEqual(line.offset, 10)
        XCTAssertTrue(line.isSteady)
        // It stalled for a second.
        line.add(9, at: 2)
        XCTAssertEqual(line.offset, 9)
        XCTAssertFalse(line.isSteady, "silence does not make it so")
        line.add(9.0003, at: 2.1)
        XCTAssertFalse(line.isSteady, "too close to tell")
        line.add(9.0001, at: 2.3)
        XCTAssertTrue(line.isSteady)
    }

    /// The server moves the last report on until the next one arrives, as if
    /// the screen played. One that is loading has not said anything new.
    func testALateReportDoesNotLookLikeALeaderThatPlays() {
        var line = SiloRemoteLine()
        for i in 0..<5 { line.add(700 - Double(i) * 0.3, at: Double(i) * 0.3) }
        for now in [1.4, 1.6, 1.8, 2.0] { line.add(698.8, at: now) }
        XCTAssertFalse(line.isSteady, "the same report for 0.8 seconds")
        line.add(698, at: 2.1)
        line.add(698.0004, at: 2.4)
        XCTAssertTrue(line.isSteady, "two reports that agree")
        // A leader that plays along has no reason to say more.
        line.reset()
        for now in [3.0, 3.6, 4.1] { line.add(700, at: now) }
        XCTAssertTrue(line.isSteady)
    }

    func testALeaderWithAnUnsteadyClockStillPlays() {
        var line = SiloRemoteLine()
        for i in 0..<10 { line.add(i.isMultiple(of: 2) ? 10 : 9.92, at: Double(i) * 0.25) }
        XCTAssertFalse(line.add(10, at: 2.5), "nothing to ask about")
        XCTAssertTrue(line.isSteady)
        // One that loads never gets ahead of an earlier report.
        for i in 0..<10 {
            line.add(10 - Double(i) * 0.25, at: 3 + Double(i) * 0.25)
            XCTAssertEqual(line.isSteady, i == 0)
        }
        // Too far ahead for a clock: it was sent somewhere else.
        line.add(12, at: 6)
        XCTAssertFalse(line.isSteady)
    }

    /// Followers see when a report arrives, not when it was read.
    func testALoadingLeaderCannotLookLikeOneThatPlaysByReportingTwiceInARow() {
        var samples = SiloRemoteSamples(), line = SiloRemoteLine()
        func report(_ position: Double, at: Int64) -> Double {
            let told = samples.next(.init(position: position, at: at, isPlaying: true))
            return told.position - Double(told.at) / 1_000
        }
        // It stands on the frame it was sent to, and says so 8 ms apart.
        line.add(report(700, at: 50_000), at: 50)
        line.add(report(700, at: 50_008), at: 50.3)
        XCTAssertFalse(line.isSteady)
        // It got there and plays. That is news at once, and holds from the next report.
        line.add(report(700, at: 50_900), at: 50.9)
        line.add(report(700.15, at: 51_050), at: 51.05)
        XCTAssertFalse(line.isSteady)
        line.add(report(700.2503, at: 51_150), at: 51.15)
        XCTAssertTrue(line.isSteady)
    }

    /// Until a leader answers a seek, the server shows where it sent it.
    func testWhereALeaderWasSentIsNoReport() throws {
        let seek = try HTTPClient.makeJSONDecoder().decode(SiloRemoteCommand.self, from: Data("""
        {"id":"s","operation_id":"o","action":"seek","position":700,"execute_at_ms":50000}
        """.utf8))
        XCTAssertEqual(seek.line, 650)
        var line = SiloRemoteLine()
        line.reset(planned: seek.line)
        // Shown a little early once, and then as planned.
        for (offset, now) in [(650.004, 50), (650, 50.25)] { line.add(offset, at: now) }
        // It stood there at 50.03, and that took a while to arrive.
        XCTAssertTrue(line.add(649.97, at: 50.4), "its first word")
        XCTAssertFalse(line.isSteady)
        line.add(649.7, at: 50.7)
        XCTAssertFalse(line.isSteady, "it still loads")
        // Once it plays, one more report is enough, as after any other move.
        line.add(649.2, at: 50.9)
        line.add(649.2004, at: 51.1)
        XCTAssertTrue(line.isSteady)
    }

    func testATVIsCalledWhatItsOwnerCallsIt() {
        XCTAssertEqual(SiloRemoteRoomName.resolve(device: "Apple TV", stored: "Bedroom"), "Bedroom")
        XCTAssertEqual(SiloRemoteRoomName.resolve(device: "Apple TV", stored: nil), "Apple TV")
        XCTAssertEqual(SiloRemoteRoomName.resolve(device: "iPhone", stored: "Bedroom"), "iPhone")
        // Advertising again before the last one is gone.
        XCTAssertEqual(SiloRemoteRoomName.keep("Bedroom", registered: "Bedroom (2)"), "Bedroom")
        XCTAssertEqual(SiloRemoteRoomName.keep("Bedroom", registered: "Den"), "Den")
        XCTAssertEqual(SiloRemoteRoomName.keep(nil, registered: "Den (2)"), "Den (2)")
        XCTAssertEqual(SiloRemoteRoomName.keep("Den", registered: " "), "Den")
    }
}

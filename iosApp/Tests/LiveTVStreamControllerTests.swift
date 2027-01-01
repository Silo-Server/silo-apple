#if os(iOS) || os(tvOS)
import XCTest
@testable import Silo

/// A server with one stream per session, as the controller sees it. A test
/// takes it offline, holds an answer or ends a session.
@MainActor
private final class LiveServerStub {
    var offline = false
    var refusals: [String: Error] = [:]
    /// Channels whose start, and sessions whose read, waits until the test answers it.
    var slow: Set<String> = []
    /// Channels whose start is answered `starting`, until the test opens or refuses them.
    var opening: Set<String> = []
    var refusal: LiveTVStreamSession.Refusal?
    /// How many of the next starts make a session whose answer never arrives.
    var lostAnswers = 0
    private(set) var starts: [(channel: String, replacing: String?, attempt: String)] = []
    private(set) var stopped: [String] = []
    var released: [String] = []
    private(set) var reads = 0
    private(set) var beats: [String: Int] = [:]
    private(set) var lastBeat: LiveTVHeartbeat?
    var reportsStalls = true
    /// Whether the device takes HEVC. Each start notes what it asked for.
    var takesHEVC = false
    private(set) var askedForHEVC: [Bool] = []
    /// Whether device and server know the channel's own stream.
    var takesDirect = false
    private(set) var askedForDirect: [Bool] = []
    var refusesDirect: Error?
    var refusesHEVC: Error?
    var refusesRelease: Error?
    /// An AirPlay receiver has the sound.
    var isOnReceiver = false
    /// Refuses a start that does not ask for HEVC.
    var refusesH264: Error?
    private var ended: [String: String] = [:]
    private var live: [String: String] = [:]
    private var direct: Set<String> = []
    private var replaces: [String: String] = [:]
    private var attempts: [String: String] = [:]
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    var running: Set<String> { Set(live.keys).subtracting(ended.keys).subtracting(stopped) }

    func end(_ id: String, _ reason: String) { ended[id] = reason }
    /// Answers the oldest request that waits, or the newest.
    func answer(_ asked: String, newest: Bool = false) {
        guard var requests = waiting[asked], !requests.isEmpty else { return }
        let request = newest ? requests.removeLast() : requests.removeFirst()
        waiting[asked] = requests
        request.resume()
    }

    private func waitIfSlow(_ asked: String) async {
        if slow.contains(asked) { await withCheckedContinuation { waiting[asked, default: []].append($0) } }
    }

    private func session(_ id: String) throws -> LiveTVStreamSession {
        if offline { throw HTTPError.network(underlying: URLError(.notConnectedToInternet)) }
        guard let channel = live[id] else { throw LiveTVFixtures.notFound }
        var state = ended[id] == nil ? "ready" : "ended"
        if state == "ready", opening.contains(channel) { state = refusal == nil ? "starting" : "ended" }
        if state == "ready", let old = replaces.removeValue(forKey: id) { ended[old] = ended[old] ?? "replaced" }
        return LiveTVStreamSession(
            id: id, channelId: channel, state: state, heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 300,
            masterUrl: direct.contains(id) ? "" : "/api/v2/tv/live/s/\(id)/master.m3u8",
            delivery: direct.contains(id) ? "direct" : "hls",
            streamUrl: direct.contains(id) ? "/api/v2/tv/live/s/\(id)/stream.ts" : nil, endReason: ended[id] ?? (refusal == nil ? nil : "ingest_ended"),
            refusal: opening.contains(channel) ? refusal : nil
        )
    }

    var service: LiveTVStreamService {
        LiveTVStreamService(server: "https://example.org", start: { @MainActor channel, replacing, attempt, forms in
            self.starts.append((channel, replacing, attempt))
            self.askedForHEVC.append(forms.hevc != nil)
            self.askedForDirect.append(forms.direct != nil)
            let id = self.attempts[attempt] ?? "s\(self.starts.count)"
            await self.waitIfSlow(channel)
            if self.offline { throw HTTPError.network(underlying: URLError(.notConnectedToInternet)) }
            if let refusal = self.refusals[channel] { throw refusal }
            if forms.direct != nil, let refusesDirect = self.refusesDirect { throw refusesDirect }
            if forms.hevc != nil, let refusesHEVC = self.refusesHEVC { throw refusesHEVC }
            if forms == LiveTVForms(), let refusesH264 = self.refusesH264 { throw refusesH264 }
            self.replaces[id] = replacing
            self.live[id] = channel
            if forms.direct != nil { self.direct.insert(id) }
            self.attempts[attempt] = id
            if self.lostAnswers > 0 {
                self.lostAnswers -= 1
                throw HTTPError.network(underlying: URLError(.networkConnectionLost))
            }
            return try self.session(id)
        }, read: { @MainActor id in
            self.reads += 1
            await self.waitIfSlow(id)
            return try self.session(id)
        }, heartbeat: { @MainActor id, beat in
            self.beats[id, default: 0] += 1
            self.lastBeat = beat
            let session = try self.session(id)
            if session.state == "ended" { throw LiveTVFixtures.problem("tv_session_ended", status: 410) }
            return session
        }, stop: { @MainActor id in
            await self.waitIfSlow("stop \(id)")
            self.stopped.append(id)
        }, release: { @MainActor id in
            self.released.append(id)
            if let refusesRelease = self.refusesRelease { throw refusesRelease }
            self.stopped.append(id)
        }, reportsStalls: { self.reportsStalls }, forms: { lastResort in
            LiveTVForms(hevc: self.takesHEVC ? LiveTVHEVC(maxWidth: 3840, maxHeight: 2160) : nil,
                        direct: self.takesDirect && (lastResort || !self.isOnReceiver) ? LiveTVDirect(videoCodecs: ["h264", "hevc"]) : nil)
        })
    }
}

@MainActor
final class LiveTVStreamControllerTests: XCTestCase {
    private let clock = LiveTVManualScheduler()
    private let server = LiveServerStub()
    private var notices: [LiveTVMessage] = []
    private lazy var controller: LiveTVStreamController = {
        let service = server.service
        let controller = LiveTVStreamController(scheduler: clock) { service }
        controller.onRefusedChange = { [weak self] in self?.notices.append($0) }
        return controller
    }()

    private func channel(_ id: String) -> LiveTVChannel {
        var channel = LiveTVChannel(id: id, name: id)
        channel.mode = "live"
        return channel
    }

    private var load: Int? {
        if case .ready(let load) = controller.state { return load.number }
        return nil
    }

    /// Lets answered requests reach the controller.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Moves the clock a second at a time, so each answer lands before the next timer.
    private func pass(_ seconds: Int) async {
        for _ in 0..<seconds {
            clock.advance(by: 1)
            await settle()
        }
    }

    private func play(_ id: String) async {
        controller.watch(channel(id))
        await pass(1)
        XCTAssertNotNil(load)
        controller.pictureIsMoving()
    }

    func testHEVCWithoutAPictureIsAskedForAsH264() async {
        server.takesHEVC = true
        controller.watch(channel("uhd"))
        await pass(1)
        XCTAssertEqual(server.askedForHEVC, [true])
        controller.pictureStopped(failed: true)
        await pass(1)
        XCTAssertEqual(server.askedForHEVC, [true, false])
        XCTAssertEqual(server.starts.last?.replacing, "s1", "It keeps its place")
        XCTAssertEqual(server.running, ["s2"])
        XCTAssertEqual(load, 2)
        controller.pictureIsMoving()
        // The channel stays in this form until the viewer picks it again.
        server.end("s2", "expired")
        await pass(20)
        XCTAssertEqual(server.askedForHEVC, [true, false, false])
        controller.leave()
        controller.watch(channel("uhd"))
        await pass(1)
        XCTAssertEqual(server.askedForHEVC.last, true)
    }

    func testHEVCIsTriedOnceMoreWhereTheServerDoesNotConvert() async {
        server.takesHEVC = true
        controller.watch(channel("uhd"))
        await pass(1)
        server.refusesH264 = LiveTVFixtures.problem("tv_unsupported_source", status: 422)
        controller.pictureStopped(failed: true)
        await pass(1)
        XCTAssertEqual(server.askedForHEVC, [true, false, true])
        controller.pictureStopped(failed: true)
        await pass(1)
        XCTAssertEqual(server.askedForHEVC, [true, false, true, false])
        XCTAssertEqual(controller.state, .stopped(.unsupported))
    }

    func testHEVCThatWasWatchedIsNotGivenUpForAStreamThatBreaks() async {
        server.takesHEVC = true
        await play("uhd")
        for load in 2...3 {
            controller.pictureStopped(failed: true)
            await pass(3)
            XCTAssertEqual(self.load, load)
        }
        XCTAssertEqual(server.askedForHEVC, [true])
    }

    func testTheChannelsOwnStreamIsPlayedAndLeftOutWithoutAPicture() async throws {
        server.takesDirect = true
        server.takesHEVC = true
        controller.watch(channel("news"))
        await pass(1)
        guard case .ready(let first) = controller.state else { return XCTFail("not ready") }
        XCTAssertTrue(first.isDirect)
        XCTAssertEqual(first.url.absoluteString, "https://example.org/api/v2/tv/live/s/s1/stream.ts")
        // No picture and no word of it either.
        await pass(Int(LiveTVStreamController.directPictureLimit))
        XCTAssertEqual(server.askedForDirect, [true, false])
        XCTAssertEqual(server.askedForHEVC, [true, true], "HEVC in a playlist may still do")
        XCTAssertEqual(server.starts.last?.replacing, "s1", "It keeps its place")
        guard case .ready(let second) = controller.state else { return XCTFail("not ready") }
        XCTAssertFalse(second.isDirect)
        XCTAssertEqual(second.url.lastPathComponent, "master.m3u8")
        controller.pictureStopped(failed: true)
        await pass(1)
        XCTAssertEqual(server.askedForHEVC, [true, true, false])
        controller.leave()
        controller.watch(channel("news"))
        await pass(1)
        XCTAssertEqual(server.askedForDirect.last, true)
    }

    func testABreakOfTheChannelsOwnStreamIsMendedUntilItKeepsBreaking() async {
        server.takesDirect = true
        await play("news")
        // Now and then is what sources do.
        for _ in 0..<4 {
            controller.pictureStopped(failed: false)
            await pass(15)
            controller.pictureIsMoving()
            clock.advance(by: 60)
        }
        XCTAssertEqual(server.askedForDirect, [true])
        clock.advance(by: 60)
        // It freezes again and again, without a failure.
        for _ in 0..<3 {
            XCTAssertEqual(server.askedForDirect, [true])
            controller.pictureStopped(failed: false)
            await pass(15)
            controller.pictureIsMoving()
        }
        XCTAssertEqual(server.askedForDirect, [true, false])
    }

    func testAStreamThatWasNotReachedIsOpenedAgain() async {
        server.takesDirect = true
        controller.watch(channel("news"))
        await pass(1)
        controller.pictureStopped(failed: true, notReached: true)
        await pass(3)
        XCTAssertEqual(server.askedForDirect, [true])
        XCTAssertEqual(load, 2)
    }

    /// The source gets its moment between two streams while the app waits for
    /// the next press.
    func testADirectChannelIsLetGoAsSoonAsTheViewerLeavesIt() async {
        server.takesDirect = true
        await play("news")
        controller.watch(channel("sport"))
        await settle()
        XCTAssertEqual(server.released, ["s1"])
        XCTAssertEqual(server.starts.count, 1, "The app still waits for the next press")
        controller.watch(channel("film"))
        await pass(1)
        XCTAssertEqual(server.released, ["s1"])
        XCTAssertEqual(server.starts.map(\.channel), ["news", "film"])
        XCTAssertEqual(server.starts.last?.replacing, "s1", "The release may come second")
        XCTAssertEqual(server.running, ["s2"])
    }

    func testAPlaylistChannelIsKeptUntilTheNextOneIsReady() async {
        await play("news")
        controller.watch(channel("sport"))
        await settle()
        XCTAssertEqual(server.released, [])
        XCTAssertEqual(server.stopped, [])
    }

    func testAnOlderServerIsAskedAgainWithoutTheDirectForm() async {
        server.takesDirect = true
        server.refusesDirect = LiveTVFixtures.problem("validation_failed", status: 422)
        controller.watch(channel("news"))
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false])
        XCTAssertEqual(load, 1)
        XCTAssertEqual(server.running, ["s2"])
    }

    func testAServerTooOldForHEVCIsAskedForH264() async {
        server.takesDirect = true
        server.takesHEVC = true
        server.refusesDirect = LiveTVFixtures.problem("validation_failed", status: 422)
        server.refusesHEVC = server.refusesDirect
        controller.watch(channel("news"))
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false, false])
        XCTAssertEqual(server.askedForHEVC, [true, true, false])
        XCTAssertEqual(load, 1)
    }

    /// An older server of a cluster does not know `release`, and the session goes on.
    func testAChannelThatCannotBeReleasedIsStopped() async {
        server.takesDirect = true
        server.refusesRelease = LiveTVFixtures.problem("validation_failed", status: 422)
        await play("news")
        controller.watch(channel("sport"))
        await settle()
        XCTAssertEqual(server.released, ["s1"])
        XCTAssertEqual(server.stopped, ["s1"])
    }

    /// The stall belonged to the stream that was given up.
    func testThePlaylistAfterAFrozenStreamIsOpenedAtOnce() async {
        server.takesDirect = true
        await play("news")
        for _ in 0..<2 {
            controller.pictureStopped(failed: false)
            await pass(15)
            controller.pictureIsMoving()
        }
        server.opening = ["news"]
        controller.pictureStopped(failed: false)
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false])
        // The frozen picture stays until the next one, and says so again.
        controller.pictureStopped(failed: false)
        await pass(2)
        controller.pictureStopped(failed: false)
        server.opening = []
        await pass(1)
        guard case .ready(let next) = controller.state else { return XCTFail("not ready") }
        XCTAssertFalse(next.isDirect)
    }

    func testHEVCThatWasNotReachedIsNotGivenUp() async {
        server.takesHEVC = true
        controller.watch(channel("uhd"))
        await pass(1)
        controller.pictureStopped(failed: true, notReached: true)
        await pass(3)
        XCTAssertEqual(server.askedForHEVC, [true])
        XCTAssertEqual(load, 2)
    }

    /// A receiver gets the sound alone where the server does not convert.
    func testAReceiverDoesNotEndAChannelWithoutAPlaylist() async {
        server.takesDirect = true
        await play("news")
        server.isOnReceiver = true
        server.refusesH264 = LiveTVFixtures.problem("tv_unsupported_source", status: 422)
        controller.leaveOutDirect()
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false, true])
        guard case .ready(let next) = controller.state else { return XCTFail("not ready") }
        XCTAssertTrue(next.isDirect)
        XCTAssertTrue(controller.triedFormsAgain)
    }

    func testAReceiverChosenInAPauseDoesNotEndAChannelWithoutAPlaylist() async {
        server.takesDirect = true
        await play("news")
        controller.isPaused = true
        server.isOnReceiver = true
        server.refusesH264 = LiveTVFixtures.problem("tv_unsupported_source", status: 422)
        controller.leaveOutDirect()
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false, true])
        XCTAssertEqual(load, 2)
        XCTAssertTrue(controller.isPaused)
    }

    func testAChannelWithoutAPlaylistStartsOnAReceiver() async {
        server.takesDirect = true
        server.isOnReceiver = true
        server.refusesH264 = LiveTVFixtures.problem("tv_unsupported_source", status: 422)
        controller.watch(channel("news"))
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [false, true])
        XCTAssertEqual(load, 1)
    }

    func testALostAnswerToAnotherFormIsAskedForAgain() async {
        server.takesDirect = true
        await play("news")
        server.lostAnswers = 1
        controller.leaveOutDirect()
        await pass(3)
        XCTAssertEqual(server.starts.count, 3)
        XCTAssertEqual(server.starts[1].attempt, server.starts[2].attempt)
        XCTAssertEqual(server.starts[2].replacing, "s1")
        XCTAssertEqual(server.running, ["s2"], "No second session is left behind")
    }

    func testADirectStreamOpenedInAPauseIsLeftOutAsSoonAsAnyOther() async {
        server.takesDirect = true
        server.opening = ["news"]
        controller.watch(channel("news"))
        await pass(1)
        controller.isPaused = true
        server.opening = []
        await pass(30)
        XCTAssertEqual(server.askedForDirect, [true])
        _ = controller.resume()
        await pass(Int(LiveTVStreamController.directPictureLimit) + 1)
        XCTAssertEqual(server.askedForDirect, [true, false])
    }

    func testTheReplacedSessionIsStoppedWhenTheViewerLeavesBeforeTheNewOneIsReady() async {
        server.takesDirect = true
        await play("news")
        server.opening = ["news"]
        controller.leaveOutDirect()
        await pass(1)
        XCTAssertEqual(server.running, ["s1", "s2"])
        controller.leave()
        await pass(1)
        XCTAssertEqual(server.running, [], "Neither keeps a stream of the source")
    }

    func testAReceiverMovesARunningChannelToAPlaylist() async {
        server.takesDirect = true
        await play("news")
        controller.leaveOutDirect()
        await pass(1)
        XCTAssertEqual(server.askedForDirect, [true, false])
        XCTAssertEqual(server.running, ["s2"])
        XCTAssertEqual(load, 2)
        controller.leaveOutDirect()
        await pass(1)
        XCTAssertEqual(server.starts.count, 2, "It is in a playlist already")
    }

    func testStallsAreSentAsTotalsOfTheSession() async throws {
        await play("news")
        func stall(_ seconds: TimeInterval) {
            controller.stallBegan()
            clock.advance(by: seconds)
            controller.stallEnded()
        }
        func beat() async throws -> LiveTVHeartbeat {
            await pass(16)
            return try XCTUnwrap(server.lastBeat)
        }
        stall(0.2)
        var sent = try await beat()
        XCTAssertEqual(sent, LiveTVHeartbeat(isPaused: false, stallCount: 0, stalledMs: 0), "Too short to notice")
        stall(0.25)
        stall(2)
        for _ in 0..<2 {
            sent = try await beat()
            XCTAssertEqual(sent, LiveTVHeartbeat(isPaused: false, stallCount: 2, stalledMs: 2250))
        }

        // One that goes on is told of as far as it is.
        controller.stallBegan()
        sent = try await beat()
        XCTAssertEqual(sent.stallCount, 3)
        XCTAssertGreaterThan(try XCTUnwrap(sent.stalledMs), 2250)

        // Another session has had none, also while the picture still waits.
        server.end("s1", "expired")
        await pass(20)
        XCTAssertEqual(server.starts.count, 2)
        sent = try await beat()
        XCTAssertEqual(sent, LiveTVHeartbeat(isPaused: false, stallCount: 0, stalledMs: 0))
    }

    // Such a server refuses the members, and the session ends without heartbeats.
    func testAServerThatDoesNotKnowStallsIsSentNone() async throws {
        server.reportsStalls = false
        await play("news")
        controller.stallBegan()
        await pass(16)
        let body = try JSONEncoder().encode(XCTUnwrap(server.lastBeat))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"is_paused":false}"#)
        server.reportsStalls = true
        await pass(16)
        let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(server.lastBeat))) as? [String: Any]
        XCTAssertEqual(known.map { Set($0.keys) }, ["is_paused", "stall_count", "stalled_ms"])
    }

    // The server takes 40 seconds at most, and 5 more for the viewer's buffer.
    func testAStartMayTakeAsLongAsTheServerAllows() async throws {
        server.opening = ["news"]
        controller.watch(channel("news"))
        await pass(2)
        // An answer that arrives after so long is still waited on.
        clock.advance(by: 45)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            clock.advance(by: 0.2)
        }
        XCTAssertEqual(controller.state, .starting)
        server.opening = []
        for _ in 0..<100 where load == nil {
            try await Task.sleep(for: .milliseconds(20))
            clock.advance(by: 0.02)
        }
        XCTAssertNotNil(load)
        XCTAssertEqual(server.starts.count, 1)
    }

    // The network can be away for 20 seconds while the buffer plays on.
    func testAnOutageKeepsTheBufferAndThenComesBackToTheSameSession() async {
        await play("news")
        let first = load
        server.offline = true
        for _ in 0..<20 {
            await pass(1)
            controller.pictureIsMoving()
        }
        XCTAssertEqual(load, first, "Failed heartbeats leave a playing picture alone")

        controller.pictureStopped(failed: true)
        await pass(6)
        XCTAssertEqual(controller.state, .waiting(.unreachable))
        server.offline = false
        controller.hurry()
        await settle()
        XCTAssertEqual(load, first.map { $0 + 1 }, "The address is opened again at once")
        XCTAssertEqual(server.starts.count, 1)
    }

    func testASessionThatRanOutDuringTheOutageIsReplacedWithoutTheViewer() async {
        await play("news")
        server.offline = true
        controller.pictureStopped(failed: true)
        await pass(60)
        server.end("s1", "expired")
        server.offline = false
        await pass(16)
        XCTAssertNotNil(load)
        XCTAssertEqual(server.starts.map(\.channel), ["news", "news"])
    }

    func testTenMinutesWithoutAPictureStopsAndLeavesTheNextTryToTheViewer() async {
        await play("news")
        server.offline = true
        controller.pictureStopped(failed: true)
        await pass(599)
        XCTAssertEqual(controller.state, .waiting(.unreachable))
        await pass(20)
        XCTAssertEqual(controller.state, .stopped(.unreachable))
        XCTAssertEqual(server.stopped, ["s1"])
        let reads = server.reads
        await pass(120)
        XCTAssertEqual(server.reads, reads)
        server.offline = false
        controller.tryAgain()
        await settle()
        XCTAssertNotNil(load)
    }

    func testOnlyEndsThatPassAreStartedAgain() async {
        for (reason, trouble) in [
            ("stopped_by_admin", LiveTVTrouble.stoppedByAdmin), ("replaced", .replaced), ("access_changed", .noAccess),
            ("signed_out", .signedOut), ("profile_changed", .signedOut), ("repeating_clip", .repeatingClip),
            ("unsupported_source", .unsupported),
        ] {
            await play("news")
            await pass(10)
            let count = server.starts.count
            controller.sessionEnded(id: "s\(count)", reason: reason)
            await pass(30)
            XCTAssertEqual(controller.state, .stopped(trouble), reason)
            XCTAssertEqual(server.starts.count, count, reason)
            controller.leave()
        }
        for reason in ["expired", "upstream_lost", "ingest_ended", "server_stopping"] {
            await play("news")
            let count = server.starts.count
            server.end("s\(count)", reason)
            controller.sessionEnded(id: "s\(count)", reason: reason)
            await settle()
            XCTAssertEqual(server.starts.count, count + 1, reason)
            XCTAssertNotNil(load, reason)
            controller.leave()
        }
    }

    func testQuickPicksSettleOnTheLastAndReplaceThePictureTheViewerHad() async {
        await play("news")
        for id in ["a", "b", "c"] {
            controller.watch(channel(id))
            clock.advance(by: 0.1)
            await settle()
        }
        await pass(1)
        XCTAssertEqual(server.starts.map(\.channel), ["news", "c"])
        XCTAssertEqual(server.starts.last?.replacing, "s1")
        XCTAssertEqual(controller.channel?.id, "c")
        XCTAssertNotNil(load)
    }

    /// Channel up and down through a lineup that mixes both kinds of channel.
    func testLiveChannelsPassedBetweenScheduledOnesAreNotStarted() async {
        let scheduled = LiveTVChannel(id: "movies", name: "movies")
        for id in ["a", "b"] {
            controller.watch(channel(id), from: scheduled)
            clock.advance(by: 0.1)
            await settle()
            controller.leave()
        }
        controller.watch(channel("c"), from: scheduled)
        await pass(1)
        XCTAssertEqual(server.starts.map(\.channel), ["c"])
    }

    func testAPickOvertakesASlowStartAndLeavesNoStreamBehind() async {
        await play("news")
        server.slow = ["slow"]
        controller.watch(channel("slow"))
        await pass(1)
        controller.watch(channel("next"))
        await pass(1)
        XCTAssertEqual(server.starts.map(\.channel), ["news", "slow", "next"])
        XCTAssertNotNil(load, "The slow start is not waited for")
        server.answer("slow")
        await settle()
        XCTAssertEqual(server.running, ["s3"])
        XCTAssertEqual(controller.channel?.id, "next")
    }

    func testARefusedChangeReturnsToTheChannelThatWasPlaying() async {
        let full = LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)
        // The server may have given up the old session to make room.
        for givenUp in [false, true] {
            await play("news")
            let session = "s\(server.starts.count)"
            let starts = server.starts.count
            server.refusals = ["full": full]
            if givenUp { server.end(session, "replaced") }
            controller.watch(channel("full"))
            await pass(2)
            XCTAssertEqual(controller.channel?.id, "news")
            XCTAssertNotNil(load)
            XCTAssertEqual(server.starts.count, starts + (givenUp ? 2 : 1))
            XCTAssertEqual(notices.popLast(), .refusedChange(to: channel("full"), for: .limit(.unknown)))
            controller.leave()
        }
    }

    func testStepsGoOnFromARefusedChannelUntilTheNextPickOrAMinute() async {
        server.refusals = ["full": LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)]
        await play("news")
        controller.watch(channel("full"))
        await pass(2)
        XCTAssertEqual(controller.channel?.id, "news")
        XCTAssertEqual(controller.stepOrigin?.id, "full")

        // The picture that comes back is the old channel's, not a new pick.
        controller.pictureIsMoving()
        XCTAssertEqual(controller.stepOrigin?.id, "full")
        await pass(60)
        XCTAssertEqual(controller.stepOrigin?.id, "news")

        controller.watch(channel("full"))
        await pass(2)
        controller.watch(channel("sports"))
        XCTAssertEqual(controller.stepOrigin?.id, "sports")
    }

    func testASecondRefusalBeforeThePictureIsBackStillReturns() async {
        let full = LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)
        server.refusals = ["full": full, "fuller": full]
        await play("news")
        for asked in ["full", "fuller"] {
            controller.watch(channel(asked))
            await pass(2)
            XCTAssertEqual(controller.channel?.id, "news")
            XCTAssertEqual(controller.stepOrigin?.id, asked)
            XCTAssertNotNil(load)
        }
    }

    func testARefusedChangeFromAScheduledChannelHandsBackToIt() async {
        server.refusals = ["full": LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)]
        var returned: [String] = []
        controller.onReturnToScheduled = { returned.append($0.id) }
        controller.watch(channel("full"), from: LiveTVChannel(id: "movies", name: "movies"))
        await pass(2)
        XCTAssertEqual(returned, ["movies"])
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(notices, [.refusedChange(to: channel("full"), for: .limit(.unknown))])
        XCTAssertEqual(controller.stepOrigin?.id, "full")
        await pass(60)
        XCTAssertNil(controller.stepOrigin)
    }

    func testAChannelRefusedWhileItOpensGoesBackToTheSessionThatWasKept() async {
        await play("news")
        server.opening = ["next"]
        controller.watch(channel("next"))
        await pass(20)
        XCTAssertEqual(controller.state, .starting)
        XCTAssertGreaterThan(server.beats["s1"] ?? 0, 0, "The old session is kept alive meanwhile")
        XCTAssertEqual(server.running, ["s1", "s2"])

        server.refusal = .init(type: "tv_stream_limit_reached", code: "conversion_off")
        await pass(2)
        XCTAssertEqual(controller.channel?.id, "news")
        XCTAssertNotNil(load)
        XCTAssertEqual(server.starts.count, 2, "The session that was playing goes on")
        XCTAssertEqual(notices, [.refusedChange(to: channel("next"), for: .limit(.conversionOff))])
    }

    func testAPauseThatOutlivesTheSessionOpensTheChannelAgainOnPlay() async {
        await play("news")
        controller.isPaused = true
        server.end("s1", "expired")
        await pass(40)
        XCTAssertEqual(server.starts.count, 1, "Nothing is opened for a viewer who paused")
        XCTAssertEqual(controller.resume(), .restarted, "The server had not heard from it. The pause itself was short")
        await settle()
        XCTAssertEqual(server.starts.count, 2)
        XCTAssertNotNil(load)
    }

    // MARK: Starts that cross each other
    // A plays, B is the change. Only one channel may end up playing, in one session.

    private func expectOnlySession(of id: String, line: UInt = #line) async {
        await pass(30)
        XCTAssertEqual(controller.channel?.id, id, line: line)
        XCTAssertNotNil(load, "\(controller.state)", line: line)
        XCTAssertEqual(server.running, controller.session.map { [$0.id] }, line: line)
    }

    func testGoingBackBeforeTheChangeIsAnsweredStaysOnTheOldSession() async {
        await play("news")
        server.slow = ["sports"]
        controller.watch(channel("sports"))
        await pass(1)
        controller.watch(channel("news"))
        await pass(3)
        XCTAssertNotNil(load)
        XCTAssertEqual(server.starts.count, 2, "The old session has not ended")
        // The start that was given up still ends it, as it was asked to.
        server.answer("sports")
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.starts.map(\.channel), ["news", "sports", "news"])
    }

    func testTheChangeGetsReadyWhileTheWayBackSettles() async {
        await play("news")
        server.slow = ["sports"]
        controller.watch(channel("sports"))
        await pass(1)
        controller.watch(channel("news"))
        clock.advance(by: 0.1)
        server.end("s1", "replaced")
        controller.sessionEnded(id: "s1", reason: "replaced")
        XCTAssertEqual(controller.state, .starting)
        server.answer("sports")
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.starts.count, 3)
    }

    // Inside one playlist source the server ends the old channel before it opens the new one.
    func testTheOldSessionEndedForAChangeThatWasGivenUp() async {
        for byEvent in [true, false] {
            await play("news")
            let first = server.starts.count
            server.opening = ["sports"]
            controller.watch(channel("sports"))
            await pass(2)
            server.end("s\(first)", "replaced")
            controller.watch(channel("news"))
            if byEvent { controller.sessionEnded(id: "s\(first)", reason: "replaced") }
            await expectOnlySession(of: "news")
            XCTAssertEqual(server.starts.count, first + 2)
            controller.leave()
            await controller.settled()
        }
    }

    // A refusal can come before the change it overtook is answered.
    func testAnOlderChangeGetsReadyAfterARefusalWentBack() async {
        await play("news")
        server.slow = ["sports"]
        controller.watch(channel("sports"))
        await pass(1)
        server.refusals = ["gone": LiveTVFixtures.notFound]
        controller.watch(channel("gone"))
        await pass(2)
        XCTAssertEqual(controller.channel?.id, "news")
        controller.pictureIsMoving()
        await pass(20)
        server.end("s1", "replaced")
        controller.sessionEnded(id: "s1", reason: "replaced")
        server.answer("sports")
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.starts.count, 4)
    }

    // Two starts can reach the server in the wrong order. It then ends the newer one.
    func testAStartOvertakenOnItsWayIsAskedForAgainUpToThreeTimes() async {
        for opening in [true, false] {
            await play("news")
            if opening { server.opening = ["sports"] }
            controller.watch(channel("sports"))
            await pass(1)
            for _ in 1...3 {
                let ended = "s\(server.starts.count)"
                server.end(ended, "replaced")
                controller.sessionEnded(id: ended, reason: "replaced")
                await settle()
                XCTAssertNotEqual("s\(server.starts.count)", ended)
                XCTAssertEqual(server.starts.last?.channel, "sports")
            }
            server.opening = []
            await pass(1)
            XCTAssertNotNil(load)
            XCTAssertTrue(notices.isEmpty)

            controller.pictureIsMoving()
            controller.sessionEnded(id: "s\(server.starts.count)", reason: "replaced")
            XCTAssertEqual(controller.state, .stopped(.replaced))
            controller.leave()
            await controller.settled()
        }
    }

    // Going back after a refusal counts as a pick, so an older start may cross it as well.
    func testTheWayBackFromARefusalCanBeCrossedToo() async {
        await play("news")
        await pass(60)
        server.refusals = ["gone": LiveTVFixtures.notFound]
        server.end("s1", "replaced")
        controller.watch(channel("gone"))
        await pass(1)
        XCTAssertEqual(server.starts.map(\.channel), ["news", "gone", "news"])
        server.end("s3", "replaced")
        controller.sessionEnded(id: "s3", reason: "replaced")
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.starts.count, 4)
    }

    // A change before the picture appears still names the session the server opened for it.
    func testAChangeBeforeThePictureNamesTheSessionAndCanGoBackToIt() async {
        server.refusals = ["full": LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)]
        controller.watch(channel("news"))
        await pass(1)
        controller.watch(channel("sports"))
        await pass(1)
        XCTAssertEqual(server.starts.last?.replacing, "s1")
        controller.watch(channel("full"))
        await pass(1)
        XCTAssertEqual(server.starts.last?.replacing, "s2")
        await expectOnlySession(of: "sports")
        XCTAssertEqual(server.starts.count, 3, "The session was only waiting for its picture")
    }

    // The start that was given up has the only stream until its own stop is through.
    func testAStartRefusedForAnOvertakenOneWaitsForItsStop() async {
        server.slow = ["sports"]
        controller.watch(channel("sports"))
        await pass(1)
        server.refusals = ["news": LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)]
        controller.watch(channel("news"))
        await pass(1)
        server.slow = ["stop s1"]
        server.answer("sports")
        await settle()
        XCTAssertEqual(server.starts.count, 2, "The stream is not free yet")
        server.refusals = [:]
        server.answer("stop s1")
        await expectOnlySession(of: "news")
    }

    // MARK: Starts without an answer

    // It may have made its session. The same attempt answers that one and takes no second stream.
    func testAStartWithoutAnAnswerIsSentAgainAsTheSameAttempt() async {
        server.lostAnswers = 2
        controller.watch(channel("news"))
        await expectOnlySession(of: "news")
        XCTAssertEqual(controller.session?.id, "s1")
        XCTAssertEqual(Set(server.starts.map(\.attempt)).count, 1)
        server.end("s1", "expired")
        controller.sessionEnded(id: "s1", reason: "expired")
        await expectOnlySession(of: "news")
        XCTAssertNotEqual(server.starts.last?.attempt, server.starts.first?.attempt, "That one had its answer")
    }

    // The repeat is on its way while the viewer goes one channel on and straight back.
    func testARepeatOvertakenByTheWayBackDoesNotStopTheSessionOnScreen() async {
        server.lostAnswers = 1
        controller.watch(channel("news"))
        await settle()
        server.slow = ["news"]
        await pass(1)
        controller.watch(channel("sports"))
        controller.watch(channel("news"))
        await pass(1)
        XCTAssertEqual(server.starts.map(\.channel), ["news", "news", "news"])
        server.slow = []
        server.answer("news", newest: true)
        await settle()
        controller.pictureIsMoving()
        server.answer("news")
        await expectOnlySession(of: "news")
    }

    // Pause and Play while the repeat is on its way and the buffer still plays.
    func testARepeatOvertakenByAPauseDoesNotStopTheSessionOnScreen() async {
        await play("news")
        server.lostAnswers = 1
        server.end("s1", "server_stopping")
        controller.sessionEnded(id: "s1", reason: "server_stopping")
        await settle()
        server.slow = ["news"]
        await pass(1)
        controller.isPaused = true
        XCTAssertEqual(controller.resume(), .restarted)
        await settle()
        XCTAssertEqual(server.starts.count, 4)
        server.slow = []
        server.answer("news")
        await settle()
        server.answer("news")
        await settle()
        controller.pictureIsMoving()
        await expectOnlySession(of: "news")
    }

    // An older start of the same channel that fails last is not the one to send again.
    func testOnlyTheStartOfTheLastPickIsSentAgain() async {
        server.slow = ["news", "sports"]
        for id in ["news", "sports", "news"] {
            controller.watch(channel(id))
            await pass(1)
        }
        XCTAssertEqual(server.starts.map(\.channel), ["news", "sports", "news"])
        server.offline = true
        server.answer("sports")
        server.answer("news", newest: true)
        await settle()
        server.answer("news")
        await settle()
        server.slow = []
        server.offline = false
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.starts.dropFirst(3).map(\.attempt), [server.starts[2].attempt])
    }

    func testAnUnfinishedChangeIsStoppedWhenTheViewerGoesBack() async {
        await play("news")
        server.opening = ["sports"]
        controller.watch(channel("sports"))
        await pass(2)
        controller.watch(channel("news"))
        await expectOnlySession(of: "news")
        XCTAssertEqual(server.stopped, ["s2"])
        XCTAssertEqual(server.starts.count, 2)
    }

    // MARK: Pauses and long absences

    // A phone or a TV left paused must not take a stream from the source again and again.
    func testAPausedChannelStaysPausedWhateverHappensToItsSession() async {
        for reason in ["expired", "server_stopping", "upstream_lost", "ingest_ended", "source_changed"] {
            await play("news")
            let (shown, starts) = (load, server.starts.count)
            controller.isPaused = true
            server.end("s\(starts)", reason)
            controller.sessionEnded(id: "s\(starts)", reason: reason)
            controller.pictureStopped(failed: true)
            controller.hurry()
            for _ in 0..<45 {
                clock.advance(by: 60)
                await settle()
            }
            XCTAssertEqual(server.starts.count, starts, reason)
            XCTAssertEqual(load, shown, "The paused picture stays")
            XCTAssertEqual(controller.resume(), .restarted, "The stream ended first. The viewer is told that the channel moved to live")
            await settle()
            XCTAssertEqual(server.starts.count, starts + 1, reason)
            controller.leave()
            await controller.settled()
        }
    }

    func testAPauseWhileANewSessionIsOnItsWayStopsTheTries() async {
        for offline in [true, false] {
            let before = server.starts.count
            await play("news")
            let shown = load
            let id = "s\(server.starts.count)"
            // The buffer still plays, so the viewer can pause.
            server.offline = offline
            server.slow = ["news"]
            server.end(id, "server_stopping")
            controller.sessionEnded(id: id, reason: "server_stopping")
            await settle()
            controller.isPaused = true
            server.answer("news")
            await settle()
            server.slow = []
            server.offline = false
            await pass(120)
            XCTAssertEqual(server.starts.count, before + 2)
            XCTAssertEqual(load, shown)
            XCTAssertEqual(server.running, [], "What the unanswered start made is given back")
            XCTAssertEqual(controller.resume(), .restarted)
            await settle()
            XCTAssertEqual(server.starts.count, before + 3)
            XCTAssertNotEqual(load, shown)
            controller.leave()
            await controller.settled()
        }
    }

    // Headphones taken off while the channel opens. What was asked for goes on, and waits for Play.
    func testAChannelPausedWhileItOpensComesUpPausedAndIsWatchedAfterPlay() async {
        server.opening = ["news"]
        controller.watch(channel("news"))
        await pass(3)
        controller.isPaused = true
        await pass(3)
        XCTAssertEqual(controller.state, .starting)
        server.opening = []
        await pass(60)
        XCTAssertEqual(load, 1)
        XCTAssertTrue(controller.isPaused)
        XCTAssertEqual(controller.resume(), .goesOn)
        await pass(25)
        XCTAssertNotEqual(load, 1, "Without a picture it is opened again, as after any start")
        XCTAssertEqual(server.starts.count, 1)
    }

    // No start, no way back and no other channel may come up by itself after a pause.
    func testAStartThatFailsAfterAPauseIsLeftToTheViewer() async {
        let refusal = LiveTVFixtures.problem("tv_stream_limit_reached", status: 409)
        for (error, trouble) in [(LiveTVFixtures.unreachable, LiveTVTrouble.unreachable), (refusal, LiveTVTrouble(refusal))] {
            await play("news")
            server.slow = ["sports"]
            controller.watch(channel("sports"))
            await pass(1)
            controller.isPaused = true
            server.refusals = ["sports": error]
            server.answer("sports")
            await settle()
            server.slow = []
            server.refusals = [:]
            let starts = server.starts.count
            await pass(120)
            XCTAssertEqual(controller.state, .stopped(trouble))
            XCTAssertEqual(controller.channel?.id, "sports")
            XCTAssertEqual(server.starts.count, starts)
            XCTAssertTrue(notices.isEmpty)
            XCTAssertEqual(server.running, [])
            controller.tryAgain()
            await settle()
            XCTAssertNotNil(load)
            XCTAssertFalse(controller.isPaused)
            controller.leave()
            await controller.settled()
        }
    }

    // It never had a picture, so there is nothing to keep on screen.
    func testAPauseWhileAChannelThatNeverPlayedIsTriedAgainStopsTheTries() async {
        server.offline = true
        controller.watch(channel("news"))
        await pass(5)
        XCTAssertEqual(controller.state, .waiting(.unreachable))
        controller.isPaused = true
        server.offline = false
        controller.hurry()
        await pass(120)
        XCTAssertEqual(controller.state, .stopped(.unreachable))
        XCTAssertEqual(server.running, [])

        // The same with the next try already on its way.
        server.offline = true
        controller.tryAgain()
        await pass(1)
        server.offline = false
        server.slow = ["news"]
        controller.hurry()
        await settle()
        controller.isPaused = true
        server.answer("news")
        await pass(60)
        XCTAssertEqual(controller.state, .stopped(.unreachable))
        XCTAssertEqual(server.running, [])
    }

    // Listening on a locked phone counts as watching. Paused before the drop does not.
    func testALostConnectionIsMendedForAListenerAndLeftAloneAfterAPause() async {
        for paused in [false, true] {
            let before = server.starts.count
            await play("news")
            controller.isPaused = paused
            server.offline = true
            controller.pictureStopped(failed: true)
            await pass(5 * 60)
            server.end("s\(server.starts.count)", "expired")
            server.offline = false
            await pass(16)
            XCTAssertNotNil(load)
            XCTAssertEqual(server.starts.count, before + (paused ? 1 : 2))
            controller.leave()
            await controller.settled()
        }
    }

    func testTenMinutesCountWhileTheDeviceSleeps() async {
        for noticed in [true, false] {
            let before = server.starts.count
            await play("news")
            server.offline = true
            if noticed {
                controller.pictureStopped(failed: true)
                await pass(20)
            }
            clock.sleep(for: 10 * 3600)
            server.end("s\(before + 1)", "expired")
            server.offline = false
            if !noticed { controller.sessionEnded(id: "s\(before + 1)", reason: "expired") }
            await pass(60)
            XCTAssertEqual(controller.state, .stopped(.unreachable))
            XCTAssertEqual(server.starts.count, before + 1)
            controller.leave()
            await controller.settled()
        }
    }

    func testPlayAfterALongPauseStartsTheTenMinutesAnew() async {
        await play("news")
        controller.pictureStopped(failed: true)
        await pass(2)
        controller.pictureIsMoving()
        controller.isPaused = true
        server.end("s1", "expired")
        await pass(20)
        clock.sleep(for: 3600)
        XCTAssertNotEqual(controller.resume(), .goesOn)
        await settle()
        XCTAssertNotNil(load)
        XCTAssertEqual(server.starts.count, 2)
    }

    // Pause in the small window while the stream is being brought back.
    func testAPauseWhileTheSessionIsReadLeavesThePictureAlone() async {
        await play("news")
        let shown = load
        server.slow = ["s1"]
        controller.pictureStopped(failed: false)
        await pass(1)
        controller.isPaused = true
        server.answer("s1")
        await pass(30)
        XCTAssertEqual(load, shown)
        XCTAssertEqual(controller.resume(), .goesOn, "The session is still there")
    }

    func testALateAnswerForTheChannelBeforeDoesNotStopTheChange() async {
        for offline in [false, true] {
            let first = "s\(server.starts.count + 1)"
            await play("news")
            controller.pictureStopped(failed: true)
            server.slow = [first]
            await pass(1)
            controller.watch(channel("sports"))
            server.offline = offline
            server.answer(first)
            await settle()
            XCTAssertEqual(controller.state, .starting)
            server.offline = false
            await pass(1)
            XCTAssertEqual(server.starts.last?.channel, "sports")
            XCTAssertNotNil(load)
            controller.leave()
            await controller.settled()
        }
    }

    func testTheEndOfTheReplacedSessionDoesNotLoseTheAnswerForTheNewOne() async {
        await play("news")
        server.opening = ["sports"]
        server.slow = ["s2"]
        controller.watch(channel("sports"))
        await pass(2)
        server.opening = []
        server.end("s1", "replaced")
        controller.sessionEnded(id: "s1", reason: "replaced")
        server.answer("s2")
        await settle()
        XCTAssertNotNil(load)
        XCTAssertEqual(controller.session?.id, "s2")
    }

    func testAPictureThatCameBackByItselfIsNotOpenedAgain() async {
        await play("news")
        let shown = load
        server.slow = ["s1"]
        controller.pictureStopped(failed: false)
        await pass(1)
        controller.pictureIsMoving()
        server.answer("s1")
        await pass(5)
        XCTAssertEqual(load, shown)
    }
}
#endif

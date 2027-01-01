#if os(iOS) || os(tvOS)
import AVFoundation
import XCTest
@testable import Silo

/// A channel as a remote sees it.
@MainActor
final class LiveTVControlTests: XCTestCase {
    private let clock = LiveTVManualScheduler()

    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready(), "Timed out", file: file, line: line)
    }

    private func live(_ id: String, number: String? = nil, name: String) -> LiveTVChannel {
        var channel = LiveTVChannel(id: id, number: number, name: name)
        channel.mode = "live"
        return channel
    }

    private final class Picture: LiveTVDirectPicture {
        var onChange: () -> Void = {}
        var motion = LiveTVMotion.waiting
        var isPlaying: Bool { motion == .moving }
        let wasNotReached = false
        var timeline: (position: Double, seekable: ClosedRange<Double>)?
        var hasCaptions = true
        var showsCaptions = false
        private(set) var sought: [Double] = []
        func open(_ url: URL, window: Int, plays: Bool, switchesScreen: Bool) {}
        func close() {}
        func play() { motion = .moving }
        func pause() { motion = .paused }
        func seek(to seconds: Double) async { sought.append(seconds) }
    }

    /// Every channel but those in `full` and `silent` starts, and plays in `picture`.
    private func player(_ picture: Picture, full: Set<String> = [], silent: Set<String> = []) -> LiveTVStreamPlayer {
        func session(_ id: String) -> LiveTVStreamSession {
            LiveTVStreamSession(id: id, channelId: id, state: "ready", heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 1800,
                                delivery: "direct", streamUrl: "/api/v2/tv/live/s/\(id)/stream.ts")
        }
        let service = LiveTVStreamService(server: "http://127.0.0.1:9", start: { channel, _, _, _ in
            if silent.contains(channel) { throw URLError(.timedOut) }
            if full.contains(channel) { throw LiveTVFixtures.problem("tv_stream_limit_reached", status: 409) }
            return session(channel)
        }, read: { session($0) }, heartbeat: { id, _ in session(id) }, stop: { _ in },
           forms: { _ in LiveTVForms(direct: LiveTVDirect(videoCodecs: ["h264"])) })
        return LiveTVStreamPlayer(scheduler: clock, connect: { service }, makeDirect: { picture })
    }

    func testARefusedChangeGoesBackToTheViewingBeforeIt() async throws {
        let stream = player(Picture(), full: ["two"])
        defer { stream.reset() }
        stream.tune(live("one", name: "One"), requestID: "r-one")
        let first = try XCTUnwrap(stream.viewing)
        XCTAssertEqual(first.id, first.id.lowercased())
        try await waitUntil { stream.isOpen }

        stream.tune(live("two", name: "Two"), requestID: "r-two")
        let second = try XCTUnwrap(stream.viewing)
        XCTAssertNotEqual(second.id, first.id)
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { stream.channel?.id == "one" }
        XCTAssertEqual(stream.viewing, first)
        XCTAssertEqual(stream.refusedViewing?.viewing, second)
        XCTAssertEqual(stream.refusedViewing?.trouble, .limit(.unknown))

        try await waitUntil { stream.isOpen }
        stream.stop()
        XCTAssertNil(stream.viewing)
        stream.tune(live("one", name: "One"))
        XCTAssertNotEqual(stream.viewing?.id, first.id)
    }

    /// The channel stands still behind what played before it, and no server
    /// session starts until that one has ended.
    func testAChannelWaitsForTheTitleItReplaces() async throws {
        let stream = player(Picture())
        defer { stream.reset() }
        var finish: CheckedContinuation<Void, Never>?
        let title = Task { await withCheckedContinuation { finish = $0 } }
        stream.tune(live("one", name: "One"), after: title)
        XCTAssertEqual(stream.phase, .tuning)
        try await waitUntil { finish != nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(stream.isOpen)
        finish?.resume()
        try await waitUntil { stream.isOpen }
    }

    #if os(tvOS)
    private var store: LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.onNowPage = { _ in throw URLError(.unsupportedURL) }
        service.guidePage = { _ in throw CancellationError() }
        service.channels = { LiveTVChannelList(items: [], lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.observeEvents = { _ in }
        let nothing = LiveTVFixtures.unavailable(retryAfter: 60, scheduler: clock)
        service.tune = { _ in nothing }
        return LiveTVStore(service: service, scheduler: clock)
    }

    func testALiveChannelsStateAndCommands() async throws {
        let picture = Picture(), store = store
        let stream = player(picture)
        defer { stream.reset() }
        XCTAssertNil(stream.controlState(store: store))
        stream.tune(live("ch-5", number: "5", name: "News"), store: store, requestID: "request")
        try await waitUntil { stream.isOpen }
        let opening = try XCTUnwrap(stream.controlState(store: store))
        XCTAssertTrue(opening.isLoading)
        XCTAssertNil(opening.channel?.seekStart)
        XCTAssertNil(opening.channel?.livePosition)
        XCTAssertEqual(opening.duration, 0)

        picture.timeline = (1812, 12...1820)
        picture.motion = .moving
        picture.onChange()
        let state = try XCTUnwrap(stream.controlState(store: store))
        XCTAssertEqual(state.sessionId, stream.viewing?.id)
        XCTAssertNil(state.contentId)
        XCTAssertEqual(state.title, "News")
        XCTAssertEqual(state.subtitle, "5 News")
        XCTAssertTrue(state.isPlaying)
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.error)
        XCTAssertEqual(state.currentTime, 1812)
        XCTAssertEqual(state.duration, 1812)
        let channel = try XCTUnwrap(state.channel)
        XCTAssertEqual(channel.kind, "live")
        XCTAssertEqual(channel.requestId, "request")
        XCTAssertEqual(channel.livePosition, 1812)
        let start = try XCTUnwrap(channel.seekStart)

        try stream.applyControl(.pause)
        XCTAssertTrue(stream.paused)
        try stream.applyControl(.seek(seconds: -50))
        try await waitUntil { picture.sought == [start] }
        XCTAssertTrue(stream.paused, "A seek leaves the pause alone")
        try stream.applyControl(.goLive)
        XCTAssertFalse(stream.paused)
        try await waitUntil { picture.sought.count == 2 }
        XCTAssertEqual(picture.sought.last, 1812)

        // Asked for again, it stays one viewing and goes live.
        let viewing = try XCTUnwrap(stream.viewing)
        try stream.applyControl(.pause)
        stream.tune(live("ch-5", number: "5", name: "News"), store: store, requestID: "again")
        XCTAssertFalse(stream.paused)
        XCTAssertEqual(stream.viewing?.id, viewing.id)
        XCTAssertEqual(stream.controlState(store: store)?.channel?.requestId, "again")

        let captions = try XCTUnwrap(state.subtitleTracks.first)
        try stream.applyControl(.selectSubtitleTrack(captions.trackId))
        XCTAssertTrue(picture.showsCaptions)
        try stream.applyControl(.setVolume(0.4))
        XCTAssertEqual(stream.controlState(store: store)?.volume, 0.4)
        XCTAssertThrowsError(try stream.applyControl(.setPlaybackSpeed(2)))
        XCTAssertThrowsError(try stream.applyControl(.playNext))
    }

    func testAStartWithoutAFreeStreamIsAStreamLimit() async throws {
        let stream = player(Picture(), full: ["one"]), store = store
        defer { stream.reset() }
        stream.tune(live("one", name: "One"), store: store, requestID: "request")
        try await waitUntil { stream.phase == .failed }
        XCTAssertEqual(stream.controlFailure?.code, "stream_limit")
        let state = try XCTUnwrap(stream.controlState(store: store))
        XCTAssertFalse(state.isLoading)
        XCTAssertNotNil(state.error)
        XCTAssertEqual(state.channel?.requestId, "request", "The channel stays through an error")
        stream.leaveFailedLaunch(for: nil)
        XCTAssertNil(stream.channel)
        for trouble in [LiveTVTrouble.gone, .noAccess, .unsupported, .limit(.conversionOff)] {
            XCTAssertEqual(LiveTVStreamPlayer.ControlFailure(trouble).code, "channel_unavailable")
        }
    }

    /// A source that does not answer would be tried for ten minutes. A launch
    /// from a phone ends with the first refusal, and the channel before plays on.
    func testAFailedLaunchGoesBackToTheChannelBeforeIt() async throws {
        let stream = player(Picture(), silent: ["two"]), store = store
        defer { stream.reset() }
        let one = live("one", name: "One")
        stream.tune(one, store: store)
        try await waitUntil { stream.isOpen }
        let first = try XCTUnwrap(stream.viewing)
        stream.tune(live("two", name: "Two"), store: store, requestID: "request")
        XCTAssertNil(stream.launchFailure)
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { stream.launchFailure != nil }
        XCTAssertEqual(stream.launchFailure?.code, "channel_unavailable")
        stream.leaveFailedLaunch(for: one)
        XCTAssertEqual(stream.viewing, first)
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil { stream.isOpen }
        XCTAssertEqual(stream.channel?.id, "one")
    }

    /// The remote's launch succeeded: the channel is on, with nothing to show yet.
    func testAScheduledChannelWithNothingOnIsNotAFailure() async throws {
        let store = store, stream = player(Picture())
        defer { stream.reset(); store.reset() }
        stream.tune(LiveTVChannel(id: "one", number: "1", name: "Movies"), store: store, requestID: "request")
        XCTAssertEqual(stream.controlState(store: store)?.isLoading, true)
        try await waitUntil { stream.scheduled?.session.phase == .nothingPlaying(between: false) }
        let state = try XCTUnwrap(stream.controlState(store: store))
        XCTAssertNil(stream.controlFailure)
        XCTAssertNil(state.error)
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.contentId)
        XCTAssertEqual(state.title, "Movies")
        XCTAssertEqual(state.channel?.kind, "scheduled")
        XCTAssertEqual(state.channel?.requestId, "request")
    }
    #endif
}
#endif

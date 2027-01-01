#if os(iOS) || os(tvOS)
import AVFoundation
import XCTest
@testable import Silo

final class LiveTVPictureStub: LiveTVDirectPicture {
    var onChange: () -> Void = {}
    var motion = LiveTVMotion.waiting
    var hasPicture = false
    var isPlaying: Bool { motion == .moving }
    let wasNotReached = false
    var timeline: (position: Double, seekable: ClosedRange<Double>)?
    var hasCaptions = true
    var showsCaptions = false
    private(set) var sought: [Double] = []
    func open(_ url: URL, window: Int, plays: Bool, switchesScreen: Bool) {}
    func close() { motion = .waiting }
    func play() { motion = .moving }
    func pause() { motion = .paused }
    func seek(to seconds: Double) async { sought.append(seconds) }

    /// The first picture, or the next look at one.
    func show(at position: Double = 1812, live: Double = 1820) {
        timeline = (position, 12...live)
        motion = .moving
        onChange()
    }
}

extension LiveTVFixtures {
    /// Every channel but those in `full` and `silent` starts, and plays in
    /// `picture`. `stop` answers for the end of one.
    @MainActor
    static func player(
        _ picture: LiveTVPictureStub, clock: LiveTVManualScheduler, full: Set<String> = [], silent: Set<String> = [],
        start: @escaping @MainActor @Sendable (String) async -> Void = { _ in },
        stop: @escaping @MainActor @Sendable (String) async throws -> Void = { _ in }
    ) -> LiveTVStreamPlayer {
        func session(_ id: String) -> LiveTVStreamSession {
            LiveTVStreamSession(id: id, channelId: id, state: "ready", heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 1800,
                                delivery: "direct", streamUrl: "/api/v2/tv/live/s/\(id)/stream.ts")
        }
        let service = LiveTVStreamService(server: "http://127.0.0.1:9", start: { channel, _, _, _ in
            await start(channel)
            if silent.contains(channel) { throw URLError(.timedOut) }
            if full.contains(channel) { throw problem("tv_stream_limit_reached", status: 409) }
            return session(channel)
        }, read: { session($0) }, heartbeat: { id, _ in session(id) }, stop: { try await stop($0) },
           forms: { _ in LiveTVForms(direct: LiveTVDirect(videoCodecs: ["h264"])) })
        return LiveTVStreamPlayer(scheduler: clock, connect: { service }, makeDirect: { picture })
    }

    static func liveChannel(_ id: String, number: String? = nil, name: String? = nil) -> LiveTVChannel {
        var channel = LiveTVChannel(id: id, number: number, name: name ?? id)
        channel.mode = "live"
        return channel
    }

    /// Lists nothing, and knows every live channel but `missing` by its ID.
    @MainActor
    static func quietStore(
        clock: LiveTVManualScheduler, missing: Set<String> = [], stream: LiveTVStreamPlayer? = nil,
        onAir: LiveTVTune? = nil,
        find: @escaping @MainActor @Sendable (String) async -> Void = { _ in }
    ) -> LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.onNowPage = { _ in throw URLError(.unsupportedURL) }
        service.guidePage = { _ in throw CancellationError() }
        service.channels = { LiveTVChannelList(items: [], lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.observeEvents = { _ in }
        service.channel = {
            await find($0)
            if missing.contains($0) { throw problem("not_found", status: 404) }
            return liveChannel($0)
        }
        let answer = onAir ?? unavailable(retryAfter: 60, scheduler: clock)
        service.tune = { _ in answer }
        guard let stream else { return LiveTVStore(service: service, scheduler: clock) }
        return LiveTVStore(service: service, scheduler: clock, stream: stream)
    }
}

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
        LiveTVFixtures.liveChannel(id, number: number, name: name)
    }

    private typealias Picture = LiveTVPictureStub

    private func player(_ picture: Picture, full: Set<String> = [], silent: Set<String> = []) -> LiveTVStreamPlayer {
        LiveTVFixtures.player(picture, clock: clock, full: full, silent: silent)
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
    private var store: LiveTVStore { LiveTVFixtures.quietStore(clock: clock) }

    func testALiveChannelsStateAndCommands() async throws {
        let picture = Picture(), store = store
        let stream = player(picture)
        defer { stream.reset() }
        XCTAssertNil(stream.controlState(store: store))
        stream.tune(live("ch-5", number: "5", name: "News"), store: store, requestID: "request")
        try await waitUntil { stream.isOpen }
        stream.coverAppeared()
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
        XCTAssertEqual(state.channel?.canPause, false)
        for command in [SiloControlCommand.play, .pause, .playPause, .goLive] {
            XCTAssertThrowsError(try stream.applyControl(command), "There is nothing that it would do")
        }
        stream.leaveLaunch(for: nil, hasFailed: true)
        XCTAssertNil(stream.channel)
        for trouble in [LiveTVTrouble.gone, .noAccess, .unsupported, .limit(.conversionOff)] {
            XCTAssertEqual(LiveTVStreamPlayer.ControlFailure(trouble).code, "channel_unavailable")
        }
    }

    /// Paused before its first picture, there is nothing to see yet.
    func testAPauseWhileItOpensIsNoPicture() async throws {
        let picture = Picture(), stream = player(picture), store = store
        defer { stream.reset() }
        stream.tune(live("one", name: "One"), store: store, requestID: "request")
        stream.coverAppeared()
        try await waitUntil { stream.isOpen }
        stream.setPaused(true)
        picture.onChange()
        XCTAssertTrue(stream.paused)
        XCTAssertFalse(stream.hasComeUp)
        XCTAssertEqual(stream.controlState(store: store)?.isLoading, true)
        picture.hasPicture = true
        picture.onChange()
        XCTAssertTrue(stream.hasComeUp, "It stands on its first picture")
        XCTAssertEqual(stream.controlState(store: store)?.isLoading, false)
    }

    /// The remote's launch succeeded: the channel is on, with nothing to show yet.
    func testAScheduledChannelWithNothingOnIsNotAFailure() async throws {
        let store = store, stream = player(Picture())
        defer { stream.reset(); store.reset() }
        stream.tune(LiveTVChannel(id: "one", number: "1", name: "Movies"), store: store, requestID: "request")
        XCTAssertEqual(stream.controlState(store: store)?.isLoading, true)
        try await waitUntil { stream.scheduled?.session.phase == .nothingPlaying(between: false) }
        XCTAssertEqual(stream.controlState(store: store)?.isLoading, true, "Its player is not on the screen yet")
        stream.coverAppeared()
        let state = try XCTUnwrap(stream.controlState(store: store))
        XCTAssertNil(stream.controlFailure)
        XCTAssertNil(state.error)
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.contentId)
        XCTAssertEqual(state.title, "Movies")
        XCTAssertEqual(state.channel?.kind, "scheduled")
        XCTAssertEqual(state.channel?.requestId, "request")
    }

    /// The file ended before its slot. The card stays for minutes, and is what
    /// is on. Seconds before the next program it is not.
    func testAGapCountsAsWhatIsOnOnlyWhenItLasts() async throws {
        for (gap, isOn) in [(20.0, false), (600, true)] {
            let program = LiveTVFixtures.onAir("program", fileId: "1", slotEnd: clock.now.addingTimeInterval(gap), scheduler: clock)
            let store = LiveTVFixtures.quietStore(clock: clock, onAir: program), stream = player(Picture())
            defer { stream.reset(); store.reset() }
            stream.tune(LiveTVChannel(id: "one", number: "1", name: "Movies"), store: store, requestID: "request")
            try await waitUntil { stream.scheduled?.session.play != nil }
            let session = try XCTUnwrap(stream.scheduled?.session)
            session.playerEnded(playKey: try XCTUnwrap(session.play?.playKey))
            XCTAssertEqual(session.phase, .nothingPlaying(between: true))
            stream.coverAppeared()
            XCTAssertEqual(stream.hasComeUp, isOn)
            XCTAssertEqual(stream.controlState(store: store)?.isLoading, !isOn)
        }
    }
    #endif
}
#endif

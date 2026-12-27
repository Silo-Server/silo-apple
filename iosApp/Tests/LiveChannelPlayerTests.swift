#if os(iOS) || os(tvOS)
import AVKit
import SwiftUI
import XCTest
@testable import Silo

/// Channels in the real player, with the bundled video: as a file, and as the
/// server's HLS from a loopback origin.
@MainActor
final class LiveChannelPlayerTests: XCTestCase {
    private enum Stream {
        case file
        case serverHLS(dynamicRange: String)
    }

    private var origin: RotatingMediaOrigin!
    private var originURL: URL!
    private var session: LiveChannelSession!
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        origin = try RotatingMediaOrigin(bundle: Bundle(for: Self.self))
        originURL = try await origin.start()
    }

    override func tearDown() async throws {
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        origin.stop()
    }

    // MARK: The card

    func testTheCardStaysUntilTheChannelsPictureMovesInThePlayer() async throws {
        let player = try player()
        defer { player.cleanup() }
        try await load(.file, in: player, plays: false)
        try await waitUntil { player.hasStartedPlayback }
        XCTAssertFalse(player.showsChannelPicture, "It is ready, and stands")

        player.aetherPlaybackController.play()
        try await waitUntil { player.showsChannelPicture }
        XCTAssertGreaterThan(player.aetherPlaybackController.engine.currentTime, 0)
    }

    func testAPictureThatStandsInThePlayerIsShownInTheEnd() async throws {
        let player = try player()
        defer { player.cleanup() }
        player.channelPictureWait = .milliseconds(200)
        try await load(.file, in: player, plays: false)
        try await waitUntil { player.showsChannelPicture }
        XCTAssertEqual(player.aetherPlaybackController.engine.currentTime, 0, accuracy: 0.1)
    }

    /// The server is away, so the second try fails too. Its card must not
    /// hide because the first one had a picture.
    func testAStartThatIsTriedAgainShowsTheCard() async throws {
        let player = try player()
        defer { player.cleanup() }
        let play = try XCTUnwrap(player.liveChannelPlay)
        player.startLiveChannelPlay(play)
        try await waitUntil { !player.isLoading }

        try await load(.file, in: player)
        try await waitUntil { player.showsChannelPicture }
        player.startLiveChannelPlay(play)
        try await waitUntil { !player.isLoading }
        XCTAssertFalse(player.showsChannelPicture)
    }

    // MARK: The TV's picture mode

    #if os(tvOS)
    func testChannelDisplayMatchesOnlyTheRequestedProperty() {
        for rate in [50.0, 59.94] {
            let home = ChannelDisplayMode(rate: rate, range: .sdr)
            XCTAssertEqual(home.matching(rate: false, range: true, fps: 23.976, format: "dolby_vision"),
                           ChannelDisplayMode(rate: rate, range: .dolbyVision))
            XCTAssertEqual(home.matching(rate: true, range: false, fps: 23.976, format: "hdr10"),
                           ChannelDisplayMode(rate: 23.976, range: .sdr))
            XCTAssertNil(home.matching(rate: false, range: false, fps: 23.976, format: "hdr10"))
        }
        XCTAssertEqual(ChannelDisplayMode.outputFormat("dolby_vision", baseOnly: true, compatibility: 1, profile: 8),
                       "hdr10")
    }

    func testRangeOnlyKeepsOneDisplayRequestAcrossFrameRateChanges() async throws {
        let tv = try StandInTV()
        defer { tv.remove() }
        let display = ChannelDisplay()
        defer { display.clear() }
        display.configure(rate: false, range: true, fps: 24, format: "hdr10")
        try await waitUntil { tv.requests == [true] }
        display.configure(rate: false, range: true, fps: 50, format: "hdr10")
        XCTAssertEqual(tv.requests, [true])
        display.configure(rate: false, range: true, fps: 50, format: "sdr")
        XCTAssertEqual(tv.requests, [true, true])
        display.clear()
        XCTAssertEqual(tv.requests, [true, true, false])
    }

    func testDisablingBothChannelSwitchesLeavesTheTVAloneAndStillMatchesMovies() async throws {
        let settings = PlayerSettings.shared
        let rate = settings.channelMatchFrameRate, range = settings.channelMatchDynamicRange
        defer {
            settings.channelMatchFrameRate = rate
            settings.channelMatchDynamicRange = range
        }
        settings.channelMatchFrameRate = false
        settings.channelMatchDynamicRange = false
        let tv = try StandInTV()
        defer { tv.remove() }
        let channel = try player()
        defer { channel.cleanup() }
        try await load(.file, in: channel)
        XCTAssertEqual(tv.requests, [])
        channel.stopLiveChannelPlay()
        let movie = try player(isChannel: false)
        defer { movie.cleanup() }
        try await load(.file, in: movie)
        XCTAssertEqual(tv.requests, [true])
    }

    /// Nothing else would clear the mode of the stream before.
    func testAServerStreamInSDRPlaysInTheTVsOwnMode() async throws {
        let tv = try StandInTV()
        defer { tv.remove() }
        let ways: [(String, (PlayerViewModel) -> Void)] = [
            ("a step from another channel", { $0.stopLiveChannelPlay(beforeAnother: true) }),
            ("the channel's next program", { $0.aetherPlaybackController.prepareForReplacement() }),
            ("the same program, no longer as a file", { _ in }),
        ]
        for (way, leave) in ways {
            let player = try player()
            defer { player.cleanup() }
            tv.requests = []
            try await load(.file, in: player)
            XCTAssertEqual(tv.requests, [true], way)

            leave(player)
            try await load(.serverHLS(dynamicRange: "sdr"), in: player)
            let engine = player.aetherPlaybackController.engine
            try await waitUntil { engine.currentTime > 0.2 }
            XCTAssertEqual(tv.requests, [true, false], way)
        }
    }

    /// Each change of mode is a black screen. A file and HDR bring their own
    /// mode, and films are the engine's to decide.
    func testEveryOtherStreamKeepsTheModeUntilItBringsItsOwn() async throws {
        let tv = try StandInTV()
        defer { tv.remove() }
        let cases: [(String, Stream, channel: Bool)] = [
            ("a file", .file, true),
            ("HDR from the server", .serverHLS(dynamicRange: "hdr10"), true),
            ("a film from the server", .serverHLS(dynamicRange: "sdr"), false),
        ]
        for (name, next, isChannel) in cases {
            let player = try player(isChannel: isChannel)
            defer { player.cleanup() }
            tv.requests = []
            try await load(.file, in: player)
            player.aetherPlaybackController.prepareForReplacement()
            try await load(next, in: player)
            XCTAssertEqual(tv.requests, [true], name)
        }
    }
    #endif

    /// The channel's logo stays off during credits, which offer no skip: that
    /// would jump ahead of the channel.
    func testAChannelKnowsItsFilesCreditsAndOffersNoSkip() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data(
            #"{"file_id": 42, "credits": {"start": 90, "end": 120}}"#.utf8
        ))
        for isChannel in [true, false] {
            let player = try player(isChannel: isChannel)
            defer { player.cleanup() }
            player.adoptReplannedVersion(version)
            XCTAssertEqual(player.fileMarkers.occurrences.map(\.range), [TimeRange(start: 90, end: 120)])
            XCTAssertEqual(player.markerTimeline.occurrences.isEmpty, isChannel)
        }
    }

    // MARK: Support

    private func player(isChannel: Bool = true) throws -> PlayerViewModel {
        let player = PlayerViewModel()
        if isChannel {
            let now = Date()
            session = LiveChannelSession(
                channelId: "ch",
                dependencies: LiveChannelSession.Dependencies(
                    tune: { _, _ in }, isNotFound: { _ in false },
                    channel: { _ in nil }, neighbour: { _, _ in nil },
                    storedLastChannelId: { nil }, rememberChannel: { _ in }, noteAnswer: { _ in },
                    scheduler: LiveTVManualScheduler()
                )
            )
            player.prepareLiveChannel(session: session)
            player.liveChannelPlay = LiveChannelPlay(
                playKey: "tv:ch:p:1", channel: LiveTVChannel(id: "ch", number: "8", name: "Channel"),
                contentId: "item", tune: try XCTUnwrap(LiveTVOnAir(
                    answer: LiveTVTune(
                        status: "on_air", serverTime: now, lineupRevision: "rev", fileId: "42", mediaItemId: "item",
                        startPositionSeconds: 0, slotEndAt: now.addingTimeInterval(3600),
                        program: LiveTVFixtures.program("p", start: now, end: now.addingTimeInterval(3600))
                    ),
                    receivedAt: now
                ))
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: PlayerVideoSurface(viewModel: player))
        window.isHidden = false
        windows.append(window)
        return player
    }

    private func load(_ stream: Stream, in player: PlayerViewModel, plays: Bool = true) async throws {
        let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "v3_h264_aac", withExtension: "mp4"))
        let file = OfflinePlaybackBuilder.makePreparedPlayback(
            leafContentId: "item", manifest: try manifest(), mediaURL: video, subtitleURLs: [], resumePosition: nil
        )
        let prepared: PreparedPlayback
        let request: StreamRequest
        switch stream {
        case .file:
            prepared = file
            request = StreamRequest(url: video, headers: [:], serverUrl: "", capturedAuth: nil)
        case .serverHLS(let dynamicRange):
            prepared = PreparedPlayback(
                watchDetail: file.watchDetail, selectedVersion: file.selectedVersion, session: file.session,
                protocolV3: PreparedPlaybackV3(
                    playbackAttemptId: "attempt", planAttemptId: "plan", planAttemptKey: "key",
                    outputContextId: nil, serverFeatures: [], plan: try hlsPlan(dynamicRange: dynamicRange)
                )
            )
            request = StreamRequest(
                url: originURL, headers: ["Authorization": RotatingMediaOrigin.initialAuthorization],
                serverUrl: "http://127.0.0.1", capturedAuth: nil
            )
        }
        try await player.loadAether(
            prepared: prepared, streamRequest: request,
            expectedStreamLoadGeneration: player.streamLoadGeneration, shouldPlayWhenReady: plays
        )
    }

    private func manifest() throws -> OfflineManifest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(OfflineManifest.self, from: Data(#"""
        {"download_id": "d", "content_id": "item", "type": "movie", "title": "Film", "quality": "original",
         "media_file_id": "42", "container": "mp4", "codec_video": "h264", "codec_audio": "aac", "duration_seconds": 2}
        """#.utf8))
    }

    private func hlsPlan(dynamicRange: String) throws -> PlaybackV3Plan {
        let decision = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var plan = try XCTUnwrap(decision["playback_plan"] as? [String: Any])
        func edit(_ key: String, _ changes: [String: Any]) throws {
            plan[key] = try XCTUnwrap(plan[key] as? [String: Any]).merging(changes) { $1 }
        }
        plan["delivery"] = PlaybackProtocolV3.PlanDelivery.transcodeHLS
        try edit("stream", ["protocol": "hls", "container": "mpegts", "mime_type": "application/vnd.apple.mpegurl"])
        try edit("timeline", ["source_start_seconds": 0, "player_start_seconds": 0])
        try edit("effective_recipe", ["dynamic_range": dynamicRange])
        return try PlaybackV3FixtureTestSupport.v2Plan(plan)
    }

    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(ready(), "Timed out", file: file, line: line)
    }
}

#if os(tvOS)
/// A TV with Match Content on, which a simulator doesn't have. It notes each
/// change of picture mode the player asks for: true to one of the stream's,
/// false back to the TV's own.
@MainActor
private final class StandInTV {
    var requests: [Bool] = []
    private var criteria: AVDisplayCriteria?
    private var originals: [(Method, IMP)] = []

    init() throws {
        let matches: @convention(block) (AnyObject) -> Bool = { _ in true }
        let get: @convention(block) (AnyObject) -> AVDisplayCriteria? = { [weak self] _ in
            MainActor.assumeIsolated { self?.criteria }
        }
        let set: @convention(block) (AnyObject, AVDisplayCriteria?) -> Void = { [weak self] _, new in
            MainActor.assumeIsolated {
                self?.criteria = new
                self?.requests.append(new != nil)
            }
        }
        for (name, block) in [
            ("isDisplayCriteriaMatchingEnabled", matches as Any),
            ("preferredDisplayCriteria", get as Any),
            ("setPreferredDisplayCriteria:", set as Any),
        ] {
            let method = try XCTUnwrap(class_getInstanceMethod(AVDisplayManager.self, Selector(name)), name)
            originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
        }
    }

    func remove() {
        for (method, original) in originals { method_setImplementation(method, original) }
    }
}
#endif
#endif

import XCTest
@testable import Silo

/// A channel may be paused and rewound, and nothing seeks past the point the
/// channel has reached. The player has many ways to seek; each is checked
/// here against the same limit.
@MainActor
final class LiveChannelSeekTests: XCTestCase {
    private var scheduler: LiveTVManualScheduler!
    private var session: LiveChannelSession!
    /// Where the channel is in its file, give or take the test's own run time.
    private let live: Double = 600
    private let duration: Double = 3600

    override func setUp() async throws {
        scheduler = LiveTVManualScheduler()
    }

    private func tune(position: Double, receivedAt: Date = Date()) throws -> LiveTVOnAir {
        try XCTUnwrap(LiveTVOnAir(
            answer: LiveTVTune(
                status: "on_air", serverTime: receivedAt, lineupRevision: "rev", fileId: "4217", mediaItemId: "item",
                startPositionSeconds: position, slotEndAt: receivedAt.addingTimeInterval(duration - position),
                program: LiveTVFixtures.program("p", start: receivedAt.addingTimeInterval(-position),
                                                end: receivedAt.addingTimeInterval(duration - position))
            ),
            receivedAt: receivedAt
        ))
    }

    /// A player in channel mode, `behind` seconds behind the channel.
    private func channelPlayer(behind: Double = 300) throws -> PlayerViewModel {
        let player = PlayerViewModel()
        let stub = LiveTVTuneStub([{ nil }])
        session = LiveChannelSession(
            channelId: "ch",
            dependencies: LiveChannelSession.Dependencies(
                tune: stub.tune, isNotFound: { _ in false },
                channel: { _ in nil }, neighbour: { _, _ in nil },
                storedLastChannelId: { nil }, rememberChannel: { _ in }, noteAnswer: { _ in },
                scheduler: scheduler
            )
        )
        player.prepareLiveChannel(session: session)
        player.liveChannelPlay = LiveChannelPlay(
            playKey: "tv:ch:p:1", channel: LiveTVChannel(id: "ch", number: "8", name: "Channel"),
            contentId: "item", tune: try tune(position: live)
        )
        player.duration = duration
        player.currentTime = live - behind
        return player
    }

    private func assertAtLivePoint(_ value: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(value, live, file: file, line: line)
        XCTAssertLessThan(value, live + 5, "past the point the channel has reached", file: file, line: line)
    }

    #if os(tvOS)
    func testChannelHidesCompanionEvenWithALibraryOffer() throws {
        let player = try channelPlayer()
        defer { player.cleanup() }
        player.subtitleTracks = [PlayerTrack(
            trackId: 1, kind: .sub, title: nil, lang: "eng", codec: "srt", audioChannelCount: nil,
            bitrate: nil, isDefault: true, isForced: false, isHearingImpaired: false,
            isExternal: false, isSelected: true, ffIndex: 1, srcId: 1
        )]
        player.companion.playbackChanged(
            to: .init(contentId: "episode:1", fileId: 1, attemptId: "attempt", isMovie: false),
            capability: .init(justSaid: true, recaps: false)
        )
        XCTAssertEqual(player.companion.offer, .justSaid)
        XCTAssertNil(player.companionPlayback)
        XCTAssertFalse(TVPlayerMenu.controls(for: player).contains(.catchUp))
    }
    #endif

    // MARK: The limit

    func testASeekBehindTheChannelGoesWhereItWasAsked() throws {
        let player = try channelPlayer()
        player.seekTo(seconds: 120)
        XCTAssertEqual(player.currentTime, 120)
    }

    func testAnAbsoluteSeekStopsAtTheLivePoint() throws {
        // The tvOS scrubber, a chapter jump and a Now Playing position change
        // all seek to an absolute time.
        let player = try channelPlayer()
        player.seekTo(seconds: 3000)
        assertAtLivePoint(player.currentTime)
    }

    /// The server swapped in a version 100 seconds longer, which it starts
    /// 100 seconds further in. A new tune for the same play keeps that.
    func testTheLivePointMovesWithTheVersionTheServerPlays() throws {
        let player = try channelPlayer()
        let versions = try HTTPClient.makeJSONDecoder().decode([FileVersion].self, from: Data(
            #"[{"file_id":4217,"duration":3600},{"file_id":2,"duration":3700}]"#.utf8))
        let detail = WatchDetail(
            contentId: "item", type: "movie", title: "Film", year: nil, overview: nil,
            versions: versions, subtitles: nil, intro: nil, credits: nil, userData: nil,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
        )
        player.bindMarkerReconciliationForTesting(sessionId: "s", detail: detail, version: versions[1])
        player.duration = 3700
        player.updateLiveChannelTune(try tune(position: live), playKey: "tv:ch:p:1")

        player.seekTo(seconds: 3000)
        XCTAssertEqual(player.currentTime, live + 100, accuracy: 5)
    }

    func testSkippingForwardStopsAtTheLivePoint() async throws {
        // The skip buttons, the remote's right press, a keyboard arrow and
        // the Now Playing skip command.
        let player = try channelPlayer(behind: 15)
        player.skipForward(30)
        assertAtLivePoint(player.scrubPreviewTime)
        // Past the skip's debounce, where the seek is committed.
        try await Task.sleep(for: .milliseconds(400))
        assertAtLivePoint(player.currentTime)
    }

    func testAScrubStopsAtTheLivePointWhileDraggingAndWhenReleased() throws {
        let player = try channelPlayer()
        player.beginScrub(fraction: 0.9)
        assertAtLivePoint(player.scrubPreviewTime)
        player.updateScrub(fraction: 1)
        assertAtLivePoint(player.scrubPreviewTime)
        player.endScrub()
        assertAtLivePoint(player.currentTime)
    }

    func testARemoteSessionSeekStopsAtTheLivePoint() throws {
        // A phone controlling this player, or an administrator's command.
        let player = try channelPlayer()
        try player.applySiloControlCommand(SiloControlCommand(name: .seek, seconds: 3000))
        assertAtLivePoint(player.currentTime)
    }

    #if os(iOS) || os(macOS)
    func testATrackpadScrubStopsAtTheLivePoint() throws {
        let player = try channelPlayer(behind: 5)
        player.trackpadScrubBegan()
        player.trackpadScrubMoved(by: CGSize(width: 4000, height: 0))
        player.trackpadScrubEnded(committing: true)
        XCTAssertLessThan(player.currentTime, live + 5)
    }
    #endif

    func testALibraryTitleSeeksWhereItIsAsked() {
        let player = PlayerViewModel()
        player.duration = duration
        player.currentTime = 10
        player.seekTo(seconds: 3000)
        XCTAssertEqual(player.currentTime, 3000)
    }

    // MARK: Behind live

    func testBehindLiveIsMoreThanAStartupDelayBehindTheChannel() throws {
        let now = Date()
        let tune = try tune(position: live, receivedAt: now)
        XCTAssertFalse(LiveChannelSeek.isBehindLive(position: live - 4, tune: tune, now: now))
        XCTAssertTrue(LiveChannelSeek.isBehindLive(position: live - 60, tune: tune, now: now))
        // Paused, the channel moves on without the viewer.
        XCTAssertTrue(LiveChannelSeek.isBehindLive(position: live, tune: tune, now: now.addingTimeInterval(30)))
    }

    // MARK: Where a play starts

    func testAStartBeginsWhereTheChannelIsWhenTheRequestIsBuilt() throws {
        let received = Date()
        let start = LiveChannelStart(tune: try tune(position: 2045, receivedAt: received), followsLivePoint: true)

        // Two and a half seconds went by between the tune and the start.
        XCTAssertEqual(
            start.startPosition(requested: 2045, at: received.addingTimeInterval(2.5)), 2047.5, accuracy: 0.001
        )
    }

    func testAReloadKeepsTheViewersPlaceButNeverPassesTheChannel() throws {
        let received = Date()
        let start = LiveChannelStart(tune: try tune(position: 2045, receivedAt: received), followsLivePoint: false)
        let later = received.addingTimeInterval(60)

        // A viewer who rewound comes back where they were.
        XCTAssertEqual(start.startPosition(requested: 1200, at: later), 1200)
        // A position ahead of the channel is pulled back to it.
        XCTAssertEqual(start.startPosition(requested: 9000, at: later), 2105, accuracy: 0.001)
    }

    // MARK: A start that fails

    func testOnlyAChannelWhoseTitleIsAll4KSaysSo() throws {
        func shown(_ resolutions: [String], reason: String = "no_alternate_version", channel: Bool = true) throws -> String {
            let rows = resolutions.enumerated().map { #"{"file_id":\#($0 + 1),"resolution":"\#($1)"}"# }
            return PlaybackSessionBridge.terminalFailure(
                PlaybackV3Terminal(reason: reason, message: "Server text", retryable: false), onChannel: channel,
                versions: try HTTPClient.makeJSONDecoder().decode(
                    [FileVersion].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
            ).localizedDescription
        }
        let only4K = AppLanguage.string(.tvPlayerStartFailedOnly4K)
        XCTAssertEqual(try shown(["2160p"]), only4K)
        XCTAssertEqual(try shown(["2160p", "4320p"]), only4K)
        XCTAssertEqual(try shown(["2160p", "1080p"]), "Server text")
        XCTAssertEqual(try shown(["2160p"], reason: "transcoding_disabled"), "Server text")
        XCTAssertEqual(try shown(["2160p"], channel: false), "Server text")
    }

    func testARefusalIsNotRetriedAndAPassingFailureIs() {
        XCTAssertFalse(LiveChannelPlay.isTransientStartFailure(
            PlaybackV3TerminalFailure(reason: "policy_denied", message: "No", retryable: false)
        ))
        XCTAssertFalse(LiveChannelPlay.isTransientStartFailure(LiveTVFixtures.notFound))
        XCTAssertFalse(LiveChannelPlay.isTransientStartFailure(
            LiveTVFixtures.problem("adaptation_unavailable", status: 409)
        ))
        XCTAssertFalse(LiveChannelPlay.isTransientStartFailure(APIError.httpError(statusCode: 404)))
        XCTAssertTrue(LiveChannelPlay.isTransientStartFailure(LiveTVFixtures.unreachable))
        XCTAssertTrue(LiveChannelPlay.isTransientStartFailure(LiveTVFixtures.problem("internal_error", status: 500)))
        // The library's storage is away: the file may only be unmounted, so
        // the slot is kept and the start tried again.
        XCTAssertTrue(LiveChannelPlay.isTransientStartFailure(LiveTVFixtures.problem("dependency_unavailable", status: 503)))
        // A replan while the storage is away says the same; a file that is
        // gone does not.
        XCTAssertTrue(LiveChannelPlay.isTransientStartFailure(
            PlaybackV3TerminalFailure(reason: "source_unavailable", message: "Away", retryable: true)
        ))
        XCTAssertFalse(LiveChannelPlay.isTransientStartFailure(
            PlaybackV3TerminalFailure(reason: "source_unavailable", message: "Gone", retryable: false)
        ))
    }

    // MARK: The card before the picture

    func testTheCardStaysUntilThePictureMoves() {
        var picture = LiveChannelPicture()
        // Playing is reported over a picture that still stands.
        picture.note(hasPicture: false, playing: true, clock: 40, paused: false)
        picture.note(hasPicture: true, playing: false, clock: 42, paused: false)
        picture.note(hasPicture: true, playing: true, clock: 42, paused: false)
        picture.note(hasPicture: true, playing: true, clock: 42, paused: false)
        XCTAssertFalse(picture.isShown)
        picture.note(hasPicture: true, playing: true, clock: 42.1, paused: false)
        XCTAssertTrue(picture.isShown)
        // A stall later on does not bring the card back.
        picture.note(hasPicture: true, playing: false, clock: 42.1, paused: false)
        XCTAssertTrue(picture.isShown)
    }

    func testAPauseShowsThePictureThatStands() {
        var picture = LiveChannelPicture()
        picture.note(hasPicture: false, playing: false, clock: 0, paused: true)
        XCTAssertFalse(picture.isShown, "There is no picture yet")
        picture.note(hasPicture: true, playing: false, clock: 0, paused: true)
        XCTAssertTrue(picture.isShown)
    }

    func testAPictureThatNeverMovesIsShownInTheEnd() {
        var picture = LiveChannelPicture()
        picture.note(hasPicture: true, playing: true, clock: 42, paused: false)
        picture.limitReached()
        XCTAssertTrue(picture.isShown)
    }

    // MARK: Another channel

    /// A full stop sends the TV back to its own picture mode, and the next
    /// channel waits for that and for its own mode after it.
    func testAChangeOfChannelIsAReplacementAndNotAFullStop() throws {
        let player = try channelPlayer()
        player.stopLiveChannelPlay(beforeAnother: true)
        XCTAssertFalse(player.aetherPlaybackController.engine.deactivatesAudioSessionOnStop)
        player.stopLiveChannelPlay()
        XCTAssertTrue(player.aetherPlaybackController.engine.deactivatesAudioSessionOnStop)
    }

    // MARK: Pause

    /// The channel plays, and the viewer pauses it.
    private func pausedPlayer(_ pause: (PlayerViewModel) throws -> Void) throws -> PlayerViewModel {
        let player = try channelPlayer(behind: 0)
        player.isLoading = false
        player.isPlaying = true
        try pause(player)
        player.isPlaying = false
        return player
    }

    /// The program that follows, which has been on for as long as the channel is in it.
    private func nextProgram() throws -> LiveChannelPlay {
        LiveChannelPlay(playKey: "tv:ch:q:2", channel: LiveTVChannel(id: "ch", number: "8", name: "Channel"),
                        contentId: "next", tune: try tune(position: live))
    }

    func testAPauseHoldsWhenTheNextProgramBegins() throws {
        var ways: [(String, (PlayerViewModel) throws -> Void)] = [
            ("on screen", { $0.togglePlayPause() }),
            ("the remote's button or a headset", { $0.handleNowPlayingPause() }),
            ("Silo on a phone", { try $0.applySiloControlCommand(SiloControlCommand(name: .pause)) }),
            ("the sleep timer", { $0.sleepTimerDidExpire() }),
        ]
        #if os(tvOS)
        ways.append(("Select on the timeline", { $0.pauseForTimelineSelection() }))
        #endif
        for (way, pause) in ways {
            let player = try pausedPlayer(pause)
            player.startLiveChannelPlay(try nextProgram())
            XCTAssertFalse(player.playsWhenLoaded(true), way)
            // Pressed while it loads, Play is for what loads.
            player.togglePlayPause()
            XCTAssertTrue(player.playsWhenLoaded(true), way)
            player.stopLiveChannelPlay()
        }
    }

    /// Nothing plays between the end of a file and the next program. A press
    /// then is a pause, and the buttons say so.
    func testAPressAtTheEndOfAFilePausesTheNextProgram() throws {
        let player = try channelPlayer(behind: 0)
        player.isLoading = false
        player.isPlaying = true
        player.currentTime = duration
        player.handleEndOfFile()
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.offersPause)

        player.togglePlayPause()
        XCTAssertFalse(player.offersPause)
        player.togglePlayPause()
        XCTAssertTrue(player.offersPause)
        player.togglePlayPause()
        player.startLiveChannelPlay(try nextProgram())
        XCTAssertFalse(player.playsWhenLoaded(true))
        player.stopLiveChannelPlay()

        let film = PlayerViewModel()
        film.hasReachedEndOfFile = true
        XCTAssertFalse(film.offersPause, "A film that ended waits for the viewer")
    }

    func testPlayAfterThePausedProgramEndedJoinsTheChannelWhereItIs() throws {
        for play: (PlayerViewModel) -> Void in [{ $0.togglePlayPause() }, { $0.handleNowPlayingPlay() }] {
            let player = try pausedPlayer { $0.togglePlayPause() }
            play(player)
            XCTAssertFalse(player.isLoading, "The same program goes on where it was paused")

            player.isPlaying = true
            player.togglePlayPause()
            player.isPlaying = false
            // It came up paused at its beginning, some time ago.
            player.liveChannelPlay = try nextProgram()
            player.currentTime = 0
            play(player)
            XCTAssertTrue(player.playsWhenLoaded(true))
            // No stream is there to seek in, so it starts at the live point.
            XCTAssertTrue(player.isLoading)
            player.stopLiveChannelPlay()
        }
    }

    /// The film before leaves the player at once when another program begins,
    /// also when that is the same film again. The same program goes on, as
    /// after a lost connection.
    func testTheSameFilmAgainIsAnotherProgram() throws {
        let player = try channelPlayer()
        let first = try XCTUnwrap(player.liveChannelPlay)
        player.startLiveChannelPlay(first)
        let engine = player.aetherPlaybackController.engine

        engine.deactivatesAudioSessionOnStop = true
        player.startLiveChannelPlay(first)
        XCTAssertTrue(engine.deactivatesAudioSessionOnStop, "The same program keeps what is on screen")

        let slot = LiveTVFixtures.program("q", start: first.tune.receivedAt, end: first.tune.receivedAt.addingTimeInterval(duration))
        let again = try XCTUnwrap(LiveTVOnAir(
            answer: LiveTVTune(
                status: "on_air", serverTime: first.tune.receivedAt, lineupRevision: "rev", fileId: "4217", mediaItemId: "item",
                startPositionSeconds: 0, slotEndAt: first.tune.receivedAt.addingTimeInterval(duration), program: slot
            ),
            receivedAt: first.tune.receivedAt
        ))
        player.startLiveChannelPlay(LiveChannelPlay(
            playKey: "tv:ch:q:2", channel: first.channel, contentId: first.contentId, tune: again
        ))
        XCTAssertFalse(engine.deactivatesAudioSessionOnStop, "Handed over to the next program")
        player.stopLiveChannelPlay()
    }

    func testAPauseInTheLibraryIsNotAChannels() {
        let player = PlayerViewModel()
        player.togglePlayPause()
        player.handleNowPlayingPause()
        XCTAssertTrue(player.playsWhenLoaded(true))
    }

    // MARK: Library-only behaviour

    #if os(tvOS)
    /// Select paused on the timeline, and the program ended meanwhile. The one
    /// on now came up paused, and Select there plays it.
    func testSelectOnTheTimelinePlaysAProgramThatCameUpPaused() throws {
        let player = try pausedPlayer { XCTAssertEqual($0.openTimelineSelection(), true) }
        player.cancelScrub()
        XCTAssertEqual(player.openTimelineSelection(), false, "The same program: Select chooses a place in it")
        player.cancelScrub()

        player.liveChannelPlay = try nextProgram()
        player.currentTime = 0
        XCTAssertNil(player.openTimelineSelection())
        XCTAssertFalse(player.isScrubbing)
        XCTAssertTrue(player.playsWhenLoaded(true))
        player.stopLiveChannelPlay()
    }

    /// Hold Left and Select, in a program that came up paused: it plays from
    /// there. Nothing pressed later starts it again where the channel is.
    func testAPlaceChosenInAProgramThatCameUpPausedIsKept() throws {
        let presses: [(String, (PlayerViewModel) -> Void)] = [
            ("Play", { $0.togglePlayPause() }), ("Select", { _ = $0.openTimelineSelection() }),
        ]
        for (press, act) in presses {
            let player = try pausedPlayer { $0.togglePlayPause() }
            player.liveChannelPlay = try nextProgram()
            XCTAssertTrue(player.liveChannelCameUpPaused, "The Select that ends the hold plays")
            player.beginScrub(fraction: 0.05)
            player.endScrub()
            act(player)
            XCTAssertNil(player.lastLoadRequest, press)
            XCTAssertEqual(player.currentTime, 0.05 * duration, accuracy: 1, press)
            player.stopLiveChannelPlay()
        }
    }

    /// Select pauses on the timeline, and a second Select plays from the new
    /// place. A converted channel needs another stream for that.
    func testSelectPlaysFromANewPlaceThatNeedsAnotherStream() throws {
        let player = try pausedPlayer { $0.pauseForTimelineSelection() }
        player.beginScrub(fraction: 0.1)
        player.endScrub(resumePlayback: true)
        XCTAssertTrue(player.playsWhenLoaded(true))
        player.stopLiveChannelPlay()
    }

    func testPausedTimelineAndChapterAvailabilityMoveWithTheChannel() throws {
        let player = try channelPlayer()
        let received = try XCTUnwrap(player.liveChannelPlay?.tune.receivedAt)
        let initial = try XCTUnwrap(TVChannelTimeline(player, at: received))
        XCTAssertEqual(initial.fraction(of: duration), live / duration, accuracy: 0.0001)
        XCTAssertTrue(initial.hasAired(live))
        XCTAssertFalse(initial.hasAired(live + 60))

        let later = try XCTUnwrap(TVChannelTimeline(player, at: received.addingTimeInterval(60)))
        XCTAssertTrue(later.hasAired(live + 60))
        XCTAssertEqual(later.fraction(of: duration), (live + 60) / duration, accuracy: 0.0001)
        XCTAssertEqual(later.fraction(of: 0), 0)
        XCTAssertEqual(later.fraction(of: live), 1)
        XCTAssertNil(TVChannelTimeline(PlayerViewModel(), at: received))
    }

    func testScheduledMenusLeaveRoomForCaptionsAndKeepSingleStationActions() throws {
        let player = try channelPlayer()
        player.isLoading = false
        player.showControls = true
        let transport = player.tvChannelSubtitleClearance()
        XCTAssertGreaterThan(transport, 0)
        XCTAssertTrue(TVPlayerTransportCluster.FocusTarget.channels.isAvailable(in: player))
        XCTAssertTrue(TVPlayerTransportCluster.FocusTarget.guide.isAvailable(in: player))
        // As Up on the picture: while the lineup is still being read, a step waits for it.
        XCTAssertFalse(LiveTVStore.shared.lineupIsComplete)
        XCTAssertTrue(TVPlayerTransportCluster.FocusTarget.channelUp.isAvailable(in: player))
        XCTAssertFalse(TVPlayerTransportCluster.FocusTarget.channelUp.isAvailable(in: PlayerViewModel()))
        player.tvMenu = .playback
        player.isHUDPresented = true
        XCTAssertGreaterThan(player.tvChannelSubtitleTrailingClearance, 0)
        player.tvPlaybackDetail = .chapters
        XCTAssertGreaterThan(player.tvChannelSubtitleClearance(), transport)
        XCTAssertEqual(player.tvChannelSubtitleTrailingClearance, 0)
        player.isHUDPresented = false
        player.showControls = false
        XCTAssertEqual(player.tvChannelSubtitleClearance(), 0)
        let preview = player.tvChannelSubtitleClearance(showsTimelinePreview: true)
        XCTAssertGreaterThan(preview, 0)
        XCTAssertLessThan(preview, transport)

        let library = PlayerViewModel()
        library.showControls = true
        library.isLoading = false
        XCTAssertEqual(library.tvChannelSubtitleClearance(), 0)
        XCTAssertFalse(TVPlayerTransportCluster.FocusTarget.guide.isAvailable(in: library))
    }

    func testChannelCaptionsWaitForTheLastControlsFadeAndCancelOnReveal() throws {
        let player = try channelPlayer()
        player.isLoading = false
        player.showControls = true
        let raised = player.tvChannelSubtitleClearance()
        XCTAssertGreaterThan(raised, 0)
        let first = player.holdChannelCaptionsForFade()
        player.showControls = false
        XCTAssertEqual(player.tvChannelSubtitleClearance(), raised)

        player.pinControlsVisible()
        XCTAssertNil(player.channelControlsFade)
        let next = player.holdChannelCaptionsForFade()
        player.showControls = false
        first()
        XCTAssertEqual(player.tvChannelSubtitleClearance(), raised)
        next()
        XCTAssertEqual(player.tvChannelSubtitleClearance(), 0)
    }

    func testChapterCardsKeepPreviewSheetsForLibraryPlaybackOnly() throws {
        let manifest = ServerTrickplay(
            fileId: 4217, interval: 10, thumbnailWidth: 20, thumbnailHeight: 20,
            columns: 20, rows: 18, count: 360,
            sheetURLs: [try XCTUnwrap(URL(string: "https://example.invalid/sheet.jpg"))],
            expiresAt: .distantFuture
        )
        let sheets = ServerTrickplaySheets(manifest) { nil }
        let channel = try channelPlayer()
        XCTAssertNil(HUDChaptersPane(viewModel: channel, previews: sheets).previews)
        XCTAssertTrue(HUDChaptersPane(viewModel: PlayerViewModel(), previews: sheets).previews === sheets)
    }
    #endif

    func testAChannelPlaysAtNormalSpeedWhateverTheProfileSet() throws {
        let player = try channelPlayer()
        player.setPlaybackSpeed(2)
        try player.applySiloControlCommand(.setPlaybackSpeed(2))
        let state = player.makeSiloControlPlaybackState(contentId: "item")
        XCTAssertEqual(state.supportsPlaybackSpeed, false)
        XCTAssertEqual(state.playbackSpeed, 1)
        XCTAssertEqual(player.effectivePlaybackSpeed, 1)
        XCTAssertEqual(player.nominalPlaybackSpeed, 1)
    }

    func testAFilesEndGoesToTheTunerAndStartsNoNextUp() throws {
        let player = try channelPlayer()
        player.currentTime = duration

        player.handleEndOfFile()

        XCTAssertFalse(player.showNextUpScreen)
        XCTAssertNil(player.error)
        XCTAssertTrue(player.hasReachedEndOfFile)
    }

    func testAChannelWritesNoResumePointAndNoTrackChoiceForTheLibraryTitle() throws {
        // Both library writes the player can make (the resume point a
        // session renewal syncs, the track choice a pick remembers) ask this.
        XCTAssertTrue(PlayerViewModel().writesLibraryState)
        XCTAssertFalse(try channelPlayer().writesLibraryState)
    }

    func testChannelModeOutlivesItsSession() throws {
        let player = try channelPlayer()
        session = nil

        // The session is held weakly; nothing of a library title comes back
        // on when it goes first.
        XCTAssertTrue(player.isLiveChannelPlayback)
        XCTAssertFalse(player.writesLibraryState)
        XCTAssertEqual(player.nominalPlaybackSpeed, 1)
    }

    // MARK: A stream that stops

    func testAStreamThatEndsShortOfItsFileIsNotTakenForTheProgramsEnd() throws {
        // A connection reset at 20 minutes of an hour: the channel must try
        // again, not sit dark until the slot is over.
        let player = try channelPlayer(behind: 0)
        player.currentTime = 1200

        player.handleEndOfFile()

        XCTAssertFalse(player.hasReachedEndOfFile)
        XCTAssertNil(player.error, "the channel's card shows, not the error wall")
        XCTAssertTrue(LiveChannelPlay.endedEarly(position: 0, duration: 3600))
        XCTAssertTrue(LiveChannelPlay.endedEarly(position: 1200, duration: 3600))
        XCTAssertFalse(LiveChannelPlay.endedEarly(position: 3597, duration: 3600))
        XCTAssertFalse(LiveChannelPlay.endedEarly(position: 1200, duration: 0), "an unknown length ends as reported")
    }

    // MARK: A stream the system took away

    func testATuneRestartsATornDownStreamAtTheViewersPlaceAndNothingElse() {
        // Paused, in the background for two minutes: the stream is gone and
        // the tune on return names the same program.
        XCTAssertEqual(
            LiveChannelRestore.restartPosition(transportTornDown: true, loadInFlight: false, fileEnded: false, position: 2752),
            2752
        )
        // A stream that is there is left alone, and so is a start on its way.
        XCTAssertNil(LiveChannelRestore.restartPosition(
            transportTornDown: false, loadInFlight: false, fileEnded: false, position: 2752
        ))
        XCTAssertNil(LiveChannelRestore.restartPosition(
            transportTornDown: true, loadInFlight: true, fileEnded: false, position: 2752
        ))
        XCTAssertNil(LiveChannelRestore.restartPosition(
            transportTornDown: true, loadInFlight: false, fileEnded: true, position: 2752
        ))
    }

    func testGoToLiveSeeksAReadyStreamAndRestartsOneThatIsGone() {
        XCTAssertEqual(
            LiveChannelRestore.goLive(livePosition: 2900, duration: 3600, transportReady: true, fileEnded: false),
            .seek(2900)
        )
        // Torn down: a seek has nothing to land on.
        XCTAssertEqual(
            LiveChannelRestore.goLive(livePosition: 2900, duration: 3600, transportReady: false, fileEnded: false),
            .restart
        )
        // The file ended at its own end: the next program is the tuner's.
        XCTAssertEqual(
            LiveChannelRestore.goLive(livePosition: 3599, duration: 3600, transportReady: true, fileEnded: true),
            .nothing
        )
        // Paused in a version shorter than its slot, which the channel is past.
        XCTAssertEqual(
            LiveChannelRestore.goLive(livePosition: 3700, duration: 3600, transportReady: true, fileEnded: false),
            .nothing
        )
    }
}

import XCTest
@testable import Silo

/// The player's sleep timer pickers (the iPhone settings sheet and the Apple
/// TV menu) drive the timer with one call per pick: a duration starts it
/// over, and Off, which is 0, cancels it.
@MainActor
final class SleepTimerTests: XCTestCase {
    func testPickingADurationRestartsTheTimerAndOffCancelsIt() {
        let timer = SleepTimer()
        addTeardownBlock { @MainActor in timer.cancel() }

        timer.start(minutes: 15)
        XCTAssertTrue(timer.isActive)
        XCTAssertEqual(timer.mode, .minutes(15))
        XCTAssertEqual(timer.activePresetMinutes, 15)
        XCTAssertFalse(timer.isEndOfChapter)
        XCTAssertEqual(timer.remainingSeconds, 15 * 60)
        XCTAssertEqual(timer.selectedDurationOption, 15)

        timer.start(minutes: 5)
        XCTAssertTrue(timer.isActive)
        XCTAssertEqual(timer.mode, .minutes(5))
        XCTAssertEqual(timer.activePresetMinutes, 5)
        XCTAssertEqual(timer.remainingSeconds, 5 * 60)
        XCTAssertEqual(timer.selectedDurationOption, 5)

        timer.start(minutes: 0)
        XCTAssertFalse(timer.isActive)
        XCTAssertEqual(timer.mode, .off)
        XCTAssertNil(timer.activePresetMinutes)
        XCTAssertEqual(timer.remainingSeconds, 0)
        XCTAssertEqual(timer.selectedDurationOption, 0)
    }

    func testEndOfChapterModeTracksCountdownAndTriggersCallbackOnce() {
        let timer = SleepTimer()
        addTeardownBlock { @MainActor in timer.cancel() }
        var fireCount = 0
        timer.configure { fireCount += 1 }

        timer.startEndOfChapter(remainingSeconds: 420)
        XCTAssertTrue(timer.isActive)
        XCTAssertTrue(timer.isEndOfChapter)
        XCTAssertEqual(timer.mode, .endOfChapter)
        XCTAssertNil(timer.activePresetMinutes)
        XCTAssertEqual(timer.selectedDurationOption, 0)
        XCTAssertEqual(timer.remainingSeconds, 420)

        timer.updateEndOfChapterRemaining(180)
        XCTAssertEqual(timer.remainingSeconds, 180)

        timer.triggerEndOfChapter()
        XCTAssertEqual(fireCount, 1)
        XCTAssertFalse(timer.isActive)
        XCTAssertEqual(timer.mode, .off)
        XCTAssertEqual(timer.remainingSeconds, 0)

        // Second trigger after firing is a no-op.
        timer.triggerEndOfChapter()
        XCTAssertEqual(fireCount, 1)
    }

    func testTimelineChapterMetricsAndEndOfChapterPolicy() {
        let chapters = [
            AudioPlaybackChapter(index: 0, title: "Prologue", startSeconds: 0, endSeconds: 600, trackIndex: 0),
            AudioPlaybackChapter(index: 1, title: "Chapter 1", startSeconds: 600, endSeconds: 1800, trackIndex: 0),
            AudioPlaybackChapter(index: 2, title: "Chapter 2", startSeconds: 1800, endSeconds: 3000, trackIndex: 0),
        ]
        let totalDuration = 3000.0

        XCTAssertEqual(AudioPlaybackTimeline.chapterDuration(at: 0, in: chapters, totalDuration: totalDuration), 600)
        XCTAssertEqual(AudioPlaybackTimeline.chapterDuration(at: 1, in: chapters, totalDuration: totalDuration), 1200)
        XCTAssertEqual(AudioPlaybackTimeline.chapterRemaining(at: 900, in: chapters, totalDuration: totalDuration), 900)
        XCTAssertEqual(AudioPlaybackTimeline.chapterProgress(at: 900, in: chapters, totalDuration: totalDuration) ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(AudioPlaybackTimeline.speedAdjustedDuration(900, rate: 1.5), 600, accuracy: 0.0001)

        XCTAssertTrue(AudioPlaybackTimeline.isChapterCompleted(
            at: 0, currentChapterIndex: 1, globalTime: 900, in: chapters, totalDuration: totalDuration
        ))
        XCTAssertFalse(AudioPlaybackTimeline.isChapterCompleted(
            at: 1, currentChapterIndex: 1, globalTime: 900, in: chapters, totalDuration: totalDuration
        ))
        XCTAssertFalse(AudioPlaybackTimeline.isChapterCompleted(
            at: 2, currentChapterIndex: 1, globalTime: 900, in: chapters, totalDuration: totalDuration
        ))

        // Mid-chapter at 1.5x reports wall-clock seconds remaining.
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 900,
                currentChapterID: chapters[1].id,
                targetChapterID: chapters[1].id,
                chapters: chapters,
                totalDuration: totalDuration,
                playbackRate: 1.5
            ),
            .remaining(600)
        )
        // Within boundary lead fires before next chapter leaks.
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 1799.9,
                currentChapterID: chapters[1].id,
                targetChapterID: chapters[1].id,
                chapters: chapters,
                totalDuration: totalDuration,
                playbackRate: 1.0
            ),
            .fire
        )
        // Crossing into the next chapter also fires.
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 1800.2,
                currentChapterID: chapters[2].id,
                targetChapterID: chapters[1].id,
                chapters: chapters,
                totalDuration: totalDuration,
                playbackRate: 1.0
            ),
            .fire
        )
        // Unknown target cancels cleanly.
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 900,
                currentChapterID: chapters[1].id,
                targetChapterID: "missing",
                chapters: chapters,
                totalDuration: totalDuration,
                playbackRate: 1.0
            ),
            .cancel
        )
    }

    #if DEBUG
    func testAudioPlayerEndOfChapterSleepAdjustsWithSpeedAndReanchorsOnSeek() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(OfflineManifest.self, from: Data("""
        {"download_id":"eoc-1","content_id":"book-eoc","type":"audiobook","title":"Dune","quality":"original","media_file_id":"42",
         "chapters":[
           {"index":0,"title":"Chapter 1","start_seconds":0,"end_seconds":600},
           {"index":1,"title":"Chapter 2","start_seconds":600,"end_seconds":1800}
         ]}
        """.utf8))
        let record = DownloadRecord(
            id: "eoc-1", contentId: "book-eoc", episodeId: nil, batchId: nil, mediaFileId: "42",
            format: "original", serverStatus: "ready", localStatus: .completed, fileSize: 1, bytesDownloaded: 1,
            mediaFilename: "media.m4a", manifestFilename: "manifest.json", posterFilename: nil,
            backdropFilename: nil, logoFilename: nil, subtitleFilenames: [:], title: "Dune",
            subtitle: "Frank Herbert", type: "audiobook", seriesId: nil, posterThumbhash: nil,
            container: "mp4", stableIdentity: nil, registeredAt: Date(), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        let context = try XCTUnwrap(AudiobookPlaybackContext(
            download: record, manifest: manifest, posterUrl: nil, resumePositionSeconds: 300
        ))
        let player = AudioPlayerViewModel()
        addTeardownBlock { @MainActor in player.cancelSleepTimer() }
        player.installPreviewSession(context: context, currentTime: 300, isPlaying: true, playbackRate: 1.0)

        XCTAssertTrue(player.canSleepEndOfChapter)
        player.startSleepEndOfChapter()
        XCTAssertTrue(player.sleepTimer.isEndOfChapter)
        XCTAssertEqual(player.sleepTimer.remainingSeconds, 300)

        // Speeding up to 1.5x recalculates wall-clock remaining seconds immediately.
        player.setPlaybackRate(1.5)
        XCTAssertEqual(player.sleepTimer.remainingSeconds, 200)

        // Requesting an explicit seek does not mutate the committed chapter target
        // until the seek actually commits; committing re-anchors to Chapter 2.
        let chapter1ID = try XCTUnwrap(context.chapters.first?.id)
        let chapter2ID = try XCTUnwrap(context.chapters.last?.id)
        player.seek(to: 900)
        XCTAssertTrue(player.sleepTimer.isEndOfChapter)
        XCTAssertEqual(player.sleepEndOfChapterTargetIDForTesting, chapter1ID)

        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        XCTAssertTrue(player.sleepTimer.isEndOfChapter)
        XCTAssertEqual(player.sleepEndOfChapterTargetIDForTesting, chapter2ID)
        XCTAssertEqual(player.sleepTimer.remainingSeconds, 600)

        // Automatic non-explicit track commit must not re-anchor away from Chapter 2.
        player.commitPlayheadForTesting(at: 100, isExplicitSeek: false)
        XCTAssertEqual(player.sleepEndOfChapterTargetIDForTesting, chapter2ID)

        player.cancelSleepTimer()
        XCTAssertFalse(player.sleepTimer.isActive)
    }

    func testEndOfChapterSleepPreservedUntilChapterlessSeekCommits() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(OfflineManifest.self, from: Data("""
        {"download_id":"eoc-2","content_id":"book-eoc-2","type":"audiobook","title":"Dune","quality":"original","media_file_id":"42",
         "chapters":[
           {"index":0,"title":"Chapter 1","start_seconds":10,"end_seconds":600},
           {"index":1,"title":"Chapter 2","start_seconds":600,"end_seconds":1800}
         ]}
        """.utf8))
        let record = DownloadRecord(
            id: "eoc-2", contentId: "book-eoc-2", episodeId: nil, batchId: nil, mediaFileId: "42",
            format: "original", serverStatus: "ready", localStatus: .completed, fileSize: 1, bytesDownloaded: 1,
            mediaFilename: "media.m4a", manifestFilename: "manifest.json", posterFilename: nil,
            backdropFilename: nil, logoFilename: nil, subtitleFilenames: [:], title: "Dune",
            subtitle: "Frank Herbert", type: "audiobook", seriesId: nil, posterThumbhash: nil,
            container: "mp4", stableIdentity: nil, registeredAt: Date(), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        let context = try XCTUnwrap(AudiobookPlaybackContext(
            download: record, manifest: manifest, posterUrl: nil, resumePositionSeconds: 700
        ))
        let player = AudioPlayerViewModel()
        addTeardownBlock { @MainActor in player.cancelSleepTimer() }
        player.installPreviewSession(context: context, currentTime: 700, isPlaying: true, playbackRate: 1.0)
        player.startSleepEndOfChapter()

        let chapter2ID = try XCTUnwrap(context.chapters.last?.id)
        // Seeking to 0s (before Chapter 1 starts at 10s) must keep the committed
        // Chapter 2 timer intact while the seek is still negotiating.
        player.seek(to: 0)
        XCTAssertTrue(player.sleepTimer.isEndOfChapter)
        XCTAssertEqual(player.sleepEndOfChapterTargetIDForTesting, chapter2ID)

        // Once the explicit seek to a chapterless position commits, cancel the timer.
        player.commitPlayheadForTesting(at: 0, isExplicitSeek: true)
        XCTAssertFalse(player.sleepTimer.isActive)
        XCTAssertFalse(player.sleepTimer.isEndOfChapter)
        XCTAssertNil(player.sleepEndOfChapterTargetIDForTesting)
    }
    #endif

    func testPlayheadTickFilterDropsStartupZeroTickDuringResume() {
        // Resuming at chapter 26 (18_500s): Aether emits 0.0 / early startup ticks
        // before its first decoded packet at the resume point lands.
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0, currentTime: 18_500, seekWindow: nil),
            .ignore
        )
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0.25, currentTime: 18_500, seekWindow: nil),
            .ignore
        )
        // Once the engine reaches the resume point (or within jitter tolerance), accept it.
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 18_499.5, currentTime: 18_500, seekWindow: nil),
            .accept(clearsSeekWindow: false)
        )
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 18_500.2, currentTime: 18_500, seekWindow: nil),
            .accept(clearsSeekWindow: false)
        )
    }

    func testPlayheadTickFilterAllowsZeroStartFromBeginning() {
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0, currentTime: 0, seekWindow: nil),
            .accept(clearsSeekWindow: false)
        )
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0.2, currentTime: 0, seekWindow: nil),
            .accept(clearsSeekWindow: false)
        )
    }

    func testPlayheadTickFilterDropsStaleOriginAndZeroAfterBackwardSeek() {
        // User jumped back from chapter 26 (18_500s) to chapter 5 (3_000s).
        let window = AudioPlayheadTickFilter.SeekWindow(origin: 18_500, target: 3_000)

        // Queued pre-seek tick from chapter 26 is rejected.
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 18_500.2, currentTime: 3_000, seekWindow: window),
            .ignore
        )
        // Transient 0.0 tick from a replan/track reload is also rejected.
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0, currentTime: 3_000, seekWindow: window),
            .ignore
        )
        // Landing at chapter 5 accepts and clears the seek window.
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 3_000.1, currentTime: 3_000, seekWindow: window),
            .accept(clearsSeekWindow: true)
        )

        // Explicit backward seek all the way to 0.0 still accepts 0.0 while dropping 18_500.
        let toStart = AudioPlayheadTickFilter.SeekWindow(origin: 18_500, target: 0)
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 18_500.1, currentTime: 0, seekWindow: toStart),
            .ignore
        )
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: 0, currentTime: 0, seekWindow: toStart),
            .accept(clearsSeekWindow: true)
        )
    }

    func testPlayheadTickFilterRejectsInvalidCandidates() {
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: .nan, currentTime: 100, seekWindow: nil),
            .ignore
        )
        XCTAssertEqual(
            AudioPlayheadTickFilter.evaluate(candidate: -1, currentTime: 0, seekWindow: nil),
            .ignore
        )
    }

    func testChapterEndHonorsExplicitEndSecondsWithGapsAndEarlyFinalEnd() {
        let chapters = [
            AudioPlaybackChapter(index: 0, title: "Ch 1", startSeconds: 0, endSeconds: 500, trackIndex: 0),
            AudioPlaybackChapter(index: 1, title: "Ch 2", startSeconds: 600, endSeconds: 1_100, trackIndex: 0),
        ]
        // Gap between 500 and 600: chapter 1 ends at 500, not 600.
        XCTAssertEqual(AudioPlaybackTimeline.chapterEnd(at: 0, in: chapters, totalDuration: 1_500), 500)
        XCTAssertEqual(AudioPlaybackTimeline.chapterDuration(at: 0, in: chapters, totalDuration: 1_500), 500)
        // Early final chapter end before totalDuration (1500): ends at 1100, not 1500.
        XCTAssertEqual(AudioPlaybackTimeline.chapterEnd(at: 1, in: chapters, totalDuration: 1_500), 1_100)
        XCTAssertEqual(AudioPlaybackTimeline.chapterDuration(at: 1, in: chapters, totalDuration: 1_500), 500)

        // End-of-Chapter sleep fires at chapter 1's explicit end (500), not waiting until 600.
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 499.9,
                currentChapterID: chapters[0].id,
                targetChapterID: chapters[0].id,
                chapters: chapters,
                totalDuration: 1_500,
                playbackRate: 1.0
            ),
            .fire
        )
    }

    func testChapterEndIgnoresEqualStartSiblingAndUsesNextStrictlyLaterStart() {
        let chapters = [
            AudioPlaybackChapter(index: 0, title: "Intro", startSeconds: 0, endSeconds: 600, trackIndex: 0),
            AudioPlaybackChapter(index: 1, title: "Part 1", startSeconds: 0, endSeconds: nil, trackIndex: 0),
            AudioPlaybackChapter(index: 2, title: "Chapter 2", startSeconds: 600, endSeconds: 1_200, trackIndex: 0),
        ]
        XCTAssertNil(AudioPlaybackTimeline.chapterIndex(at: -1, in: chapters))
        XCTAssertEqual(AudioPlaybackTimeline.chapterIndex(at: 300, in: chapters), 0)
        XCTAssertEqual(AudioPlaybackTimeline.chapterIndex(at: 600, in: chapters), 2)
        XCTAssertEqual(AudioPlaybackTimeline.chapterEnd(at: 0, in: chapters, totalDuration: 1_200), 600)
        XCTAssertEqual(AudioPlaybackTimeline.chapterDuration(at: 0, in: chapters, totalDuration: 1_200), 600)
        XCTAssertEqual(AudioPlaybackTimeline.chapterProgress(at: 300, in: chapters, totalDuration: 1_200), 0.5)
        XCTAssertEqual(
            AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: 300,
                currentChapterID: chapters[0].id,
                targetChapterID: chapters[0].id,
                chapters: chapters,
                totalDuration: 1_200,
                playbackRate: 1.0
            ),
            .remaining(300)
        )

        let trailingDuplicates = [
            AudioPlaybackChapter(index: 0, title: "Only", startSeconds: 0, endSeconds: 450, trackIndex: 0),
            AudioPlaybackChapter(index: 1, title: "Duplicate", startSeconds: 0, endSeconds: nil, trackIndex: 0),
        ]
        XCTAssertEqual(AudioPlaybackTimeline.chapterEnd(at: 0, in: trailingDuplicates, totalDuration: 900), 450)
        XCTAssertEqual(AudioPlaybackTimeline.chapterEnd(at: 1, in: trailingDuplicates, totalDuration: 900), 900)
    }

    func testCompactDurationLabelAndMiniPlayerSubtitleSubMinuteAndMetadataFallback() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(AudioFullPlayerView.compactDurationLabel(30, locale: en), "0:30")
        XCTAssertEqual(AudioFullPlayerView.compactDurationLabel(0.4, locale: en), "0:01")
        XCTAssertEqual(AudioFullPlayerView.compactDurationLabel(60, locale: en), "1m")
        XCTAssertEqual(AudioChaptersSheet.chapterDurationLabel(45, locale: en), "0:45")

        // Book with valid duration but no author or chapter still appends
        // remaining time on regular-width mini shelves, using sub-minute clock format.
        let expanded = AudioMiniPlayerLayout.subtitleText(
            chapterTitle: nil,
            authorSubtitle: nil,
            currentTime: 120,
            remainingSeconds: 45,
            showsRemainingTime: true,
            locale: en
        )
        XCTAssertTrue(expanded.hasPrefix("2:00 · "), "Expected elapsed prefix, got \(expanded)")
        XCTAssertTrue(expanded.contains("0:45"), "Expected sub-minute remaining time, got \(expanded)")

        let compact = AudioMiniPlayerLayout.subtitleText(
            chapterTitle: nil,
            authorSubtitle: nil,
            currentTime: 120,
            remainingSeconds: 45,
            showsRemainingTime: false,
            locale: en
        )
        XCTAssertEqual(compact, "2:00")
    }

    func testDeferredTrackEndRetryPolicy() {
        // Failed/canceled seek left the same ended track installed -> retry EOF.
        XCTAssertTrue(AudioPlayerViewModel.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: nil,
            deferredTrackEndEpoch: 1,
            activeEngineEpoch: 1,
            isEnded: true
        ))
        // Still waiting on a newer in-flight seek -> keep deferring.
        XCTAssertFalse(AudioPlayerViewModel.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: 900,
            deferredTrackEndEpoch: 1,
            activeEngineEpoch: 1,
            isEnded: true
        ))
        // Engine track was replaced or torn down -> do not retry stale EOF.
        XCTAssertFalse(AudioPlayerViewModel.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: nil,
            deferredTrackEndEpoch: 1,
            activeEngineEpoch: 2,
            isEnded: true
        ))
        XCTAssertFalse(AudioPlayerViewModel.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: nil,
            deferredTrackEndEpoch: 1,
            activeEngineEpoch: nil,
            isEnded: true
        ))
        // Track is no longer ended (e.g. resumed/repositioned) -> do not retry.
        XCTAssertFalse(AudioPlayerViewModel.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: nil,
            deferredTrackEndEpoch: 1,
            activeEngineEpoch: 1,
            isEnded: false
        ))
    }
}

/// What the player does when the sleep timer runs out.
@MainActor
final class SleepTimerExpiryTests: XCTestCase {
    /// An episode that ends a few seconds before the timer runs out starts
    /// Up Next's countdown. The pause at zero cannot stop it, because the
    /// item has already ended, so the countdown itself has to stop or the
    /// next episode starts while the viewer sleeps.
    func testExpiryDuringTheUpNextCountdownStopsIt() throws {
        let harness = try PlayerSettingsHarness()
        let model = try startCountdown(settings: harness.settings)
        defer { model.cleanup() }

        model.sleepTimerDidExpire()

        XCTAssertNil(model.nextUpCountdownSeconds)
    }

    func testTurningOffAutoplayInSettingsStopsAnActiveCountdown() async throws {
        let harness = try PlayerSettingsHarness()
        let model = try startCountdown(settings: harness.settings)
        defer { model.cleanup() }
        let initial = try XCTUnwrap(model.nextUpCountdownSeconds)

        // The player's startup refresh reads back the change made in Mac Settings.
        // The fake records writes but normally returns an empty settings response.
        harness.transport.onWrite = { [weak transport = harness.transport] write in
            guard write.key == .playbackAutoPlayNext else { return }
            transport?.effective = [
                .init(key: SettingKey.playbackNextUpEnabled.rawValue, value: .bool(true), source: .scope(.profile), scope: .profile),
                .init(key: write.key.rawValue, value: write.value, source: .scope(.profileDevice), scope: .profileDevice)
            ]
        }
        harness.settings.setAutoPlayNextEpisode(false)
        XCTAssertFalse(model.settings.autoPlayNextEpisode)
        try await waitUntil("the next countdown tick") { model.nextUpCountdownSeconds != initial }

        XCTAssertFalse(model.settings.autoPlayNextEpisode, "The settings refresh must preserve the saved choice")
        XCTAssertNil(model.nextUpCountdownSeconds)
        XCTAssertEqual(model.nextUpEpisode?.contentId, "synthetic-episode-b", "Play Now remains available")
    }

    func testCountdownResumesAfterAnUnchangedSettingsRefresh() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [.init(
            key: SettingKey.playbackNextUpEnabled.rawValue, value: .bool(true),
            source: .scope(.profileDevice), scope: .profileDevice
        )]
        let gate = SettingsWriteGate()
        await gate.block()
        harness.transport.effectiveGate = gate
        let model = try startCountdown(settings: harness.settings)
        defer { model.cleanup() }

        // Hold the startup read across a tick. A hidden countdown cannot advance.
        await gate.waitUntilEntered()
        try await waitUntil("countdown suspended during the read") { model.nextUpCountdownSeconds == nil }
        await gate.release()
        try await waitUntil("countdown resumes after On is confirmed") {
            model.nextUpCountdownSeconds != nil
        }
    }

    private func startCountdown(settings: PlayerSettings) throws -> PlayerViewModel {
        let episode = try HTTPClient.makeJSONDecoder().decode(EpisodeListItem.self, from: Data(
            #"{"content_id":"synthetic-episode-b","season_number":1,"episode_number":2,"title":"Next"}"#.utf8
        ))
        settings.setNextUpEnabled(true)
        let model = PlayerViewModel(settings: settings)
        model.nextUpEpisode = PlayerNextUpEpisode(episode: episode, seriesId: "synthetic-series", seriesTitle: "Series")
        model.duration = 2_600
        model.currentTime = 2_600
        model.handleEndOfFile()
        XCTAssertTrue(model.showNextUpScreen)
        XCTAssertNotNil(model.nextUpCountdownSeconds, "the next episode counts down")
        return model
    }
}

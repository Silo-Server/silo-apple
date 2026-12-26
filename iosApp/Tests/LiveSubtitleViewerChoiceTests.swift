import XCTest
@testable import Silo

/// What the viewer does while an AI subtitle job runs outranks what the
/// player puts back when the job ends. Runs the production coordinator and
/// adapters on a real player model.
@MainActor
final class LiveSubtitleViewerChoiceTests: XCTestCase {
    private func subtitle(_ id: Int64, _ language: String) -> PlayerTrack {
        PlayerTrack(
            trackId: id, kind: .sub, title: nil, lang: language, codec: "subrip",
            audioChannelCount: nil, bitrate: nil, isDefault: false, isForced: false,
            isHearingImpaired: false, isExternal: false, isSelected: false, ffIndex: Int(id), srcId: nil
        )
    }

    private func accept(on player: PlayerViewModel, job: String = "42") {
        player.subtitleAI.seedAcceptedJobForTesting(SubtitleJob(
            id: job, mediaFileId: 1, kind: .translate, sourceIndex: 0, sourceLanguage: nil,
            targetLanguage: "es", engine: nil, model: nil, status: .running, progress: 0,
            progressMessage: nil, resultSubtitleId: nil, errorMessage: nil, createdAt: nil, updatedAt: nil
        ))
    }

    private func streamFirstCues(on player: PlayerViewModel, job: String = "42") {
        player.subtitleAI.handle(.started(.init(
            fileId: 1, jobId: nil, trackKey: "ai-\(job)", language: "es", label: "Spanish", totalCues: 10
        )))
        player.subtitleAI.handle(.cues(.init(
            trackKey: "ai-\(job)", cues: [PlaybackRealtimeSubtitleCue(start: 10, end: 12, text: "hola")], done: 1, total: 10
        )))
    }

    private func selectionAfterASocketDrop(
        pickingWhileQueued early: ((PlayerViewModel) -> Void)? = nil,
        picking pick: ((PlayerViewModel) -> Void)?
    ) throws -> Int64? {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        let english = subtitle(1, "en")
        player.subtitleTracks = [english, subtitle(2, "fr")]
        player.selectSubtitle(english)
        player.subtitleAI.beginSubmitWindowForTesting()
        accept(on: player)
        early?(player)
        streamFirstCues(on: player)
        if early == nil {
            XCTAssertTrue(SubtitleTrackIdSpace.isAILive(try XCTUnwrap(player.selectedSubtitleId)))
        } else {
            XCTAssertEqual(player.selectedSubtitleId, 2, "the job starting does not take over")
            XCTAssertTrue(player.subtitleAI.viewerPickedSinceSubmit)
        }
        pick?(player)
        player.subtitleAI.realtimeDidBecomeUnavailable()
        return player.selectedSubtitleId
    }

    func testALostLiveTranslationKeepsTheSubtitleTheViewerPickedMeanwhile() throws {
        XCTAssertEqual(try selectionAfterASocketDrop(picking: nil), 1, "back to English")
        XCTAssertNil(try selectionAfterASocketDrop(picking: { $0.disableSubtitles() }), "Off stays off")
        let pickFrench: (PlayerViewModel) -> Void = { player in
            player.selectSubtitle(player.subtitleTracks.first { $0.trackId == 2 }!)
        }
        XCTAssertEqual(try selectionAfterASocketDrop(picking: pickFrench), 2, "French stays")
        XCTAssertEqual(
            try selectionAfterASocketDrop(pickingWhileQueued: pickFrench, picking: nil), 2,
            "French, picked before the job started, stays"
        )
    }

    /// A finished job turns its subtitle on unless the viewer's last choice
    /// since is another one. An Off they went back on must not count again
    /// when the live track is lost and the player puts English back.
    func testOnlyAPickAwayFromTheLiveTrackCountsAsTheViewersChoice() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        let english = subtitle(1, "en")
        player.subtitleTracks = [english]
        player.selectSubtitle(english)
        let atSubmit = player.subtitlePickGeneration
        player.subtitleAI.beginSubmitWindowForTesting()
        accept(on: player)
        streamFirstCues(on: player)
        XCTAssertFalse(player.viewerPickedSubtitle(since: atSubmit))
        let live = try XCTUnwrap(player.subtitleTracks.first { SubtitleTrackIdSpace.isAILive($0.trackId) })
        player.disableSubtitles()
        XCTAssertTrue(player.viewerPickedSubtitle(since: atSubmit))
        player.selectSubtitle(live)
        XCTAssertFalse(player.viewerPickedSubtitle(since: atSubmit))
        player.subtitleAI.realtimeDidBecomeUnavailable()
        XCTAssertEqual(player.selectedSubtitleId, 1, "the player put English back")
        XCTAssertFalse(player.viewerPickedSubtitle(since: atSubmit))
    }

    /// A second job can start while the first one's live track still waits
    /// for its stored subtitle. That track is nothing to go back to.
    func testLosingASecondJobGoesBackToTheSubtitleFromBeforeTheFirst() {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        let english = subtitle(1, "en")
        player.subtitleTracks = [english]
        player.selectSubtitle(english)
        for job in ["42", "43"] {
            player.subtitleAI.beginSubmitWindowForTesting()
            accept(on: player, job: job)
            streamFirstCues(on: player, job: job)
            guard job == "42" else { break }
            player.subtitleAI.handle(.completed(.init(
                trackKey: "ai-42", subtitleId: 555, language: "es", label: "Spanish"
            )))
        }
        player.subtitleAI.realtimeDidBecomeUnavailable()
        XCTAssertEqual(player.selectedSubtitleId, 1)
    }

    /// The first job's live row closes late while its stored subtitle is
    /// still on its way. A second job's cues use the same buffer by then.
    func testALateCloseOfTheFirstJobKeepsTheSecondJobsCues() async {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.deferredLiveSubtitleCloseWait = .milliseconds(20)
        let first = player.installLiveSubtitleTrackRow(ordinal: 0, label: "Spanish", language: "es")
        player.armDeferredLiveSubtitleClose(trackId: first)
        let second = player.installLiveSubtitleTrackRow(ordinal: 1, label: "French", language: "fr")
        var cues = LiveSubtitleTrack()
        player.feedLiveSubtitleCue(cues.makeCue(start: 10, end: 12, text: "salut")!)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.livePrimarySubtitleCues.count, 1)
        XCTAssertEqual(player.subtitleTracks.map(\.trackId), [second])
    }

    private func playsAfterFirstCues(viewer: (PlayerViewModel) -> Void) -> Bool {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.isPlaying = true
        player.subtitleAI.beginSubmitWindowForTesting()
        player.isPlaying = false
        XCTAssertFalse(player.aetherPlaybackController.shouldPlayWhenReady, "the submit pauses")
        viewer(player)
        accept(on: player)
        streamFirstCues(on: player)
        return player.aetherPlaybackController.shouldPlayWhenReady
    }

    func testFirstCuesDoNotResumeAVideoTheViewerPausedMeanwhile() {
        XCTAssertTrue(playsAfterFirstCues { _ in }, "the job's own pause ends")
        XCTAssertFalse(playsAfterFirstCues { player in
            player.togglePlayPause()
            player.isPlaying = true
            player.togglePlayPause()
        })
    }
}

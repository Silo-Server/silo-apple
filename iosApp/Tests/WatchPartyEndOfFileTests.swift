import AetherEngine
import XCTest
@testable import Silo

/// A Watch Party member whose stream reaches end of file must stay movable by
/// the room, and must not drag the room back to where its stream stopped.
@MainActor
final class WatchPartyEndOfFileTests: XCTestCase {
    private func partyPlayer() -> (PlayerViewModel, WatchPartyPlaybackAdapter) {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        return (player, adapter)
    }

    func testPreparationRequiresMovementOnTheReleasedFileAndSession() {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 2, contentId: "episode",
            fileId: 42, libraryId: nil, startPosition: 0,
            preparation: WatchPartyPreparation(roomId: "room", transitionId: "next")
        ))
        var sample = WatchPartyPlaybackSnapshot(sessionId: "a", fileId: 42, isPlaying: true, isReady: true)
        adapter.update(sample)
        sample.sourceTime = 0.25
        adapter.update(sample)
        XCTAssertTrue(adapter.awaitsFirstFrame)
        adapter.releasePreparation()
        adapter.update(sample)
        sample.sessionId = "b"
        sample.sourceTime = 0.5
        adapter.update(sample)
        XCTAssertNil(adapter.startedPreparationSessionId)
        sample.sourceTime = 0.75
        adapter.update(sample)
        XCTAssertEqual(adapter.startedPreparationSessionId, "b")
        XCTAssertFalse(adapter.awaitsFirstFrame)
    }

    func testRevokedGuestSeekDoesNotPreviewOrSendAMarker() {
        let (player, adapter) = partyPlayer()
        defer { adapter.stop() }
        adapter.canPlayPause = true
        adapter.canSeek = true
        var markers: [String] = []
        adapter.onMarkerSeek = { _, paused, intent in
            XCTAssertTrue(paused)
            markers.append(intent)
            return true
        }
        player.seekTo(seconds: 22, intent: "skip_intro")
        adapter.canSeek = false
        player.seekTo(seconds: 44, intent: "skip_recap")
        XCTAssertFalse(player.skipForward())
        XCTAssertFalse(player.skipBackward())
        XCTAssertFalse(player.isScrubbing)
        XCTAssertEqual(markers, ["skip_intro"])
    }

    func testEndedStreamStillReportsAndTakesRoomCommands() {
        XCTAssertTrue(PlayerViewModel.isWatchPartyReadyPhase(.ended))
        XCTAssertTrue(PlayerViewModel.isWatchPartyReadyPhase(.paused))
        XCTAssertTrue(PlayerViewModel.isWatchPartyReadyPhase(.playing))
        for phase: PlaybackPhase in [
            .idle, .loading, .seeking, .rebuffering,
            .stalled(reconnecting: true), .stalled(reconnecting: false), .error("failed"),
        ] {
            XCTAssertFalse(PlayerViewModel.isWatchPartyReadyPhase(phase), "\(phase)")
        }
    }

    /// A room that waits pauses this member, which then never uses up its
    /// buffer, and the engine reports a lost source only once it has.
    func testAMemberThatPlaysFromItsBufferDoesNotHoldTheRoom() {
        XCTAssertTrue(PlayerViewModel.isWatchPartyReadyPhase(.stalled(reconnecting: false), playsFromBuffer: true))
        XCTAssertTrue(PlayerViewModel.isWatchPartyReadyPhase(.stalled(reconnecting: true), playsFromBuffer: true))
        XCTAssertFalse(PlayerViewModel.isWatchPartyReadyPhase(.rebuffering, playsFromBuffer: true))
    }

    func testSeekAfterEndOfFileIsRequestedFromTheRoom() {
        let (player, adapter) = partyPlayer()
        defer { adapter.stop() }
        adapter.canSeek = true
        var requests: [WatchPartyPlaybackAction] = []
        adapter.onUserTransport = { action, _, _ in requests.append(action); return true }
        player.duration = 1_200
        player.currentTime = 1_200
        player.hasReachedEndOfFile = true

        player.seekTo(seconds: 300)
        player.beginScrub(fraction: 0.5)
        player.endScrub()

        XCTAssertEqual(requests, [.seek(300), .seek(600)])
        // The timeline holds the newest request until the room's seek runs;
        // only that command remounts the ended stream.
        XCTAssertEqual(player.currentTime, 600)
        XCTAssertTrue(player.hasReachedEndOfFile)
    }

    /// The end of the stream closes a solo scrub, which could no longer seek.
    /// A member's scrub is a request to the room, so it stays open.
    func testScrubOpenAcrossEndOfFileStillReachesTheRoom() {
        let (player, adapter) = partyPlayer()
        defer { adapter.stop() }
        adapter.canSeek = true
        var requests: [WatchPartyPlaybackAction] = []
        adapter.onUserTransport = { action, _, _ in requests.append(action); return true }
        player.duration = 1_200
        player.currentTime = 1_195
        player.beginScrub(fraction: 0.5)

        player.handleEndOfFile()
        XCTAssertTrue(player.isScrubbing)
        player.endScrub()

        XCTAssertEqual(requests, [.seek(600)])
    }

    func testPlayFromTheEndIsNotSentToTheRoom() {
        let (player, adapter) = partyPlayer()
        defer { adapter.stop() }
        adapter.canPlayPause = true
        adapter.canSeek = true
        var requests: [WatchPartyPlaybackAction] = []
        adapter.onUserTransport = { action, _, _ in requests.append(action); return true }
        player.hasReachedEndOfFile = true
        adapter.update(player.watchPartyPlaybackSnapshot)

        player.togglePlayPause()
        XCTAssertEqual(requests, [])

        adapter.request(.seek(10))
        XCTAssertEqual(requests, [.seek(10)])

        adapter.update(WatchPartyPlaybackSnapshot(sourceTime: 10, isReady: true))
        adapter.request(.play)
        XCTAssertEqual(requests, [.seek(10), .play])
    }

    func testSoloPlaybackStillStopsSeeksAtEndOfFile() {
        let player = PlayerViewModel()
        player.duration = 1_200
        player.currentTime = 1_200
        player.hasReachedEndOfFile = true

        player.seekTo(seconds: 300)
        player.beginScrub(fraction: 0.5)
        // The double-tap gesture shows no skip flash or haptic for these.
        XCTAssertFalse(player.skipForward(10, revealingControls: false))
        XCTAssertFalse(player.skipBackward(10, revealingControls: false))

        XCTAssertEqual(player.currentTime, 1_200)
        XCTAssertFalse(player.isScrubbing)
    }
}

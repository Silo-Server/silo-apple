#if os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class TVPlayerHUDNavigationTests: XCTestCase {
    func testSelectRevealsControlsWithoutPausingOrStartingAScrub() {
        let player = PlayerViewModel()
        player.isLoading = false
        player.duration = 120
        player.aetherPlaybackController.play()
        player.isPlaying = true
        player.dismissControls()

        player.handleTVSelect { XCTFail("No buffering prompt is visible") }

        XCTAssertTrue(player.showControls)
        XCTAssertTrue(player.aetherPlaybackController.shouldPlayWhenReady)
        XCTAssertFalse(player.isScrubbing)
    }

    /// Controls shown on the way back to the video would take the next Back
    /// press, so leaving the player from Up Next would need three.
    func testReturningFromUpNextKeepsTheControlsHidden() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.aetherPlaybackController.beginLoad(
            try AetherLoadSpec(offlineURL: URL(fileURLWithPath: "/tmp/episode.mkv"), startPosition: 0, audioOnly: false)
        )
        player.isLoading = false
        player.isPlaying = true
        player.showNextUpScreen = true

        XCTAssertTrue(player.keepWatchingCurrentEpisode())

        XCTAssertFalse(player.showNextUpScreen)
        XCTAssertFalse(player.showControls)
    }

    func testTransportMenusFollowTheCurrentItem() {
        let player = PlayerViewModel()
        XCTAssertEqual(TVPlayerMenu.controls(for: player), [.playback])
        player.chapters = [.init(index: 0, title: nil, time: 0)]
        player.audioTracks = [track(.audio)]
        XCTAssertFalse(TVPlayerMenu.controls(for: player).contains(.audio))
        player.audioTracks.append(track(.audio, id: 2))
        player.subtitleTracks = [track(.sub)]
        XCTAssertEqual(TVPlayerMenu.controls(for: player), [.audio, .subtitles, .playback])
        player.subtitleTracks = []
        XCTAssertEqual(TVPlayerMenu.controls(for: player), [.audio, .playback])
    }

    func testInfoAlwaysOpensDirectlyAfterUsingAnotherMenu() {
        let player = PlayerViewModel()
        player.openHUD(.playback)
        XCTAssertTrue(player.isHUDPresented)
        XCTAssertTrue(player.showControls)
        player.tvPlaybackDetail = .chapters
        player.closeHUD()
        XCTAssertNil(player.tvPlaybackDetail)
        XCTAssertFalse(player.isHUDPresented)
        player.openHUD(.info)
        XCTAssertEqual(player.tvMenu, .info)
        XCTAssertTrue(player.isHUDPresented)
        player.closeHUD()
    }

    func testQuickInfoRestoresThePictureOnlyWhilePlaying() {
        let player = PlayerViewModel()
        player.isPlaying = true
        player.dismissControls()
        player.openHUD(.info)
        player.closeHUD()
        XCTAssertFalse(player.showControls)

        player.revealControls()
        player.openHUD(.info)
        player.closeHUD()
        XCTAssertTrue(player.showControls)

        player.dismissControls()
        player.openHUD(.info)
        player.isPlaying = false
        player.closeHUD()
        XCTAssertTrue(player.showControls)
    }

    private func track(_ kind: PlayerTrack.Kind, id: Int64 = 1) -> PlayerTrack {
        PlayerTrack(
            trackId: id, kind: kind, title: nil, lang: "eng", codec: nil, audioChannelCount: nil,
            bitrate: nil, isDefault: true, isForced: false, isHearingImpaired: false,
            isExternal: false, isSelected: true, ffIndex: 1, srcId: 1
        )
    }
}
#endif

#if os(tvOS)
import SwiftUI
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
        XCTAssertEqual(TVPlayerMenu.controls(for: player), [.subtitles, .audio, .playback])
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

    func testControlsOpenOnPlayPauseAlsoRightAfterASkip() async throws {
        for reveal: (PlayerViewModel) -> Void in [
            { $0.revealControls() },
            { $0.skipForward(revealingControls: false); $0.revealControls() }
        ] {
            let frame = try await focusedFrame(revealingWith: reveal)
            // Pause is the first button, and the timeline spans the screen.
            XCTAssertEqual(frame.minX, TVPlayerMetrics.margin, accuracy: 30)
            XCTAssertLessThan(frame.width, 300)
        }
    }

    func testAMenuReadsFromTheRightInArabic() async throws {
        final class Seen { var direction: LayoutDirection? }
        struct Probe: View {
            let seen: Seen
            @Environment(\.layoutDirection) private var direction
            var body: some View { Color.clear.frame(width: 300, height: 200).onAppear { seen.direction = direction } }
        }
        let seen = Seen()
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(
            rootView: Probe(seen: seen).playerMenuPosition().environment(\.layoutDirection, .rightToLeft)
        )
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(seen.direction, .rightToLeft)
    }

    /// The frame of what has focus once the controls are up.
    private func focusedFrame(revealingWith reveal: (PlayerViewModel) -> Void) async throws -> CGRect {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.isLoading = false
        player.duration = 120
        player.isPlaying = true
        player.dismissControls()

        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: ControlsHost(player: player))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(100))

        reveal(player)
        XCTAssertTrue(player.showControls)
        try await Task.sleep(for: .milliseconds(500))
        return try XCTUnwrap(TVFocusSystemProbe.focusedItemFrame(), "Nothing has focus.")
    }

    private struct ControlsHost: View {
        let player: PlayerViewModel
        @FocusState private var bufferingAction: TVBufferingQualityPill.Action?

        var body: some View {
            TVPlayerControls(
                viewModel: player,
                showsTimelinePreview: false,
                bufferingPillFocus: $bufferingAction,
                showsCornerCapsule: false,
                onTimelineScrubbingChange: { _ in }
            )
        }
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

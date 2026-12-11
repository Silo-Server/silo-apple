#if canImport(UIKit)
import UIKit
import MediaPlayer
import XCTest
@testable import Silo

#if os(iOS)
final class NowPlayingHandoffTests: XCTestCase {
    @MainActor
    func testEndingRemoteSessionRestoresCurrentLocalMetadataAndCommands() async {
        let local = NowPlayingController()
        let remote = NowPlayingController()
        let info = MPNowPlayingInfoCenter.default()
        let commands = MPRemoteCommandCenter.shared()
        defer {
            remote.detach()
            local.detach()
        }

        var handlers = NowPlayingController.Handlers(
            play: {}, pause: {}, isPaused: { false }, currentTime: { 0 }, seek: { _ in }
        )
        local.attach(session: nil, useSharedFallback: true, handlers: handlers)
        local.update(title: "First episode", duration: 60, position: 5, isPlaying: true)
        handlers.next = {}
        handlers.isNextEnabled = { true }
        remote.attach(handlers: handlers)
        remote.update(
            title: "Remote", duration: 90, position: 10, isPlaying: true,
            mediaKind: .audio, artist: "Artist", albumTitle: nil, playbackRate: 1
        )

        local.update(title: "Next episode", duration: 120, position: 2, isPlaying: true)
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Remote")
        XCTAssertTrue(commands.nextTrackCommand.isEnabled)
        remote.detach()
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Next episode")
        XCTAssertNil(info.nowPlayingInfo?[MPMediaItemPropertyArtist])
        XCTAssertFalse(commands.nextTrackCommand.isEnabled)
        XCTAssertTrue(commands.playCommand.isEnabled)
    }
}
#endif

final class NowPlayingArtworkTests: XCTestCase {
    private func cover(_ pixels: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels), format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
    }

    func testCoverIsDrawnAtTheRequestedSizeForSharpScreens() {
        let artwork = SizedNowPlayingArtwork.artwork(for: cover(1280))
        let small = artwork.image(at: CGSize(width: 100, height: 100))
        XCTAssertEqual(small?.size.width, 300, "3x the requested points")
        XCTAssertTrue(artwork.image(at: CGSize(width: 100, height: 100)) === small, "each size is drawn once")
    }

    func testCoverIsNeverScaledUp() {
        let original = cover(400)
        let artwork = SizedNowPlayingArtwork.artwork(for: original)
        XCTAssertTrue(artwork.image(at: CGSize(width: 300, height: 300)) === original)
    }
}
#endif

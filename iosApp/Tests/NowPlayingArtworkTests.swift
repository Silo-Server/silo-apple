#if canImport(UIKit)
import UIKit
import MediaPlayer
import Nuke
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

    @MainActor
    private func cacheCover(_ url: URL) -> ImageRequest {
        var request = PosterImageCache.nowPlayingArtworkRequest(for: url)
        request.options.remove(.disableMemoryCacheWrites)
        ImagePipeline.shared.cache[request] = ImageContainer(image: cover(100))
        return request
    }

    @MainActor
    private func attachedPlayer() -> NowPlayingController {
        let player = NowPlayingController()
        player.attach(session: nil, useSharedFallback: true, handlers: .init(
            play: {}, pause: {}, isPaused: { false }, currentTime: { 0 }, seek: { _ in }
        ))
        return player
    }

    @MainActor
    func testChangingArtworkClearsPreviousCoverBeforeReplacementLoads() async throws {
        let first = try XCTUnwrap(URL(string: "https://example.test/\(UUID().uuidString)/first.jpg"))
        let second = first.deletingLastPathComponent().appendingPathComponent("second.jpg")
        let request = cacheCover(first)

        let player = attachedPlayer()
        let info = MPNowPlayingInfoCenter.default()
        defer {
            player.detach()
            ImagePipeline.shared.cache[request] = nil
        }
        player.update(title: "First", duration: 60, position: 0, isPlaying: true)
        player.setArtworkURL(first)
        try await waitUntil("first cover published") {
            info.nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil
        }

        player.setArtworkURL(first)
        XCTAssertNotNil(info.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        player.update(title: "Second", duration: 65, position: 0, isPlaying: true)
        player.setArtworkURL(second)
        // No suspension here. Even before the next fetch starts, the old cover is gone.
        XCTAssertNil(info.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Second")
    }

    #if os(iOS)
    @MainActor
    func testRemoteEpisodeFallsBackToSeriesBackdropAndClearsArtworkForNextTitle() async throws {
        func state(_ id: String?) -> SiloControlPlaybackState {
            SiloControlPlaybackState(
                contentId: id, sessionId: nil, title: id ?? "", subtitle: nil,
                isPlaying: true, isLoading: false, isBuffering: false, currentTime: 0, duration: 60,
                audioTracks: [], subtitleTracks: [], selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
                qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
                playbackSpeed: 1, videoGravity: "fit", hdrEnabled: false, supportsVideoGravity: true,
                volume: 1, isMuted: false, hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
            )
        }
        let first = UUID().uuidString
        let second = UUID().uuidString
        let rejected = try LoopbackHTTPListener(status: 403)
        defer { rejected.stop() }
        let port = try await rejected.start()
        let url = try XCTUnwrap(URL(string: "https://example.test/\(first).jpg"))
        let request = cacheCover(url)
        let detail = try HTTPClient.makeJSONDecoder().decode(ItemDetail.self, from: Data("""
            {"content_id":"\(first)","type":"episode","title":"First",
             "series_poster_url":"http://127.0.0.1:\(port)/\(first).jpg",
             "series_backdrop_url":"\(url.absoluteString)"}
            """.utf8))
        let key = CacheKey.itemDetail(first)
        ResponseCache.shared.set(detail, for: key)
        let client = SiloControlClient()
        let info = MPNowPlayingInfoCenter.default()
        defer {
            client.updateNowPlaying(for: state(nil))
            ResponseCache.shared.remove(key)
            ImagePipeline.shared.cache[request] = nil
        }
        client.updateNowPlaying(for: state(first))
        try await waitUntil("remote fallback cover published") {
            info.nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil
        }
        XCTAssertFalse(rejected.requestLines().isEmpty)
        client.updateNowPlaying(for: state(second))
        XCTAssertNil(info.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, second)
    }
    #endif

    @MainActor
    func testArtworkHintFollowsTheRequestedTitleThroughRetryAndNextUp() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let first = try XCTUnwrap(URL(string: "https://example.test/first.jpg"))
        let second = try XCTUnwrap(URL(string: "https://example.test/second.jpg"))
        model.loadAndPlay(contentId: "ep-1", startFromBeginning: false, artworkURLHint: first)
        model.loadAndPlay(contentId: "ep-2", startFromBeginning: false, artworkURLHint: second)
        XCTAssertEqual(model.lastLoadRequest?.artworkURLHint, second)
        model.retry()
        XCTAssertEqual(model.lastLoadRequest?.artworkURLHint, second)

        let episode = try HTTPClient.makeJSONDecoder().decode(EpisodeListItem.self, from: Data(
            #"{"content_id":"ep-3","season_number":1,"episode_number":3,"title":"Three"}"#.utf8))
        model.nextUpEpisode = PlayerNextUpEpisode(episode: episode, seriesId: "series", seriesTitle: "Series")
        model.playNextEpisodeNow()
        XCTAssertEqual(model.lastLoadRequest?.contentId, "ep-3")
        XCTAssertNil(model.lastLoadRequest?.artworkURLHint)
    }

    @MainActor
    func testEpisodeHintClearsPublishedCoverWhileCatalogArtworkLoads() async throws {
        let watch = try WatchDetail(v2: HTTPClient.makeJSONDecoder().decode(APIv2CatalogRead.WatchDetail.self, from: Data(
            #"{"content_id":"episode:1","type":"episode","title":"Pilot","versions":[],"subtitles":[]}"#.utf8)))
        let url = try XCTUnwrap(URL(string: "https://example.test/\(UUID().uuidString).jpg"))
        let request = cacheCover(url)
        let player = attachedPlayer()
        let info = MPNowPlayingInfoCenter.default()
        defer {
            player.detach()
            ImagePipeline.shared.cache[request] = nil
        }
        player.update(title: watch.title, duration: 60, position: 0, isPlaying: true)
        player.setArtworkURL(url)
        try await waitUntil("cover published") {
            info.nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil
        }
        XCTAssertFalse(player.applyArtworkHint(url, for: watch))
        XCTAssertNil(info.nowPlayingInfo?[MPMediaItemPropertyArtwork])
    }

    @MainActor
    func testNowPlayingPrefersParentArtworkOverEpisodeStills() throws {
        func artwork(type: String = "episode", posterIsStill: Bool? = true, parentFields: String = "") throws -> String? {
            let detail = try HTTPClient.makeJSONDecoder().decode(ItemDetail.self, from: Data("""
                {"content_id":"item","type":"\(type)","title":"Title","user_data":{"played":true},
                 "poster_url":"https://example.test/poster.jpg","poster_is_episode_still":\(posterIsStill.map(String.init) ?? "null"),
                 "backdrop_url":"https://example.test/still.jpg","backdrop_is_episode_still":true\(parentFields)}
                """.utf8))
            return NowPlayingController.artworkCandidates(for: detail).first?.lastPathComponent
        }
        let seriesPoster = #", "series_poster_url":"https://example.test/series.jpg""#
        let seriesBackdrop = #", "series_backdrop_url":"https://example.test/series-backdrop.jpg""#
        let seasonPoster = #", "season_poster_url":"https://example.test/season.jpg""#
        XCTAssertEqual(try artwork(parentFields: seriesPoster + seriesBackdrop + seasonPoster), "series.jpg")
        XCTAssertEqual(try artwork(parentFields: seriesBackdrop + seasonPoster), "series-backdrop.jpg")
        XCTAssertEqual(try artwork(parentFields: seasonPoster), "season.jpg")
        XCTAssertEqual(try artwork(posterIsStill: false), "poster.jpg")
        XCTAssertNil(try artwork())
        XCTAssertNil(try artwork(posterIsStill: nil))
        XCTAssertEqual(try artwork(type: "movie"), "poster.jpg")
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

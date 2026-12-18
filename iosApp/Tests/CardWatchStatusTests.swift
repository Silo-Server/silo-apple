import SwiftUI
import XCTest
@testable import Silo

/// The poster's watch-status corner, matched against the web client's
/// `remainingEpisodes` in `CardWatchStatus.tsx`.
@MainActor
final class CardWatchStatusTests: XCTestCase {
    func testLongBadgesStayBesideTheCountOnNarrowPosters() throws {
        #if os(tvOS)
        let width = 176
        #else
        let width = 116
        #endif
        // Compare the opaque columns near the top with the count on its own.
        // This also catches a fixed-width rating drawing through the gap.
        func columns(_ id: OverlayId?, preset: PresetId = .classic, size: Double = 1) throws -> Set<Int> {
            var prefs = CardOverlayPrefs(version: 2, preset: preset, order: [], items: [:])
            prefs.style = OverlayStyle(size: size)
            if let id { prefs.items[id] = OverlayItemConfig(enabled: true, position: .topLeft) }
            let overlay = CardOverlays(
                data: OverlayData(resolution: "2160p", hdr: "HDR10+", audio: "Atmos", ratingRtAudience: 100),
                played: false, episodesLeft: 1234, prefs: prefs
            )
            .frame(width: CGFloat(width), height: CGFloat(width) * 1.5)
            .dynamicTypeSize(.accessibility3)
            .environment(\.locale, Locale(identifier: "en_US"))
            let image = try XCTUnwrap(ImageRenderer(content: overlay).cgImage)
            let strip = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: width, height: 24)))
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: strip.height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: strip.height))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return withExtendedLifetime(context) {
                Set((0..<width).filter { x in
                    (0..<strip.height).contains { y in pixels[(y * width + x) * 4 + 3] > 100 }
                })
            }
        }

        let count = try columns(nil)
        let countStart = try XCTUnwrap(count.min())
        for row in try [
            columns(.resolutionHdrAudio),
            columns(.ratingRtAudience, preset: .plate),
            columns(.audio, preset: .plate, size: 2),
        ] {
            XCTAssertTrue(row.contains { $0 < width / 3 }, "The left badge moved below the count")
            XCTAssertEqual(row.filter { $0 >= countStart - 1 }, count, "The count needs a clear gap")
        }
    }

    func testEpisodesLeftShowsOnlyOnAStartedUnfinishedTitle() {
        XCTAssertEqual(MediaItemUserState(watchedCount: 4, unplayedCount: 6).episodesLeft, 6)
        // Untouched: its count would be on every new show.
        XCTAssertNil(MediaItemUserState(watchedCount: 0, unplayedCount: 10).episodesLeft)
        XCTAssertNil(MediaItemUserState(unplayedCount: 10).episodesLeft)
        // Finished, or watched: the check stands for it.
        XCTAssertNil(MediaItemUserState(watchedCount: 10, unplayedCount: 0).episodesLeft)
        XCTAssertNil(MediaItemUserState(played: true, watchedCount: 4, unplayedCount: 6).episodesLeft)
        // A movie carries no counts.
        XCTAssertNil(MediaItemUserState().episodesLeft)
    }

    func testCardUserStateDecodesTheCatalogCounts() throws {
        let json = #"{"played":false,"is_favorite":false,"in_watchlist":true,"not_interested":false,"watched_count":2,"unplayed_count":73}"#
        let state = try HTTPClient.makeJSONDecoder().decode(MediaItemUserState.self, from: Data(json.utf8))
        XCTAssertEqual(state.episodesLeft, 73)
        XCTAssertTrue(state.inWatchlist)
        XCTAssertEqual(state.notInterested, false)

        let finished = #"{"played":true,"is_favorite":false,"in_watchlist":false,"not_interested":false}"#
        let decoded = try HTTPClient.makeJSONDecoder().decode(MediaItemUserState.self, from: Data(finished.utf8))
        XCTAssertNil(decoded.watchedCount)
        XCTAssertNil(decoded.episodesLeft)
    }

    func testAWatchedChangeFromTheCardHidesTheStaleCount() async {
        let base = MediaItemUserState(watchedCount: 4, unplayedCount: 6)
        let state = MediaCardPersonalState(writes: .init(
            watched: { _, _, _ in .applied },
            favorite: { _, _, _ in .applied },
            watchlist: { _, _, _ in .applied }
        ))
        XCTAssertEqual(state.episodesLeft(base), 6)

        state.toggleWatched(from: base, via: .catalog(contentId: "series-1"))
        // The change runs in a task of its own.
        for _ in 0..<1_000 where !state.isPlayed(base) { await Task.yield() }
        XCTAssertTrue(state.isPlayed(base))
        XCTAssertNil(state.episodesLeft(base), "the loaded counts predate the change")

        // The card's `userState` changed: the fresh counts show again.
        state.reset()
        XCTAssertEqual(state.episodesLeft(base), 6)
    }
}

import XCTest
@testable import Silo

@MainActor
final class ArtworkLookaheadTests: XCTestCase {
    private func item(_ id: String, type: String = "movie", poster: Bool = true) throws -> SectionItem {
        let posterField = poster ? ",\"posterUrl\":\"file:///lookahead/\(id).jpg\"" : ""
        return try JSONDecoder().decode(SectionItem.self, from: Data(
            "{\"contentId\":\"\(id)\",\"type\":\"\(type)\",\"title\":\"\(id)\"\(posterField)}".utf8
        ))
    }

    private func section(_ type: String, _ items: [SectionItem]) -> ResolvedSection {
        ResolvedSection(id: type, sectionType: type, title: type, featured: nil, itemLimit: nil,
                        totalCount: nil, isCustom: nil, customized: nil, items: items)
    }

    func testRowShapeFollowsTheSectionContent() throws {
        let movie = try item("m1")
        let episode = try item("e1", type: "episode")
        let audiobook = try item("a1", type: "audiobook")
        let series = try item("s1", type: "series")

        XCTAssertEqual(SectionRow.layout(for: section("next_up", [movie])), .thumbnail)
        XCTAssertEqual(SectionRow.layout(for: section("continue_watching", [episode])), .thumbnail)
        XCTAssertEqual(SectionRow.layout(for: section("trending", [audiobook])), .square)
        XCTAssertEqual(SectionRow.layout(for: section("trending", [audiobook, movie])), .poster)
        // The shared Recently Added row mixes movies with TV arrivals. One new
        // episode must not turn every movie in it into a still.
        XCTAssertEqual(SectionRow.layout(for: section("recently_added", [movie, episode, series])), .poster)
        // Only Next Up and Continue Watching use stills. Episode-only rows
        // (Recently Released Episodes, Recently Added TV) and the books'
        // Next in Series row keep posters on every platform.
        XCTAssertEqual(SectionRow.layout(for: section("recently_added", [series, episode])), .poster)
        XCTAssertEqual(SectionRow.layout(for: section("recently_released", [episode, episode])), .poster)
        XCTAssertEqual(SectionRow.layout(for: section("next_in_series", [movie])), .poster)
        #if os(tvOS)
        // Skyline keeps resume rows as stills even when they hold only movies.
        XCTAssertEqual(SectionRow.layout(for: section("continue_watching", [movie])), .thumbnail)
        #else
        XCTAssertEqual(SectionRow.layout(for: section("continue_watching", [movie])), .poster)
        #endif
    }

    #if !os(tvOS)
    func testOnlyResumeRowsShowProgressOnMoviePostersAndSquareCovers() throws {
        for (type, layout) in [("movie", MediaRowLayout.poster), ("audiobook", .square)] {
            let item = try JSONDecoder().decode(SectionItem.self, from: Data(
                #"{"contentId":"id","type":"\#(type)","title":"Title","positionSeconds":15,"durationSeconds":60}"#.utf8
            ))
            for kind in ["continue_watching", "in_progress", "trending"] {
                let shelf = section(kind, [item])
                let row = MediaRow(title: kind, items: shelf.items, onItemTap: { _ in },
                                   layout: SectionRow.layout(for: shelf), isContinueWatching: shelf.isContinueWatchingSection)
                let expected: Double? = kind == "trending" ? nil : 0.25
                XCTAssertEqual(row.layout, layout)
                XCTAssertEqual(row.posterProgress(for: item), expected)
                XCTAssertEqual(HomeFeed.isResume(shelf) ? HomeFeedMeta.progress(for: item) : nil, expected)
            }
        }
    }
    #endif

    /// The lookahead decodes the cards after the one shown, at the size the
    /// card draws, so the card later paints from that decode.
    func testWarmsTheNextCardsAtTheSizeTheCardDraws() throws {
        let items = try (0..<(ArtworkLookahead.cardsAhead + 4)).map { try item("look-\($0)") }
        let cardWidth: CGFloat = 176
        let drawn = try XCTUnwrap(PosterImageCache.decodePixelSize(
            forPointSize: MediaCard.artworkSize(cardWidthOverride: cardWidth, aspect: .poster),
            scale: PosterImageCache.displayScale
        ))

        ArtworkLookahead.warmCards(after: 1, in: items) {
            MediaRow.cardArtwork(for: $0, layout: .poster, cardWidth: cardWidth)
        }

        let warmed = items.indices.filter { index in
            ArtworkVariants.shared.sizes(for: URL(string: items[index].posterUrl!)!).contains(drawn)
        }
        XCTAssertEqual(warmed, Array(2...(1 + ArtworkLookahead.cardsAhead)))
    }

    /// Home rows hold up to 100 items. The launch warm-up covers the first
    /// screen of each row instead of spending its budget on the first row.
    func testHomeArtworkWarmsTheLeadingCardsOfEachRow() throws {
        let rows = try (0..<2).map { row in
            section("row\(row)", try (0..<100).map { try item("home-\(row)-\($0)") })
        }

        let warmed = Set(StartupContentPrefetcher.homeArtworkURLs(for: rows).map(\.lastPathComponent))

        let leading = (0..<ArtworkLookahead.cardsAhead).flatMap { ["home-0-\($0).jpg", "home-1-\($0).jpg"] }
        XCTAssertEqual(warmed, Set(leading))
    }

    func testWarmingPastTheLastCardDoesNothing() throws {
        let items = try [item("end-0"), item("end-1", poster: false)]
        ArtworkLookahead.warmCards(after: 1, in: items) {
            MediaRow.cardArtwork(for: $0, layout: .poster, cardWidth: nil)
        }
        ArtworkLookahead.warmCards(after: 0, in: items) {
            MediaRow.cardArtwork(for: $0, layout: .poster, cardWidth: nil)
        }
        XCTAssertTrue(ArtworkVariants.shared.sizes(for: URL(string: items[0].posterUrl!)!).isEmpty)
    }
}

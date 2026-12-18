#if os(tvOS)
import XCTest
@testable import Silo

final class TVDescriptionEpisodeTests: XCTestCase {
    private let locale = Locale(identifier: "en")

    func testLaterPartUsesItsOwnTextAndTranslationEvenWhileFirstIsTranslating() throws {
        let row = try episode()
        let part = try XCTUnwrap(row.tabbedPart(selectedId: "second"))
        let synopsis = TVDescriptionEpisode(
            episode: row, part: part, playback: try playback(), translating: true,
            hidesOverview: false, locale: locale
        )
        XCTAssertEqual(synopsis.number, 2)
        XCTAssertEqual(synopsis.title, "Episode 2")
        XCTAssertEqual(synopsis.inlineText, "Episode 2 · Second · with a separator.")
        XCTAssertEqual(synopsis.status, .machineTranslated)
        XCTAssertNil(synopsis.airDate)
        XCTAssertNil(synopsis.crew)
    }

    func testSpoilerProtectionHidesBothSourcesAndTranslationStatus() throws {
        let row = try episode()
        let detail = try playback()
        for part in row.parts {
            let synopsis = TVDescriptionEpisode(
                episode: row, part: part, playback: detail, translating: true,
                hidesOverview: true, locale: locale
            )
            XCTAssertNil(synopsis.overview)
            XCTAssertNil(synopsis.status)
            XCTAssertEqual(synopsis.inlineText, synopsis.title)
        }
    }

    func testRefreshedSeasonTextWinsOverTheCachedPlaybackOverview() throws {
        let synopsis = TVDescriptionEpisode(
            episode: try episode(), playback: try playback(), hidesOverview: false, locale: locale
        )
        XCTAssertEqual(synopsis.overview, "Fresh.")
        XCTAssertNil(synopsis.status)
    }

    private func episode() throws -> EpisodeListItem {
        try JSONDecoder().decode(EpisodeListItem.self, from: Data(#"""
        {
          "contentId": "first", "seasonNumber": 1, "episodeNumber": 1, "episodeNumberEnd": 2,
          "title": "Opening", "overview": "Fresh.", "airDate": "2024-06-01", "pendingTranslationLanguage": "fr",
          "spannedEpisodes": [{
            "contentId": "second", "episodeNumber": 2, "overview": "Second · with a separator.",
            "machineTranslatedFields": ["overview"]
          }]
        }
        """#.utf8))
    }

    private func playback() throws -> ItemDetail {
        try JSONDecoder().decode(ItemDetail.self, from: Data(#"""
        {
          "contentId": "first", "type": "episode", "title": "Opening",
          "overview": "Old.", "machineTranslatedFields": ["overview"],
          "crew": [{"name": "First director", "job": "Director"}]
        }
        """#.utf8))
    }
}
#endif

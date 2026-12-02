import XCTest
@testable import Silo

final class EpisodeRangeTests: XCTestCase {
    // MARK: - Rows

    func testAMultiEpisodeRowReadsItsRange() throws {
        let row = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [
          { "content_id": "e5", "episode_number": 5, "title": "World War Three (2)", "overview": "Second." }
        ]
        """#)
        XCTAssertTrue(row.isMultiEpisode)
        XCTAssertEqual(row.rangeCount, 2)
        let en = Locale(identifier: "en")
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .dotted, locale: en), "S1·E4–E5")
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, locale: en), "S01E04–E05")
        // The series download sheet uses the caption style.
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .caption, locale: en), "S1·E4–E5")
        XCTAssertEqual(
            EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .spoken, locale: en),
            "Season 1, Episodes 4 to 5"
        )
        // Watch Party's episode line and lobby name the whole range too.
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .watchPartyLine, locale: en), "S1·E4–E5")
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .watchParty, locale: en), "S1·E4–E5")
        XCTAssertEqual(row.parts.map(\.contentId), ["e4", "e5"])
        XCTAssertTrue(row.folds("e5"))
        XCTAssertFalse(row.folds("e4"))
        XCTAssertEqual([row].anchor(folding: "e5")?.contentId, "e4")
        XCTAssertEqual([row].row(for: "e5")?.contentId, "e4")
        XCTAssertEqual([row].row(for: "e4")?.contentId, "e4")
        XCTAssertNil([row].row(for: "e6"))
    }

    func testASingleEpisodeHasNoRange() throws {
        let row = try episode("")
        XCTAssertFalse(row.isMultiEpisode)
        XCTAssertEqual(
            EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .dotted, locale: Locale(identifier: "en")),
            "S1·E4"
        )
        XCTAssertNil(row.tabbedPart(selectedId: nil))
        XCTAssertNil(row.rangeCountText())
        XCTAssertFalse(row.showsPartTabs)
    }

    /// A card reads "S01E04–E05" beside its neighbours' "S01E03"; the play
    /// button keeps "S1·E4–E5". A multi-episode card shows its first
    /// episode's title only, as stored.
    func testAMultiEpisodeCardUsesThePaddedRangeTag() throws {
        let row = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [{ "content_id": "e5", "episode_number": 5, "title": "World War Three (2)" }]
        """#)
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: row, locale: Locale(identifier: "en")),
            "S01E04–E05 · Aliens of London (1)"
        )
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: try episode(""), locale: Locale(identifier: "en")),
            "S01E04 · Aliens of London (1)"
        )
        // A date-labeled series leads with the first episode's title alone.
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: row, episodeLabels: "air_date", locale: Locale(identifier: "en")),
            "Aliens of London (1)"
        )
        // The runtime that follows is formatted in the app's language, so
        // only the part this change owns is checked.
        XCTAssertTrue(
            episodeRailAccessibilityLabel(for: row, isCurrent: false, isPlayed: false, locale: Locale(identifier: "en"))
                .hasPrefix("Season 1, Episodes 4 to 5, Aliens of London (1), 2 episodes")
        )
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: try episode(""), episodeLabels: "air_date", locale: Locale(identifier: "en")),
            "Aliens of London (1)"
        )
    }

    /// A date-labeled series falls back to the code when an episode has no
    /// title and no air date; a multi-episode row keeps its range there.
    func testAnUntitledUndatedDatedSeriesRowKeepsItsRange() throws {
        let json = #"""
        {
          "content_id": "e4", "season_number": 1, "episode_number": 4, "episode_number_end": 5,
          "spanned_episodes": [{ "content_id": "e5", "episode_number": 5 }]
        }
        """#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let row = try decoder.decode(EpisodeListItem.self, from: Data(json.utf8))
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: row, episodeLabels: "air_date", locale: Locale(identifier: "en")),
            "S01E04–E05"
        )
        XCTAssertTrue(
            episodeRailAccessibilityLabel(
                for: row, isCurrent: false, isPlayed: false, episodeLabels: "air_date", locale: Locale(identifier: "en")
            ).hasPrefix("Season 1, Episodes 4 to 5")
        )
    }

    // MARK: - Tabs

    func testTabsShowOnlyWhenTheDescriptionsDiffer() throws {
        let differing = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [{ "content_id": "e5", "episode_number": 5, "title": "B", "overview": "Second." }]
        """#)
        XCTAssertTrue(differing.showsPartTabs)
        XCTAssertEqual(differing.tabbedPart(selectedId: "e5")?.contentId, "e5")
        XCTAssertEqual(differing.tabbedPart(selectedId: nil)?.contentId, "e4")

        let same = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [{ "content_id": "e5", "episode_number": 5, "title": "B", "overview": " First. " }]
        """#)
        XCTAssertFalse(same.showsPartTabs)

        XCTAssertFalse(EpisodeRange.partsDiffer([nil, ""]))
        XCTAssertTrue(EpisodeRange.partsDiffer([nil, "Second."]))
    }

    /// Each tab carries its own episode's AI-translation flag, so a later
    /// episode's machine-translated description keeps its marker.
    func testEachTabCarriesItsOwnTranslationFlag() throws {
        let row = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [
          { "content_id": "e5", "episode_number": 5, "title": "B", "overview": "Second.", "machine_translated_fields": ["overview"] }
        ]
        """#)
        XCTAssertFalse(MachineTranslation.isOverviewMarked(row.tabbedPart(selectedId: "e4")?.machineTranslatedFields))
        XCTAssertTrue(MachineTranslation.isOverviewMarked(row.tabbedPart(selectedId: "e5")?.machineTranslatedFields))
    }

    private func episode(_ extraFields: String) throws -> EpisodeListItem {
        let extra = extraFields.isEmpty ? "" : ",\n" + extraFields
        let json = """
        {
          "content_id": "e4", "season_number": 1, "episode_number": 4, "runtime": 45,
          "title": "Aliens of London (1)", "overview": "First."\(extra)
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(EpisodeListItem.self, from: Data(json.utf8))
    }
}

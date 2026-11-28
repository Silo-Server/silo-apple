import XCTest
@testable import Silo

final class EpisodeRangeTests: XCTestCase {
    // MARK: - Combined title

    func testNumberedPartsOfOneNameShowTheNameOnce() {
        XCTAssertEqual(
            EpisodeRange.combinedTitle(["Of Course He's Dead (1)", "Of Course He's Dead (2)"]),
            "Of Course He's Dead"
        )
        XCTAssertEqual(EpisodeRange.combinedTitle(["The Finale, Part 1", "The Finale, Part 2"]), "The Finale")
        XCTAssertEqual(EpisodeRange.combinedTitle(["The Finale: part 1", "The Finale - Part 2"]), "The Finale")
    }

    func testNumberedPartsWithOtherNamesDropTheirNumbers() {
        XCTAssertEqual(
            EpisodeRange.combinedTitle(["Aliens of London (1)", "World War Three (2)"]),
            "Aliens of London / World War Three"
        )
    }

    func testAPartWithoutANumberKeepsEveryTitleWhole() {
        XCTAssertEqual(EpisodeRange.combinedTitle(["Pilot (1)", "Tabula Rasa"]), "Pilot (1) / Tabula Rasa")
        XCTAssertEqual(EpisodeRange.combinedTitle(["(1)", "(2)"]), "(1) / (2)")
    }

    func testUntitledPartsAreLeftOut() {
        XCTAssertEqual(EpisodeRange.combinedTitle(["Pilot", ""]), "Pilot")
        XCTAssertEqual(EpisodeRange.combinedTitle([" Pilot ", nil, "  "]), "Pilot")
        XCTAssertEqual(EpisodeRange.combinedTitle([nil, ""]), "")
    }

    // MARK: - Rows

    func testAMultiEpisodeRowReadsItsRangeAndCombinedTitle() throws {
        let row = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [
          { "content_id": "e5", "episode_number": 5, "title": "World War Three (2)", "overview": "Second." }
        ]
        """#)
        XCTAssertTrue(row.isMultiEpisode)
        XCTAssertEqual(row.rangeCount, 2)
        XCTAssertEqual(row.combinedTitle, "Aliens of London / World War Three")
        let en = Locale(identifier: "en")
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .dotted, locale: en), "S1·E4–E5")
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, locale: en), "S01E04–E05")
        // The series download sheet uses the caption style.
        XCTAssertEqual(EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .caption, locale: en), "S1·E4–E5")
        XCTAssertEqual(
            EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .spoken, locale: en),
            "Season 1, Episodes 4 to 5"
        )
        XCTAssertEqual(row.parts.map(\.contentId), ["e4", "e5"])
        XCTAssertTrue(row.folds("e5"))
        XCTAssertFalse(row.folds("e4"))
        XCTAssertEqual([row].anchor(folding: "e5")?.contentId, "e4")
        XCTAssertEqual([row].row(for: "e5")?.contentId, "e4")
        XCTAssertEqual([row].row(for: "e4")?.contentId, "e4")
        XCTAssertNil([row].row(for: "e6"))
    }

    func testASingleEpisodeKeepsItsOwnTitleAndNoRange() throws {
        let row = try episode("")
        XCTAssertFalse(row.isMultiEpisode)
        XCTAssertEqual(row.combinedTitle, "Aliens of London (1)")
        XCTAssertEqual(
            EpisodeLabel.code(season: 1, episode: 4, end: row.episodeNumberEnd, style: .dotted, locale: Locale(identifier: "en")),
            "S1·E4"
        )
        XCTAssertNil(row.tabbedPart(selectedId: nil))
        XCTAssertNil(row.rangeCountText())
        XCTAssertFalse(row.showsPartTabs)
    }

    /// A card reads "S01E04–E05" beside its neighbours' "S01E03"; the play
    /// button keeps "S1·E4–E5".
    func testAMultiEpisodeCardUsesThePaddedRangeTag() throws {
        let row = try episode(#"""
        "episode_number_end": 5,
        "spanned_episodes": [{ "content_id": "e5", "episode_number": 5, "title": "World War Three (2)" }]
        """#)
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: row, locale: Locale(identifier: "en")),
            "S01E04–E05 · Aliens of London / World War Three"
        )
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: try episode(""), locale: Locale(identifier: "en")),
            "S01E04 · Aliens of London (1)"
        )
        // A date-labeled series leads with the title alone, still the whole range's.
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: row, episodeLabels: "air_date", locale: Locale(identifier: "en")),
            "Aliens of London / World War Three"
        )
        XCTAssertEqual(
            EpisodeCardCaption.railTitle(for: try episode(""), episodeLabels: "air_date", locale: Locale(identifier: "en")),
            "Aliens of London (1)"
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

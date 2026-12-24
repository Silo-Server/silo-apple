import XCTest
@testable import Silo

/// Sort and filters on a saved list: the catalog decides what matches and in
/// what order, and the app applies that to the list it already holds.
final class SavedListArrangementTests: XCTestCase {
    private func items(_ ids: [String]) throws -> [BrowseItem] {
        try ids.map {
            let type = $0 == "episode" ? "episode" : "movie"
            return try HTTPClient.makeJSONDecoder().decode(
                BrowseItem.self, from: Data(#"{"content_id":"\#($0)","type":"\#(type)","title":"\#($0)"}"#.utf8)
            )
        }
    }

    private func arranged(_ arrangement: SavedListArrangement, _ ids: [String], matching matches: [String]) throws -> [String] {
        arrangement.arrange(try items(ids), matching: matches).map(\.contentId)
    }

    private var movies: CatalogFilterState {
        var filters = CatalogFilterState()
        filters.mediaScope = "movie"
        return filters
    }

    func testFiltersAloneKeepTheListsOwnOrder() throws {
        // Without a sort the catalog answers in the order saved on the web.
        XCTAssertEqual(try arranged(SavedListArrangement(filters: movies), ["c", "a", "b"], matching: ["a", "c"]), ["c", "a"])
    }

    func testSortAloneNeverHidesASavedTitle() throws {
        XCTAssertEqual(
            try arranged(SavedListArrangement(sort: .title), ["episode", "b", "a"], matching: ["a", "b"]),
            ["a", "b", "episode"], "the catalog leaves saved episodes out"
        )
    }

    func testSortWithFiltersShowsOnlyMatches() throws {
        XCTAssertEqual(
            try arranged(SavedListArrangement(sort: .title, filters: movies), ["episode", "b", "a"], matching: ["a", "removed", "b"]),
            ["a", "b"], "a title just taken off the list stays off"
        )
    }

    func testPickingTheCurrentSortAgainFlipsIt() {
        let year = SavedListArrangement().selectingSort(.year)
        XCTAssertEqual(year.effectiveOrder, .desc)
        XCTAssertEqual(year.selectingSort(.year).effectiveOrder, .asc)
        XCTAssertEqual(year.selectingSort(.year).selectingSort(.runtime).effectiveOrder, .desc,
                       "a new sort starts in its own direction")
        XCTAssertTrue(year.selectingSort(nil).isDefault)
    }

    func testQueryReadsTheSavedList() throws {
        let query = try SavedListArrangement(sort: .year, filters: movies).query(for: .watchlist).getParameters()
        XCTAssertEqual(query["source"], "watchlist")
        XCTAssertEqual(query["sort"], "-year")
        XCTAssertNil(query["type"])
        XCTAssertNil(query["library_id"])
        XCTAssertTrue(try XCTUnwrap(query["groups"]).contains("movie"))
        XCTAssertNil(try SavedListArrangement(filters: movies).query(for: .watchlist).getParameters()["sort"])
    }

    func testSavedListSortsLeaveOutPerProfileOnes() {
        let keys = CatalogSortKey.availableForSavedList(shownRatingSources: [], current: nil)
        XCTAssertTrue(Set(keys).isDisjoint(with: [.progress, .dateViewed, .plays]), "the server rejects them here")
        XCTAssertFalse(keys.contains(.ratingRtCritic))
        XCTAssertTrue(keys.contains(.author))
    }
}

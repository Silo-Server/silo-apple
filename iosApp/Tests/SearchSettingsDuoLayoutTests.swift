import XCTest
@testable import Silo

#if os(iOS)
final class SearchSettingsDuoLayoutTests: XCTestCase {
    private func item(_ id: String, type: String) throws -> BrowseItem {
        try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(
            #"{"content_id":"\#(id)","type":"\#(type)","title":"Title \#(id)"}"#.utf8))
    }

    func testOpenDuoNeverSplitsSearchWhateverTheSidebar() {
        // Beside the open sidebar (~693 x 669) and with it collapsed (951 x 669).
        for size in [CGSize(width: 693, height: 669), CGSize(width: 951, height: 669)] {
            XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
                containerSize: size,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                isOpenDuo: true
            ))
        }
        // A full-screen landscape iPad keeps the list and preview.
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 1180, height: 820),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
    }

    func testResultSectionsGroupByKindInFixedOrderKeepingRelevance() throws {
        let results = [
            try item("s1", type: "series"),
            try item("m1", type: "movie"),
            try item("e1", type: "episode"),
            try item("m2", type: "movie"),
            try item("b1", type: "audiobook"),
            try item("x1", type: "music_video"),
        ]
        let sections = SearchResultSection.sections(for: results)
        XCTAssertEqual(sections.map(\.kind), [.movies, .series, .episodes, .audiobooks, .other])
        XCTAssertEqual(sections[0].items.map(\.contentId), ["m1", "m2"])
        XCTAssertNil(sections.last?.kind.title)
    }

    func testResultSectionsOmitMissingKinds() throws {
        let sections = SearchResultSection.sections(for: [try item("m1", type: "movie")])
        XCTAssertEqual(sections.map(\.kind), [.movies])
        XCTAssertTrue(SearchResultSection.sections(for: []).isEmpty)
    }

    func testNextPageIsAskedForDirectlyOnlyWhileEveryRowFits() throws {
        let short = SearchResultSection.sections(for: try (1...5).map { try item("m\($0)", type: "movie") }
            + [try item("s1", type: "series")])
        XCTAssertTrue(SearchResultSection.allRowsFitOnScreen(short))
        // A sixth poster gives the row an end to scroll to.
        let long = SearchResultSection.sections(for: try (1...6).map { try item("m\($0)", type: "movie") })
        XCTAssertFalse(SearchResultSection.allRowsFitOnScreen(long))
    }

    func testFivePostersFillTheRow() {
        // Open portrait: 669pt page less 16pt gutters.
        let width = SearchResultSection.posterWidth(rowWidth: 637)
        XCTAssertEqual(width, 117)
        XCTAssertLessThanOrEqual(width * 5 + SearchResultSection.posterSpacing * 4, 637)
        XCTAssertEqual(SearchResultSection.posterWidth(rowWidth: 0), 0)
    }

    func testSettingsColumnWidths() {
        // Open portrait: 669pt page, 560pt column.
        XCTAssertEqual(SettingsColumnLayout.sideMargin(pageWidth: 669, isLandscape: false), 54)
        // Open landscape beside the sidebar (~693pt) and collapsed (951pt): 500pt column.
        XCTAssertEqual(SettingsColumnLayout.sideMargin(pageWidth: 693, isLandscape: true), 96)
        XCTAssertEqual(SettingsColumnLayout.sideMargin(pageWidth: 951, isLandscape: true), 225)
        // Narrower than the column: the list keeps its own margin.
        XCTAssertEqual(SettingsColumnLayout.sideMargin(pageWidth: 500, isLandscape: false), 20)
    }
}
#endif

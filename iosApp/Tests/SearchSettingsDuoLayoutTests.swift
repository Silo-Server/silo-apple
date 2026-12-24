import XCTest
@testable import Silo

#if os(iOS)
final class SearchSettingsDuoLayoutTests: XCTestCase {
    private func item(_ id: String, type: String) throws -> BrowseItem {
        try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(
            #"{"content_id":"\#(id)","type":"\#(type)","title":"Title \#(id)"}"#.utf8))
    }

    func testExpandedLandscapeAndActiveFoldsSplitSearch() {
        // Open Duo landscape (951 x 669, or 882 x 669 beside vertical bar) splits
        // into results + quick preview.
        for size in [CGSize(width: 882, height: 669), CGSize(width: 951, height: 669)] {
            XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
                containerSize: size,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular
            ))
        }
        // Half-open Book landscape inside NavigationStack + .searchable has
        // safe-area height just under 500pt (~495pt) and must stay split.
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 865, height: 495),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            hasActiveFold: true
        ))
        // Flat open Duo portrait (669 x 951) stays single-column; bending to
        // Tabletop at the exact same dimensions splits across the horizontal fold.
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            hasActiveFold: false
        ))
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            hasActiveFold: true
        ))
        // Closed Duo and regular phones stay single-column.
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 466, height: 678),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular,
            hasActiveFold: false
        ))
        // Full-screen landscape iPad keeps the list and preview.
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 1180, height: 820),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
    }

    @MainActor
    func testSearchSessionStatePreservesQueryFilterAndPreviewSelection() {
        let session = SearchSessionState(audiobooksEnabled: false)
        XCTAssertFalse(session.viewModel.audiobooksEnabled)
        session.viewModel.query = "Dune"
        session.viewModel.selectedMediaType = .movie
        session.selectedPreviewItemID = "movie-42"

        XCTAssertEqual(session.viewModel.query, "Dune")
        XCTAssertEqual(session.viewModel.selectedMediaType, .movie)
        XCTAssertEqual(session.selectedPreviewItemID, "movie-42")

        // Resetting on server/profile change clears state inside the same
        // SearchSessionState instance while keeping the active profile's
        // audiobook preference applied to the replacement view model.
        let beforeReset = session
        session.reset(audiobooksEnabled: false)
        XCTAssertTrue(session === beforeReset)
        XCTAssertEqual(session.viewModel.query, "")
        XCTAssertEqual(session.viewModel.selectedMediaType, .all)
        XCTAssertFalse(session.viewModel.audiobooksEnabled)
        XCTAssertNil(session.selectedPreviewItemID)

        session.reset(audiobooksEnabled: true)
        XCTAssertTrue(session.viewModel.audiobooksEnabled)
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

    func testSettingsRailLeavesRoomForTheFormOnBothInnerDisplayOrientations() throws {
        for width: CGFloat in [669, 865, 882, 951] {
            let rail = try XCTUnwrap(SettingsSplitLayout.railWidth(width: width, regular: true, isPad: false))
            XCTAssertGreaterThanOrEqual(width - rail - 1, 400)
            XCTAssertGreaterThanOrEqual(rail, 210)
        }
        XCTAssertNil(SettingsSplitLayout.railWidth(width: 466, regular: false, isPad: false))
        XCTAssertNil(SettingsSplitLayout.railWidth(width: 882, regular: false, isPad: false))
        XCTAssertNil(SettingsSplitLayout.railWidth(width: 580, regular: true, isPad: false))
        XCTAssertNil(SettingsSplitLayout.railWidth(width: 669, regular: true, isPad: true))
        XCTAssertEqual(SettingsSplitLayout.railWidth(width: 720, regular: true, isPad: true), 280)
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

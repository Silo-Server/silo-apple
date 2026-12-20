import XCTest
@testable import Silo

/// A row's Explore all page opens before its titles arrive, so the target
/// carries the row's card shape for the page's first-load placeholders.
final class SectionCatalogTargetTests: XCTestCase {
    private func item(_ id: String, type: String) throws -> SectionItem {
        try JSONDecoder().decode(SectionItem.self, from: Data(
            "{\"contentId\":\"\(id)\",\"type\":\"\(type)\",\"title\":\"\(id)\"}".utf8
        ))
    }

    private func target(_ type: String, _ items: [SectionItem]) -> SectionCatalogTarget {
        SectionCatalogTarget(
            ResolvedSection(id: type, sectionType: type, title: type, featured: nil, itemLimit: nil,
                            totalCount: nil, isCustom: nil, customized: nil, items: items),
            scope: .library(1)
        )
    }

    func testExploreAllPlaceholdersTakeTheRowsCardShape() throws {
        let audiobook = try item("a1", type: "audiobook")
        let movie = try item("m1", type: "movie")

        XCTAssertEqual(target("next_in_series", [audiobook, audiobook]).cardAspect, .square)
        XCTAssertEqual(target("recently_added", [audiobook, movie]).cardAspect, .poster)
        // A resume row of stills opens a poster grid.
        XCTAssertEqual(target("next_up", [movie]).cardAspect, .poster)
    }
}

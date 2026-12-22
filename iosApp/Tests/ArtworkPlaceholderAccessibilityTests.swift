#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// What a missing image shows is decoration: neither VoiceOver nor UI
/// automation (XCUITest, Maestro) may see it as an element, such as a glyph
/// labelled "Movie", next to the card's title.
@MainActor
final class ArtworkPlaceholderAccessibilityTests: XCTestCase {
    func testMissingImagePlaceholdersAreNotAccessibilityElements() async throws {
        let view = VStack {
            Text("Marker")
            AsyncImageView(
                url: "",
                targetSize: CGSize(width: 120, height: 180),
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.television
            )
                .frame(width: 120, height: 180)
            AsyncImageView(url: "", targetSize: CGSize(width: 120, height: 180))
                .frame(width: 120, height: 180)
        }
        let labels = try await accessibilityLabels(of: view, waitingFor: "Marker")
        XCTAssertTrue(labels.allSatisfy { $0 == "Marker" }, "\(labels)")
    }

    func testLibraryCardExposesOnlyItsOwnLabel() async throws {
        let card = MediaCard(
            title: "Placeholder Show",
            posterUrl: "",
            mediaType: "series",
            year: 2008,
            action: {}
        )
        .environment(AppRouter())
        .environmentObject(OverlayPrefsStore())
        let labels = try await accessibilityLabels(of: card, waitingFor: "Placeholder Show")
        let glyphLabels = ["tv", "film", "movie"]
        XCTAssertFalse(labels.contains { label in
            glyphLabels.contains { label.caseInsensitiveCompare($0) == .orderedSame }
        }, "\(labels)")
    }

    override func setUp() async throws {
        try await super.setUp()
        AccessibilityTree.setEnabled(true)
    }

    override func tearDown() async throws {
        AccessibilityTree.setEnabled(false)
        try await super.tearDown()
    }

    /// Labels across both trees: VoiceOver's elements and the automation
    /// elements UI tests read, which also include non-accessible children.
    private func accessibilityLabels(of view: some View, waitingFor marker: String) async throws -> [String] {
        try await AccessibilityTree.read(view, waitingFor: marker) { $0.compactMap(\.accessibilityLabel) }
    }
}
#endif

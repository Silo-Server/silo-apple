#if os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class TVCardBadgesTests: XCTestCase {
    /// Badges on a thumbnail are drawn at the current Poster Size, so a layer
    /// still waiting when the viewer changes that setting must not be saved
    /// for the size it was queued at. Going back would show the wrong badges.
    func testBadgesQueuedForAnotherPosterSizeAreNotSaved() async throws {
        let current = UICustomizationPreferences.shared.cardPresentation.posterSize
        let other = try XCTUnwrap(CardPosterSize.allCases.first { $0 != current })
        let badges = TVCardBadges.shared
        badges.prepare([key(other), key(current)])

        // They are drawn in order, so once the second is ready the first has
        // had its turn.
        let deadline = ContinuousClock.now + .seconds(5)
        while badges.image(for: key(current)) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(badges.image(for: key(current)))
        XCTAssertNil(badges.image(for: key(other)))
    }

    private func key(_ posterSize: CardPosterSize) -> TVCardBadges.Key {
        TVCardBadges.Key(
            data: nil, played: true, episodesLeft: nil,
            prefs: CardOverlayPrefs(version: 2, preset: .vibrant, order: [], items: [:]),
            variant: .wide, hasProgressBar: false, width: 360, height: 202,
            posterSize: posterSize, scale: 1, locale: Locale(identifier: "en_US")
        )
    }
}
#endif

#if os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class TVCardBadgesTests: XCTestCase {
    /// Badges are drawn at the current Poster Size and in the current app
    /// language. A layer still waiting when the viewer changes either must not
    /// be saved for the old one. Going back would show the wrong badges.
    func testBadgesQueuedForAnotherPosterSizeOrLanguageAreNotSaved() async throws {
        let size = UICustomizationPreferences.shared.cardPresentation.posterSize
        let otherSize = try XCTUnwrap(CardPosterSize.allCases.first { $0 != size })
        let locale = AppLanguagePreferences.shared.locale
        let otherLocale = Locale(identifier: locale.language.languageCode == .french ? "de" : "fr")
        let current = key(size, locale)
        let badges = TVCardBadges.shared
        badges.prepare([key(otherSize, locale), key(size, otherLocale), current])

        // They are drawn in order, so once the last is ready the others have
        // had their turn.
        let deadline = ContinuousClock.now + .seconds(5)
        while badges.image(for: current) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(badges.image(for: current))
        XCTAssertNil(badges.image(for: key(otherSize, locale)))
        XCTAssertNil(badges.image(for: key(size, otherLocale)))
    }

    private func key(_ posterSize: CardPosterSize, _ locale: Locale) -> TVCardBadges.Key {
        TVCardBadges.Key(
            data: nil, played: true, episodesLeft: nil,
            prefs: CardOverlayPrefs(version: 2, preset: .vibrant, order: [], items: [:]),
            variant: .wide, hasProgressBar: false, width: 360, height: 202,
            posterSize: posterSize, scale: 1, locale: locale
        )
    }
}
#endif

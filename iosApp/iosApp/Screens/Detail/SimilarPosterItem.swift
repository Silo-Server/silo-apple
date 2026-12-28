import Foundation

/// View-side projection of a recommendation card containing only what
/// the poster card needs. Decoupled so the card never re-renders when
/// unrelated card fields change.
struct SimilarPosterItem: Identifiable, Hashable {
    let contentId: String
    let title: String
    let posterUrl: String?
    let posterThumbhash: String?
    let year: Int?
    /// Replaces the year caption when set, e.g. "Book 2" in a series rail.
    let subtitle: String?
    /// Mark for a missing poster when the item's own type is known;
    /// otherwise the rail's `placeholderSymbol` applies.
    let placeholderSymbol: String?
    let accessibilityDescription: String
    /// The catalog card, offered to the page a tap opens.
    let card: BrowseItem?
    var id: String { contentId }

    init(card: BrowseItem) {
        self.card = card
        self.contentId = card.contentId
        self.title = card.title
        self.posterUrl = card.posterUrl
        self.posterThumbhash = card.posterThumbhash
        self.year = card.year
        self.subtitle = nil
        self.placeholderSymbol = ArtworkPlaceholderSymbol.forMediaType(card.type)
        self.accessibilityDescription = [card.title, card.year.map { LocaleFormat.integer($0) }]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    init(audiobook item: AudiobookRelatedItem) {
        self.card = BrowseItem(audiobook: item)
        self.contentId = item.contentId
        self.title = item.title
        self.posterUrl = item.posterUrl
        self.posterThumbhash = item.posterThumbhash
        self.year = item.year
        self.subtitle = item.seriesIndex.map { AudiobookDetailFormatting.bookNumber($0) }
        self.placeholderSymbol = nil
        self.accessibilityDescription = audiobookRelatedItemAccessibilityLabel(item)
    }
}

extension BrowseItem {
    /// A book from an audiobook page's series or related rails, lifted into
    /// a card so the page it opens draws it until its detail loads.
    init(audiobook item: AudiobookRelatedItem) {
        self.init(
            contentId: item.contentId,
            type: "book",
            title: item.title,
            year: item.year,
            genres: nil,
            contentRating: nil,
            advisoryAge: nil,
            advisorySource: nil,
            status: nil,
            ratingImdb: nil,
            ratingTmdb: nil,
            ratingRtCritic: nil,
            ratingRtAudience: nil,
            runtime: nil,
            originalLanguage: nil,
            studios: nil,
            networks: nil,
            showStatus: nil,
            overview: nil,
            posterUrl: item.posterUrl,
            posterThumbhash: item.posterThumbhash,
            backdropUrl: nil,
            backdropThumbhash: nil,
            addedAt: nil,
            releaseDate: nil,
            lastAirDate: nil,
            userState: nil,
            overlaySummary: nil
        )
    }
}

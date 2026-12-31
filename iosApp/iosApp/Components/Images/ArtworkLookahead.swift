import Foundation

/// A card's artwork and the size the card draws it at.
struct CardArtwork {
    let url: String
    let pointSize: CGSize
}

/// Decodes the artwork of cards just past the ones on screen, at the size
/// those cards draw it, so a card that scrolls or is focused into view
/// paints its image on its first frame instead of its thumbhash.
@MainActor
enum ArtworkLookahead {
    /// On the dual-core HD, keep the speculative work to one visible row
    /// of posters. Visible cards still request their own images at high priority.
    #if os(tvOS)
    static let cardsAhead = AppleDecodeCapabilities.isAppleTVHD ? 7 : 10
    static let rowsAhead = AppleDecodeCapabilities.isAppleTVHD ? 1 : 2
    #else
    static let cardsAhead = 6
    static let rowsAhead = 2
    #endif

    /// A screen of Apple TV holds half as many stills as posters, and each
    /// takes a hero's decode.
    static func cardsAhead(in layout: MediaRowLayout) -> Int {
        #if os(tvOS)
        layout == .thumbnail ? cardsAhead / 2 : cardsAhead
        #else
        cardsAhead
        #endif
    }

    /// Warms the cards after `index` in a row, up to `limit`.
    static func warmCards<Item>(
        after index: Int, in items: [Item], limit: Int = cardsAhead, artwork: (Item) -> CardArtwork?
    ) {
        guard index + 1 < items.count else { return }
        let end = min(items.count, index + 1 + limit)
        PosterImageCache.prefetchArtwork(items[(index + 1)..<end].compactMap(artwork))
    }

    /// Warms the leading cards of each row.
    /// Returns what it warmed, so the caller can cancel it.
    @discardableResult
    static func warmRows<Row, Item>(
        _ rows: some Sequence<Row>,
        items: (Row) -> [Item],
        artwork: (Row, Item) -> CardArtwork?
    ) -> [CardArtwork] {
        let cards = rows.flatMap { row in items(row).prefix(cardsAhead).compactMap { artwork(row, $0) } }
        PosterImageCache.prefetchArtwork(cards)
        return cards
    }
}

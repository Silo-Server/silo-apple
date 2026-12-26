#if os(tvOS)
import SwiftUI

/// Collection poster card (Skyline §6.3): a standard 2:3 poster built from the
/// collection's own artwork, sharing the library Browse poster grammar
/// (`TVMediaCard` — outlined card focus lift, `cornerRadius`, centered caption)
/// so a collection reads as a first-class browseable tile rather than a
/// bespoke surface. The caption carries the collection name with an item-count
/// line beneath it, paralleling the title/year caption on media cards.
///
/// Artwork: `LibraryCollection.posterUrl`. When the server returns no poster
/// the card degrades to a deterministic gradient with a stack glyph, so an
/// art-less collection still reads as a collection rather than a blank tile.
struct TVCollectionPosterCard: View {
    let collection: LibraryCollection
    let action: () -> Void

    /// Poster width; height tracks the 2:3 ratio. Defaults to the standard
    /// tvOS poster so the collections grid matches the library grid.
    var cardWidth: CGFloat = SiloTheme.posterCardWidth
    /// Off in a Movies or Series view of a mixed library, whose page lists
    /// one type while the count covers the whole collection.
    var showsItemCount = true
    /// Default-focus hook for the grid's first card on tab entry.
    var prefersDefaultFocus: Bool = false
    var defaultFocusNamespace: Namespace.ID? = nil
    /// External focus binding so the grid can route d-pad-entry focus onto a
    /// specific card (mirrors `TVMediaCard.focusBinding`).
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusContentId: String? = nil

    @FocusState private var isFocused: Bool
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    private static let captionSpacing: CGFloat = 16

    // Standard 2:3 movie-poster aspect ratio — height tracks width.
    private var resolvedCardWidth: CGFloat {
        cardWidth * uiCustomization.cardPresentation.posterSize.scale
    }
    private var cardHeight: CGFloat { resolvedCardWidth * 1.5 }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.captionSpacing) {
            posterButton
            caption.tvCardCaptionFocus(
                isFocused: isFocused,
                posterOverhang: TVCardOutlineButtonStyle.focusedOverhang(forHeight: cardHeight),
                spacing: Self.captionSpacing
            )
        }
        .frame(width: resolvedCardWidth)
    }

    private var posterButton: some View {
        Button(action: action) { poster }
            .buttonStyle(TVCardOutlineButtonStyle())
            .focused($isFocused)
            .applyDefaultFocusIfNeeded(prefersDefaultFocus, namespace: defaultFocusNamespace)
            .tvFocused(focusBinding, equals: focusContentId)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
    }

    // MARK: - Poster

    @ViewBuilder
    private var poster: some View {
        Group {
            if let url = collection.posterUrl, !url.isEmpty {
                AsyncImageView(
                    url: url,
                    thumbhash: collection.posterThumbhash,
                    targetSize: CGSize(width: resolvedCardWidth, height: cardHeight),
                    contentMode: .fill
                )
            } else {
                placeholder
            }
        }
        .frame(width: resolvedCardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
    }

    /// Art-less fallback: a deterministic gradient + stack glyph so the tile
    /// still reads as a collection.
    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hue: hue, saturation: 0.50, brightness: 0.42),
                    Color(hue: hue, saturation: 0.32, brightness: 0.22),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "square.stack.fill")
                .font(.system(size: 56, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
        }
    }

    // MARK: - Caption

    /// Centered name with an item-count line beneath — the collection analogue
    /// of `TVMediaCard`'s title/year caption.
    private var caption: some View {
        VStack(spacing: 4) {
            Text(collection.name)
                .font(.siloPosterTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .tvCardTitleFocus(isFocused: isFocused)
                .frame(width: resolvedCardWidth, alignment: .center)

            if let countText {
                Text(countText)
                    .font(.siloPosterMetadata)
                    .tvCardSubtitleFocus(isFocused: isFocused)
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: resolvedCardWidth, alignment: .center)
    }

    // MARK: - Derived

    private var shownCount: Int? {
        guard showsItemCount, let count = collection.itemCount, count > 0 else { return nil }
        return count
    }

    /// `12 MOVIES`-style caps count. Uses the collection's content noun when
    /// the type is known, else the neutral `ITEMS`.
    private var countText: String? {
        guard let count = shownCount else { return nil }
        return AppLanguage.string(countMessage(for: count), locale: locale).uppercased(with: locale)
    }

    /// `collectionType` is the server's collection kind (data, D44).
    private func countMessage(for count: Int) -> LocalizedStringResource {
        let text = LocaleFormat.groupedCount(count)
        switch collection.collectionType?.lowercased() {
        case "movie", "movies":
            return .libraryCollectionCardMovies(count: count, text)
        case "series", "show", "shows", "tvshows":
            return .libraryCollectionCardShows(count: count, text)
        case "album", "albums":
            return .libraryCollectionCardAlbums(count: count, text)
        case "audiobook", "audiobooks", "book", "books":
            return .libraryCollectionCardBooks(count: count, text)
        default:
            return .collectionsItemCount(count: count, text)
        }
    }

    private var accessibilityLabel: String {
        if let count = shownCount {
            return AppLanguage.string(.libraryCollectionCardSpokenCount(count: count, LocaleFormat.groupedCount(count, locale: locale), collection.name), locale: locale)
        }
        return AppLanguage.string(.libraryCollectionCardSpoken(collection.name), locale: locale)
    }

    /// Stable hue for the art-less placeholder, derived from the id so a
    /// collection's fallback tile looks the same on every launch. FNV-1a,
    /// because `Hasher` is randomly seeded per process.
    private var hue: Double {
        let hash = collection.id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Double(hash % 360) / 360.0
    }
}
#endif

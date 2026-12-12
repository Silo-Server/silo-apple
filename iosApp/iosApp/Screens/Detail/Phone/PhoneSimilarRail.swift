#if !os(tvOS)
import SwiftUI

/// Horizontal poster rail of "More Like This" items shown at the bottom
/// of Movie / Series detail pages. One request returns the ranked cards;
/// tapping a card opens its detail page.
///
/// The rail self-loads its data when the parent provides a
/// `contentId`. Hidden when the request fails or returns nothing —
/// recommendations are non-essential, so a missing rail is preferable
/// to an error placeholder. The section header lives in here (not the
/// parent) for the same reason: when recommendations are disabled or
/// empty, an orphaned "More Like This" title must vanish with the cards.
struct PhoneSimilarRail: View {
    let contentId: String
    let onSelect: (String) -> Void

    @State private var items: [SimilarPosterItem] = []
    @State private var isLoading = true
    @State private var loadedFor: String? = nil
    @Environment(\.locale) private var locale
    private var uiCustomization: UICustomizationPreferences { .shared }

    var body: some View {
        Group {
            if isLoading {
                section { loadingPlaceholder }
            } else if !items.isEmpty {
                section { rail }
            }
        }
        .task(id: contentId) { await load() }
    }

    private func section(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.detailMoreLikeThis, locale: locale))
                .padding(.horizontal, SiloTheme.safePadding)
            content()
        }
    }

    // MARK: - Rail

    private var rail: some View {
        PhonePosterRailCards(items: items, onSelect: onSelect)
    }

    // MARK: - Loading placeholder

    private var loadingPlaceholder: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: SiloTheme.cornerRadius)
                        .fill(Color.siloSurfaceElevated)
                        .frame(
                            width: SiloTheme.posterCardWidth
                                * uiCustomization.cardPresentation.posterSize.scale,
                            height: SiloTheme.posterCardHeight
                                * uiCustomization.cardPresentation.posterSize.scale
                        )
                }
            }
            .padding(.horizontal, SiloTheme.safePadding)
            .padding(.vertical, 4)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Data loading

    private func load() async {
        // Bail if we already populated for this id.
        guard loadedFor != contentId else { return }
        isLoading = true
        items = []

        do {
            let cards = try await SiloAPI.shared.recommendationsSimilar(
                contentId: contentId,
                limit: 12
            )
            items = cards.map(SimilarPosterItem.init(card:))
        } catch {
            // Cancelled because the page left the screen (e.g. Play was
            // pressed early): load again when it comes back.
            guard !Task.isCancelled else { return }
            items = []
        }
        loadedFor = contentId
        isLoading = false
    }
}

// MARK: - Poster rail

/// Titled horizontal rail of poster cards, shared by the detail pages'
/// "More Like This" rail and the book rails (series, more by author).
/// `aspectRatio` is width ÷ height: 2:3 video posters by default, square
/// for audiobook covers.
struct PhonePosterRail: View {
    let title: String
    let items: [SimilarPosterItem]
    var aspectRatio: CGFloat = SiloTheme.posterCardWidth / SiloTheme.posterCardHeight
    var placeholderSymbol: String = ArtworkPlaceholderSymbol.fallback
    let onSelect: (String) -> Void

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                PhoneSectionHeader(title: title)
                    .padding(.horizontal, SiloTheme.safePadding)
                PhonePosterRailCards(
                    items: items,
                    aspectRatio: aspectRatio,
                    placeholderSymbol: placeholderSymbol,
                    onSelect: onSelect
                )
            }
        }
    }
}

/// The untitled card strip inside `PhonePosterRail`.
struct PhonePosterRailCards: View {
    let items: [SimilarPosterItem]
    var aspectRatio: CGFloat = SiloTheme.posterCardWidth / SiloTheme.posterCardHeight
    var placeholderSymbol: String = ArtworkPlaceholderSymbol.fallback
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: HorizontalMediaRailLayout.cardAlignment, spacing: 12) {
                ForEach(items) { item in
                    Button {
                        DetailSeedStore.offer(item.card.map(DetailSeedSource.browse), opening: item.contentId)
                        onSelect(item.contentId)
                    } label: {
                        PhonePosterCard(
                            item: item,
                            aspectRatio: aspectRatio,
                            placeholderSymbol: item.placeholderSymbol ?? placeholderSymbol
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.accessibilityDescription)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 4)
            .phoneMediaRailBounds()
            .mouseDragScrolling()
        }
        .contentMargins(.horizontal, SiloTheme.safePadding, for: .scrollContent)
        .mediaRailScrolling()
    }
}

// MARK: - Card

private struct PhonePosterCard: View {
    let item: SimilarPosterItem
    let aspectRatio: CGFloat
    let placeholderSymbol: String
    private var uiCustomization: UICustomizationPreferences { .shared }
    @Environment(\.locale) private var locale

    private var cardWidth: CGFloat {
        SiloTheme.posterCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }
    private var cardHeight: CGFloat {
        cardWidth / aspectRatio
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            poster
            Text(item.title)
                .font(.siloSubheadline)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            if let caption = item.subtitle ?? item.year.map({ LocaleFormat.integer($0, locale: locale) }) {
                Text(caption)
                    .font(.siloCaption)
                    .foregroundColor(.siloSecondaryText)
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var poster: some View {
        AsyncImageView(
            url: item.posterUrl ?? "",
            thumbhash: item.posterThumbhash,
            targetSize: CGSize(width: cardWidth, height: cardHeight),
            contentMode: .fill,
            placeholderStyle: .artwork,
            placeholderSymbol: placeholderSymbol
        )
            .frame(width: cardWidth, height: cardHeight)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
    }
}
#endif

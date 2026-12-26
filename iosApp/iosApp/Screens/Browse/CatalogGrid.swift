import SwiftUI

/// Append at least enough titles to move the near-end trigger onto a new card.
let catalogGridLoadMoreLead = 6

#if !os(tvOS)
/// A poster grid sized for the current iPhone, iPad, or Mac window.
struct CatalogGrid: View {
    let items: [BrowseItem]
    let isLoading: Bool
    let hasMore: Bool
    /// Library grids stay three-up on iPhone even when the shared card
    /// preference is Large. Other CatalogGrid call sites remain adaptive.
    var forcesThreeColumnsOnPhone = false
    let onItemTap: (BrowseItem) -> Void
    let onLoadMore: () -> Void
    /// Titles exist above the first card, after a jump to a letter started
    /// the grid partway down its list; reaching the top asks for them.
    var hasEarlier = false
    var onLoadEarlier: (Int) -> Void = { _ in }
    /// Makes the cards scroll targets, so the scroll view can keep the card
    /// in view still when titles load above it. Off unless asked for, as it
    /// costs work on every scroll.
    var tracksScrollPosition = false
    /// Told how many columns the grid lays out.
    var onColumnCount: (Int) -> Void = { _ in }
    /// The shape of the first-load placeholders: square where the titles
    /// will be audiobooks.
    var placeholderAspect: MediaCardAspect = .poster
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var gridWidth: CGFloat = 0
    @State private var cardStates = MediaCardStates()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    #if os(iOS)
    private var metrics: BrowseGridMetrics {
        BrowseGridMetrics.resolve(
            containerWidth: gridWidth,
            horizontalSizeClass: hSize,
            verticalSizeClass: vSize,
            dynamicTypeSize: dynamicTypeSize,
            posterSize: uiCustomization.cardPresentation.posterSize,
            forcesThreeColumnsOnPhone: forcesThreeColumnsOnPhone
        )
    }
    #endif
    private var columns: [GridItem] {
        #if os(iOS)
        return metrics.columns
        #else
        return AdaptiveColumns.posters(for: hSize, posterSize: uiCustomization.cardPresentation.posterSize, spacing: 8)
        #endif
    }

    var body: some View {
        let columns = columns
        let laidOutColumns = Self.laidOutColumnCount(columns, width: gridWidth)
        let widthOverride = cardWidthOverride(columnCount: laidOutColumns)
        LazyVGrid(columns: columns, spacing: 12) {
            if items.isEmpty && isLoading {
                // First page still loading: the grid's own shape, unfilled.
                ForEach(0..<(laidOutColumns * 4), id: \.self) { _ in
                    PosterSkeletonCard(aspect: placeholderAspect)
                }
            }
            ForEach(IndexedItems(items: items)) { entry in
                let item = entry.item
                // Search can return episodes: caption them with the series
                // name and "S01E02 · Pilot", as on Home.
                CatalogGridCard(
                    item: item,
                    widthOverride: widthOverride,
                    onItemTap: onItemTap,
                    states: cardStates
                )
                .frame(maxWidth: .infinity)
                .onAppear {
                    if item.id == items.suffix(catalogGridLoadMoreLead).first?.id, hasMore {
                        onLoadMore()
                    }
                    if hasEarlier, entry.index < laidOutColumns * 2 {
                        onLoadEarlier(laidOutColumns)
                    }
                }
            }
        }
        .scrollTargetLayout(isEnabled: tracksScrollPosition)
        .onChange(of: laidOutColumns, initial: true) { _, count in
            onColumnCount(count)
        }
        .updatesMediaCardStates(cardStates, for: items)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard abs(width - gridWidth) >= 0.5 else { return }
            gridWidth = width
        }

        if isLoading && !items.isEmpty {
            HStack {
                Spacer()
                ProgressView()
                    .tint(.siloOnSurface)
                    .padding()
                Spacer()
            }
        }
    }

    /// Columns the grid lays out. The Mac's single adaptive column holds as
    /// many cards as fit the width, as LazyVGrid fits them.
    static func laidOutColumnCount(_ columns: [GridItem], width: CGFloat) -> Int {
        guard columns.count == 1, case .adaptive(let minimum, _) = columns[0].size else {
            return max(columns.count, 1)
        }
        let spacing = columns[0].spacing ?? 8
        return AdaptiveColumns.widthFittedPosters(
            containerWidth: width, minimumCardWidth: minimum, spacing: spacing, minimumColumns: 1
        )?.columnCount ?? 1
    }

    private func cardWidthOverride(columnCount: Int) -> CGFloat? {
        #if os(iOS)
        let width = metrics.cardWidth
        #else
        guard gridWidth > 0 else { return nil }
        let width = AdaptiveColumns.fittedPosterWidth(
            containerWidth: gridWidth, columnCount: columnCount, spacing: 8, maximumWidth: gridWidth
        )
        #endif
        return width / uiCustomization.cardPresentation.posterSize.scale
    }
}

/// One catalog item as a poster card: a box set opens its own page, any
/// other title its detail page. Shared by the poster grids so a title looks
/// and behaves the same in each.
struct CatalogGridCard: View {
    let item: BrowseItem
    let widthOverride: CGFloat?
    let onItemTap: (BrowseItem) -> Void
    var onUserStateChanged: ((MediaItemUserState) -> Void)? = nil
    var aspectOverride: MediaCardAspect? = nil
    /// Set by a lazy list, which drops the cards far off screen.
    var states: MediaCardStates? = nil
    @Environment(\.locale) private var locale
    @Environment(AppRouter.self) private var router

    var body: some View {
        // Keep the stack: it makes every card exactly one view. SwiftUI can't
        // tell how many views an `if` holds, so without the stack a lazy grid
        // builds every card above the visible ones each time titles are added.
        ZStack { card }
    }

    @ViewBuilder
    private var card: some View {
        if let boxSet = item.boxSet, item.isBoxSet {
            // A box set opens its own page and has no title menu or Play.
            MediaCard(
                title: item.title,
                posterUrl: item.posterUrl ?? boxSet.posterUrl ?? "",
                thumbhash: item.posterThumbhash ?? boxSet.posterThumbhash,
                mediaType: "movie",
                subtitle: boxSet.cardCaption(locale: locale),
                progress: boxSet.watchedProgress,
                action: {
                    if let route = Route.boxSet(boxSet) { router.navigate(to: route) }
                },
                aspect: .poster,
                cardWidthOverride: widthOverride,
                boxSet: boxSet
            )
        } else {
            MediaCard(
                title: EpisodeCardCaption.cardTitle(for: item),
                posterUrl: item.posterUrl ?? "",
                thumbhash: item.posterThumbhash,
                episodeWatchState: item.isEpisodeItem ? EpisodeWatchState(browseItem: item) : nil,
                imageIsEpisodeStill: item.posterIsEpisodeStill,
                mediaType: item.type,
                year: item.year,
                subtitle: EpisodeCardCaption.line(for: item, locale: locale)
                    ?? CardYears.caption(for: item, locale: locale),
                userState: item.userState,
                overlayData: OverlayData.from(item),
                action: { onItemTap(item) },
                contentId: item.contentId,
                seriesContext: SeriesDetailContext(item: SectionItem(browseItem: item)),
                collectionTargetTitle: item.isEpisodeItem ? item.seriesTitle : item.title,
                detailSeedSource: .browse(item),
                aspect: aspectOverride ?? (item.isAudiobook ? .square : .poster),
                cardWidthOverride: widthOverride,
                episodeAccessibilityLabel: EpisodeCardCaption.accessibilityLabel(for: item, locale: locale),
                onUserStateChanged: onUserStateChanged,
                keptState: states?.state(for: item)
            )
        }
    }
}

/// The grid's items with their positions, without copying the array: a card
/// finds its row from its position, and stays keyed by its item's ID.
private struct IndexedItems: RandomAccessCollection {
    struct Entry: Identifiable {
        let index: Int
        let item: BrowseItem
        var id: String { item.id }
    }

    let items: [BrowseItem]
    var startIndex: Int { items.startIndex }
    var endIndex: Int { items.endIndex }

    subscript(position: Int) -> Entry {
        Entry(index: position, item: items[position])
    }
}
#endif

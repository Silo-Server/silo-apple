#if os(tvOS)
import SwiftUI

/// Flexible poster grid for tvOS. Delegates pagination + prefetch to the
/// caller via callbacks so the same view works against any paged catalog
/// source (library browse, collection detail, filter result).
///
/// - Pagination: `onNearEnd(index)` fires when a cell in the last
///   `prefetchRowsRemaining` rows appears.
/// - Prefetch: row visibility reports let the caller cancel stale work and
///   warm a bounded nearby window. The grid does not touch the image cache.
/// - Columns: caller picks `columnCount` (default 6). Drop to 5 when a
///   side-rail (alphabet jumper etc.) eats horizontal space, or the
///   fixed `posterCardWidth` cards start overlapping each other. Under
///   `tvCatalogGridWidthFitting()` it also shows no more columns than fit.
struct TVCatalogGrid: View {
    @Environment(\.locale) private var locale
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.tvCatalogGridAvailableWidth) private var availableWidth
    let items: [BrowseItem]
    let isLoading: Bool
    let hasMore: Bool
    let onItemTap: (BrowseItem) -> Void
    let onNearEnd: (Int) -> Void
    var columnCount: Int = 6
    /// Per-card width. Defaults to the theme poster size; shrink when a
    /// side-rail squeezes the usable width and the default cards would
    /// overflow their grid cells.
    var cardWidth: CGFloat = SiloTheme.posterCardWidth
    /// Optional uniform card aspect for mixed grids (e.g. Watchlist/Favorites)
    /// so every card in a row shares the same height. Nil infers per item.
    var aspectOverride: MediaCardAspect? = nil
    var prefersDefaultFocusOnFirstItem: Bool = false
    var focusRequest: Int = 0
    var onRowVisibilityChange: ((Range<Int>, Bool) -> Void)? = nil
    var pager: CatalogPositionPager?
    var pageRevision = 0
    var libraryScroll: TVLibraryScroll?
    var onUserStateChanged: ((BrowseItem, MediaItemUserState) -> Void)? = nil

    @Namespace private var gridFocusNamespace
    @FocusState private var focusedItemId: String?
    @State private var cardStates = MediaCardStates()
    @State private var lastAppliedFocusRequest = 0
    @State private var focused = FocusedTitle()
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.browseLibraryId) private var playbackLibraryId
    @Environment(\.allowsDirectPlayback) private var allowsDirectPlayback
    @Environment(AppRouter.self) private var router

    private let cardInputs = TVFocusInputs()

    /// Values `card(for:at:)` reads that can change without a
    /// new grid from the parent.
    private struct CardContext: Equatable {
        let columnCount: Int
        let locale: Locale
        let playbackLibraryId: Int?
        let allowsDirectPlayback: Bool
    }

    /// The title with focus, in the first row or below it. Nothing is drawn
    /// from it.
    private final class FocusedTitle {
        var id: String?
    }

    /// Everything the cards below the first row are drawn from.
    private struct Content: Equatable {
        let items: [BrowseItem]
        let columnCount: Int
        let size: CGSize
        let aspect: MediaCardAspect?
        let isBold: Bool
        let total: Int?
        let pageRevision: Int
    }

    private let columnSpacing: CGFloat = 40
    private let rowSpacing: CGFloat = 60

    private var resolvedColumnCount: Int {
        let posterSize = uiCustomization.cardPresentation.posterSize
        let count = AdaptiveColumns.tvPosterCount(standardCount: columnCount, posterSize: posterSize)
        guard let fit = AdaptiveColumns.widthFittedPosters(
                  containerWidth: availableWidth ?? (1920 - 2 * SiloTheme.safePadding),
                  minimumCardWidth: cardWidth * posterSize.scale,
                  spacing: columnSpacing,
                  minimumColumns: 1
              ) else { return count }
        return min(count, fit.columnCount)
    }

    var body: some View {
        let count = resolvedColumnCount
        // Focus comes into the grid through its first row, and the page goes
        // back to its top there. That row is a SwiftUI one for it.
        VStack(alignment: .leading, spacing: rowSpacing) {
            TVCatalogGridRows(
                items: Array(items.prefix(count)),
                columnCount: count,
                columnSpacing: columnSpacing,
                rowSpacing: rowSpacing,
                onRowVisibilityChange: onRowVisibilityChange
            ) { index, item in
                TVFocusContent(
                    inputs: cardInputs,
                    context: CardContext(
                        columnCount: count,
                        locale: locale,
                        playbackLibraryId: playbackLibraryId,
                        allowsDirectPlayback: allowsDirectPlayback
                    ),
                    isFocused: focusedItemId == item.contentId
                ) {
                    card(for: item, at: index)
                }
                .equatable()
            }
            if items.count > count {
                TVCardGrid(
                    content: Content(
                        items: items, columnCount: count, size: artworkSize(.poster),
                        aspect: aspectOverride, isBold: legibilityWeight == .bold,
                        total: pager?.total, pageRevision: pageRevision
                    ),
                    ids: { pager != nil ? [] : items[count...].map(\.contentId) },
                    metrics: { metrics(columnCount: count) },
                    card: { index, cell in
                        guard let item = item(at: index + count) else {
                            return LoadingCard(size: artworkSize(aspectOverride ?? .poster), cell: cell)
                        }
                        return TVCatalogGridCell(
                            item: item, size: artworkSize(aspect(for: item)), state: cardStates.state(for: item), cell: cell
                        )
                    },
                    actions: { index in
                        guard let item = item(at: index + count) else {
                            return TVCardActions(select: {}, accessibilityLabel: {
                                AppLanguage.string(.commonLoading, locale: locale)
                            }, accessibilityIdentifier: "loading.\(index + count)")
                        }
                        return actions(for: item)
                    },
                    onShow: { noteShown($0 + count) },
                    onRowVisibilityChange: onRowVisibilityChange.map { report in
                        { report($0.lowerBound + count..<$0.upperBound + count, $1) }
                    },
                    columnAbove: focusedItemId.flatMap { id in items.prefix(count).firstIndex { $0.contentId == id } },
                    focusAbove: { focusedItemId = items[$0].contentId },
                    onFocus: { focused.id = $0 },
                    libraryScroll: libraryScroll
                )
            }
        }
        .updatesMediaCardStates(cardStates, for: items)
        .focusScope(gridFocusNamespace)
        .focusSection()
        .onAppear { applyFocusRequest(focusRequest) }
        .onChange(of: focusRequest) { _, request in applyFocusRequest(request) }
        // Only the first item matters: a pending request lands once it exists.
        .onChange(of: items.first?.contentId) { _, _ in applyFocusRequest(focusRequest) }
        .onChange(of: focusedItemId) { old, new in noteFocus(from: old, to: new) }
        .onChange(of: items.map(\.contentId)) { old, new in keepFocus(from: old, to: new) }

        if isLoading {
            HStack {
                Spacer()
                ProgressView()
                    .tint(.siloOnSurface)
                    .padding()
                Spacer()
            }
        }
    }

    private func card(for item: BrowseItem, at index: Int) -> some View {
        let boxSet = item.shownBoxSet
        return TVMediaCard(
            title: EpisodeCardCaption.cardTitle(for: item),
            posterUrl: item.posterUrl ?? boxSet?.posterUrl ?? "",
            posterThumbhash: item.posterThumbhash ?? boxSet?.posterThumbhash,
            episodeWatchState: item.isEpisodeItem ? EpisodeWatchState(browseItem: item) : nil,
            imageIsEpisodeStill: item.posterIsEpisodeStill,
            mediaType: boxSet == nil ? item.type : "movie",
            subtitle: TVCatalogGridCell.secondLine(for: item, locale: locale),
            userState: boxSet == nil ? item.userState : nil,
            overlayData: boxSet == nil ? OverlayData.from(item) : nil,
            action: { open(item) },
            playAction: playAction(for: item),
            cardWidth: cardWidth,
            aspect: aspect(for: item),
            prefersDefaultFocus: prefersDefaultFocusOnFirstItem && index == 0,
            defaultFocusNamespace: gridFocusNamespace,
            focusBinding: $focusedItemId,
            focusContentId: item.contentId,
            contentId: boxSet == nil ? item.contentId : nil,
            boxSet: boxSet,
            onUserStateChanged: onUserStateChanged.map { update in { update(item, $0) } }
        )
        .onAppear { noteShown(index) }
    }

    private func item(at index: Int) -> BrowseItem? {
        if let pager { return pager.item(at: index) }
        return items.indices.contains(index) ? items[index] : nil
    }

    private func noteShown(_ index: Int) {
        guard pager == nil else { return }
        // Eight rows of lead time still catch fast scrolls that skip cells.
        if hasMore, index >= items.count - 8 * resolvedColumnCount { onNearEnd(index) }
    }

    private func artworkSize(_ aspect: MediaCardAspect) -> CGSize {
        TVMediaCard.artworkSize(cardWidth: cardWidth, aspect: aspect)
    }

    private func aspect(for item: BrowseItem) -> MediaCardAspect {
        aspectOverride ?? (item.isAudiobook ? .square : .poster)
    }

    private func metrics(columnCount: Int) -> TVCardGridMetrics {
        if let pager {
            return TVCardGridMetrics(
                positions: pager.total - columnCount, columnCount: columnCount,
                columnSpacing: columnSpacing, rowSpacing: rowSpacing,
                size: artworkSize(aspectOverride ?? .poster), caption: TVCardCaptionHeight.height(hasSecondLine: true)
            )
        }
        let items = items[columnCount...]
        return TVCardGridMetrics(
            columnCount: columnCount, columnSpacing: columnSpacing, rowSpacing: rowSpacing,
            artwork: items.map { artworkSize(aspect(for: $0)) },
            captions: items.map { TVCardCaptionHeight.height(hasSecondLine: TVCatalogGridCell.hasSecondLine($0)) }
        )
    }

    private func actions(for item: BrowseItem) -> TVCardActions {
        let state = cardStates.state(for: item).personal
        let boxSet = item.shownBoxSet
        let userState = boxSet == nil ? item.userState : nil
        return TVCardActions(
            select: { open(item) },
            play: playAction(for: item),
            menu: {
                state.menuItems(
                    contentId: item.contentId,
                    userState: userState,
                    mediaType: item.type,
                    allowsWatched: aspect(for: item) != .square,
                    onApplied: onUserStateChanged.map { update in { update(item, $0) } }
                )?.actions(locale: locale) ?? []
            },
            accessibilityLabel: {
                TVMediaCard.accessibilityLabel(
                    title: EpisodeCardCaption.cardTitle(for: item),
                    secondLine: TVCatalogGridCell.secondLine(for: item, locale: locale),
                    isPlayed: state.isPlayed(userState), boxSet: boxSet, locale: locale
                )
            },
            accessibilityIdentifier: "card.\(item.contentId)"
        )
    }

    private func open(_ item: BrowseItem) {
        if item.isBoxSet {
            if let boxSet = item.boxSet, let route = Route.boxSet(boxSet) { router.navigate(to: route) }
            return
        }
        onItemTap(item)
    }

    private func playAction(for item: BrowseItem) -> (() -> Void)? {
        guard allowsDirectPlayback, SiloMediaType.isDirectlyPlayable(item.type) else { return nil }
        return {
            router.presentPlayer(
                contentId: item.contentId,
                libraryId: playbackLibraryId,
                posterURL: item.posterUrl,
                backdropURL: item.backdropUrl
            )
        }
    }

    private func noteFocus(from old: String?, to new: String?) {
        if let new {
            focused.id = new
        } else if focused.id == old, items.contains(where: { $0.contentId == old }), !TVActionMenuPresenter.shared.holdsFocus {
            // Focus moved on. A card's menu only borrows it, and a card that
            // is gone hands it to the next one.
            focused.id = nil
        }
    }

    /// The title that takes the place of a removed one takes its focus, too.
    /// `TVCardGrid` does so below the first row.
    private func keepFocus(from old: [String], to new: [String]) {
        guard let id = focused.id, !new.isEmpty, !new.contains(id), let index = old.firstIndex(of: id) else { return }
        let next = min(index, new.count - 1)
        guard next < resolvedColumnCount else { return }
        focusedItemId = new[next]
    }

    private func applyFocusRequest(_ request: Int) {
        guard request > 0, request != lastAppliedFocusRequest else { return }
        guard let firstItemId = items.first?.contentId else { return }
        lastAppliedFocusRequest = request
        focusedItemId = firstItemId
    }
}

private extension BrowseItem {
    var shownBoxSet: CatalogBoxSet? { isBoxSet ? boxSet : nil }
}

/// A position is focusable before its page arrives. The same cell takes
/// the title and its actions as soon as the read completes.
private struct LoadingCard: View, Equatable {
    let size: CGSize
    let cell: TVCardCellState

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.cell === rhs.cell
    }

    var body: some View {
        RoundedRectangle(cornerRadius: SiloTheme.cornerRadius)
            .fill(Color.siloOnSurface.opacity(0.1))
            .frame(width: size.width, height: size.height)
            .overlay {
                if cell.isFocused {
                    RoundedRectangle(cornerRadius: SiloTheme.cornerRadius).stroke(Color.siloOnSurface, lineWidth: 4)
                    ProgressView()
                }
            }
    }
}

/// A title in the grid.
private struct TVCatalogGridCell: View, Equatable {
    let item: BrowseItem
    let size: CGSize
    let state: MediaCardState
    let cell: TVCardCellState

    @Environment(\.locale) private var locale

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.size == rhs.size && lhs.state === rhs.state && lhs.cell === rhs.cell
    }

    var body: some View {
        let boxSet = item.shownBoxSet
        let userState = boxSet == nil ? item.userState : nil
        TVMediaCardFace(
            title: EpisodeCardCaption.cardTitle(for: item),
            posterUrl: item.posterUrl ?? boxSet?.posterUrl ?? "",
            posterThumbhash: item.posterThumbhash ?? boxSet?.posterThumbhash,
            episodeWatchState: item.isEpisodeItem ? EpisodeWatchState(browseItem: item) : nil,
            imageIsEpisodeStill: item.posterIsEpisodeStill,
            mediaType: boxSet == nil ? item.type : "movie",
            secondLine: Self.secondLine(for: item, locale: locale),
            overlayData: boxSet == nil ? OverlayData.from(item) : nil,
            isPlayed: state.personal.isPlayed(userState),
            episodesLeft: state.personal.episodesLeft(userState),
            size: size,
            boxSet: boxSet,
            showsFocus: cell.isFocused || cell.isMenuOpen,
            isPressed: cell.isPressed
        )
        .mediaActionFeedback(state.personal.feedback)
        // A cell is used again for another title. Nothing of this one stays.
        .id(item.contentId)
    }

    static func secondLine(for item: BrowseItem, locale: Locale) -> String? {
        item.shownBoxSet?.cardCaption(locale: locale)
            ?? EpisodeCardCaption.line(for: item, locale: locale)
            ?? CardYears.caption(for: item, locale: locale)
    }

    /// A numbered episode shows its code or air date even without a title.
    /// Skip formatting it when measuring the rows.
    static func hasSecondLine(_ item: BrowseItem) -> Bool {
        if item.year != nil { return true }
        if item.seasonNumber != nil, item.episodeNumber != nil, EpisodeCardCaption.isEpisode(item) { return true }
        return secondLine(for: item, locale: .current) != nil
    }
}

/// How far a card's caption reaches below its artwork. The fonts don't scale on
/// Apple TV and a line is as tall in every script, so one measurement will do.
@MainActor
private enum TVCardCaptionHeight {
    private static var heights: [[Bool]: CGFloat] = [:]

    static func height(hasSecondLine: Bool) -> CGFloat {
        let key = [hasSecondLine, UIAccessibility.isBoldTextEnabled]
        if let height = heights[key] { return height }
        let sample = TVMediaCardFace(
            title: "Ag", posterUrl: "", secondLine: hasSecondLine ? "2000" : nil, size: CGSize(width: 200, height: 0) // i18n-ignore: measures a card
        )
        let height = UIHostingController(rootView: sample.environmentObject(OverlayPrefsStore.shared))
            .sizeThatFits(in: CGSize(width: 200, height: 1000)).height
        heights[key] = height
        return height
    }
}

/// Full-width row focus sections let a down swipe land in a ragged row.
struct TVCatalogGridRows<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let columnCount: Int
    let columnSpacing: CGFloat
    let rowSpacing: CGFloat
    var onRowVisibilityChange: ((Range<Int>, Bool) -> Void)? = nil
    @ViewBuilder let card: (Int, Item) -> Card

    var body: some View {
        // Build the entry row eagerly so focus can reach it from an earlier
        // section, even when it starts just below the scroll view's edge.
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: rowSpacing) {
                row(start: 0)
                if items.count > columnCount {
                    LazyVStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(Array(stride(from: columnCount, to: items.count, by: columnCount)), id: \.self) { start in
                            row(start: start)
                        }
                    }
                }
            }
        }
    }

    private func row(start: Int) -> some View {
        let end = min(start + columnCount, items.count)
        return HStack(alignment: .top, spacing: columnSpacing) {
            ForEach(Array(items[start..<end].enumerated()), id: \.element.id) { offset, item in
                card(start + offset, item)
                    .frame(maxWidth: .infinity)
            }
            ForEach(0..<(columnCount - (end - start)), id: \.self) { _ in
                Color.clear.frame(maxWidth: .infinity).frame(height: 1)
            }
        }
        .frame(maxWidth: .infinity)
        .focusSection()
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            onRowVisibilityChange?(start..<end, isVisible)
        }
    }
}

/// A focused row can become the first row or stop being it. Keep the
/// modifier in place so that change doesn't rebuild the focused card.
/// A nil action leaves movement entirely to the native focus engine.
struct TVCatalogFirstRowBoundary: ViewModifier {
    let onMoveUp: (() -> Void)?

    func body(content: Content) -> some View {
        content.onMoveCommand(perform: move)
    }

    private var move: ((MoveCommandDirection) -> Void)? {
        guard let onMoveUp else { return nil }
        return { direction in
            if direction == .up { onMoveUp() }
        }
    }
}

extension EnvironmentValues {
    /// Set by `tvCatalogGridWidthFitting()`. Nil fits columns to the full
    /// 1920pt tvOS canvas minus horizontal safe-area padding.
    @Entry var tvCatalogGridAvailableWidth: CGFloat? = nil
}

extension View {
    /// Fits a tvOS search page's result grids to the width the system gives
    /// the page. Beside the Grid keyboard that is about 1030pt. Six poster
    /// columns don't fit there; their rows widen the scroll view, which is
    /// then centered under the keyboard with its last column off-screen.
    ///
    /// The width comes from a `GeometryReader` because that is the proposal,
    /// which doesn't grow with the content as the scroll view does. Columns
    /// fit that width, so a full row can still reach into the page's
    /// horizontal padding, as six columns always have. The fixed frame keeps
    /// the page centered when it does; a reader alone would pin it leading.
    func tvCatalogGridWidthFitting() -> some View {
        GeometryReader { proxy in
            self
                .environment(\.tvCatalogGridAvailableWidth, proxy.size.width)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}
#endif

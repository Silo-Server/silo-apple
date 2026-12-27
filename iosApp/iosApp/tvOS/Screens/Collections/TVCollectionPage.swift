#if os(tvOS)
import SwiftUI

enum TVCollectionLayout {
    /// As on the box set page: six fit inside the detail pages' insets.
    static let cardWidth: CGFloat = 220
    /// The grid centers each card in its column. This much puts the first
    /// poster under the title's leading edge at the default poster size.
    static let gridInset: CGFloat = 80
}

/// "100 items", or "60+ items" while the server hasn't given an exact total.
enum CollectionCount {
    static func text(loaded: Int, total: Int?, hasMore: Bool, locale: Locale) -> String? {
        guard loaded > 0 else { return nil }
        if let total {
            return AppLanguage.string(.collectionsItemCount(count: total, LocaleFormat.integer(total)), locale: locale)
        }
        let count = LocaleFormat.integer(loaded)
        return AppLanguage.string(
            hasMore ? .collectionsItemCountMore(count: loaded, count) : .collectionsItemCount(count: loaded, count),
            locale: locale
        )
    }
}

/// A personal or library collection on Apple TV: a hero built on the detail
/// pages' surfaces, with the titles as a grid under it. The hero is part of
/// the scrolling page and leaves the screen with it.
struct TVCollectionPage<Grid: View>: View {
    /// Shuffle for this collection, where the server offers it.
    struct Shuffle {
        let isStarting: Bool
        let start: () -> Void
    }

    let title: String?
    /// Nil until the first titles arrive.
    let countText: String?
    let items: [BrowseItem]
    /// The collection has loaded and holds no titles.
    let isEmpty: Bool
    let emptySubtitle: String
    let shuffle: Shuffle?
    /// Off where the collection can't be pinned: the page then only reads its
    /// description and has no three-dot menu.
    let offersPlacement: Bool
    let grid: () -> Grid

    @State private var placement: CollectionPlacementModel
    @State private var pageScroller = TVDetailPageScroller()
    @Environment(\.locale) private var locale

    init(
        title: String?,
        countText: String?,
        items: [BrowseItem],
        isEmpty: Bool,
        emptySubtitle: String,
        shuffle: Shuffle?,
        offersPlacement: Bool = true,
        placement: @autoclosure () -> CollectionPlacementModel,
        @ViewBuilder grid: @escaping () -> Grid
    ) {
        self.title = title
        self.countText = countText
        self.items = items
        self.isEmpty = isEmpty
        self.emptySubtitle = emptySubtitle
        self.shuffle = shuffle
        self.offersPlacement = offersPlacement
        self.grid = grid
        _placement = State(initialValue: placement())
    }

    var body: some View {
        let backdrop = CollectionHeroBackdrop.resolve(placement: placement, items: items)
        TVDetailPageSurface(backdropURL: backdrop?.url) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    hero(backdrop)
                    Group {
                        if isEmpty {
                            emptyState
                        } else {
                            grid()
                        }
                    }
                    .padding(.horizontal, TVCollectionLayout.gridInset)
                    .padding(.bottom, TVDetailLayout.pageBottomPadding)
                }
                .tvDetailPageScroller(pageScroller)
            }
            .ignoresSafeArea()
        }
        .onDisappear { pageScroller.detach() }
        .task {
            if offersPlacement {
                await placement.load()
            } else {
                await placement.loadDetails()
            }
        }
        .collectionPlacementAlert(placement)
    }

    private func hero(_ backdrop: CollectionHeroBackdrop?) -> some View {
        TVDetailHero(
            title: resolvedTitle,
            logoUrl: nil,
            backdropUrl: backdrop?.url,
            backdropThumbhash: backdrop?.thumbhash,
            eyebrow: AppLanguage.string(.collectionsCollection, locale: locale),
            sourceTokens: [],
            ratingChip: nil,
            overview: placement.details?.description,
            factsLine: facts,
            starringText: nil,
            playbackSummary: TVPlaybackSelectionSummary(version: nil, audio: nil, subtitles: nil),
            reservesPlaybackSummary: false,
            heroHeight: Self.heroHeight,
            topInset: heroTopInset,
            synopsisReservedHeight: reservedDescriptionHeight,
            extendsBackdropFadeBelowHero: true,
            actions: {
                TVCollectionActionRow(
                    shuffle: isEmpty ? nil : shuffle.map { ($0.isStarting, $0.start) },
                    placement: offersPlacement ? placement : nil,
                    onFocusEnter: { [pageScroller] in pageScroller.scrollToTop() }
                )
            },
            belowSynopsis: { EmptyView() }
        )
    }

    /// Shorter than a title's hero, so a whole row of posters fits under it.
    private static var heroHeight: CGFloat { 620 }

    /// Without a description the title and buttons sit lower, nearer the posters.
    private var heroTopInset: CGFloat {
        reservedDescriptionHeight == 0 && placement.details?.description == nil ? 140 : 80
    }

    /// A library collection's description arrives after the page. Its three
    /// lines are kept free so the buttons don't move when it does. Personal
    /// collections rarely have one.
    private var reservedDescriptionHeight: CGFloat {
        placement.isUserCollection ? 0 : 106
    }

    private var resolvedTitle: String {
        title ?? placement.collectionTitle ?? AppLanguage.string(.collectionsCollection, locale: locale)
    }

    private var facts: [String] {
        var facts = [countText].compactMap { $0 }
        if placement.isPinnedOnHome {
            facts.append(AppLanguage.string(.collectionsPinOnHome, locale: locale))
        }
        return facts
    }

    @ViewBuilder
    private var emptyState: some View {
        let title = AppLanguage.string(.collectionsEmptyItemsTitle, locale: locale)
        let state = EmptyStateView(icon: "square.stack", title: title, subtitle: emptySubtitle)
            .frame(maxWidth: .infinity)
        if !offersPlacement {
            // Nothing in the hero can take focus either.
            state.tvPageFocusOwner(focusRequest: 1, isTopMenuFocused: false, accessibilityLabel: title, onMoveUp: nil)
        } else {
            state
        }
    }
}

/// Shuffle and the three-dot menu. Holds the row's focus itself, so moving
/// between the two doesn't run the page's body.
private struct TVCollectionActionRow: View {
    let shuffle: (isStarting: Bool, start: () -> Void)?
    let placement: CollectionPlacementModel?
    let onFocusEnter: () -> Void

    private enum Action: Hashable {
        case shuffle, more
    }

    @FocusState private var focused: Action?
    @State private var lastFocused = Action.shuffle
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 18) {
            if let shuffle {
                TVPrimaryPillButton(
                    icon: "shuffle",
                    title: AppLanguage.string(.libraryShufflePill, locale: locale),
                    action: shuffle.start
                )
                // Stays enabled while starting: a disabled button loses
                // focus, and the launcher ignores repeat presses.
                .opacity(shuffle.isStarting ? 0.6 : 1)
                .focused($focused, equals: .shuffle)
                .accessibilityIdentifier("collection-shuffle")
            }
            if let placement {
                TVCollectionMoreMenu(model: placement)
                    .focused($focused, equals: .more)
                    .accessibilityIdentifier("collection-more")
            }
        }
        .focusSection()
        .defaultFocus($focused, entry, priority: .userInitiated)
        .onChange(of: focused) { previous, current in
            guard let current else { return }
            lastFocused = current
            if previous == nil { onFocusEnter() }
        }
    }

    private var entry: Action {
        if placement == nil { return .shuffle }
        return shuffle == nil ? .more : lastFocused
    }
}

/// Where the collection shows: Home, the libraries' pages and, for a personal
/// collection, the household's other profiles.
private struct TVCollectionMoreMenu: View {
    let model: CollectionPlacementModel
    @Environment(\.locale) private var locale

    var body: some View {
        TVCircleMenuButton(
            title: AppLanguage.string(.detailMore, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailMoreOptions, locale: locale),
            stabilizesFocusMotion: true,
            items: { items },
            onSelect: select
        )
    }

    private var items: [TVActionPopoverItem] {
        var items = [
            TVActionPopoverItem(
                id: "home",
                title: AppLanguage.string(
                    model.isPinnedOnHome ? .collectionsPinOnHome : .collectionsPinPinToHome,
                    locale: locale
                ),
                systemImage: model.isPinnedOnHome ? "pin.fill" : "pin",
                isSelected: model.isPinnedOnHome,
                isEnabled: !model.isLoading && model.hasLoadedHome && !model.isUpdatingHome
            ),
        ]
        if model.hasFailedLoad && !model.isLoading {
            items.append(TVActionPopoverItem(
                id: "retry",
                title: AppLanguage.string(.commonRetry, locale: locale),
                detail: model.loadErrorMessage,
                systemImage: "arrow.clockwise"
            ))
        }
        for (index, placement) in model.libraryPlacements.enumerated() {
            let isPinned = placement.hasLoaded && placement.isPinned
            items.append(TVActionPopoverItem(
                id: "lib:\(placement.libraryId)",
                title: placement.libraryName,
                detail: isPinned ? AppLanguage.string(.collectionsPinPinnedOnLibrary, locale: locale) : nil,
                systemImage: placement.hasLoaded ? "film.stack" : "exclamationmark.triangle",
                isSelected: isPinned,
                isEnabled: !model.isLoading && placement.hasLoaded
                    && !model.updatingLibraryIds.contains(placement.libraryId),
                startsSection: index == 0
            ))
        }
        if model.isUserCollection && model.canToggleShare {
            items.append(TVActionPopoverItem(
                id: "share",
                title: AppLanguage.string(.collectionsPinShareWithProfilesTv, locale: locale),
                detail: AppLanguage.string(
                    model.isShared ? .collectionsPinVisibleToHousehold : .collectionsPinOnlyThisProfile,
                    locale: locale
                ),
                systemImage: "person.2",
                isSelected: model.isShared,
                isEnabled: !model.isLoading && !model.isUpdatingShare,
                startsSection: true
            ))
        }
        return items
    }

    private func select(_ item: TVActionPopoverItem) {
        Task {
            switch item.id {
            case "home": await model.toggleHomePin()
            case "retry": await model.load()
            case "share": await model.toggleShared()
            default:
                if let id = Int(item.id.dropFirst("lib:".count)) { await model.toggleLibraryPin(libraryId: id) }
            }
        }
    }
}
#endif

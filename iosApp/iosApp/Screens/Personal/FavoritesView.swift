import SwiftUI

/// Movies / TV Shows / Audiobooks split for the saved-list screens
/// (Favorites and Watchlist on iOS, Favorites on tvOS).
enum PersonalMediaSection: CaseIterable, Identifiable {
    case movies
    case tvShows
    case audiobooks

    var id: Self { self }

    var label: LocalizedStringResource {
        switch self {
        case .movies: .personalFilterMovies
        case .tvShows: .personalFilterTvShows
        case .audiobooks: .personalFilterAudiobooks
        }
    }

    var systemImage: String {
        switch self {
        case .movies: "film"
        case .tvShows: "tv"
        case .audiobooks: "book.closed"
        }
    }

    func includes(_ item: BrowseItem) -> Bool {
        includes(type: item.type)
    }

    func includes(type: String) -> Bool {
        switch self {
        case .movies:
            return SiloMediaType.isMovieLibrary(type)
        case .tvShows:
            return SiloMediaType.isSeries(type) || SiloMediaType.isEpisode(type)
        case .audiobooks:
            return SiloMediaType.isAudiobook(type)
        }
    }

    /// The sections offered: Audiobooks only while audiobooks are turned on.
    static func available(showAudiobooks: Bool) -> [PersonalMediaSection] {
        allCases.filter { showAudiobooks || $0 != .audiobooks }
    }

    /// This section, or Movies when it is Audiobooks and audiobooks have
    /// since been turned off.
    func resolved(showAudiobooks: Bool) -> PersonalMediaSection {
        self == .audiobooks && !showAudiobooks ? .movies : self
    }
}

/// All / Movies / TV Shows / Audiobooks: what the iPhone For You tab's dock
/// narrows its pages to.
enum PersonalMediaFilter: String, CaseIterable, Identifiable {
    case all
    case movies
    case tvShows
    case audiobooks

    var id: Self { self }

    var label: LocalizedStringResource {
        section?.label ?? .searchFilterAll
    }

    var systemImage: String {
        section?.systemImage ?? "square.stack.3d.up"
    }

    /// The split this narrows to; nil keeps everything.
    var section: PersonalMediaSection? {
        switch self {
        case .all: nil
        case .movies: .movies
        case .tvShows: .tvShows
        case .audiobooks: .audiobooks
        }
    }

    func includes(type: String) -> Bool {
        section?.includes(type: type) ?? true
    }

    /// The filters offered: Audiobooks only while audiobooks are turned on.
    static func available(showAudiobooks: Bool) -> [PersonalMediaFilter] {
        allCases.filter { showAudiobooks || $0 != .audiobooks }
    }

    /// This filter, or All when it is Audiobooks and audiobooks have since
    /// been turned off.
    func resolved(showAudiobooks: Bool) -> PersonalMediaFilter {
        self == .audiobooks && !showAudiobooks ? .all : self
    }

    /// "9 movies", "6 shows", "3 books", "14 titles": how many titles are
    /// showing.
    func countLabel(_ count: Int) -> LocalizedStringResource {
        let text = LocaleFormat.groupedCount(count)
        switch self {
        case .all: return .libraryTitleCount(count: count, text)
        case .movies: return .libraryCollectionCardMovies(count: count, text)
        case .tvShows: return .libraryCollectionCardShows(count: count, text)
        case .audiobooks: return .libraryCollectionCardBooks(count: count, text)
        }
    }
}

/// Makes a saved list a page of the iPhone For You tab: the tab's dock
/// picks the type, so the list shows no picker of its own, and the tab's
/// header shows the count the list reports.
struct PersonalListDockPage {
    let filter: PersonalMediaFilter
    /// Bumped each time the page is switched to, so the list reads again,
    /// as a screen pushed afresh would.
    let reloadRequest: Int
    /// How many titles are showing; nil until the list has loaded.
    let onCount: (Int?) -> Void
}

extension Array where Element == BrowseItem {
    /// Square covers when every title shown is an audiobook; otherwise
    /// posters, so a mixed grid keeps one card height and its rows line up.
    var savedListCoverAspect: MediaCardAspect {
        !isEmpty && allSatisfy(\.isAudiobook) ? .square : .poster
    }
}

#if os(iOS)
/// Shared iPhone/iPad picker used by Favorites and Watchlist, so both
/// saved-list screens keep identical tabs.
struct IOSPersonalMediaSectionPicker: View {
    @Binding var selection: PersonalMediaSection
    let sections: [PersonalMediaSection]

    var body: some View {
        Picker(selection: $selection) {
            ForEach(sections) { section in
                Text(section.label).tag(section)
            }
        } label: {
            Text(.personalMediaType)
        }
        .pickerStyle(.segmented)
        .tint(.white)
        .accessibilityLabel(Text(.personalMediaTypeAccessibility))
    }
}

/// Saved titles use a three-column poster grid on iPhone, with width-fitted
/// adaptive columns on iPad and wide phone windows (iPhone Duo's inner display),
/// matching `CatalogGrid`.
struct IOSPersonalMediaPosterLayout: View {
    let items: [BrowseItem]
    let states: MediaCardStates
    let onUserStateChanged: (BrowseItem, MediaItemUserState) -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var gridWidth: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let coverAspect = items.savedListCoverAspect
        let metrics = metrics
        let cardWidth = metrics.cardWidth / uiCustomization.cardPresentation.posterSize.scale
        LazyVGrid(columns: metrics.columns, spacing: 12) {
            ForEach(items) { item in
                CatalogGridCard(
                    item: item,
                    widthOverride: cardWidth,
                    onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
                    onUserStateChanged: { onUserStateChanged(item, $0) },
                    aspectOverride: coverAspect,
                    states: states
                )
                .frame(maxWidth: .infinity)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard abs(width - gridWidth) >= 0.5 else { return }
            gridWidth = width
        }
    }

    private var metrics: BrowseGridMetrics {
        BrowseGridMetrics.resolve(
            containerWidth: gridWidth,
            horizontalSizeClass: hSize,
            verticalSizeClass: verticalSizeClass,
            dynamicTypeSize: dynamicTypeSize,
            posterSize: uiCustomization.cardPresentation.posterSize,
            forcesThreeColumnsOnPhone: true
        )
    }
}
#endif

struct FavoritesView: View {
    var showsNavigationTitle = true
    var usesTVTopMenu = false
    var focusRequest = 0
    var isTopMenuFocused = false
    var onTopMenuFocusRequest: (() -> Void)?
    var dockPage: PersonalListDockPage?

    var body: some View {
        SavedListView(
            kind: .favorites,
            showsNavigationTitle: showsNavigationTitle,
            usesTVTopMenu: usesTVTopMenu,
            focusRequest: focusRequest,
            isTopMenuFocused: isTopMenuFocused,
            onTopMenuFocusRequest: onTopMenuFocusRequest,
            dockPage: dockPage
        )
    }
}

extension APIv2PersonalListKind {
    var cacheKey: String {
        switch self {
        case .favorites: CacheKey.favorites
        case .watchlist: CacheKey.watchlist
        case .notInterested: CacheKey.notInterested
        }
    }

    @MainActor
    func fetchItems(
        api: SiloAPI = .shared, retryIfInvalidated: Bool = false,
        publish: (CatalogResponse) -> Void
    ) async throws {
        let owner = HTTPRequestIdentity.activeProfile()
        // A card action can invalidate the list without starting another load.
        // Keep the edited grid, or retry once if there was no grid to show.
        let attempts = retryIfInvalidated ? 2 : 1
        for _ in 0..<attempts {
            try Task.checkCancellation()
            let token = ResponseCache.shared.writeToken
            let result: Result<CatalogResponse, Error>
            do {
                result = .success(try await api.personalList(self))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, HTTPRequestIdentity.activeProfile() == owner else { throw CancellationError() }
            if !ResponseCache.shared.wasInvalidated(cacheKey, after: token) {
                // Publish in the same main-actor turn as the last validity check.
                publish(try result.get())
                return
            }
        }
        throw CancellationError()
    }
}

/// The two entry points keep separate state when switching For You pages.
struct SavedListView: View {
    let kind: APIv2PersonalListKind
    let showsNavigationTitle: Bool
    let usesTVTopMenu: Bool
    let focusRequest: Int
    let isTopMenuFocused: Bool
    let onTopMenuFocusRequest: (() -> Void)?
    let dockPage: PersonalListDockPage?

    private var isFavorites: Bool { kind == .favorites }
    private var title: LocalizedStringResource { isFavorites ? .personalFavoritesTitle : .personalWatchlistTitle }
    private var emptyTitle: LocalizedStringResource { isFavorites ? .personalFavoritesEmpty : .personalWatchlistEmpty }
    private var emptyHint: LocalizedStringResource {
        #if os(tvOS)
        // Apple TV has nothing to tap, and its title pages keep Favorites in the More menu.
        isFavorites ? .personalFavoritesEmptyBody : .personalWatchlistEmptyBody
        #else
        isFavorites ? .personalFavoritesEmptyTapHint : .personalWatchlistEmptyTapHint
        #endif
    }

    @State private var items: [BrowseItem] = []
    @State private var isLoading = false
    @State private var error: ErrorState?
    /// Counts loads, so a reply overtaken by a later load is dropped.
    @State private var loadGeneration = 0
    @State private var listRevision: UInt64 = 0
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    #if os(tvOS)
    @FocusState private var focusedSection: PersonalMediaSection?
    @State private var lastAppliedFocusRequest = 0
    @State private var controlFocusRequest = 0
    @State private var openPanel: TVBrowsePanel?
    /// The watchlist's sort and filters. Favorites has its media type pills.
    @State private var modelSlot = LazyModel<TVSavedListModel>()

    private var tvModel: TVSavedListModel { modelSlot.value { TVSavedListModel(kind: kind) } }

    /// What the watchlist's matches are read for.
    private struct MatchesRequest: Equatable {
        let arrangement: SavedListArrangement
        let listRevision: UInt64
    }
    #endif
    #if !os(macOS)
    @State private var selectedSection: PersonalMediaSection = .movies
    @State private var navPrefs = AppNavPreferences.shared

    /// The picked section, falling back to Movies if audiobooks were turned
    /// off while Audiobooks was picked.
    private var activeSection: PersonalMediaSection {
        selectedSection.resolved(showAudiobooks: navPrefs.showAudiobooks)
    }
    #endif

    #if !os(tvOS)
    @State private var cardStates = MediaCardStates()
    #endif

    #if os(macOS)
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.horizontalSizeClass) private var hSize

    private var columns: [GridItem] {
        AdaptiveColumns.posters(
            for: hSize,
            posterSize: uiCustomization.cardPresentation.posterSize
        )
    }
    #endif

    private func updateMembership(_ item: BrowseItem, _ state: MediaItemUserState) {
        let isSaved = isFavorites ? state.isFavorite : state.inWatchlist
        guard !isSaved else { return }
        withAnimation { items.removeAll { $0.contentId == item.contentId } }
    }

    #if os(iOS)
    private func iosGridContent(_ visibleItems: [BrowseItem]) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                if dockPage == nil {
                    IOSPersonalMediaSectionPicker(
                        selection: Binding(get: { activeSection }, set: { selectedSection = $0 }),
                        sections: PersonalMediaSection.available(showAudiobooks: navPrefs.showAudiobooks)
                    )
                }

                if visibleItems.isEmpty {
                    iosSelectedSectionEmptyState
                } else {
                    IOSPersonalMediaPosterLayout(
                        items: visibleItems, states: cardStates, onUserStateChanged: updateMembership
                    )
                }
            }
            .padding(SiloTheme.padding)
        }
        .reportsPageChromeScroll()
        .scrollsToTopOnLibraryDockRequest()
    }

    private var filteredIOSItems: [BrowseItem] {
        if let dockPage {
            guard let section = dockPage.filter.section else { return items }
            return items.filter(section.includes)
        }
        return items.filter(activeSection.includes)
    }

    /// The type the picker or the dock narrows to; the dock's All never
    /// reaches the empty state, which needs a list with nothing at all.
    private var iosEmptySection: PersonalMediaSection {
        guard let dockPage else { return activeSection }
        return dockPage.filter.section ?? .movies
    }

    private var iosSelectedSectionEmptyState: some View {
        ContentUnavailableView {
            Label(iosEmptyTitle, systemImage: iosEmptySection.systemImage)
        } description: {
            Text(isFavorites ? .personalFavoritesEmptyBody : .personalWatchlistEmptyBody)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }

    private var iosEmptyTitle: LocalizedStringResource {
        switch iosEmptySection {
        case .movies: isFavorites ? .personalFavoritesEmptyMoviesTitle : .personalWatchlistEmptyMoviesTitle
        case .tvShows: isFavorites ? .personalFavoritesEmptyTvShowsTitle : .personalWatchlistEmptyTvShowsTitle
        case .audiobooks: isFavorites ? .personalFavoritesEmptyAudiobooksTitle : .personalWatchlistEmptyAudiobooksTitle
        }
    }
    #endif

    var body: some View {
        #if os(iOS)
        let visibleItems = filteredIOSItems
        let dockCount = dockPage != nil && (!items.isEmpty || (!isLoading && error == nil)) ? visibleItems.count : nil
        #endif
        Group {
            if !items.isEmpty {
                #if os(iOS)
                iosGridContent(visibleItems)
                #else
                gridContent
                #endif
            } else if let error {
                ErrorView(state: error, onRetry: { Task { await loadItems() } })
            } else if isLoading {
                Color.clear
                #if os(tvOS)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tvPageFocusOwner(
                        focusRequest: focusRequest,
                        isTopMenuFocused: isTopMenuFocused,
                        accessibilityLabel: AppLanguage.string(isFavorites ? .personalFavoritesLoading : .personalWatchlistLoading, locale: locale),
                        onMoveUp: onTopMenuFocusRequest
                    )
                #endif
            } else {
                EmptyStateView(
                    icon: isFavorites ? "heart" : "bookmark",
                    title: AppLanguage.string(emptyTitle, locale: locale),
                    subtitle: AppLanguage.string(emptyHint, locale: locale)
                )
                #if os(tvOS)
                .tvPageFocusOwner(
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: AppLanguage.string(emptyTitle, locale: locale),
                    onMoveUp: onTopMenuFocusRequest
                )
                #endif
            }
        }
        .siloPageBackground()
        .modifier(PersonalListNavigationChrome(title: showsNavigationTitle ? title : nil))
        // A detail can edit this list while the grid stays mounted underneath.
        .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
            listRevision = ResponseCache.shared.invalidationToken(for: kind.cacheKey)
        }
        .task(id: listRevision) {
            await loadItems()
        }
        .refreshable {
            await loadItems()
        }
        #if os(iOS)
        .onChange(of: dockPage?.reloadRequest) {
            Task { await loadItems() }
        }
        .onChange(of: dockCount, initial: true) {
            dockPage?.onCount(dockCount)
        }
        #endif
        #if os(tvOS)
        .onChange(of: items.map(\.contentId)) { _, _ in applyFocusRequest(focusRequest) }
        .task(id: MatchesRequest(arrangement: tvModel.arrangement, listRevision: listRevision)) {
            if !isFavorites { await tvModel.loadMatches() }
        }
        .task(id: listRevision) {
            if !isFavorites { await tvModel.loadFacets() }
        }
        #else
        .updatesMediaCardStates(cardStates, for: items)
        #endif
    }

    #if !os(iOS)
    @ViewBuilder
    private var gridContent: some View {
        #if os(tvOS)
        tvGridContent
        #else
        let coverAspect = items.savedListCoverAspect
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(items) { item in
                    CatalogGridCard(
                        item: item,
                        widthOverride: nil,
                        onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
                        onUserStateChanged: { updateMembership(item, $0) },
                        aspectOverride: coverAspect,
                        states: cardStates
                    )
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(SiloTheme.padding)
        }
        .reportsPageChromeScroll()
        #endif
    }
    #endif

    #if os(tvOS)
    private var tvGridContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 40) {
                let visibleItems = isFavorites ? items.filter(activeSection.includes) : tvModel.visibleItems(items)
                if usesTVTopMenu {
                    Text(title)
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(Color.siloOnSurface)
                }

                if isFavorites { sectionSelector } else { arrangementControls }

                if !isFavorites, let error = tvModel.error {
                    // A focus section, so Down from the left-aligned pills
                    // reaches the centered button.
                    ErrorView(state: error, onRetry: retryMatches)
                        .focusSection()
                } else if let visibleItems, visibleItems.isEmpty {
                    if isFavorites {
                        selectedSectionEmptyState
                    } else {
                        TVNoFilterMatchesView(onClear: clearFilters)
                            .frame(maxWidth: .infinity, minHeight: 400)
                            .focusSection()
                    }
                } else if let visibleItems {
                    TVCatalogGrid(
                        items: visibleItems,
                        isLoading: false,
                        hasMore: false,
                        onItemTap: { item in
                            router.navigate(to: isFavorites
                                ? .itemDetail(browseItem: item)
                                : .itemDetail(contentId: item.contentId))
                        },
                        onNearEnd: { _ in },
                        columnCount: 8,
                        cardWidth: SiloTheme.Skyline.densePosterCardWidth,
                        aspectOverride: visibleItems.savedListCoverAspect,
                        onUserStateChanged: updateMembership
                    )
                    .opacity(!isFavorites && tvModel.isRearranging ? 0.5 : 1)
                } else {
                    ProgressView()
                        .tint(.siloOnSurface)
                        .frame(maxWidth: .infinity, minHeight: 400)
                }
            }
            .padding(.horizontal, SiloTheme.safePadding)
            .padding(.top, usesTVTopMenu ? TVTopMenuLayout.contentTopInset : (isFavorites ? 20 : SiloTheme.smallPadding))
            .padding(.bottom, SiloTheme.safePadding)
        }
        .modifier(TVMenuEntryScroll(request: focusRequest, isTopMenuFocused: isTopMenuFocused, onReady: applyFocusRequest))
        .tvFocusCover(item: openPanel) { panel in
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                panelOverlay(panel)
            }
        }
    }

    private var arrangementControls: some View {
        let arrangement = tvModel.arrangement
        return TVBrowseControlRow(
            sortLabel: arrangement.sort?.label ?? .catalogSortRecentlySaved,
            sortDirection: arrangement.sort?.directionLabel(for: arrangement.effectiveOrder),
            filterCount: arrangement.filters.activeFacetCount,
            focusRequest: controlFocusRequest,
            onMoveUp: onTopMenuFocusRequest,
            onSort: { openPanel = .sort },
            onFilter: {
                openPanel = .filter
                // Without them the panel lists only the fixed filters, so a
                // failed first read is tried again here.
                Task { await tvModel.loadFacetsIfMissing() }
            }
        )
    }

    @ViewBuilder
    private func panelOverlay(_ panel: TVBrowsePanel) -> some View {
        let arrangement = tvModel.arrangement
        switch panel {
        case .sort:
            TVBrowseSortPanel(
                options: [nil] + CatalogSortKey.availableForSavedList(
                    shownRatingSources: RatingSourcesStore.shared.shown,
                    current: arrangement.sort
                ),
                current: arrangement.sort,
                order: arrangement.effectiveOrder,
                onSelect: { key in
                    tvModel.setArrangement(arrangement.selectingSort(key))
                    openPanel = nil
                },
                onClose: { openPanel = nil }
            )
        case .filter:
            TVBrowseFilterPanel(
                mediaType: .mixed,
                facets: tvModel.facets ?? CatalogFacets(),
                initial: arrangement.filters,
                preserveEnabled: tvModel.preserveEnabled,
                onApply: { tvModel.setFilters($0) },
                onPreserveChange: { tvModel.setPreserveEnabled($0) },
                onClose: { openPanel = nil }
            )
        }
    }

    // Both remove the button that was pressed, so they hand focus to the
    // pills instead of leaving the focus engine to guess.

    private func clearFilters() {
        controlFocusRequest += 1
        tvModel.clearFilters()
    }

    private func retryMatches() {
        controlFocusRequest += 1
        Task { await tvModel.loadMatches() }
    }

    private var sectionSelector: some View {
        HStack(spacing: 14) {
            ForEach(PersonalMediaSection.available(showAudiobooks: navPrefs.showAudiobooks)) { section in
                Button {
                    withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) {
                        selectedSection = section
                    }
                } label: {
                    Text(section.label)
                        .font(.system(size: 24, weight: .semibold))
                        .lineLimit(1)
                }
                .buttonStyle(FavoriteSectionPillStyle(isSelected: activeSection == section))
                .accessibilityAddTraits(activeSection == section ? .isSelected : [])
                .focused($focusedSection, equals: section)
            }

            Spacer(minLength: 0)
        }
        .focusSection()
        .onMoveCommand { direction in
            if direction == .up {
                onTopMenuFocusRequest?()
            }
        }
    }

    private var tvEmptyTitle: LocalizedStringResource {
        switch activeSection {
        case .movies: .personalFavoritesNoMovies
        case .tvShows: .personalFavoritesNoTvShows
        case .audiobooks: .personalFavoritesNoAudiobooks
        }
    }

    private var selectedSectionEmptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: activeSection.systemImage)
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Color.siloOnSurface.opacity(0.34))

            Text(tvEmptyTitle)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)

            Text(.personalFavoritesEmptyAnyBody)
                .font(.system(size: 22))
                .foregroundStyle(Color.siloSecondaryText)
        }
        .frame(maxWidth: .infinity, minHeight: 430)
    }

    private func applyFocusRequest(_ request: Int) {
        guard usesTVTopMenu,
              request > 0,
              request != lastAppliedFocusRequest,
              !isTopMenuFocused,
              !items.isEmpty else { return }
        lastAppliedFocusRequest = request
        if isFavorites {
            focusedSection = activeSection
        } else {
            controlFocusRequest += 1
        }
    }
    #endif

    private func loadItems() async {
        loadGeneration += 1
        let generation = loadGeneration
        let cacheKey = kind.cacheKey
        if items.isEmpty,
           let cached: CatalogResponse = ResponseCache.shared.get(cacheKey) {
            items = cached.items
        }
        if items.isEmpty {
            isLoading = true
        }
        error = nil
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            try await kind.fetchItems(retryIfInvalidated: items.isEmpty) { response in
                guard generation == loadGeneration else { return }
                ResponseCache.shared.set(response, for: cacheKey)
                items = response.items
            }
        } catch let err {
            if generation == loadGeneration, items.isEmpty, !(err is CancellationError) {
                self.error = ErrorState(err)
            }
        }
    }
}

#if os(tvOS)
private struct FavoriteSectionPillStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        FavoriteSectionPillBody(
            configuration: configuration,
            isSelected: isSelected
        )
    }
}

private struct FavoriteSectionPillBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
            .foregroundStyle(isFocused ? Color.siloBackground : Color.siloOnSurface)
            .background(
                Capsule().fill(
                    isFocused
                        ? Color.siloOnSurface
                        : (isSelected
                            ? Color.siloChromeSelectedFill
                            : Color.siloChromeRestingFill)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    isFocused
                        ? Color.clear
                        : (isSelected
                            ? Color.siloChromeSelectedBorder
                            : Color.siloChromeRestingBorder),
                    lineWidth: 1
                )
            )
            .scaleEffect(isFocused ? 1.04 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }
}
#endif

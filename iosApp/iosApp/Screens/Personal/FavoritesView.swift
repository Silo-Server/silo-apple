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

    func includes(_ item: BrowseItem) -> Bool {
        includes(type: item.type)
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
    let onUserStateChanged: (BrowseItem, MediaItemUserState) -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var gridWidth: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let coverAspect = items.savedListCoverAspect
        LazyVGrid(columns: metrics.columns, spacing: 12) {
            ForEach(items) { item in
                CatalogGridCard(
                    item: item,
                    widthOverride: metrics.cardWidth / uiCustomization.cardPresentation.posterSize.scale,
                    onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
                    onUserStateChanged: { onUserStateChanged(item, $0) },
                    aspectOverride: coverAspect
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

/// Grid of the user's favorited items.
struct FavoritesView: View {
    let showsNavigationTitle: Bool
    let usesTVTopMenu: Bool
    var focusRequest: Int
    var isTopMenuFocused: Bool
    var onTopMenuFocusRequest: (() -> Void)?
    /// Set when the list is a page of the iPhone For You tab.
    var dockPage: PersonalListDockPage?

    @State private var items: [BrowseItem] = []
    @State private var isLoading = false
    @State private var error: ErrorState?
    /// Counts loads, so a reply overtaken by a later load is dropped.
    @State private var loadGeneration = 0
    @State private var uiCustomization = UICustomizationPreferences.shared
    #if os(tvOS)
    @State private var selectedSection: PersonalMediaSection = .movies
    @FocusState private var focusedSection: PersonalMediaSection?
    @State private var lastAppliedFocusRequest = 0
    #endif
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.locale) private var locale
    #if os(iOS)
    @State private var selectedSection: PersonalMediaSection = .movies
    #endif
    #if !os(macOS)
    @State private var navPrefs = AppNavPreferences.shared

    /// The picked section, falling back to Movies if audiobooks were turned
    /// off while Audiobooks was picked.
    private var activeSection: PersonalMediaSection {
        selectedSection.resolved(showAudiobooks: navPrefs.showAudiobooks)
    }
    #endif

    #if os(macOS)
    private var columns: [GridItem] {
        AdaptiveColumns.posters(
            for: hSize,
            posterSize: uiCustomization.cardPresentation.posterSize
        )
    }
    #endif

    init(
        showsNavigationTitle: Bool = true,
        usesTVTopMenu: Bool = false,
        focusRequest: Int = 0,
        isTopMenuFocused: Bool = false,
        onTopMenuFocusRequest: (() -> Void)? = nil,
        dockPage: PersonalListDockPage? = nil
    ) {
        self.dockPage = dockPage
        self.showsNavigationTitle = showsNavigationTitle
        self.usesTVTopMenu = usesTVTopMenu
        self.focusRequest = focusRequest
        self.isTopMenuFocused = isTopMenuFocused
        self.onTopMenuFocusRequest = onTopMenuFocusRequest
    }

    #if os(iOS)
    private var iosGridContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                let visibleItems = filteredIOSItems
                if dockPage == nil {
                    IOSPersonalMediaSectionPicker(
                        selection: Binding(get: { activeSection }, set: { selectedSection = $0 }),
                        sections: PersonalMediaSection.available(showAudiobooks: navPrefs.showAudiobooks)
                    )
                }

                if visibleItems.isEmpty {
                    iosSelectedSectionEmptyState
                } else {
                    IOSPersonalMediaPosterLayout(items: visibleItems) { item, state in
                        guard !state.isFavorite else { return }
                        withAnimation {
                            items.removeAll { $0.contentId == item.contentId }
                        }
                    }
                }
            }
            .padding(SiloTheme.padding)
        }
        .reportsPageChromeScroll()
        .scrollsToTopOnLibraryDockRequest()
    }

    private var filteredIOSItems: [BrowseItem] {
        if let dockPage { return items.filter(dockPage.filter.includes) }
        return items.filter(activeSection.includes)
    }

    /// The type the picker or the dock narrows to; the dock's All never
    /// reaches the empty state, which needs a list with nothing at all.
    private var iosEmptySection: PersonalMediaSection {
        guard let dockPage else { return activeSection }
        return dockPage.filter.section ?? .movies
    }

    /// The count for the For You tab's header; nil until the list loads.
    private var dockCount: Int? {
        guard dockPage != nil, !items.isEmpty || (!isLoading && error == nil) else { return nil }
        return filteredIOSItems.count
    }

    private var iosSelectedSectionEmptyState: some View {
        ContentUnavailableView {
            Label(iosEmptyTitle, systemImage: iosEmptySection.systemImage)
        } description: {
            Text(.personalFavoritesEmptyBody)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }

    private var iosEmptyTitle: LocalizedStringResource {
        switch iosEmptySection {
        case .movies: .personalFavoritesEmptyMoviesTitle
        case .tvShows: .personalFavoritesEmptyTvShowsTitle
        case .audiobooks: .personalFavoritesEmptyAudiobooksTitle
        }
    }
    #endif

    var body: some View {
        Group {
            if !items.isEmpty {
                #if os(iOS)
                iosGridContent
                #else
                gridContent
                #endif
            } else if let error {
                ErrorView(state: error, onRetry: { Task { await loadFavorites() } })
            } else if isLoading {
                Color.clear
                #if os(tvOS)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tvPageFocusOwner(
                        focusRequest: focusRequest,
                        isTopMenuFocused: isTopMenuFocused,
                        accessibilityLabel: AppLanguage.string(.personalFavoritesLoading, locale: locale),
                        onMoveUp: onTopMenuFocusRequest
                    )
                #endif
            } else {
                EmptyStateView(
                    icon: "heart",
                    title: AppLanguage.string(.personalFavoritesEmpty, locale: locale),
                    subtitle: AppLanguage.string(.personalFavoritesEmptyTapHint, locale: locale)
                )
                #if os(tvOS)
                .tvPageFocusOwner(
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: AppLanguage.string(.personalFavoritesEmpty, locale: locale),
                    onMoveUp: onTopMenuFocusRequest
                )
                #endif
            }
        }
        .siloPageBackground()
        .modifier(PersonalListNavigationChrome(title: showsNavigationTitle ? .personalFavoritesTitle : nil))
        .task {
            await loadFavorites()
        }
        .refreshable {
            await loadFavorites()
        }
        #if os(iOS)
        .onChange(of: dockPage?.reloadRequest) {
            Task { await loadFavorites() }
        }
        .onChange(of: dockCount, initial: true) {
            dockPage?.onCount(dockCount)
        }
        #endif
        #if os(tvOS)
        .onChange(of: items.map(\.contentId)) { _, _ in applyFocusRequest(focusRequest) }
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
                        onUserStateChanged: { update in
                            guard !update.isFavorite else { return }
                            withAnimation { items.removeAll { $0.contentId == item.contentId } }
                        },
                        aspectOverride: coverAspect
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
    private var filteredItems: [BrowseItem] {
        items.filter(activeSection.includes)
    }

    private var tvGridContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 40) {
                let visibleItems = filteredItems
                if usesTVTopMenu {
                    Text(.personalFavoritesTitle)
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(Color.siloOnSurface)
                }

                sectionSelector

                if visibleItems.isEmpty {
                    selectedSectionEmptyState
                } else {
                    TVCatalogGrid(
                        items: visibleItems,
                        isLoading: false,
                        hasMore: false,
                        onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
                        onNearEnd: { _ in },
                        columnCount: 8,
                        cardWidth: SiloTheme.Skyline.densePosterCardWidth,
                        aspectOverride: visibleItems.savedListCoverAspect,
                        onUserStateChanged: { item, update in
                            guard !update.isFavorite else { return }
                            withAnimation { items.removeAll { $0.contentId == item.contentId } }
                        }
                    )
                }
            }
            .padding(.horizontal, SiloTheme.safePadding)
            .padding(.top, usesTVTopMenu ? TVTopMenuLayout.contentTopInset : 20)
            .padding(.bottom, SiloTheme.safePadding)
        }
        .modifier(TVMenuEntryScroll(request: focusRequest, isTopMenuFocused: isTopMenuFocused, onReady: applyFocusRequest))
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
        focusedSection = activeSection
    }
    #endif


    private func loadFavorites() async {
        loadGeneration += 1
        let generation = loadGeneration
        if items.isEmpty,
           let cached: CatalogResponse = ResponseCache.shared.get(CacheKey.favorites) {
            items = cached.items
        }
        if items.isEmpty {
            isLoading = true
        }
        error = nil
        do {
            let response = try await SiloAPI.shared.favorites()
            guard generation == loadGeneration else { return }
            ResponseCache.shared.set(response, for: CacheKey.favorites)
            items = response.items
        } catch let err {
            guard generation == loadGeneration else { return }
            if items.isEmpty {
                self.error = ErrorState(err)
            }
        }
        isLoading = false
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

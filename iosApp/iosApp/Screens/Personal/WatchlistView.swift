import SwiftUI

/// Grid of items in the user's watchlist.
struct WatchlistView: View {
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
    #if os(iOS)
    @State private var selectedSection: PersonalMediaSection = .movies
    @State private var navPrefs = AppNavPreferences.shared

    /// The picked section, falling back to Movies if audiobooks were turned
    /// off while Audiobooks was picked.
    private var activeSection: PersonalMediaSection {
        selectedSection.resolved(showAudiobooks: navPrefs.showAudiobooks)
    }
    #endif
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.locale) private var locale

    #if os(tvOS)
    @State private var gridFocusRequest = 0
    @State private var lastAppliedFocusRequest = 0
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

    var body: some View {
        Group {
            if !items.isEmpty {
                gridContent
            } else if let error {
                ErrorView(state: error, onRetry: { Task { await loadWatchlist() } })
            } else if isLoading {
                Color.clear
                #if os(tvOS)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tvPageFocusOwner(
                        focusRequest: focusRequest,
                        isTopMenuFocused: isTopMenuFocused,
                        accessibilityLabel: AppLanguage.string(.personalWatchlistLoading, locale: locale),
                        onMoveUp: onTopMenuFocusRequest
                    )
                #endif
            } else {
                EmptyStateView(
                    icon: "bookmark",
                    title: AppLanguage.string(.personalWatchlistEmpty, locale: locale),
                    subtitle: AppLanguage.string(.personalWatchlistEmptyTapHint, locale: locale)
                )
                #if os(tvOS)
                .tvPageFocusOwner(
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: AppLanguage.string(.personalWatchlistEmpty, locale: locale),
                    onMoveUp: onTopMenuFocusRequest
                )
                #endif
            }
        }
        .siloPageBackground()
        .modifier(PersonalListNavigationChrome(title: showsNavigationTitle ? .personalWatchlistTitle : nil))
        .task {
            await loadWatchlist()
        }
        .refreshable {
            await loadWatchlist()
        }
        #if os(iOS)
        .onChange(of: dockPage?.reloadRequest) {
            Task { await loadWatchlist() }
        }
        .onChange(of: dockCount, initial: true) {
            dockPage?.onCount(dockCount)
        }
        #endif
        #if os(tvOS)
        .onChange(of: items.map(\.contentId)) { _, _ in applyFocusRequest(focusRequest) }
        #endif
    }

    @ViewBuilder
    private var gridContent: some View {
        #if os(tvOS)
        tvGridContent
        #elseif os(iOS)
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
                        guard !state.inWatchlist else { return }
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
                            guard !update.inWatchlist else { return }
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

    #if os(tvOS)
    private var tvGridContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 40) {
                if usesTVTopMenu {
                    Text(.personalWatchlistTitle)
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(Color.siloOnSurface)
                }

                TVCatalogGrid(
                    items: items,
                    isLoading: false,
                    hasMore: false,
                    onItemTap: { router.navigate(to: .itemDetail(contentId: $0.contentId)) },
                    onNearEnd: { _ in },
                    columnCount: 8,
                    cardWidth: SiloTheme.Skyline.densePosterCardWidth,
                    aspectOverride: items.savedListCoverAspect,
                    focusRequest: gridFocusRequest,
                    onUserStateChanged: { item, update in
                        guard !update.inWatchlist else { return }
                        withAnimation { items.removeAll { $0.contentId == item.contentId } }
                    },
                    onFirstRowMoveUp: onTopMenuFocusRequest
                )
            }
            .padding(.horizontal, SiloTheme.safePadding)
            .padding(.top, usesTVTopMenu ? TVTopMenuLayout.contentTopInset : SiloTheme.smallPadding)
            .padding(.bottom, SiloTheme.safePadding)
        }
        .modifier(TVMenuEntryScroll(request: focusRequest, isTopMenuFocused: isTopMenuFocused, onReady: applyFocusRequest))
    }

    private func applyFocusRequest(_ request: Int) {
        guard usesTVTopMenu,
              request > 0,
              request != lastAppliedFocusRequest,
              !isTopMenuFocused,
              !items.isEmpty else { return }
        lastAppliedFocusRequest = request
        gridFocusRequest += 1
    }
    #elseif os(iOS)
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
            Text(.personalWatchlistEmptyBody)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }

    private var iosEmptyTitle: LocalizedStringResource {
        switch iosEmptySection {
        case .movies: .personalWatchlistEmptyMoviesTitle
        case .tvShows: .personalWatchlistEmptyTvShowsTitle
        case .audiobooks: .personalWatchlistEmptyAudiobooksTitle
        }
    }
    #endif


    private func loadWatchlist() async {
        loadGeneration += 1
        let generation = loadGeneration
        if items.isEmpty,
           let cached: CatalogResponse = ResponseCache.shared.get(CacheKey.watchlist) {
            items = cached.items
        }
        if items.isEmpty {
            isLoading = true
        }
        error = nil
        do {
            let response = try await SiloAPI.shared.watchlist()
            guard generation == loadGeneration else { return }
            ResponseCache.shared.set(response, for: CacheKey.watchlist)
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

import SwiftUI

#if os(iOS)
/// Pure layout selector for Search master-detail on Open iPhone Duo landscape
/// (`951 x 669` collapsed, `~693 x 669` beside the open sidebar) and wide
/// landscape iPads.
enum SearchMasterDetailLayout {
    struct ResolvedArtwork: Equatable {
        let url: String
        let thumbhash: String?
        let shouldBlur: Bool
    }

    static let minimumWidth: CGFloat = 620

    /// The open iPhone Duo keeps one layout whether its sidebar is open or
    /// closed, so collapsing the sidebar never swaps the poster rows for a
    /// list; wide iPads keep the split.
    static func usesSplitLayout(
        containerSize: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?,
        isOpenDuo: Bool = false
    ) -> Bool {
        !isOpenDuo
            && horizontalSizeClass == .regular
            && verticalSizeClass == .regular
            && containerSize.width >= minimumWidth
            && containerSize.width > containerSize.height
    }

    /// Directly playable video types in the Search Quick Preview pane,
    /// using shared media-type normalization and alias handling.
    static func isDirectlyPlayable(_ mediaType: String) -> Bool {
        SiloMediaType.isMovieLibrary(mediaType) || SiloMediaType.isEpisode(mediaType)
    }

    /// Resolves thumbnail artwork for a search result row, preferring safe
    /// series artwork or applying spoiler blur for hidden unwatched episodes.
    static func rowArtwork(for item: BrowseItem, spoilers: EpisodeSpoilerSettings) -> ResolvedArtwork {
        if item.isEpisodeItem {
            let state = EpisodeWatchState(browseItem: item)
            if spoilers.hidesImage(for: state, isEpisodeStill: item.posterIsEpisodeStill) {
                if let safeSeries = item.seriesPosterUrl, !safeSeries.isEmpty {
                    return ResolvedArtwork(url: safeSeries, thumbhash: item.seriesPosterThumbhash, shouldBlur: false)
                }
                return ResolvedArtwork(url: item.posterUrl ?? "", thumbhash: item.posterThumbhash, shouldBlur: true)
            }
        }
        return ResolvedArtwork(
            url: item.posterUrl ?? item.seriesPosterUrl ?? "",
            thumbhash: item.posterThumbhash ?? item.seriesPosterThumbhash,
            shouldBlur: false
        )
    }

    /// Resolves hero artwork for the Search Quick Preview card while respecting
    /// per-slot episode still provenance and active spoiler preferences.
    static func previewHeroArtwork(for item: BrowseItem, spoilers: EpisodeSpoilerSettings) -> ResolvedArtwork {
        if SiloMediaType.isAudiobook(item.type) {
            return ResolvedArtwork(
                url: item.posterUrl ?? item.backdropUrl ?? "",
                thumbhash: item.posterThumbhash ?? item.backdropThumbhash,
                shouldBlur: false
            )
        }
        if item.isEpisodeItem {
            let state = EpisodeWatchState(browseItem: item)
            let candidateURL: String
            let candidateThumbhash: String?
            let candidateIsStill: Bool?
            if let backdrop = item.backdropUrl, !backdrop.isEmpty {
                candidateURL = backdrop
                candidateThumbhash = item.backdropThumbhash
                candidateIsStill = item.backdropIsEpisodeStill
            } else if let seriesBackdrop = item.seriesBackdropUrl, !seriesBackdrop.isEmpty {
                candidateURL = seriesBackdrop
                candidateThumbhash = item.seriesBackdropThumbhash
                candidateIsStill = false
            } else {
                candidateURL = item.posterUrl ?? ""
                candidateThumbhash = item.posterThumbhash
                candidateIsStill = item.posterIsEpisodeStill
            }
            if spoilers.hidesImage(for: state, isEpisodeStill: candidateIsStill) {
                if let safeBackdrop = item.seriesBackdropUrl, !safeBackdrop.isEmpty {
                    return ResolvedArtwork(url: safeBackdrop, thumbhash: item.seriesBackdropThumbhash, shouldBlur: false)
                }
                if let safePoster = item.seriesPosterUrl, !safePoster.isEmpty {
                    return ResolvedArtwork(url: safePoster, thumbhash: item.seriesPosterThumbhash, shouldBlur: false)
                }
                return ResolvedArtwork(url: candidateURL, thumbhash: candidateThumbhash, shouldBlur: true)
            }
            return ResolvedArtwork(url: candidateURL, thumbhash: candidateThumbhash, shouldBlur: false)
        }
        return ResolvedArtwork(
            url: item.backdropUrl ?? item.seriesBackdropUrl ?? item.posterUrl ?? "",
            thumbhash: item.backdropThumbhash ?? item.seriesBackdropThumbhash ?? item.posterThumbhash,
            shouldBlur: false
        )
    }

    /// Returns the preview synopsis unless spoiler settings hide unwatched
    /// episode overviews.
    static func previewOverview(for item: BrowseItem, spoilers: EpisodeSpoilerSettings) -> String? {
        guard let overview = item.overview, !overview.isEmpty else { return nil }
        if item.isEpisodeItem && spoilers.hidesOverview(for: EpisodeWatchState(browseItem: item)) {
            return nil
        }
        return overview
    }

    /// Returns spoiler-safe artwork hints for quick-play launch: hidden
    /// unwatched episode stills substitute parent series art (or nil) instead
    /// of forwarding raw still URLs from search results.
    static func playerArtworkHints(
        for item: BrowseItem,
        spoilers: EpisodeSpoilerSettings
    ) -> (posterURL: String?, backdropURL: String?) {
        guard item.isEpisodeItem else {
            return (item.posterUrl, item.backdropUrl)
        }
        let state = EpisodeWatchState(browseItem: item)
        let posterURL: String? = if spoilers.hidesImage(for: state, isEpisodeStill: item.posterIsEpisodeStill) {
            item.seriesPosterUrl
        } else {
            item.posterUrl ?? item.seriesPosterUrl
        }
        let backdropURL: String? = if spoilers.hidesImage(for: state, isEpisodeStill: item.backdropIsEpisodeStill) {
            item.seriesBackdropUrl
        } else {
            item.backdropUrl ?? item.seriesBackdropUrl
        }
        return (posterURL, backdropURL)
    }

    /// Reconciles downloaded playback resume position between local progress
    /// and a search result using their update timestamps. Returns the search
    /// result's position only when it carries a valid timestamp strictly newer
    /// than `localProgress` (or when no local entry exists); returns `nil`
    /// otherwise so `OfflinePlaybackBuilder` uses authoritative local progress.
    static func offlineResumePosition(
        for item: BrowseItem,
        localProgress: LocalProgressEntry?
    ) -> Double? {
        guard let position = item.positionSeconds,
              position.isFinite,
              position >= 0,
              let updatedAtRaw = item.progressUpdatedAt,
              let searchUpdatedAt = parseServerTimestamp(updatedAtRaw) else {
            return nil
        }
        if let localProgress, localProgress.updatedAt >= searchUpdatedAt {
            return nil
        }
        return position
    }

    private static func parseServerTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let fractional = try? Date(
            trimmed,
            strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        ) {
            return fractional
        }
        return try? Date(
            trimmed,
            strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        )
    }

    /// Locale-aware metadata facts line for the Quick Preview card.
    static func formattedFacts(for item: BrowseItem, locale: Locale) -> String {
        var parts: [String] = []
        if let year = item.year {
            parts.append(LocaleFormat.integer(year, locale: locale))
        }
        if let runtime = item.runtime, runtime > 0 {
            parts.append(LocaleFormat.duration(minutes: runtime, showZeroMinutes: false, locale: locale))
        }
        if let rating = item.contentRating, !rating.isEmpty {
            parts.append(rating)
        }
        if let imdb = item.ratingImdb, imdb > 0 {
            parts.append("★ \(LocaleFormat.decimal(imdb, fractionDigits: 1, locale: locale))")
        }
        return parts.joined(separator: " · ")
    }
}

/// Title results grouped by kind, for the iPhone Duo's open screen, where
/// each kind gets its own row of posters.
struct SearchResultSection: Identifiable {
    enum Kind: CaseIterable {
        case movies, series, episodes, audiobooks, other

        init(type: String) {
            if SiloMediaType.isMovieLibrary(type) {
                self = .movies
            } else if SiloMediaType.isSeries(type) {
                self = .series
            } else if SiloMediaType.isEpisode(type) {
                self = .episodes
            } else if SiloMediaType.isAudiobook(type) {
                self = .audiobooks
            } else {
                self = .other
            }
        }

        /// The row's heading; the filter names where there is one. Titles
        /// of any other kind follow under no heading.
        var title: LocalizedStringResource? {
            switch self {
            case .movies: .searchFilterMovies
            case .series: .searchFilterSeries
            case .episodes: .detailEpisodesTitle
            case .audiobooks: .searchFilterAudiobooks
            case .other: nil
            }
        }
    }

    let kind: Kind
    let items: [BrowseItem]
    var id: Kind { kind }

    /// One section per kind present, in a fixed order, each keeping the
    /// server's relevance order.
    static func sections(for results: [BrowseItem]) -> [SearchResultSection] {
        let grouped = Dictionary(grouping: results) { Kind(type: $0.type) }
        return Kind.allCases.compactMap { kind in
            guard let items = grouped[kind], !items.isEmpty else { return nil }
            return SearchResultSection(kind: kind, items: items)
        }
    }

    /// Posters this many across fill the open iPhone Duo's page in either
    /// orientation and either sidebar state.
    static let postersAcross = 5
    static let posterSpacing: CGFloat = 12

    /// True when every row shows all its posters at once, so no row end is
    /// left to scroll to and the markers already on screen will not appear
    /// again: the next page then has to be asked for directly.
    static func allRowsFitOnScreen(_ sections: [SearchResultSection]) -> Bool {
        sections.allSatisfy { $0.items.count <= postersAcross }
    }

    /// The poster width that fits `postersAcross` in a row `rowWidth` wide.
    static func posterWidth(rowWidth: CGFloat) -> CGFloat {
        let across = CGFloat(postersAcross)
        return max(0, ((rowWidth - posterSpacing * (across - 1)) / across).rounded(.down))
    }
}
#endif

/// Full-screen search with debounced query and grid results — Plezy style.
struct SearchView: View {
    @State private var viewModel = SearchViewModel(includesPeople: true, includesEpisodes: true, includesBoxSets: true)
    @State private var requestsViewModel = RequestSearchSectionViewModel()
    @State private var navPrefs = AppNavPreferences.shared
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    #if os(iOS)
    private struct QuickPlayOfflineChoice {
        let downloadId: String
        let leafContentId: String
        let downloadedLabel: String
        let item: BrowseItem
    }

    @FocusState private var isSearchFieldFocused: Bool
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var canUseMasterDetailSplit = false
    @State private var selectedPreviewItemID: String?
    @State private var offlinePlayChoice: QuickPlayOfflineChoice?
    @State private var unreachablePlayItem: BrowseItem?
    @Environment(\.systemStatusBand) private var systemStatusBand
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    /// The iPhone Duo's folded screen, where the page sits beside the
    /// status column.
    @State private var isBesideStatusColumn = false
    @State private var resultsWidth: CGFloat = 0
    @State private var headerScrollState = PageChromeScrollState()
    @Environment(\.searchQueryHandoff) private var searchQueryHandoff
    #endif
    private let usesTVTopMenuInset: Bool
    /// A query handed over by Siri. Search replaces whatever the field held
    /// with it, then clears it so no later Search picks it up again.
    @Binding private var seededQuery: AppRouter.SearchRequest?

    init(
        usesTVTopMenuInset: Bool = true,
        seededQuery: Binding<AppRouter.SearchRequest?> = .constant(nil)
    ) {
        self.usesTVTopMenuInset = usesTVTopMenuInset
        self._seededQuery = seededQuery
    }

    #if os(iOS)
    private var usesMasterDetailResults: Bool {
        canUseMasterDetailSplit && !viewModel.results.isEmpty && viewModel.contentState == .results
    }

    /// The open iPhone Duo puts the field in the row beside the time, where
    /// the navigation bar would leave an empty strip above it and, in
    /// landscape, put Back under the time.
    private var usesBandHeader: Bool {
        systemStatusBand != nil
    }

    /// The iPhone Duo's folded screen. The open screen's landscape window
    /// also reports a status column, so the band rules it out.
    private var isFoldedDuo: Bool {
        isBesideStatusColumn && systemStatusBand == nil
    }

    /// The iPhone Duo, open or folded, shows every filter at once.
    private var showsFilterChips: Bool {
        systemStatusBand != nil || isFoldedDuo
    }

    private var activePreviewItem: BrowseItem? {
        if let selectedPreviewItemID,
           let matched = viewModel.results.first(where: { $0.id == selectedPreviewItemID }) {
            return matched
        }
        return viewModel.results.first
    }
    #endif

    var body: some View {
        searchField(on: page)
        #if os(iOS)
        .task {
            // A Siri search shows its results; the keyboard would cover them.
            // So does a query carried over from the page this one replaced.
            guard seededQuery == nil, searchQueryHandoff?.keptQuery == nil else { return }
            await focusSearchField()
        }
        .onChange(of: router.presentedItemDetail != nil) { _, isPresented in
            // On iPad the detail sheet leaves Search on screen, so the field
            // stays first responder under it and its keyboard returns over
            // the sheet (on menus, and again when the sheet closes).
            if isPresented { isSearchFieldFocused = false }
        }
        .alert(
            Text(.detailOfflineChoiceTitle),
            isPresented: Binding(
                get: { offlinePlayChoice != nil },
                set: { if !$0 { offlinePlayChoice = nil } }
            ),
            presenting: offlinePlayChoice
        ) { choice in
            Button(choice.downloadedLabel) {
                let localProgress = DownloadManager.shared.localProgress(forMediaItemId: choice.leafContentId)
                router.presentOfflinePlayer(
                    downloadId: choice.downloadId,
                    contentId: choice.leafContentId,
                    startFromBeginning: false,
                    resumePosition: SearchMasterDetailLayout.offlineResumePosition(
                        for: choice.item,
                        localProgress: localProgress
                    )
                )
            }
            Button(.detailOfflineChoiceStream) {
                presentQuickPlayStream(for: choice.item)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { _ in
            Text(.detailOfflineChoiceBody)
        }
        .alert(
            Text(.detailUnreachableTitle),
            isPresented: Binding(
                get: { unreachablePlayItem != nil },
                set: { if !$0 { unreachablePlayItem = nil } }
            ),
            presenting: unreachablePlayItem
        ) { item in
            Button(.detailUnreachableTryAnyway) {
                Task { await ConnectionMonitor.shared.probeServer() }
                presentQuickPlayStream(for: item)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { _ in
            Text(ConnectionMonitor.shared.isDeviceOnline
                ? LocalizedStringResource.detailUnreachableServerDown
                : .detailUnreachableOffline)
        }
        #endif
        .onChange(of: viewModel.query) { _, _ in
            viewModel.onQueryChanged()
            requestsViewModel.onQueryChanged(viewModel.query)
            #if os(iOS)
            searchQueryHandoff?.queryChanged(to: viewModel.query)
            #endif
        }
        .task(id: seededQuery?.id) {
            guard let seed = seededQuery else { return }
            // A filter left from an earlier search could hide the title.
            viewModel.selectedMediaType = .all
            viewModel.query = seed.query
            seededQuery = nil
        }
        .onChange(of: viewModel.selectedMediaType) { _, _ in
            Task { await viewModel.applyMediaType() }
        }
        .onAppear {
            navPrefs.refresh()
            refreshAudiobookAvailability()
            #if os(iOS)
            // A page rebuilt by a shell change opens with the query of the
            // page it replaced.
            if let query = searchQueryHandoff?.keptQuery, viewModel.query.isEmpty {
                viewModel.query = query
            }
            // This page is now the one on screen.
            searchQueryHandoff?.queryChanged(to: viewModel.query)
            #endif
        }
        .onChange(of: navPrefs.showAudiobooks) {
            refreshAudiobookAvailability(applySearch: true)
        }
    }

    private var page: some View {
        Group {
            #if os(iOS)
            if usesMasterDetailResults {
                masterDetailBody
            } else {
                standardScrollBody
            }
            #else
            standardScrollBody
            #endif
        }
        #if os(iOS)
        // Track only the boolean split decision so animated sidebar width
        // changes never trigger frame-by-frame SearchView body rebuilds.
        .onGeometryChange(for: Bool.self) { proxy in
            SearchMasterDetailLayout.usesSplitLayout(
                containerSize: proxy.size,
                horizontalSizeClass: horizontalSizeClass,
                verticalSizeClass: verticalSizeClass,
                isOpenDuo: systemStatusBand != nil
            )
        } action: { canSplit in
            if canSplit != canUseMasterDetailSplit {
                canUseMasterDetailSplit = canSplit
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets) != nil
        } action: { isBesideStatusColumn = $0 }
        .onChange(of: viewModel.results.map(\.id)) { _, newIDs in
            if let current = selectedPreviewItemID, newIDs.contains(current) { return }
            selectedPreviewItemID = newIDs.first
        }
        #endif
        #if os(tvOS)
        .tvCatalogGridWidthFitting()
        .safeAreaPadding(.horizontal, tvSearchSafeHorizontalPadding)
        // Search opens with no navigation bar, but popping a title or box
        // set off the stack brings the bar back with a "Search" title that
        // sits over the field and stays put while the results scroll.
        // Hiding the bar keeps the page as it first opened.
        .toolbar(.hidden, for: .navigationBar)
        #else
        .siloPageBackground()
        #endif
        .navigationTitle(Text(.searchTitle))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .siloNavigationBarSurfaceBackground()
    }

    /// The system search field, or on the open iPhone Duo the page's own
    /// field in the row beside the time.
    @ViewBuilder
    private func searchField(on page: some View) -> some View {
        #if os(iOS)
        if usesBandHeader {
            page
                .safeAreaInset(edge: .top, spacing: 0) {
                    bandHeader
                        .background(PageChromeGlass(scrollState: headerScrollState))
                }
                .toolbar(.hidden, for: .navigationBar)
                .keepsBackSwipeWithHiddenBar()
                .systemStatusBandPage()
        } else {
            page
                .siloSearchable(text: $viewModel.query, prompt: searchPrompt)
                .searchFocused($isSearchFieldFocused)
        }
        #elseif os(tvOS)
        page
            .siloSearchable(text: $viewModel.query, prompt: searchPrompt)
            // Outside `.searchable`, so the page background runs behind the
            // keyboard too. Behind the results alone, it drew a black panel
            // beside the Grid keyboard, which sits on the system's search
            // background.
            .siloPageBackground()
        #else
        page
            .siloSearchable(text: $viewModel.query, prompt: searchPrompt)
        #endif
    }

    #if os(iOS)
    /// The field, with the sidebar button before it while the sidebar is
    /// closed and Cancel after it when Search was opened over a page. It
    /// ends left of the time.
    private var bandHeader: some View {
        HStack(spacing: SiloTheme.smallPadding) {
            SidebarToggleButton()

            SearchBandField(
                text: $viewModel.query,
                prompt: searchPrompt,
                isFocused: $isSearchFieldFocused
            )

            if isPresented {
                Button {
                    isSearchFieldFocused = false
                    dismiss()
                } label: {
                    Text(.commonCancel)
                        .font(.siloBody)
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .frame(minHeight: SystemStatusBand.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(minHeight: SystemStatusBand.rowHeight)
        .systemStatusBandHeaderRow()
        .padding(.horizontal, SiloTheme.padding)
        .padding(.top, SystemStatusBand.rowTopPadding)
        .padding(.bottom, SiloTheme.smallPadding)
    }
    #endif

    private var standardScrollBody: some View {
        ScrollView {
            VStack(spacing: SiloTheme.padding) {
                if shouldShowFilters {
                    mediaTypeFilter
                    #if os(tvOS)
                        .padding(.horizontal, SiloTheme.padding)
                        // The picker is a centered 760pt pill inside a
                        // 1600pt column. Stretch its focus section across
                        // the full row so up-moves from the grid's outer
                        // columns land here instead of skipping straight
                        // to the search field above.
                        .frame(maxWidth: .infinity)
                        .focusSection()
                    #elseif os(macOS)
                        .padding(.horizontal, SiloTheme.padding)
                    #endif
                }

                content

                // TMDB titles the library can't answer — the request
                // system's organic entry point. Renders nothing when the
                // server has requests disabled.
                RequestSearchSectionView(viewModel: requestsViewModel)
            }
            .padding(.horizontal, SiloTheme.padding)
            #if os(tvOS)
            .padding(.top, usesTVTopMenuInset ? TVTopMenuLayout.contentTopInset : SiloTheme.padding)
            #else
            .padding(.top, SiloTheme.smallPadding)
            #endif
#if os(tvOS)
            .siloFormWidth(tvSearchContentWidth)
#endif
            #if os(iOS)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width - SiloTheme.padding * 2
            } action: { width in
                guard abs(width - resultsWidth) >= 0.5 else { return }
                resultsWidth = width
            }
            #endif
        }
        #if os(iOS)
        .reportsPageChromeScroll(to: headerScrollState)
        // Below the header the page runs under the landscape status area's
        // inset, which only the time and connection status occupy, as the
        // other open iPhone Duo pages do.
        .ignoresSafeArea(.container, edges: systemStatusBand != nil ? .horizontal : [])
        #endif
    }

    #if os(iOS)
    /// Split master-detail search layout for wide landscape iPads:
    /// scrollable results list on the left, live Liquid Glass quick-preview
    /// card on the right.
    private var masterDetailBody: some View {
        HStack(alignment: .top, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: SiloTheme.padding) {
                    if shouldShowFilters {
                        mediaTypeFilter
                    }

                    if !viewModel.boxSets.isEmpty {
                        boxSetSection
                    }

                    if !viewModel.people.isEmpty {
                        peopleSection
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(.searchResultCount(count: viewModel.total, LocaleFormat.integer(viewModel.total)))
                            .font(.siloCaption)
                            .foregroundColor(.siloSecondaryText)

                        LazyVStack(spacing: 6) {
                            ForEach(viewModel.results) { item in
                                let isSelected = activePreviewItem?.id == item.id
                                SearchMasterResultRow(
                                    item: item,
                                    isSelected: isSelected,
                                    locale: locale
                                ) {
                                    if isSelected {
                                        router.navigate(to: .itemDetail(browseItem: item))
                                    } else {
                                        isSearchFieldFocused = false
                                        selectedPreviewItemID = item.id
                                    }
                                }
                                .onAppear {
                                    if item.id == viewModel.results.last?.id, viewModel.hasMore {
                                        Task { await viewModel.loadMore() }
                                    }
                                }
                            }
                            if viewModel.isSearching {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                    }

                    RequestSearchSectionView(viewModel: requestsViewModel)
                }
                .padding(.top, SiloTheme.smallPadding)
                .padding(.bottom, SiloTheme.largePadding)
            }
            .frame(maxWidth: .infinity)

            if let previewItem = activePreviewItem {
                SearchQuickPreviewPane(
                    item: previewItem,
                    locale: locale,
                    onPlay: {
                        isSearchFieldFocused = false
                        presentQuickPlay(for: previewItem)
                    },
                    onOpenDetails: {
                        isSearchFieldFocused = false
                        router.navigate(to: .itemDetail(browseItem: previewItem))
                    }
                )
                .frame(width: 360)
                .padding(.top, SiloTheme.smallPadding)
                .padding(.bottom, SiloTheme.padding)
            }
        }
        .padding(.horizontal, SiloTheme.padding)
    }

    private func presentQuickPlay(for item: BrowseItem) {
        // An engaged TV takes playback through the router's interceptor; skip
        // local download source choice and reachability prompts.
        if siloControl.remotePlaybackEngaged {
            presentQuickPlayStream(for: item)
            return
        }

        if let record = DownloadManager.shared.record(forContentId: item.contentId),
           record.isPlayableOffline {
            guard ConnectionMonitor.shared.isServerReachable else {
                let localProgress = DownloadManager.shared.localProgress(forMediaItemId: record.leafMediaItemId)
                router.presentOfflinePlayer(
                    downloadId: record.id,
                    contentId: record.leafMediaItemId,
                    startFromBeginning: false,
                    resumePosition: SearchMasterDetailLayout.offlineResumePosition(
                        for: item,
                        localProgress: localProgress
                    )
                )
                return
            }
            offlinePlayChoice = QuickPlayOfflineChoice(
                downloadId: record.id,
                leafContentId: record.leafMediaItemId,
                downloadedLabel: Self.downloadedOptionLabel(for: record, locale: locale),
                item: item
            )
            return
        }

        guard ConnectionMonitor.shared.isServerReachable else {
            unreachablePlayItem = item
            return
        }

        presentQuickPlayStream(for: item)
    }

    private func presentQuickPlayStream(for item: BrowseItem) {
        let hints = SearchMasterDetailLayout.playerArtworkHints(
            for: item,
            spoilers: EpisodeSpoilerPreferences.shared.settings
        )
        // Leave `resumePosition` nil so `PlaybackSessionBridge` resolves live
        // server progress from `watchDetail` rather than a stale search snapshot.
        router.presentPlayer(
            contentId: item.contentId,
            resumePosition: nil,
            posterURL: hints.posterURL,
            backdropURL: hints.backdropURL
        )
    }

    private static func downloadedOptionLabel(for record: DownloadRecord, locale: Locale) -> String {
        var parts: [String] = []
        let quality = record.effectiveQuality ?? record.format
        if !quality.isEmpty {
            parts.append(DownloadFormat(rawValue: quality)?.displayName ?? quality.capitalized)
        }
        if record.fileSize > 0 {
            parts.append(LocaleFormat.bytes(record.fileSize, locale: locale))
        }
        return AppLanguage.string(
            parts.isEmpty
                ? .detailPlayDownloaded
                : .detailPlayDownloadedDetails(parts.joined(separator: " · ")),
            locale: locale
        )
    }
    #endif

    /// Whether audiobooks take part in search. On tvOS this mirrors the
    /// Audiobooks tab — an audiobook library exists and the user has opted to
    /// show it — so a hidden audiobook library produces neither a filter chip
    /// nor results under "All". iOS has the same user-facing setting, but
    /// keeps the prior default of showing audiobooks.
    private var audiobooksAvailable: Bool {
        #if os(tvOS)
        guard navPrefs.showAudiobooks else { return false }
        guard let cached: LibrariesResponse = ResponseCache.shared.get(CacheKey.userLibraries) else {
            return false
        }
        return cached.libraries.contains { $0.isAudiobookLibrary }
        #elseif os(iOS)
        return navPrefs.showAudiobooks
        #else
        return true
        #endif
    }

    private var searchPrompt: String {
        AppLanguage.string(
            audiobooksAvailable ? .searchFieldPromptAudiobooks : .searchFieldPromptVideo,
            locale: locale
        )
    }

    private func refreshAudiobookAvailability(applySearch: Bool = false) {
        let previous = viewModel.audiobooksEnabled
        viewModel.audiobooksEnabled = audiobooksAvailable
        guard applySearch, previous != viewModel.audiobooksEnabled else { return }
        Task { await viewModel.applyMediaType() }
    }

    #if os(iOS)
    @MainActor
    private func focusSearchField() async {
        await Task.yield()
        isSearchFieldFocused = true
    }
    #endif

    // MARK: - Shared Content

    @ViewBuilder
    private var content: some View {
        switch viewModel.contentState {
        case .loading:
            searchLoading
        case .failed(let error):
            ErrorView(state: error, onRetry: { Task { await viewModel.performSearch() } })
        case .noResults:
            VStack {
                Spacer(minLength: 80)
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: AppLanguage.string(.searchEmpty, locale: locale),
                    subtitle: AppLanguage.string(.searchEmptyBody, locale: locale)
                )
            }
        case .prompt:
            VStack {
                Spacer(minLength: 80)
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: AppLanguage.string(.searchInitial, locale: locale),
                    subtitle: AppLanguage.string(.searchInitialBodyPeople, locale: locale)
                )
            }
        case .results:
            VStack(alignment: .leading, spacing: SiloTheme.padding) {
                // A matching box set leads, ahead of people and its movies.
                if !viewModel.boxSets.isEmpty {
                    boxSetSection
                }

                if !viewModel.people.isEmpty {
                    peopleSection
                }

                if !viewModel.results.isEmpty {
                    titleResults
                }
            }
        }
    }

    /// A new search with nothing to show yet: the result grid's own loading
    /// state, so a slow or unreachable server reads as progress until the
    /// answer or the request's timeout error arrives.
    @ViewBuilder
    private var searchLoading: some View {
        #if os(tvOS)
        HStack {
            Spacer()
            ProgressView()
                .tint(.siloOnSurface)
                .padding()
            Spacer()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.searchSearchingAccessibility))
        #else
        CatalogGrid(items: [], isLoading: true, hasMore: false, onItemTap: { _ in }, onLoadMore: {})
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(.searchSearchingAccessibility))
        #endif
    }

    /// Matching box sets, drawn as cards in the title grid's columns. Each
    /// opens its box set page.
    private var boxSetSection: some View {
        let cards = viewModel.boxSets.map(BrowseItem.init(boxSet:))
        #if os(tvOS)
        return VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.boxSetsSearchHeading, locale: locale))
            TVCatalogGrid(
                items: cards,
                isLoading: false,
                hasMore: false,
                onItemTap: { _ in },
                onNearEnd: { _ in },
                columnCount: 6,
                cardWidth: 220
            )
        }
        #else
        return VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.boxSetsSearchHeading, locale: locale))
            CatalogGrid(items: cards, isLoading: false, hasMore: false, onItemTap: { _ in }, onLoadMore: {})
        }
        #endif
    }

    /// Matching actors, directors, and other credited people. Each opens
    /// the person's page.
    private var peopleSection: some View {
        let people = viewModel.people.map(CastMember.init(searchResult:))
        let openPerson: (String) -> Void = { router.navigate(to: .personDetail(personId: $0)) }
        #if os(tvOS)
        return VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.searchPeople, locale: locale))
            TVDetailCastRail(cast: people, onTap: openPerson)
        }
        #else
        return VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.searchPeople, locale: locale))
            PhoneCastRail(cast: people, onTap: openPerson)
                // The rail insets its own cards, so let it scroll edge to edge.
                .padding(.horizontal, -SiloTheme.padding)
        }
        #endif
    }

    private var titleResults: some View {
        VStack(alignment: .leading, spacing: SiloTheme.padding) {
            Text(.searchResultCount(count: viewModel.total, LocaleFormat.integer(viewModel.total)))
                .font(.siloCaption)
                .foregroundColor(.siloSecondaryText)

#if os(tvOS)
            TVCatalogGrid(
                items: viewModel.results,
                isLoading: viewModel.isSearching,
                hasMore: viewModel.hasMore,
                onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
                onNearEnd: { _ in
                    Task { await viewModel.loadMore() }
                },
                columnCount: 6,
                cardWidth: 220,
                prefersDefaultFocusOnFirstItem: true
            )
#elseif os(iOS)
            if systemStatusBand != nil, case let sections = SearchResultSection.sections(for: viewModel.results),
               sections.count > 1 {
                sectionedPosterRows(sections)
            } else if isFoldedDuo {
                resultList
            } else {
                resultGrid
            }
#else
            resultGrid
#endif
        }
    }

    private var resultGrid: some View {
        CatalogGrid(
            items: viewModel.results,
            isLoading: viewModel.isSearching,
            hasMore: viewModel.hasMore,
            onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) },
            onLoadMore: {
                Task { await viewModel.loadMore() }
            }
        )
    }

    #if os(iOS)
    /// Asks for the next page of results when it scrolls into view.
    private var loadMoreMarker: some View {
        Color.clear
            .onAppear {
                if viewModel.hasMore {
                    Task { await viewModel.loadMore() }
                }
            }
    }

    /// One row of posters per kind of title, five across, on the open iPhone
    /// Duo. A single kind (a filtered search) keeps the grid.
    private func sectionedPosterRows(_ sections: [SearchResultSection]) -> some View {
        let posterWidth = SearchResultSection.posterWidth(rowWidth: resultsWidth)
        let widthOverride = posterWidth / UICustomizationPreferences.shared.cardPresentation.posterSize.scale
        return LazyVStack(alignment: .leading, spacing: SiloTheme.largePadding) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 12) {
                    if let title = section.kind.title {
                        PhoneSectionHeader(title: AppLanguage.string(title, locale: locale))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: SearchResultSection.posterSpacing) {
                            ForEach(section.items) { item in
                                CatalogGridCard(
                                    item: item,
                                    widthOverride: widthOverride,
                                    rowTitles: nil,
                                    onItemTap: { router.navigate(to: .itemDetail(browseItem: $0)) }
                                )
                                .frame(width: posterWidth)
                            }
                            // A new page mostly lengthens the rows, so each
                            // row asks for the next one when its end scrolls
                            // into view. The marker keeps its identity as the
                            // row grows: a row short enough to show it at
                            // once asks a single time rather than once per
                            // page.
                            loadMoreMarker
                                .frame(width: 1)
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .contentMargins(.horizontal, SiloTheme.padding, for: .scrollContent)
                    .padding(.horizontal, -SiloTheme.padding)
                }
            }

            // Also at the end of the stack, for results whose rows all fit
            // on screen.
            loadMoreMarker
                .frame(height: 1)

            if viewModel.isSearching {
                ProgressView()
                    .tint(.siloOnSurface)
                    .frame(maxWidth: .infinity)
                    .padding()
            }
        }
        .onChange(of: viewModel.results.count) {
            if viewModel.hasMore, SearchResultSection.allRowsFitOnScreen(sections) {
                Task { await viewModel.loadMore() }
            }
        }
    }

    /// The folded iPhone Duo's narrow page lists titles one per row: a
    /// small cover beside the title and its year.
    private var resultList: some View {
        LazyVStack(spacing: 6) {
            ForEach(viewModel.results) { item in
                SearchMasterResultRow(item: item, isSelected: false, locale: locale, opensDetails: true) {
                    isSearchFieldFocused = false
                    router.navigate(to: .itemDetail(browseItem: item))
                }
                .onAppear {
                    if item.id == viewModel.results.last?.id, viewModel.hasMore {
                        Task { await viewModel.loadMore() }
                    }
                }
            }
            if viewModel.isSearching {
                ProgressView()
                    .tint(.siloOnSurface)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
    }
    #endif

    private var shouldShowFilters: Bool {
        !viewModel.query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder
    private var mediaTypeFilter: some View {
        #if os(iOS)
        if showsFilterChips {
            SearchMediaTypeChips(
                selectedMediaType: $viewModel.selectedMediaType,
                availableTypes: viewModel.availableMediaTypes
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                SearchMediaTypeMenu(
                    selectedMediaType: $viewModel.selectedMediaType,
                    availableTypes: viewModel.availableMediaTypes
                )
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #else
        mediaTypePicker
        #endif
    }

    private var mediaTypePicker: some View {
        Picker(selection: $viewModel.selectedMediaType) {
            ForEach(viewModel.availableMediaTypes) { mediaType in
                Text(mediaType.title)
                    .tag(mediaType)
            }
        } label: {
            Text(.searchMediaTypePicker)
        }
        .pickerStyle(.segmented)
#if os(tvOS)
        .siloFormWidth(tvFilterWidth)
#endif
    }

#if os(tvOS)
    /// Search needs a balanced horizontal inset so the page body clears the
    /// collapsed sidebar without shifting the whole screen right.
    private var tvSearchSafeHorizontalPadding: CGFloat { 110 }

    /// Search needs a centered column so the segmented media-type pill and
    /// the poster grid stay visually aligned while still clearing the
    /// collapsed sidebar affordance.
    private var tvSearchContentWidth: CGFloat { 1600 }

    /// Narrower than the results column so the segmented control reads as a
    /// centered pill rather than stretching across the whole search page.
    private var tvFilterWidth: CGFloat { 760 }
#endif
}

private extension CastMember {
    /// A people search result shown on a cast rail: no role, just the person.
    init(searchResult person: Person) {
        self.init(
            name: person.name,
            character: nil,
            order: nil,
            personId: person.id,
            tmdbId: person.tmdbId,
            tvdbId: person.tvdbId,
            imdbId: person.imdbId,
            photoUrl: person.photoUrl,
            photoThumbhash: person.photoThumbhash
        )
    }
}

#if os(iOS)
/// Search's own field for the open iPhone Duo's header row, styled like
/// the system search field it replaces there.
private struct SearchBandField: View {
    @Binding var text: String
    let prompt: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.siloSecondaryText)
                .accessibilityHidden(true)

            TextField(text: $text, prompt: Text(verbatim: prompt)) {
                Text(.searchTitle)
            }
            .focused(isFocused)
            .submitLabel(.search)
            .onSubmit { isFocused.wrappedValue = false }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .foregroundStyle(Color.siloOnSurface)

            if !text.isEmpty {
                Button {
                    text = ""
                    isFocused.wrappedValue = true
                } label: {
                    Label(.settingsSearchClear, systemImage: "xmark.circle.fill")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(Color.siloSecondaryText)
                .frame(width: 32, height: SystemStatusBand.rowHeight)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, text.isEmpty ? 14 : 6)
        .frame(minHeight: SystemStatusBand.rowHeight)
        .siloGlass(in: Capsule(), interactive: true)
        .contentShape(Capsule())
        .onTapGesture { isFocused.wrappedValue = true }
    }
}

private struct SearchMasterResultRow: View {
    private static let previewAccessibilityHint = "Show preview" // i18n-ignore: pending key search.result.a11yShowPreview

    let item: BrowseItem
    let isSelected: Bool
    let locale: Locale
    /// The row opens the title's page rather than a preview beside the list.
    var opensDetails = false
    let onTap: () -> Void

    private var isSquareCover: Bool {
        SiloMediaType.isAudiobook(item.type)
    }

    private var metadataLine: String {
        var parts: [String] = []
        if let seriesTitle = item.seriesTitle, !seriesTitle.isEmpty {
            parts.append(seriesTitle)
        }
        if let year = item.year {
            parts.append(LocaleFormat.integer(year, locale: locale))
        }
        if let rating = item.contentRating, !rating.isEmpty {
            parts.append(rating)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let artwork = SearchMasterDetailLayout.rowArtwork(
            for: item,
            spoilers: EpisodeSpoilerPreferences.shared.settings
        )
        Button(action: onTap) {
            HStack(spacing: 12) {
                AsyncImageView(
                    url: artwork.url,
                    thumbhash: artwork.thumbhash,
                    targetSize: CGSize(width: 44, height: isSquareCover ? 44 : 64),
                    contentMode: .fill,
                    placeholderStyle: .artwork
                )
                .episodeSpoilerBlur(artwork.shouldBlur)
                .frame(width: 44, height: isSquareCover ? 44 : 64)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(2)

                    if !metadataLine.isEmpty {
                        Text(metadataLine)
                            .font(.caption)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloSecondaryText.opacity(0.6))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(isSelected ? 0.14 : 0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(isSelected ? 0.16 : 0.0), lineWidth: 0.75)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected || opensDetails ? Text(.detailDetails) : Text(verbatim: Self.previewAccessibilityHint))
    }
}

private struct SearchQuickPreviewPane: View {
    let item: BrowseItem
    let locale: Locale
    let onPlay: () -> Void
    let onOpenDetails: () -> Void

    private var isDirectlyPlayable: Bool {
        SearchMasterDetailLayout.isDirectlyPlayable(item.type)
    }

    private var isAudiobook: Bool {
        SiloMediaType.isAudiobook(item.type)
    }

    private var resolvedHeroArtwork: SearchMasterDetailLayout.ResolvedArtwork {
        SearchMasterDetailLayout.previewHeroArtwork(
            for: item,
            spoilers: EpisodeSpoilerPreferences.shared.settings
        )
    }

    private var factsLine: String {
        SearchMasterDetailLayout.formattedFacts(for: item, locale: locale)
    }

    private var visibleOverview: String? {
        SearchMasterDetailLayout.previewOverview(
            for: item,
            spoilers: EpisodeSpoilerPreferences.shared.settings
        )
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                heroArtwork

                VStack(alignment: .leading, spacing: 10) {
                    if let seriesTitle = item.seriesTitle, !seriesTitle.isEmpty {
                        Text(seriesTitle.uppercased())
                            .font(.caption2.weight(.bold))
                            .tracking(0.8)
                            .foregroundStyle(Color.siloSecondaryText)
                    }

                    Text(item.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(2)

                    if !factsLine.isEmpty {
                        Text(factsLine)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.siloSecondaryText)
                    }

                    if let genres = item.genres, !genres.isEmpty {
                        Text(genres.prefix(3).joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(Color.siloSecondaryText.opacity(0.85))
                            .lineLimit(1)
                    }

                    actionButtons
                        .padding(.top, 2)

                    if let overview = visibleOverview {
                        Text(overview)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloOnSurface.opacity(0.82))
                            .lineSpacing(3)
                            .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        // Prevent UIKit from re-applying the window's trailing status-column
        // safe-area inset inside the already-inset preview card scroll view.
        .ignoresSafeArea(.container, edges: .horizontal)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .siloGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous), tint: .black.opacity(0.24))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private var heroArtwork: some View {
        let artwork = resolvedHeroArtwork
        if isAudiobook {
            ZStack {
                AsyncImageView(
                    url: artwork.url,
                    thumbhash: artwork.thumbhash,
                    targetSize: CGSize(width: 320, height: 200),
                    contentMode: .fill
                )
                .scaleEffect(1.25)
                .blur(radius: 28, opaque: true)
                .overlay(Color.black.opacity(0.32))

                AsyncImageView(
                    url: artwork.url,
                    thumbhash: artwork.thumbhash,
                    targetSize: CGSize(width: 140, height: 140),
                    contentMode: .fill,
                    placeholderStyle: .artwork
                )
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 184)
            .clipped()
        } else {
            AsyncImageView(
                url: artwork.url,
                thumbhash: artwork.thumbhash,
                targetSize: CGSize(width: 420, height: 220),
                contentMode: .fill,
                placeholderStyle: .artwork
            )
            .episodeSpoilerBlur(artwork.shouldBlur)
            .frame(maxWidth: .infinity)
            .frame(height: 184)
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 64)
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            if isDirectlyPlayable {
                Button(action: onPlay) {
                    Label(.commonPlay, systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)

                Button(action: onOpenDetails) {
                    Text(.detailDetails)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.12))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                        )
                }
                .buttonStyle(.plain)
            } else {
                Button(action: onOpenDetails) {
                    Label(.detailDetails, systemImage: "info.circle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
#endif

#if os(iOS)
/// The query of the Search page on screen, kept outside the navigation tree.
/// A plain reference, so typing updates no view.
@MainActor
final class SearchQueryHandoff {
    private(set) var query = ""
    /// The query Search pages that appear open with. The shell can build
    /// more than one page while it settles, so each takes it.
    private(set) var keptQuery: String?

    func queryChanged(to query: String) {
        self.query = query
        if query != keptQuery { keptQuery = nil }
    }

    /// Keeps the current query for the Search pages that appear next.
    func keepQueryForNextPage() {
        keptQuery = query.isEmpty ? nil : query
    }

    /// Search closed: a Search opened later starts empty.
    func dropKeptQuery() {
        keptQuery = nil
    }
}

extension EnvironmentValues {
    @Entry var searchQueryHandoff: SearchQueryHandoff? = nil
}
#endif

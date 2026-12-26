import SwiftUI

extension Notification.Name {
    static let homeSectionsShouldRefresh = Notification.Name("homeSectionsShouldRefresh")
}

/// The catalog and Live TV load independently. A catalog failure can arrive
/// before or after the first TV row, and clearing that row can reveal it again.
enum HomePresentation: Equatable {
    case feed(catalogError: ErrorState?)
    case failure(ErrorState)
    case loading
    case empty

    /// `sections` are the rows of `model` that Home shows.
    @MainActor
    init(_ model: HomeViewModel, sections: [ResolvedSection], hasTVRows: Bool) {
        if !sections.isEmpty {
            self = .feed(catalogError: nil)
        } else if hasTVRows {
            self = .feed(catalogError: model.error)
        } else if let error = model.error {
            self = .failure(error)
        } else {
            self = model.isLoading ? .loading : .empty
        }
    }
}

/// Main home screen. iOS/macOS render resume-first section rows on a flat
/// background; tvOS uses the Skyline focus marquee (§5.4) — a passive
/// billboard previewing whichever card holds focus.
struct HomeView: View {
    var homeFocusRequest: Int = 0
    /// tvOS-only: a pushed detail page has popped and Home should restore the
    /// exact card/row that launched it instead of leaving the focus graph empty.
    var detailReturnFocusRequest: Int = 0
    /// tvOS-only: whether the custom top menu holds focus. Deferred entry
    /// claims are dropped while the user is up in the menu so late data
    /// loads never yank focus.
    var isTopMenuFocused: Bool = false
    var onTopMenuFocusRequest: (() -> Void)? = nil
    var tvService = LiveTVService.live

    @State private var viewModel = HomeViewModel()
    @State private var liveRails: [LiveTVHomeRail] = []
    @State private var loadedTVScope: LiveTVHomeScope?
    @State private var tvRefresh = 0
    #if !os(tvOS)
    @State private var isCustomizingHome = false
    @State private var homeEditor = HomeSectionsEditorModel(scope: .home)
    @Environment(\.homeFeedCardWidths) private var cardWidths
    #endif
    @State private var watchStateRefresh: Task<Void, Never>?
    @State private var watchStateRefreshPending = false
    @State private var hasObservedWatchState = false
    #if os(macOS)
    @State private var watchStateWindowVisible = false
    #endif
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private struct TVRead: Equatable {
        let scope: LiveTVHomeScope?
        let refresh: Int
    }

    /// The rows read last stay while the server is out of reach, as the
    /// other rows of Home do.
    private var visibleTVRails: [LiveTVHomeRail] {
        guard let loadedTVScope, loadedTVScope == tvService.homeScope() else { return [] }
        let shown = visibleSections
        return liveRails.map { $0.placed(in: viewModel.sections, shown: shown) }
    }

    private var tvRead: TVRead {
        let active = observesWatchState && !ConnectionMonitor.shared.isOffline
        return TVRead(scope: active ? tvService.homeScope() : nil, refresh: tvRefresh)
    }

    private var observesWatchState: Bool {
        guard scenePhase == .active, router.path.isEmpty, router.presentedPlayer == nil else { return false }
        #if os(iOS)
        return router.presentedItemDetail == nil
        #elseif os(macOS)
        return watchStateWindowVisible
        #else
        return true
        #endif
    }

    private struct WatchStateScope: Equatable {
        let serverID: String?
        let owner: SessionOwner?
        let credential: CredentialOwnerSnapshot
    }

    private var watchStateScope: WatchStateScope? {
        guard observesWatchState else { return nil }
        return WatchStateScope(serverID: ServerRegistry.shared.activeServerId, owner: SessionOwner.current(),
                               credential: TokenStore.shared.ownerSnapshot)
    }

    /// Home's rows. Turning Show Audiobooks off takes Continue Listening away
    /// with the libraries.
    private var visibleSections: [ResolvedSection] {
        AppNavPreferences.shared.showAudiobooks
            ? viewModel.sections
            : viewModel.sections.compactMap { $0.hidingContinueListening() }
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        Group {
            // On iOS the header floats over the scroll content, which extends
            // behind the status bar with a semi-transparent fill. On tvOS the
            // app-level top bar (owned by `TVMainTabView`) handles profile +
            // utility actions; Home renders the focus marquee over rows, with
            // the backdrop tracking whichever card holds focus (§5.4).
        #if os(tvOS)
        homeContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Returning from the player refreshes Continue Watching.
            .task {
                viewModel.isInBackground = scenePhase == .background
                await viewModel.loadSections()
            }
        #else
        ZStack(alignment: .top) {
            SiloPageBackdrop()
                .ignoresSafeArea()

            Group {
                if isCustomizingHome {
                    IOSHomeCustomizeView(
                        editor: homeEditor,
                        loadedSections: viewModel.sections,
                        topInset: topRunwaySpacing(topSafeAreaInset: 0),
                        onDone: {
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                                isCustomizingHome = false
                            }
                            Task { await viewModel.loadSections() }
                        }
                    )
                    .transition(.opacity)
                } else {
                    homeContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.2), value: isCustomizingHome)

            if ConnectionMonitor.shared.isOffline, !viewModel.sections.isEmpty {
                // Cached sections are painted but the server can't be
                // reached — say so instead of silently showing stale data.
                ServerUnreachablePill()
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(2)
            }

        }
        .animation(.easeInOut(duration: 0.18), value: ConnectionMonitor.shared.isOffline)
        #if os(iOS)
        .navigationTitle(Text(.tabHome))
        .navigationBarTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .siloRootToolbar()
        .toolbar {
            // The sidebar owns the wordmark on regular-width iPad.
            if UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass == .compact {
                ToolbarItem(placement: .topBarLeading) {
                    SiloWordmarkView(width: 72)
                        .padding(.leading, 4)
                }
                .siloHorizontalOnlyAxis()
                .siloHiddenToolbarBackground()
            }
            ToolbarItem(placement: .principal) {
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityHidden(true)
            }
            .siloHorizontalOnlyAxis()
        }
        #endif
        .task {
            viewModel.isInBackground = scenePhase == .background
            await viewModel.loadSections()
        }
        .refreshable {
            await refreshHome()
        }
        #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
            tvRefresh &+= 1
            scheduleWatchStateRefresh()
        }
        .task(id: tvRead) { await observeTVRows(tvRead) }
        .onReceive(NotificationCenter.default.publisher(for: .titleMarkedNotInterested)) { note in
            guard let contentId = note.userInfo?[NotInterestedSync.contentIdKey] as? String else { return }
            viewModel.removeNotInterested(contentId: contentId)
        }
        // Home stays mounted while the app is away. A load that failed or
        // was cut off meanwhile runs again as the app returns, instead of
        // leaving an error up until the person taps Retry.
        .onChange(of: scenePhase) { _, phase in
            viewModel.isInBackground = phase == .background
            if phase == .active {
                Task { await viewModel.reloadIfInterrupted() }
            }
        }
        #if os(macOS)
        .background(MacWindowVisibilityReader { watchStateWindowVisible = $0 })
        #endif
        .task(id: watchStateScope) {
            cancelWatchStateRefresh()
            guard observesWatchState else { return }
            // Return to the server even if the socket is unavailable.
            if hasObservedWatchState { scheduleWatchStateRefresh() }
            hasObservedWatchState = true
            await HomeWatchStateRealtime.observe { scheduleWatchStateRefresh() }
        }
        .onDisappear { cancelWatchStateRefresh() }
        .alert(
            Text(.homeUpdateFailedTitle),
            isPresented: $viewModel.isShowingActionError
        ) {
            Button(.homeUpdateFailedOk, role: .cancel) {}
        } message: {
            if let message = viewModel.actionError?.message {
                Text(message)
            } else {
                Text(.homeUpdateFailedMessage)
            }
        }
        .personalStateNoticeAlert($viewModel.personalStateNotice)
    }

    /// The TV read is independent of cached sections. A slow guide cannot
    /// delay Home, and a profile switch drops both cards and pending answers.
    private func observeTVRows(_ read: TVRead) async {
        guard let scope = read.scope else {
            if tvService.homeScope() == nil {
                liveRails = []
                loadedTVScope = nil
            }
            return
        }
        // Home can open before the guide has read the profile's time zone.
        let settings = (try? await tvService.readSettings()) ?? LiveTVStore.shared.settings
        while !Task.isCancelled && tvRead == read {
            let answer = await LiveTVHomeRail.load(
                rows: tvService.homeRows, previous: loadedTVScope == scope ? liveRails : [],
                supportsLive: scope.supportsLive, timeZoneIsSet: settings.timeZoneIsSet,
                isCurrent: { tvRead == read }, read: tvService.onNowPage
            )
            guard !Task.isCancelled, tvRead == read else { return }
            loadedTVScope = scope
            liveRails = answer.rails
            let delay = answer.failed ? LiveTVOnNowRefresh.floor
                : answer.rails.map(\.refreshAt).min()?.timeIntervalSinceNow ?? LiveTVOnNowRefresh.idle
            do {
                try await Task.sleep(for: .seconds(min(LiveTVOnNowRefresh.idle, max(LiveTVOnNowRefresh.floor, delay))))
            } catch { return }
        }
    }

    private func openLiveTV(_ destination: LiveTVHomeDestination) {
        guard let loadedTVScope, loadedTVScope == tvService.homeScope() else { return }
        LiveTVStore.shared.requestHomeDestination(destination)
        router.switchTab(to: .liveTV)
    }

    private func scheduleWatchStateRefresh() {
        guard observesWatchState else { return }
        watchStateRefreshPending = true
        guard watchStateRefresh == nil else { return }
        let scope = watchStateScope
        watchStateRefresh = Task {
            while watchStateRefreshPending && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard watchStateScope == scope else { break }
                watchStateRefreshPending = false
                StartupContentPrefetcher.invalidateHomeSectionsInFlight()
                await viewModel.loadSections()
            }
            if !Task.isCancelled { watchStateRefresh = nil }
        }
    }

    private func cancelWatchStateRefresh() {
        watchStateRefresh?.cancel()
        watchStateRefresh = nil
        watchStateRefreshPending = false
    }

    // MARK: - Content

    @ViewBuilder
    private var homeContent: some View {
        let sections = visibleSections
        let rails = visibleTVRails
        switch HomePresentation(viewModel, sections: sections, hasTVRows: !rails.isEmpty) {
        case .feed(let catalogError):
            #if os(tvOS)
            VStack(spacing: 0) {
                TVSkylineSectionFeed(
                    sections: sections,
                    tvRails: rails,
                    onOpenTV: openLiveTV,
                    focusRequest: homeFocusRequest,
                    detailReturnFocusRequest: detailReturnFocusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    onTopMenuFocusRequest: onTopMenuFocusRequest,
                    onItemTap: navigateToDetail,
                    onExploreAll: { section in
                        router.navigate(to: .sectionCatalog(SectionCatalogTarget(section, scope: .home)))
                    },
                    onRemoveFromContinueWatching: dismissContinueWatching,
                    onSetWatched: setWatched
                )
                if let catalogError {
                    catalogRecovery(catalogError)
                        .focusSection()
                }
            }
            #else
            scrollContent(catalogError: catalogError)
                .transition(.opacity)
            #endif
        case .failure(let error):
            ErrorView(
                state: error,
                onRetry: retryCatalog,
                onManageServers: { router.navigate(to: .serverList) }
            )
        case .loading:
            #if os(tvOS)
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .tvPageFocusOwner(
                    focusRequest: homeFocusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: AppLanguage.string(.homeLoading, locale: locale),
                    onMoveUp: onTopMenuFocusRequest
                )
            #else
            PosterRowsSkeleton()
                .padding(.top, topRunwaySpacing(topSafeAreaInset: 0))
            #endif
        case .empty:
            #if os(tvOS)
            EmptyStateView(
                icon: "play.rectangle.on.rectangle",
                title: AppLanguage.string(.homeEmpty, locale: locale),
                subtitle: AppLanguage.string(.homeEmptyBody, locale: locale)
            )
            .tvPageFocusOwner(
                focusRequest: homeFocusRequest,
                isTopMenuFocused: isTopMenuFocused,
                accessibilityLabel: AppLanguage.string(.homeEmpty, locale: locale),
                onMoveUp: onTopMenuFocusRequest
            )
            #else
            EmptyStateView(
                icon: "play.rectangle.on.rectangle",
                title: AppLanguage.string(.homeEmpty, locale: locale),
                subtitle: AppLanguage.string(.homeEmptyBody, locale: locale)
            ) {
                customizeHomeButton
                    .padding(.top, 4)
            }
            #endif
        }
    }

    private func retryCatalog() {
        Task { await viewModel.loadSections() }
    }

    private func catalogRecovery(_ error: ErrorState) -> some View {
        HStack(spacing: SiloTheme.padding) {
            Text(error.message)
                .font(.siloBody)
                .foregroundStyle(Color.siloSecondaryText)
                #if os(tvOS)
                .lineLimit(2)
                #endif
                .fixedSize(horizontal: false, vertical: true)
            Button(.commonRetry, action: retryCatalog)
                .buttonStyle(.bordered)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, SiloTheme.safePadding)
        .padding(.vertical, SiloTheme.smallPadding)
    }

    #if os(iOS)
    private func scrollContent(catalogError: ErrorState?) -> some View {
        feedScrollView(topSafeAreaInset: 0, catalogError: catalogError)
    }
    #elseif os(macOS)
    private func scrollContent(catalogError: ErrorState?) -> some View {
        GeometryReader { geometry in
            feedScrollView(topSafeAreaInset: geometry.safeAreaInsets.top, catalogError: catalogError)
                .siloScrollEdgeEffect()
        }
    }
    #endif

    #if !os(tvOS)
    private func feedScrollView(topSafeAreaInset: CGFloat, catalogError: ErrorState?) -> some View {
        let sections = feedSections
        let slots = HomeFeedSlot.layout(sections, with: visibleTVRails)
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: HomeFeedMetrics.sectionSpacing) {
                #if os(macOS)
                // The stack's section spacing after this marker is the Mac's
                // only top gap; the featured hero takes it back.
                Color.clear.frame(height: 0)
                #endif

                if let catalogError { catalogRecovery(catalogError) }

                ForEach(slots) { slot in
                    switch slot {
                    case .section(let section):
                        feedSection(section, leadsPage: section.id == slots.first?.id)
                            .onAppear { warmRows(after: section) }
                    case .tv(let rail):
                        LiveTVHomeRowView(rail: rail, open: openLiveTV)
                    }
                }

                // Quiet bottom-of-feed entry point (like Apple Today View / Safari Start Page)
                // so customizing Home stays discoverable without cluttering the top bar.
                HStack {
                    Spacer(minLength: 0)
                    customizeHomeButton
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
            }
            // Clear runway under the pinned header. The first row starts right
            // below it, at the same height as on the Libraries and For You tabs.
            .padding(.top, topRunwaySpacing(topSafeAreaInset: topSafeAreaInset))
            .padding(.bottom, HomeFeedMetrics.bottomRunway)
        }
        #if os(iOS)
        .siloScrollEdgeEffect()
        #endif
    }

    private var customizeHomeButton: some View {
        Button {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                isCustomizingHome = true
            }
        } label: {
            Label(.homeCustomizeTitleHome, systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.siloSecondaryText)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.07))
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The displayed rows in feed order. The Mac draws the first featured
    /// section as a hero at the top of the page wherever it sits in the Home
    /// order, as web does; any other featured section stays a row in place.
    private var feedSections: [ResolvedSection] {
        var sections = visibleSections
        #if os(macOS)
        if let index = sections.firstIndex(where: \.isFeatured), index > 0 {
            sections.insert(sections.remove(at: index), at: 0)
        }
        #endif
        return sections
    }

    @ViewBuilder
    private func feedSection(_ section: ResolvedSection, leadsPage: Bool) -> some View {
        #if os(macOS)
        if leadsPage, section.isFeatured {
            MacFeaturedHero(section: section)
                // The hero sits flush with the top of the window, so it takes
                // back the stack's leading gap and the page's top margin.
                .padding(.top, -(HomeFeedMetrics.sectionSpacing + SiloTheme.padding))
        } else {
            feedRow(section)
        }
        #else
        feedRow(section)
        #endif
    }

    private func feedRow(_ section: ResolvedSection) -> some View {
        HomeFeedRow(
            section: section,
            onExploreAll: { router.navigate(to: .sectionCatalog(SectionCatalogTarget(section, scope: .home))) },
            onRemoveFromContinueWatching: dismissContinueWatching,
            onSetWatched: setWatched,
            onMoveToTop: {
                Task {
                    let result = await homeEditor.performQuickAction { editor in
                        editor.moveToTop(id: section.id)
                    }
                    if result.succeeded {
                        await viewModel.loadSections()
                    } else if let message = result.errorMessage {
                        viewModel.presentActionError(message: message)
                    }
                }
            },
            onHideRow: {
                Task {
                    let result = await homeEditor.performQuickAction { editor in
                        editor.setHidden(true, id: section.id)
                    }
                    if result.succeeded {
                        await viewModel.loadSections()
                    } else if let message = result.errorMessage {
                        viewModel.presentActionError(message: message)
                    }
                }
            },
            onCustomizeHome: {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    isCustomizingHome = true
                }
            }
        )
        // A row filtered to one library opens its cards there, as that
        // library's page does. Its full page stays Home's.
        .environment(\.browseLibraryId, section.libraryId)
    }

    /// Decode the leading cards of the rows below one that appeared, so
    /// scrolling down reveals painted artwork rather than thumbhashes.
    private func warmRows(after section: ResolvedSection) {
        let sections = feedSections
        guard let index = sections.firstIndex(where: { $0.id == section.id }) else { return }
        let next = sections.dropFirst(index + 1).prefix(ArtworkLookahead.rowsAhead)
        ArtworkLookahead.warmRows(next, items: \.items) { section, item in
            HomeFeedRow.cardArtwork(for: item, in: section, cardWidths: cardWidths)
        }
        ArtworkLookahead.warmRows(next, items: \.collections) { _, card in
            HomeCollectionsRow.cardArtwork(for: card, cardWidths: cardWidths)
        }
    }
    #endif

    #if !os(tvOS)
    private func refreshHome() async {
        tvRefresh &+= 1
        async let homeRefresh: Void = viewModel.loadSections()
        async let libraryRefresh: LibrariesResponse? = try? await StartupContentPrefetcher
            .fetchUserLibraries(reusingRecent: false)
        _ = await (homeRefresh, libraryRefresh)
    }

    #endif

    // MARK: - Navigation

    private func navigateToDetail(_ destinationContentId: String, _ item: SectionItem, libraryId: Int?) {
        router.navigate(
            to: .itemDetail(
                destinationContentId: destinationContentId,
                sectionItem: item,
                libraryId: libraryId
            )
        )
    }

    private func dismissContinueWatching(_ item: SectionItem) {
        Task {
            await viewModel.dismissContinueWatchingItem(item)
        }
    }

    private func setWatched(_ item: SectionItem, played: Bool) async -> Bool {
        await viewModel.setWatched(item, played: played)
    }

    #if !os(tvOS)
    private func topRunwaySpacing(topSafeAreaInset: CGFloat) -> CGFloat {
        #if os(macOS)
        return 0
        #elseif os(iOS)
        // Native navigation bar owns the top inset; add a light breathing gap.
        return SiloTheme.smallPadding
        #endif
    }
    #endif
}

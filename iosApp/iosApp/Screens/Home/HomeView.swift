import SwiftUI

extension Notification.Name {
    static let homeSectionsShouldRefresh = Notification.Name("homeSectionsShouldRefresh")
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

    @State private var viewModel = HomeViewModel()
    #if !os(tvOS)
    @State private var isCustomizingHome = false
    @State private var homeEditor = HomeSectionsEditorModel(scope: .home)
    #endif
    @State private var watchStateRefresh: Task<Void, Never>?
    @State private var watchStateRefreshPending = false
    @State private var hasObservedWatchState = false
    #if os(macOS)
    @State private var watchStateWindowVisible = false
    #endif
    #if !os(tvOS)
    /// Feeds the glass strip behind the floating header as rows scroll under it (macOS).
    @State private var chromeScrollState = PageChromeScrollState()
    #endif
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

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

    var body: some View {
        @Bindable var viewModel = viewModel

        Group {
            // On iOS the header floats over the scroll content, which extends
            // behind the status bar with a semi-transparent fill. On tvOS the
            // app-level top bar (owned by `TVMainTabView`) handles profile +
            // utility actions; Home renders the focus marquee over rows, with
            // the backdrop tracking whichever card holds focus (§5.4).
        #if os(tvOS)
        // The shared Skyline feed uses the same layout component as the
        // library Browse tabs; Home supplies only the server-resolved Home rows.
        Group {
            if !viewModel.sections.isEmpty {
                TVSkylineSectionFeed(
                    sections: viewModel.sections,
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
            } else if let error = viewModel.error {
                ErrorView(
                    state: error,
                    onRetry: { Task { await viewModel.loadSections() } },
                    onManageServers: { router.navigate(to: .serverList) }
                )
            } else if viewModel.isLoading {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tvPageFocusOwner(
                        focusRequest: homeFocusRequest,
                        isTopMenuFocused: isTopMenuFocused,
                        accessibilityLabel: AppLanguage.string(.homeLoading, locale: locale),
                        onMoveUp: onTopMenuFocusRequest
                    )
            } else {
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
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Runs on every appear, so returning from the player refreshes
        // Continue Watching.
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
                } else if !viewModel.sections.isEmpty {
                    scrollContent
                        .transition(.opacity)
                } else if let error = viewModel.error {
                    ErrorView(
                        state: error,
                        onRetry: { Task { await viewModel.loadSections() } },
                        onManageServers: { router.navigate(to: .serverList) }
                    )
                } else if viewModel.isLoading {
                    PosterRowsSkeleton()
                        .padding(.top, topRunwaySpacing(topSafeAreaInset: 0))
                } else {
                    EmptyStateView(
                        icon: "play.rectangle.on.rectangle",
                        title: AppLanguage.string(.homeEmpty, locale: locale),
                        subtitle: AppLanguage.string(.homeEmptyBody, locale: locale)
                    ) {
                        customizeHomeButton
                            .padding(.top, 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.2), value: isCustomizingHome)

            #if os(macOS)
            homeHeader
            #endif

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
            ToolbarItem(placement: .topBarLeading) {
                SiloWordmarkView(width: 72)
                    .padding(.leading, 4)
            }
            .siloHorizontalOnlyAxis()
            .siloHiddenToolbarBackground()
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
            scheduleWatchStateRefresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .notInterestedMarkChanged)) { note in
            guard note.userInfo?[NotInterestedSync.markedKey] as? Bool == true,
                  let contentId = note.userInfo?[NotInterestedSync.contentIdKey] as? String else { return }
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
            await HomeWatchStateRealtime.observe { _ in scheduleWatchStateRefresh() }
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

    #if os(iOS)
    private var scrollContent: some View {
        feedScrollView(topSafeAreaInset: 0)
    }
    #elseif os(macOS)
    private var scrollContent: some View {
        GeometryReader { geometry in
            feedScrollView(topSafeAreaInset: geometry.safeAreaInsets.top)
                .siloScrollEdgeEffect()
        }
    }
    #endif

    #if !os(tvOS)
    private func feedScrollView(topSafeAreaInset: CGFloat) -> some View {
        let sections = feedSections
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: HomeFeedMetrics.sectionSpacing) {
                #if os(macOS)
                // The stack's section spacing after this marker is the Mac's
                // only top gap; the featured hero takes it back.
                Color.clear.frame(height: 0)
                #endif

                ForEach(sections) { section in
                    feedSection(section, leadsPage: section.id == sections.first?.id)
                        .onAppear { warmRows(after: section) }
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
        .reportsPageChromeScroll(to: chromeScrollState)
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
        var sections = viewModel.sections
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
            HomeFeedRow.cardArtwork(for: item, in: section)
        }
        ArtworkLookahead.warmRows(next, items: \.collections) { _, card in
            HomeCollectionsRow.cardArtwork(for: card)
        }
    }
    #endif

    #if !os(tvOS)
    private func refreshHome() async {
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

    #if os(macOS)
    private var homeHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            SidebarToggleButton(chromeScrollState: chromeScrollState)
            Spacer(minLength: 8)

            // Trailing action cluster shared by every root page.
            TabTopBarActions(
                onSearch: { router.navigate(to: .search) },
                onOpenSettings: { router.navigate(to: .settings) },
                onOpenRequests: { router.navigate(to: .requestsHub) },
                onSwitchProfile: {
                    router.switchProfile()
                },
                onSignOut: { router.signOutAndReset() },
                chromeScrollState: chromeScrollState
            )
        }
        .clearsWindowControls()
        .padding(.horizontal, SiloTheme.padding)
        .padding(.bottom, SiloTheme.smallPadding)
        .background {
            PageChromeGlass(scrollState: chromeScrollState)
        }
    }
    #endif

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

import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(macOS)
/// Root pages have no window title, so the transparent toolbar strip above
/// them is dead space. Let the page rise into it, keeping a page margin.
private struct MacRootPageTopInset: ViewModifier {
    let reclaimsToolbarStrip: Bool

    func body(content: Content) -> some View {
        if reclaimsToolbarStrip {
            content
                .padding(.top, SiloTheme.padding)
                .ignoresSafeArea(.container, edges: .top)
        } else {
            content
        }
    }
}
#endif

enum MainTabDestinationID: Hashable {
    case app(AppTab)
    /// A Mac sidebar library row.
    case library(Int)
}

struct MainTabDestination: Identifiable, Equatable {
    let id: MainTabDestinationID
    let title: String
    let icon: String
    let selectedIcon: String

    static func app(_ tab: AppTab) -> MainTabDestination {
        .init(id: .app(tab), title: tab.title, icon: tab.icon, selectedIcon: tab.selectedIcon)
    }

    /// A sidebar row for one library, with its media-type symbol.
    static func library(_ library: Library) -> MainTabDestination {
        .init(
            id: .library(library.id),
            title: library.name,
            icon: library.navigationIcon,
            selectedIcon: library.selectedNavigationIcon
        )
    }
}

/// The iPhone, iPad and Mac roots, in a fixed order that matches the Android
/// phone bar. Search, Requests and Profile live in each page's header.
func mainTabDestinations(downloadsEnabled: Bool) -> [MainTabDestination] {
    AppTab.visibleCases.map(MainTabDestination.app) + (downloadsEnabled ? [.app(.downloads)] : [])
}

func resolvedVisibleMainTabDestination(
    _ requestedDestination: MainTabDestinationID,
    visibleDestinations: [MainTabDestination]
) -> MainTabDestinationID {
    visibleDestinations.contains { $0.id == requestedDestination }
        ? requestedDestination
        : .app(.home)
}

func resolvedRequestedMainTabDestination(
    _ requestedTab: AppTab,
    visibleDestinations: [MainTabDestination]
) -> MainTabDestinationID {
    if requestedTab == .libraries,
       !visibleDestinations.contains(where: { $0.id == .app(.libraries) }),
       let libraryRoot = visibleDestinations.first(where: {
           if case .library = $0.id { return true }
           return false
       }) {
        return libraryRoot.id
    }
    return resolvedVisibleMainTabDestination(
        .app(requestedTab),
        visibleDestinations: visibleDestinations
    )
}

struct MainTabLibraryAuthority: Hashable {
    let serverId: String
    let profileId: String

    init?(serverId: String?, profileId: String?) {
        guard let serverId, !serverId.isEmpty,
              let profileId, !profileId.isEmpty else { return nil }
        self.serverId = serverId
        self.profileId = profileId
    }
}

struct MainTabLibrarySnapshot: Equatable {
    let authority: MainTabLibraryAuthority?
    let libraries: [Library]

    func availableLibraries(
        for currentAuthority: MainTabLibraryAuthority?
    ) -> [Library] {
        guard let currentAuthority, authority == currentAuthority else { return [] }
        return libraries
    }

    @MainActor
    static func cachedForCurrentAuthority() -> Self {
        let registry = ServerRegistry.shared
        let authority = MainTabLibraryAuthority(
            serverId: registry.activeServerId,
            profileId: registry.activeProfileId
        )
        let libraries = ResponseCache.shared.get(
            CacheKey.userLibraries,
            as: LibrariesResponse.self
        )?.libraries ?? []
        return .init(authority: authority, libraries: libraries)
    }
}

/// Closes open Requests screens once the server says Requests are off.
/// Its own modifier, so opening or closing a detail or a page updates only
/// this check and not the whole app under `ContentView`.
struct RequestsScreensCloser: ViewModifier {
    let router: AppRouter

    /// What decides whether open Requests screens must close: the server's
    /// answer, and the pages in view, so a Requests page that comes back into
    /// view (Back from a title opened from Requests) closes too.
    private struct Check: Equatable {
        let requestsUnavailable: Bool
        let pathCount: Int
        let detailCardID: UUID?
        let detailCardPathCount: Int
    }

    private var check: Check {
        // Only an answered probe closes anything: before the first answer,
        // after a reset, and after a failed probe the store is not "off".
        let unavailable = router.authState == .authenticated
            && RequestsFeatureStore.shared.isKnownUnavailable
        #if os(iOS)
        return Check(requestsUnavailable: unavailable, pathCount: router.path.count,
            detailCardID: router.presentedItemDetail?.id, detailCardPathCount: router.itemDetailPath.count)
        #else
        return Check(requestsUnavailable: unavailable, pathCount: router.path.count,
            detailCardID: nil, detailCardPathCount: 0)
        #endif
    }

    func body(content: Content) -> some View {
        content.onChange(of: check, initial: true) { _, check in
            guard check.requestsUnavailable else { return }
            router.closeRequestsScreens()
        }
    }
}

// iOS and macOS only: tvOS builds its shell in `TVMainTabView`.
#if !os(tvOS)
struct MainTabView: View {
    @Bindable var router: AppRouter
    #if !os(iOS)
    @State private var selectedDestinationID: MainTabDestinationID = .app(.home)
    #endif
    #if os(iOS)
    /// Tracks inline editors that keep the tab bar expanded while open.
    @State private var tabBarExpansionHost = TabBarExpansionHost()
    /// Links each card's artwork to the detail it opens (on iOS versions where
    /// zoom transitions are enabled).
    @Namespace private var detailZoomNamespace
    #endif
    @State private var serverRegistry = ServerRegistry.shared
    #if os(macOS)
    @State private var navPrefs = AppNavPreferences.shared
    @Environment(\.scenePhase) private var scenePhase
    /// Tagged with the server/profile that authorized the library list. A
    /// profile transition fails direct roots closed immediately, even before
    /// its cache invalidation and network refresh finish.
    @State private var librarySnapshot = MainTabLibrarySnapshot.cachedForCurrentAuthority()
    @State private var librariesStaleSinceBackground = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The sidebar's state before the player hid it, restored afterwards.
    @State private var columnVisibilityBeforePlayback: NavigationSplitViewVisibility?
    #endif
    @Environment(AudioPlaybackStore.self) private var audioStore
    /// Tab and sidebar labels resolve through `AppLanguage.string`; reading
    /// the locale redraws them when the app language changes.
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(SiloControlClient.self) private var siloControl
    /// For You is normally constructed lazily by TabView. Own its model at the
    /// shell level so the existing startup single-flight can fill it before
    /// the user taps the tab, making the destination paint immediately.
    @State private var recommendationsSlot = LazyModel<RecommendationsViewModel>()
    private var recommendationsViewModel: RecommendationsViewModel {
        recommendationsSlot.value { RecommendationsViewModel() }
    }
    /// Share Search state across tabs and window sizes.
    @State private var searchSessionSlot = LazyModel<SearchSessionState>()
    private var searchSession: SearchSessionState {
        searchSessionSlot.value { SearchSessionState() }
    }
    /// Reset the shared session only when the server or profile changes.
    @State private var searchSessionAuthority: MainTabLibraryAuthority?
    /// The Siri request Search fills its field from; Search clears it.
    @State private var siriSearchRequest: AppRouter.SearchRequest?
    /// Tracks whether the iOS window has a side status/vertical-bar safe area,
    /// used only to decide when the TV remote should cover the full window.
    @State private var statusColumn: StatusColumnLayout?
    /// Tracks the shell window size so expanded regular×regular screens (Open
    /// Duo and iPad) supply larger horizontal rail cards across Home, Libraries,
    /// and For You.
    @State private var shellWindowSize: CGSize = .zero
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    #endif

    /// Single authoritative selection binding: `router.activeDestinationID` on
    /// iOS (matched with per-tab `NavigationStack` paths in `AppRouter`), and
    /// local state on macOS.
    private var currentDestinationID: MainTabDestinationID {
        get {
            #if os(iOS)
            router.activeDestinationID
            #else
            selectedDestinationID
            #endif
        }
        nonmutating set {
            #if os(iOS)
            router.activeDestinationID = newValue
            #else
            selectedDestinationID = newValue
            #endif
        }
    }

    var body: some View {
        Group {
            #if os(iOS)
            iOSTabLayout
            #elseif os(macOS)
            macSidebarLayout
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    NowPlayingShelf(style: .card)
                }
                .sheet(
                    isPresented: Binding(
                        get: { audioStore.isShowingFullPlayer },
                        set: { if !$0 { audioStore.dismissFullPlayer() } }
                    )
                ) {
                    AudioFullPlayerView()
                        .frame(minWidth: 440, minHeight: 620)
                }
            #else
            EmptyView()
            #endif
        }
        #if os(iOS)
        .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets)
        } action: { statusColumn = $0 }
        #endif
        .tint(.siloOnSurface)
        #if os(iOS)
        .environment(\.detailZoomNamespace, DetailTransitionPolicy.usesZoomTransition ? detailZoomNamespace : nil)
        #endif
        .task(id: currentLibraryAuthority) {
            #if os(iOS)
            if let previous = searchSessionAuthority, previous != currentLibraryAuthority {
                searchSession.reset()
            }
            searchSessionAuthority = currentLibraryAuthority
            #else
            await loadVisibleLibraries(for: currentLibraryAuthority)
            #endif
        }
        #if os(macOS)
        .onChange(of: scenePhase) { _, phase in
            // Only a real return from background, not an `.inactive` blip.
            if phase == .background { librariesStaleSinceBackground = true }
            guard phase == .active, librariesStaleSinceBackground else { return }
            librariesStaleSinceBackground = false
            let authority = currentLibraryAuthority
            Task { await loadVisibleLibraries(for: authority) }
        }
        #endif
        // Load the saved downloads scope while the splash is up: its cached
        // capability decides whether Downloads is a tab, so the tab bar is
        // final at reveal. This is disk-only and idempotent; onAppActive()
        // runs after reveal behind network work and skips the reload.
        //
        // Then mirror Android's offline start-destination: launching with no
        // network but playable local downloads lands on Downloads instead of
        // a Home screen that can't load anything.
        .task {
            _ = await DownloadManager.shared.activateScopeIfNeeded()
            await ConnectionMonitor.shared.waitForInitialPath()
            guard !ConnectionMonitor.shared.isDeviceOnline,
                  DownloadManager.shared.downloadsEnabled,
                  DownloadManager.shared.records.contains(where: { $0.isPlayableOffline })
            else { return }
            #if os(iOS)
            Self.routeOfflineLaunch(on: router)
            #else
            guard currentDestinationID == .app(.home), router.requestedTab == nil else { return }
            currentDestinationID = .app(.downloads)
            #endif
        }
        #if os(iOS)
        // Cold-launch path for silent remote-control resume: scenePhase may
        // already be .active when the authenticated UI first appears, so the
        // scenePhase onChange alone would miss it. Idempotent — the controller
        // guards against duplicate probes.
        .task { siloControl.attemptAutoResumeIfIdle() }
        // Join the authenticated startup prefetch immediately and retain its
        // decoded rows in the model TabView will later display.
        .task { await recommendationsViewModel.loadRecommendations() }
        #endif
        .onChange(of: router.requestedTab) { _, tab in
            guard let tab else { return }
            currentDestinationID = resolvedRequestedMainTabDestination(
                tab,
                visibleDestinations: visibleDestinations
            )
            router.requestedTab = nil
        }
        #if os(iOS)
        .onChange(of: router.requestedSearch) { _, _ in
            openRequestedSearch()
        }
        .task { openRequestedSearch() }
        .onChange(of: DownloadManager.shared.downloadsEnabled) { _, enabled in
            if !enabled && router.activeDestinationID == .app(.downloads) {
                router.activeDestinationID = .app(.home)
            }
        }
        #else
        .onChange(of: navPrefs.showAudiobooks) { _, _ in
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onChange(of: RequestsFeatureStore.shared.isEnabled) { _, _ in
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onChange(of: librarySnapshot) { _, _ in
            // The fallback Libraries row gives way to the real library rows
            // once the list loads; stay in libraries instead of going Home.
            if selectedDestinationID == .app(.libraries) {
                selectedDestinationID = resolvedRequestedMainTabDestination(
                    .libraries,
                    visibleDestinations: visibleDestinations
                )
                return
            }
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) {
            notification in
            guard let authority = currentLibraryAuthority,
                  let response = notification.object as? LibrariesResponse
            else { return }
            librarySnapshot = .init(authority: authority, libraries: response.libraries)
        }
        #endif
        #if os(iOS)
        .modifier(AudioPlayerPresentationModifier(router: router))
        .modifier(PlayerPresentationModifier(router: router))
        .modifier(ItemDetailPresentationModifier(router: router, zoomNamespace: detailZoomNamespace))
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(width: proxy.size.width.rounded(), height: proxy.size.height.rounded())
        } action: { newSize in
            if newSize != shellWindowSize {
                shellWindowSize = newSize
            }
            let splitsDetail = PhoneDetailHeroLayout.usesSplitLayout(pageSize: newSize, verticalSizeClass: vSize)
            if router.presentsItemDetailFullWindow != splitsDetail {
                router.presentsItemDetailFullWindow = splitsDetail
                // A detail opened on the iPhone Duo's folded screen would stay a
                // capped card with black bars beside it once unfolded.
                if !audioStore.isShowingFullPlayer && !siloControl.isShowingRemoteControl {
                    router.refitItemDetail()
                }
            }
        }
        .environment(
            \.homeFeedCardWidths,
            HomeFeedCardWidths.expanded(
                containerSize: shellWindowSize,
                horizontalSizeClass: hSize,
                verticalSizeClass: vSize
            )
        )
        // An open detail presents the remote itself, over its own page
        // (`ItemDetailRemotePlaybackPresentation`).
        .siloRemoteControl(
            isPresented: Binding(
                get: { siloControl.isShowingRemoteControl && router.presentedItemDetail == nil },
                // Closing because a detail took the remote over is not the
                // user closing it.
                set: { if !$0, router.presentedItemDetail == nil { siloControl.hideRemoteControl() } }
            ),
            coversWindow: SiloControlRemotePresentation.coversWindow(
                isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
                presentsDetailFullWindow: router.presentsItemDetailFullWindow,
                hasStatusColumn: statusColumn != nil,
                horizontalSizeClass: hSize,
                verticalSizeClass: vSize
            ),
            controller: siloControl
        )
        #endif
        // Outside the presentation modifiers so presented covers (audio
        // player, video player) inherit the router — ErrorView requires
        // it and traps when it's absent.
        .environment(router)
    }

    #if os(iOS)
    /// The initial network check may finish after a toolbar action or Siri
    /// has opened a page on Home. Leave that page and its Back path in place.
    static func routeOfflineLaunch(on router: AppRouter) {
        guard router.activeDestinationID == .app(.home), router.path.isEmpty,
              router.requestedTab == nil, router.requestedSearch == nil,
              !router.isShowingDetailOrPlayer else { return }
        router.activeDestinationID = .app(.downloads)
    }

    private func openRequestedSearch() {
        guard let request = router.requestedSearch else { return }
        router.requestedSearch = nil
        siriSearchRequest = request
        router.pendingReplaceRemotePlayback = nil
        router.pendingOfflinePlayChoice = nil
        router.presentedPlayer = nil
        audioStore.dismissFullPlayer()
        siloControl.hideRemoteControl()
        router.dismissItemDetail()
        Self.routeRequestedSearch(on: router)
    }

    static func routeRequestedSearch(on router: AppRouter) {
        router.popToRoot()
        router.navigate(to: .search)
    }
    #endif

    private var projectedDestinations: [MainTabDestination] {
        mainTabDestinations(downloadsEnabled: DownloadManager.shared.downloadsEnabled)
    }

    /// Every destination reachable in the current shell.
    private var visibleDestinations: [MainTabDestination] {
        #if os(macOS)
        macSidebarSectionList.flatMap(\.items)
        #else
        projectedDestinations
        #endif
    }

    #if os(macOS)
    /// The Mac sidebar's groups. Every library the profile can open gets its
    /// own row.
    private var macSidebarSectionList: [MacSidebarSection] {
        macSidebarSections(
            destinations: projectedDestinations,
            libraries: librarySnapshot.availableLibraries(for: currentLibraryAuthority),
            showAudiobooks: navPrefs.showAudiobooks,
            requestsEnabled: RequestsFeatureStore.shared.isEnabled
        )
    }
    #endif

    private var currentLibraryAuthority: MainTabLibraryAuthority? {
        MainTabLibraryAuthority(
            serverId: serverRegistry.activeServerId,
            profileId: serverRegistry.activeProfileId
        )
    }

    #if os(macOS)
    private func loadVisibleLibraries(for authority: MainTabLibraryAuthority?) async {
        let retainedLibraries = librarySnapshot.authority == authority
            ? librarySnapshot.libraries
            : []
        librarySnapshot = .init(authority: authority, libraries: retainedLibraries)
        guard let authority else { return }
        do {
            let response = try await StartupContentPrefetcher.fetchUserLibraries()
            guard !Task.isCancelled, currentLibraryAuthority == authority else { return }
            librarySnapshot = .init(authority: authority, libraries: response.libraries)
        } catch {
            // Keep the active-profile cache, or fail closed with no direct
            // library roots when there is no safe offline routing metadata.
        }
    }

    private var selectedDestination: MainTabDestination {
        visibleDestinations.first(where: { $0.id == currentDestinationID })
            ?? .app(.home)
    }

    private var sidebarTitle: String {
        serverRegistry.activeServer?.displayName ?? "Silo"
    }
    #endif

    #if os(iOS)
    /// Each tab keeps its stack while the system moves the bars on fold,
    /// rotation or window resize.
    private var iOSTabLayout: some View {
        TabView(selection: $router.activeDestinationID) {
            ForEach(projectedDestinations) { destination in
                tabItem(for: destination)
            }
        }
        .tabViewStyle(.tabBarOnly)
        .siloTabBarMinimizeOnScroll(isEnabled: tabBarExpansionHost.tabBarMinimizesOnScroll)
        .modifier(NowPlayingShelfAttachment(showsCard: false))
        .environment(tabBarExpansionHost)
    }

    private func tabItem(for destination: MainTabDestination) -> some TabContent<MainTabDestinationID> {
        Tab(destination.title, systemImage: destination.icon, value: destination.id) {
            NavigationStack(path: router.pathBinding(for: destination.id)) {
                destinationContent(for: destination)
                    .navigationDestination(for: Route.self) { route in
                        routeContent(for: route)
                    }
            }
        }
    }
    #endif

    #if os(macOS)
    private var macSidebarLayout: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacSidebar(
                sections: macSidebarSectionList,
                highlight: macSidebarHighlight(
                    selected: selectedDestinationID,
                    pushedRoutes: router.visiblePushedRoutes
                ),
                onSelect: selectSidebarDestination
            )
                .navigationTitle(sidebarTitle)
                .navigationSplitViewColumnWidth(
                    min: SiloTheme.macSidebarMinWidth,
                    ideal: SiloTheme.macSidebarIdealWidth,
                    max: SiloTheme.macSidebarMaxWidth
                )
        } detail: {
            sidebarDetailContent
        }
        // One canvas for the window, title bar and page, so no separate
        // strip sits beside the sidebar.
        .containerBackground(Color.siloPageCanvas, for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .focusedSceneValue(\.macShellActions, macShellActions)
        .background(MacBackNavigationMonitor(
            isPlayerOnScreen: isPlayerOnScreen,
            canGoBack: !router.path.isEmpty,
            goBack: { router.goBack() }
        ))
        .onChange(of: isPlayerOnScreen) { _, isPlaying in
            // The player gets the whole window; the sidebar comes back as it
            // was when playback ends.
            withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) {
                if isPlaying {
                    columnVisibilityBeforePlayback = columnVisibility
                    columnVisibility = .detailOnly
                } else if let previous = columnVisibilityBeforePlayback {
                    columnVisibility = previous
                    columnVisibilityBeforePlayback = nil
                }
            }
        }
    }

    private var isPlayerOnScreen: Bool {
        switch router.visiblePushedRoutes.last {
        case .player, .playerWithFile, .offlinePlayer: return true
        default: return false
        }
    }

    /// The menu bar's commands for this window.
    private var macShellActions: MacShellActions {
        MacShellActions(
            canGoBack: !router.path.isEmpty,
            isPlayerOnScreen: isPlayerOnScreen,
            destinationGroups: macSidebarSectionList.map { section in
                section.items.map { MacShellActions.Destination(id: $0.id, title: $0.title) }
            },
            goBack: { router.goBack() },
            select: { selectSidebarDestination($0) }
        )
    }

    private var sidebarDetailContent: some View {
        NavigationStack(path: $router.path) {
            destinationContent(for: selectedDestination)
                .id(selectedDestination.id)
                // The sidebar shows the logo and the selected row; a window
                // title on root pages would repeat them.
                .toolbar(removing: .title)
                .modifier(MacRootPageTopInset(
                    // Search and Requests keep the toolbar strip: their
                    // fields live there.
                    reclaimsToolbarStrip: selectedDestination.id != .app(.search)
                        && selectedDestination.id != .app(.requests)
                ))
                .navigationDestination(for: Route.self) { route in
                    routeContent(for: route)
                }
        }
    }

    /// Sidebar rows are root destinations, even when the same row is already
    /// selected beneath a pushed screen. Clear the detail stack first so, for
    /// example, tapping Home while Search is open actually returns to Home.
    private func selectSidebarDestination(_ destinationID: MainTabDestinationID) {
        router.popToRoot()
        selectedDestinationID = destinationID
    }
    #endif

    @ViewBuilder
    private func destinationContent(for destination: MainTabDestination) -> some View {
        switch destination.id {
        case .app(let tab):
            tabContent(for: tab)
        case .library(let libraryId):
            librariesTab(fixedLibraryId: libraryId)
        }
    }

    private func librariesTab(fixedLibraryId: Int? = nil) -> some View {
        #if os(macOS)
        LibrariesTabView(
            fixedLibraryId: fixedLibraryId,
            libraryAuthority: currentLibraryAuthority,
            onLibrariesLoaded: acceptLoadedLibraries
        )
        #else
        LibrariesTabView(libraryAuthority: currentLibraryAuthority)
        #endif
    }

    #if os(macOS)
    private func acceptLoadedLibraries(
        authority: MainTabLibraryAuthority?,
        libraries: [Library]
    ) {
        guard let authority, authority == currentLibraryAuthority else { return }
        librarySnapshot = .init(authority: authority, libraries: libraries)
    }
    #endif

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .home:
            HomeView()

        case .libraries:
            librariesTab()

        case .search:
            #if os(iOS)
            SearchView(session: searchSession, seededQuery: $siriSearchRequest)
            #else
            SearchView()
            #endif

        case .recommendations:
            #if os(iOS)
            RecommendationsView(viewModel: recommendationsViewModel)
            #else
            RecommendationsView()
            #endif

        case .calendar:
            CalendarView()

        case .downloads:
            DownloadsView()

        case .requests:
            RequestsHubView()

        case .settings:
            SettingsView()

        case .switchProfile, .switchServer:
            // tvOS-only sidebar shortcuts; filtered out of iOS visibleCases.
            EmptyView()
        }
    }

    @ViewBuilder
    private func routeContent(for route: Route) -> some View {
        RouteDestinationView(route) {
            hostRouteContent(for: route)
        }
    }

    /// Routes whose page depends on this shell: Search keeps its session,
    /// and on iPhone and iPad the player and offline player are full-screen
    /// covers, so their arms exist only for switch exhaustiveness.
    @ViewBuilder
    private func hostRouteContent(for route: Route) -> some View {
        switch route {
        case .player(let contentId, let startFromBeginning, let resumePosition, let prefersLastUsedVersion, let libraryId):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                libraryId: libraryId,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition,
                prefersLastUsedVersion: prefersLastUsedVersion
            )
            #else
            EmptyView()
            #endif
        case .playerWithFile(
            let contentId,
            let fileId,
            let pinsVersion,
            let audioTrackIndex,
            let subtitleTrackIndex,
            let startFromBeginning,
            let resumePosition,
            let libraryId
        ):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                libraryId: libraryId,
                preferredFileId: fileId,
                pinsVersion: pinsVersion,
                preferredAudioTrackIndex: audioTrackIndex,
                preferredSubtitleTrackIndex: subtitleTrackIndex,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition
            )
            #else
            EmptyView()
            #endif
        case .offlinePlayer(let downloadId, let contentId, let startFromBeginning, let resumePosition):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition,
                offlineDownloadId: downloadId
            )
            #else
            EmptyView()
            #endif
        case .watchParty:
            // Watch Party is iPhone and iPad only; the Mac never pushes it.
            EmptyView()
        case .requestsHub:
            RequestsHubView()
        case .requestDiscoverRow(let key, let title):
            RequestDiscoverRowView(rowKey: key, title: title)
        case .search:
            #if os(iOS)
            SearchView(session: searchSession, seededQuery: $siriSearchRequest)
            #else
            SearchView()
            #endif
        case .offlineSeriesBrowse(let seriesId):
            OfflineSeriesBrowseView(seriesId: seriesId)
        case .offlineDownloadDetail(let downloadId):
            OfflineDownloadDetailView(downloadId: downloadId)
        case .autoDownloads:
            AutoDownloadsView()
        default:
            UnknownRouteView()
        }
    }
}
#endif

#if os(iOS)
/// Controls whether catalog details use the card-originating `.zoom` full-screen
/// transition. On iOS 27.1+, `.navigationTransition(.zoom(...))` dismissal
/// restores stale horizontal bar traits after folding (`open Details → unfold
/// Duo → close Duo → dismiss Details`), breaking native vertical bars on Home.
enum DetailTransitionPolicy {
    static var usesZoomTransition: Bool {
        if #available(iOS 27.1, *) {
            return false
        }
        return true
    }
}
#endif

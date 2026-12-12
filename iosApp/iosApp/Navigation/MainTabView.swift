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
    /// An iPad or Mac sidebar library row.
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
    /// The local audiobook opt-in; it hides audiobook libraries.
    @State private var navPrefs = AppNavPreferences.shared
    @State private var serverRegistry = ServerRegistry.shared
    /// Tagged with the server/profile that authorized the library list. A
    /// profile transition fails direct roots closed immediately, even before
    /// its cache invalidation and network refresh finish.
    @State private var librarySnapshot = MainTabLibrarySnapshot.cachedForCurrentAuthority()
    @State private var librariesStaleSinceBackground = false
    #if os(macOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The sidebar's state before the player hid it, restored afterwards.
    @State private var columnVisibilityBeforePlayback: NavigationSplitViewVisibility?
    #endif
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.scenePhase) private var scenePhase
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
    /// Shell-owned Search state so query, results, media-type filter, request
    /// results, and preview selection survive folding, unfolding, rotation,
    /// and iPad sidebar/compact transitions without losing state.
    @State private var searchSessionSlot = LazyModel<SearchSessionState>()
    private var searchSession: SearchSessionState {
        searchSessionSlot.value { SearchSessionState() }
    }
    /// Tracks the last server/profile authority bound to `searchSession` so
    /// first appearance preserves restored sidebar Search state while actual
    /// server or profile switches reset the shared session in place.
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
    /// Latest section and media-type scope for each direct iPad sidebar library
    /// root, transferred into the compact Libraries tab when narrowing.
    @State private var sidebarLibraryPresentationById: [Int: LibrariesTabPresentationState] = [:]
    /// TabView is rebuilt on a compact-width transition. Seed the new
    /// Libraries view with the live selection, including its section and scope.
    @State private var librariesPresentation: LibrariesTabPresentationState?
    @State private var requestedLibrariesTabNonce = 0
    @State private var sidebarPresentationNonces: [Int: Int] = [:]
    @State private var usesTopBar = false
    @State private var foldedDirectLibrary: Int?
    @State private var lastDirectLibrary: Int?
    /// Tracks a sidebar-only Search or Requests tab folded into `.app(.home)`
    /// while compact so widening back restores both Home's prefix and the
    /// sidebar tab's stack.
    @State private var compactFoldedSidebarTab: CompactFoldedSidebarTab?
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    private struct CompactFoldedSidebarTab: Equatable {
        let destination: MainTabDestinationID
        let separatorRoute: Route
        let homePrefixCount: Int
        let reusedHomeRoute: Bool
    }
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
                sidebarLibraryPresentationById.removeAll()
                librariesPresentation = nil
                foldedDirectLibrary = nil
                lastDirectLibrary = nil
                sidebarPresentationNonces.removeAll()
                compactFoldedSidebarTab = nil
            }
            searchSessionAuthority = currentLibraryAuthority
            #endif
            await loadVisibleLibraries(for: currentLibraryAuthority)
        }
        .onChange(of: scenePhase) { _, phase in
            // Only a real return from background, not an `.inactive` blip.
            if phase == .background { librariesStaleSinceBackground = true }
            guard phase == .active, librariesStaleSinceBackground else { return }
            librariesStaleSinceBackground = false
            let authority = currentLibraryAuthority
            Task { await loadVisibleLibraries(for: authority) }
        }
        #if !os(tvOS)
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
        #endif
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
        .onChange(of: router.activeDestinationID) { _, destination in
            guard usesSidebarCapableIdiom, hSize == .regular else { return }
            if case .library(let id) = destination {
                lastDirectLibrary = id
            } else if destination == .app(.libraries), let id = lastDirectLibrary {
                lastDirectLibrary = nil
                if router.path.isEmpty, let presentation = sidebarLibraryPresentationById[id] {
                    librariesPresentation = presentation
                    requestedLibrariesTabNonce &+= 1
                }
            }
        }
        .onChange(of: hSize == .compact || usesTopBar, initial: true) { _, hidesSidebar in
            if hidesSidebar {
                reconcileCompactDestinationIfNeeded()
            } else if hSize == .regular {
                reconcileRegularDestinationIfNeeded()
            }
        }
        #endif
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
            #if os(macOS)
            // The fallback Libraries row gives way to the real library rows
            // once the list loads; stay in libraries instead of going Home.
            if selectedDestinationID == .app(.libraries) {
                selectedDestinationID = resolvedRequestedMainTabDestination(
                    .libraries,
                    visibleDestinations: visibleDestinations
                )
                return
            }
            #endif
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

    /// Opens Search for a Siri request: the iPad sidebar Search tab when
    /// regular width on iPad, else Search pushed onto the active tab's stack.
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
        Self.routeRequestedSearch(
            on: router,
            usesSidebarSearchTab: usesSidebarCapableIdiom && hSize != .compact && !usesTopBar
        )
    }

    static func routeRequestedSearch(on router: AppRouter, usesSidebarSearchTab: Bool) {
        if usesSidebarSearchTab {
            router.popToRoot(for: .app(.search))
            router.activeDestinationID = .app(.search)
        } else {
            router.popToRoot()
            router.navigate(to: .search)
        }
    }

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// Only iPad and iOS-app-on-Mac expose a sidebar in `TabView(.sidebarAdaptable)`.
    /// Regular iPhones and iPhone Duo (across all poses: closed, open portrait,
    /// open landscape, and half-folded) use native adaptive tabs and dynamic
    /// vertical/horizontal toolbars with no sidebar.
    private var usesSidebarCapableIdiom: Bool {
        Self.allowsSidebarPlacement(
            isPad: isPad,
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac
        )
    }

    static func allowsSidebarPlacement(isPad: Bool, isiOSAppOnMac: Bool) -> Bool {
        isPad || isiOSAppOnMac
    }

    /// Direct library destinations shown inside the iPad sidebar's Libraries
    /// section. Filtered by the profile's audiobook preference.
    private var iPadSidebarLibraryDestinations: [MainTabDestination] {
        librarySnapshot
            .availableLibraries(for: currentLibraryAuthority)
            .filter { navPrefs.showAudiobooks || !$0.isAudiobookLibrary }
            .map(MainTabDestination.library(_:))
    }

    /// Fallback destination when an iPad sidebar-only tab adapts into a compact
    /// presentation (Split View / Slide Over) where only core tabs exist.
    enum CompactFallbackDestination: Equatable {
        case librariesTab(showing: Int)
        case home(opening: Route)
        case unchanged
    }

    static func compactFallbackDestination(
        from current: MainTabDestinationID
    ) -> CompactFallbackDestination {
        switch current {
        case .library(let libraryId):
            return .librariesTab(showing: libraryId)
        case .app(.search):
            return .home(opening: .search)
        case .app(.requests):
            return .home(opening: .requestsHub)
        default:
            return .unchanged
        }
    }

    /// Preserves the user's current screen and pushed routes when an iPad
    /// window narrows to compact width while a sidebar-only destination is open.
    private func reconcileCompactDestinationIfNeeded() {
        let current = router.activeDestinationID
        switch Self.compactFallbackDestination(from: current) {
        case .librariesTab(let libraryId):
            let presentation = sidebarLibraryPresentationById[libraryId]
                ?? LibrariesTabPresentationState(libraryId: libraryId, tab: .recommended, videoScope: .movie)
            if let key = librarySelectionStorageKey(fixedLibraryId: nil) {
                UserDefaults.standard.set(presentation.libraryId, forKey: key)
            }
            foldedDirectLibrary = libraryId
            lastDirectLibrary = nil
            librariesPresentation = presentation
            requestedLibrariesTabNonce &+= 1
            router.swapLibraryStack(with: libraryId)
            router.activeDestinationID = .app(.libraries)
        case .home(let route):
            let existingHomeRoutes = router.visiblePushedRoutes(for: .app(.home))
            let separatorIndex = existingHomeRoutes.last == route
                ? max(0, existingHomeRoutes.count - 1)
                : existingHomeRoutes.count
            compactFoldedSidebarTab = CompactFoldedSidebarTab(
                destination: current,
                separatorRoute: route,
                homePrefixCount: separatorIndex,
                reusedHomeRoute: existingHomeRoutes.last == route
            )
            router.transferStack(
                from: current,
                to: .app(.home),
                prepending: route,
                preservingDestination: true
            )
            router.activeDestinationID = .app(.home)
        case .unchanged:
            break
        }
    }

    /// Locate Search or Requests opened through the compact toolbar.
    static func regularSidebarRestoreCandidate(
        activeDestination: MainTabDestinationID,
        visibleRoutesOnActiveTab: [Route],
        visibleDestinations: [MainTabDestination]
    ) -> (destination: MainTabDestinationID, separatorRoute: Route, prefixCount: Int)? {
        // Handle Search or Requests opened directly via the compact toolbar on
        // any core tab: pick the topmost `.search` or `.requestsHub` route whose
        // dedicated sidebar tab is visible at regular width.
        for (index, route) in visibleRoutesOnActiveTab.enumerated().reversed() {
            let target: MainTabDestinationID?
            switch route {
            case .search: target = .app(.search)
            case .requestsHub: target = .app(.requests)
            default: target = nil
            }
            if let target,
               target != activeDestination,
               visibleDestinations.contains(where: { $0.id == target }) {
                return (destination: target, separatorRoute: route, prefixCount: index)
            }
        }
        return nil
    }

    /// Restore a sidebar-only destination after widening. The top-level
    /// Libraries shortcut stays selected when it was the original tab.
    private func reconcileRegularDestinationIfNeeded() {
        guard usesSidebarCapableIdiom else { return }
        let foldedLibrary = foldedDirectLibrary
        foldedDirectLibrary = nil

        let active = router.activeDestinationID
        defer {
            if let foldedLibrary { router.swapLibraryStack(with: foldedLibrary) }
        }
        if let folded = compactFoldedSidebarTab {
            compactFoldedSidebarTab = nil
            // Home still owns the folded stack even if another tab became active.
            if visibleDestinations.contains(where: { $0.id == folded.destination }),
               router.restoreTransferredStack(
                   from: .app(.home), to: folded.destination,
                   separatorRoute: folded.separatorRoute, prefixCount: folded.homePrefixCount,
                   keepSeparator: folded.reusedHomeRoute
               ), active == .app(.home) {
                router.activeDestinationID = folded.destination
                return
            }
        }
        if let candidate = Self.regularSidebarRestoreCandidate(
            activeDestination: active,
            visibleRoutesOnActiveTab: router.visiblePushedRoutes(for: active),
            visibleDestinations: visibleDestinations
        ),
           router.restoreTransferredStack(
               from: active,
               to: candidate.destination,
               separatorRoute: candidate.separatorRoute,
               prefixCount: candidate.prefixCount
           ) {
            router.activeDestinationID = candidate.destination
            return
        }

        let directLibraries = iPadSidebarLibraryDestinations
        guard let foldedLibrary, !directLibraries.isEmpty, active == .app(.libraries) else { return }
        let livePresentation = librariesPresentation
        let preferredId: Int? = livePresentation?.libraryId
            ?? librarySelectionStorageKey(fixedLibraryId: nil)
                .flatMap { UserDefaults.standard.object(forKey: $0) as? Int }
        let target: MainTabDestinationID
        if let preferredId, directLibraries.contains(where: { $0.id == .library(preferredId) }) {
            target = .library(preferredId)
        } else {
            target = directLibraries[0].id
        }
        guard case .library(let targetId) = target else { return }
        if let livePresentation, livePresentation.libraryId == targetId {
            sidebarPresentationNonces[targetId, default: 0] &+= 1
            sidebarLibraryPresentationById[targetId] = livePresentation
        }
        // The deferred swap restores the shortcut’s independent history.
        if foldedLibrary == targetId {
            router.activeDestinationID = target
        } else {
            Self.restoreSidebarLibrary(on: router, libraryId: targetId)
        }
    }

    /// The user may have switched libraries while compact. Keep the chosen
    /// library's previous pages underneath any pages opened in compact mode.
    static func restoreSidebarLibrary(on router: AppRouter, libraryId: Int) {
        let target = MainTabDestinationID.library(libraryId)
        router.transferStack(from: .app(.libraries), to: target, preservingDestination: true)
        router.activeDestinationID = target
    }
    #endif

    private var projectedDestinations: [MainTabDestination] {
        mainTabDestinations(downloadsEnabled: DownloadManager.shared.downloadsEnabled)
    }

    /// Every destination reachable in the current shell.
    private var visibleDestinations: [MainTabDestination] {
        #if os(macOS)
        macSidebarSectionList.flatMap(\.items)
        #elseif os(iOS)
        if usesSidebarCapableIdiom {
            var all = projectedDestinations + iPadSidebarLibraryDestinations + [.app(.search)]
            if RequestsFeatureStore.shared.isEnabled {
                all.append(.app(.requests))
            }
            return all
        }
        return projectedDestinations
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

    #if os(iOS)
    /// Single unified adaptive navigation shell across Regular iPhone, Closed
    /// iPhone Duo, Open iPhone Duo (Portrait & Landscape), Partially Folded
    /// iPhone Duo (Book & Tabletop), and iPad (Sidebar, Top Tabs, Split View,
    /// Slide Over).
    ///
    /// Putting each tab's `NavigationStack` inside its `Tab` lets iOS 27.1+
    /// place navigation bars, toolbars, and tabs natively along the system's
    /// preferred edge on iPhone Duo (trailing vertical bar when closed or open
    /// landscape; bottom tabs + top bar when open portrait or on standard
    /// iPhone) with zero shell teardown on fold/rotate, while iPad gets a
    /// native collapsible sidebar with direct library sections.
    private var iOSTabLayout: some View {
        let compactPad = usesSidebarCapableIdiom && hSize == .compact
        let showsSidebar = usesSidebarCapableIdiom && !compactPad
        // iPadOS promotes the last sidebar group into an extra tab unless
        // we remove the sidebar destinations when the bar moves to the top.
        let listsSidebarItems = showsSidebar && !usesTopBar
        let directLibraries = listsSidebarItems ? iPadSidebarLibraryDestinations : []
        let showsDownloadsTab = !showsSidebar || (usesTopBar && router.activeDestinationID == .app(.downloads))
        return TabView(selection: $router.activeDestinationID) {
            tabItem(for: .app(.home))
            tabItem(for: .app(.libraries))
            tabItem(for: .app(.recommendations))
            tabItem(for: .app(.calendar))

            if showsDownloadsTab && DownloadManager.shared.downloadsEnabled {
                tabItem(for: .app(.downloads))
            }

            if listsSidebarItems {
                if !directLibraries.isEmpty {
                    TabSection(AppLanguage.string(.shellSidebarSectionLibraries, locale: locale)) {
                        ForEach(directLibraries) { destination in
                            tabItem(for: destination)
                                .tabPlacement(.sidebarOnly)
                        }
                    }
                    .tabPlacement(.sidebarOnly)
                }

                TabSection(AppLanguage.string(.shellSidebarSectionDiscover, locale: locale)) {
                    if DownloadManager.shared.downloadsEnabled {
                        tabItem(for: .app(.downloads))
                            .tabPlacement(.sidebarOnly)
                    }
                    tabItem(for: .app(.search))
                        .tabPlacement(.sidebarOnly)
                    if RequestsFeatureStore.shared.isEnabled {
                        tabItem(for: .app(.requests))
                            .tabPlacement(.sidebarOnly)
                    }
                }
                .tabPlacement(.sidebarOnly)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .modifier(AdaptiveTabBarPlacementModifier(prefersSidebar: showsSidebar))
        .tabViewSidebarHeader {
            if showsSidebar {
                HStack(spacing: 10) {
                    SiloWordmarkView(width: 68)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }
        }
        // UIKit cannot rebuild an existing compact tab bar with sidebar-only
        // entries. Recreate just the iPad tab controller across that boundary.
        // The router owns the stacks, and iPhone/Duo keep a single controller.
        .id(compactPad)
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
            .modifier(TabPlacementObserver { placement in
                guard usesSidebarCapableIdiom, router.activeDestinationID == destination.id else { return }
                usesTopBar = placement == .topBar
            })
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
            #if os(iOS)
            LibrariesTabView(
                fixedLibraryId: libraryId,
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries,
                requestedPresentation: sidebarLibraryPresentationById[libraryId],
                requestedPresentationNonce: sidebarPresentationNonces[libraryId, default: 0],
                onPresentationStateChange: { presentation in
                    if sidebarLibraryPresentationById[libraryId] != presentation {
                        sidebarLibraryPresentationById[libraryId] = presentation
                    }
                }
            )
            #else
            LibrariesTabView(
                fixedLibraryId: libraryId,
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries
            )
            #endif
        }
    }

    private func acceptLoadedLibraries(
        authority: MainTabLibraryAuthority?,
        libraries: [Library]
    ) {
        guard let authority, authority == currentLibraryAuthority else { return }
        librarySnapshot = .init(authority: authority, libraries: libraries)
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .home:
            HomeView()

        case .libraries:
            #if os(iOS)
            LibrariesTabView(
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries,
                requestedPresentation: librariesPresentation,
                requestedPresentationNonce: requestedLibrariesTabNonce,
                onPresentationStateChange: { presentation in
                    if librariesPresentation != presentation {
                        librariesPresentation = presentation
                    }
                }
            )
            #else
            LibrariesTabView(
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries
            )
            #endif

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
private struct TabPlacementObserver: ViewModifier {
    @Environment(\.tabBarPlacement) private var placement
    let update: (TabBarPlacement) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: placement, initial: true) { _, placement in
            if let placement { update(placement) }
        }
    }
}

/// Applies the default tab bar placement for `TabView(.sidebarAdaptable)`:
/// `.sidebar` on iPad / iOS-app-on-Mac, and `.automatic` on iPhone / iPhone Duo
/// so iPhone Duo uses native dynamic vertical/horizontal bars with no sidebar.
private struct AdaptiveTabBarPlacementModifier: ViewModifier {
    let prefersSidebar: Bool

    func body(content: Content) -> some View {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.0, *) {
            content.defaultTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        } else {
            content.defaultAdaptableTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        }
        #else
        content.defaultAdaptableTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        #endif
    }
}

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

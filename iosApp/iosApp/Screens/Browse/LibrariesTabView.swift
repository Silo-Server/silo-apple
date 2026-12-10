import SwiftUI

/// The media type a library groups under. A mixed library matches both
/// Movies and Series.
enum LibraryMediaCategory: CaseIterable {
    case movies
    case series
    case audiobooks

    func matches(_ library: Library) -> Bool {
        switch self {
        case .movies: return library.isMovieLibrary || library.isMixedLibrary
        case .series: return library.isSeriesLibrary || library.isMixedLibrary
        case .audiobooks: return library.isAudiobookLibrary
        }
    }

    var navigationIcon: String {
        switch self {
        case .movies: return "film.stack"
        case .series: return "tv"
        case .audiobooks: return "book.closed"
        }
    }
}

private func sharesMediaCategory(_ lhs: Library, _ rhs: Library) -> Bool {
    // A mixed library is its own scope. Treating its Movies and Series
    // memberships as sibling relationships would expose every movie and
    // series library from it.
    if lhs.isMixedLibrary {
        return rhs.isMixedLibrary
    }
    return LibraryMediaCategory.allCases.contains { $0.matches(lhs) && $0.matches(rhs) }
}

func visibleLibrariesForRoot(
    _ libraries: [Library],
    fixedLibraryId: Int?,
    showAudiobooks: Bool
) -> [Library] {
    if let fixedLibraryId {
        // A direct library root still requires the exact library to be
        // accessible, but exposes sibling libraries of the same media type
        // so the top selector can switch between them.
        guard let fixed = libraries.first(where: { $0.id == fixedLibraryId }) else {
            return []
        }
        return libraries.filter {
            $0.id == fixed.id || sharesMediaCategory(fixed, $0)
        }
    }
    return libraries.filter { showAudiobooks || !$0.isAudiobookLibrary }
}

func resolvedLibraryIdForRoot(
    _ libraries: [Library],
    fixedLibraryId: Int?,
    showAudiobooks: Bool,
    storedLibraryId: Int,
    currentSelectionId: Int? = nil
) -> Int? {
    let visible = visibleLibrariesForRoot(
        libraries,
        fixedLibraryId: fixedLibraryId,
        showAudiobooks: showAudiobooks
    )
    if let fixedLibraryId {
        // Keep an in-session switch to a sibling library, but always land on
        // the exact library when entering the root fresh.
        if let current = currentSelectionId,
           visible.contains(where: { $0.id == current }) {
            return current
        }
        return visible.first(where: { $0.id == fixedLibraryId })?.id
    }
    if storedLibraryId != 0,
       let restored = visible.first(where: { $0.id == storedLibraryId }) {
        return restored.id
    }
    return visible.first?.id
}

private func libraryRootScopeID(
    fixedLibraryId: Int?,
    authority: MainTabLibraryAuthority?
) -> String {
    let destination = fixedLibraryId.map { "library:\($0)" } ?? "all"
    return "\(authority?.serverId ?? "none"):\(authority?.profileId ?? "none"):\(destination)"
}

/// Where the Libraries tab remembers its library. A direct library root
/// (a Mac sidebar row) has no key: its destination already fixes the ID.
func librarySelectionStorageKey(fixedLibraryId: Int?) -> String? {
    fixedLibraryId == nil ? "librariesTabSelectedLibraryId" : nil
}

func storedLibrarySelectionId(
    for storageKey: String?,
    defaults: UserDefaults = .standard
) -> Int {
    guard let storageKey else { return 0 }
    return defaults.integer(forKey: storageKey)
}

/// A mixed library shows the Movies/Series selector's choice.
func mixedLibraryVideoScope(libraryType: String, selection: LibraryVideoScope) -> LibraryVideoScope? {
    SiloMediaType.isMixedLibrary(libraryType) ? selection : nil
}

struct LibraryVideoScopePicker: View {
    @Binding var selection: LibraryVideoScope

    var body: some View {
        Picker(selection: $selection) {
            Text(.filtersValueMovie).tag(LibraryVideoScope.movie)
            Text(.filtersValueSeries).tag(LibraryVideoScope.series)
        } label: {
            Text(.libraryMediaTypePicker)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, SiloTheme.padding)
        .padding(.bottom, SiloTheme.smallPadding)
    }
}

/// Snapshot of the library, section tab, and mixed-library media scope active
/// in a `LibrariesTabView`, used to transfer state intact when an iPad sidebar
/// library adapts into the compact Libraries tab.
struct LibrariesTabPresentationState: Equatable {
    let libraryId: Int
    let tab: LibraryPageTab
    let videoScope: LibraryVideoScope
}

/// Root of the Libraries tab.
///
/// Mirrors the Plex/Android flow: the tab lands directly on the active
/// library's 3-tab view (Recommended / Library / Collections) with a custom
/// top bar — library selector on the left, search/saved/profile actions
/// on the right.
struct LibrariesTabView: View {
    let fixedLibraryId: Int?
    let libraryAuthority: MainTabLibraryAuthority?
    let onLibrariesLoaded: ((MainTabLibraryAuthority?, [Library]) -> Void)?
    let requestedPresentation: LibrariesTabPresentationState?
    let requestedPresentationNonce: Int
    let onPresentationStateChange: ((LibrariesTabPresentationState) -> Void)?

    @State private var libraries: [Library] = []
    @State private var selectedLibraryId: Int?
    @State private var selectedTab: LibraryPageTab = .recommended
    @State private var selectedVideoScope: LibraryVideoScope = .movie
    @State private var isLoading = true
    @State private var error: ErrorState?
    @State private var showPicker = false
    @State private var navPrefs = AppNavPreferences.shared
    /// Feeds the glass strip behind the hoisted top chrome. Tab content reads
    /// it from the environment so each tab's ScrollView can report its offset.
    @State private var chromeScrollState = PageChromeScrollState()
    #if os(iOS)
    /// The iPhone dock layout keeps every page it has shown alive, so each
    /// keeps its scroll position, and gives each its own chrome state, so
    /// the header's glass follows the page on screen.
    @State private var dock = LibraryDockModel()
    @State private var mountedTabs: Set<LibraryPageTab> = []
    @State private var pageChromeStates: [LibraryPageTab: PageChromeScrollState] = Dictionary(
        uniqueKeysWithValues: LibraryPageTab.allCases.map { ($0, PageChromeScrollState()) }
    )
    @State private var scrollToTopRequests: [LibraryPageTab: Int] = [:]
    /// Browse stays mounted while hidden; a title changed meanwhile marks it
    /// for a reload the next time it is selected.
    @State private var browseReloadRequests = 0
    @State private var browseIsStale = false
    @State private var scrollClaimLinks: [LibraryPageTab: LibraryPageScrollClaimLink] = Dictionary(
        uniqueKeysWithValues: LibraryPageTab.allCases.map { ($0, LibraryPageScrollClaimLink()) }
    )
    /// Exact sizes by server, profile, library and Movies/Series scope, for
    /// the header caption.
    @State private var libraryCounts: [String: Int] = [:]
    /// Titles the Browse page's filters leave, by the same keys, while its
    /// filters or letter narrow the list.
    @State private var filteredCounts: [String: BrowseViewModel.FilteredTotal] = [:]
    /// Bumped when a page or the library list is refreshed, to read the
    /// header's count again.
    @State private var countRefreshes = 0
    @State private var isDockVisible = false
    @Environment(PageDockHost.self) private var dockHost: PageDockHost?
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    /// Persist the last-selected library. Fixed-library roots have no
    /// persistence key because their destination already fixes the ID.
    private let selectionStorageKey: String?
    @State private var storedLibraryId: Int
    /// Scope the current `selectedLibraryId` belongs to. A direct-library
    /// root allows switching to sibling libraries in-session, but a fresh
    /// visit (or a reused view whose destination changed) must land on the
    /// exact library again.
    @State private var appliedScopeID: String?

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    init(
        fixedLibraryId: Int? = nil,
        libraryAuthority: MainTabLibraryAuthority? = nil,
        onLibrariesLoaded: ((MainTabLibraryAuthority?, [Library]) -> Void)? = nil,
        requestedPresentation: LibrariesTabPresentationState? = nil,
        requestedPresentationNonce: Int = 0,
        onPresentationStateChange: ((LibrariesTabPresentationState) -> Void)? = nil
    ) {
        self.fixedLibraryId = fixedLibraryId
        self.libraryAuthority = libraryAuthority
        self.onLibrariesLoaded = onLibrariesLoaded
        self.requestedPresentation = requestedPresentation
        self.requestedPresentationNonce = requestedPresentationNonce
        self.onPresentationStateChange = onPresentationStateChange
        let storageKey = librarySelectionStorageKey(fixedLibraryId: fixedLibraryId)
        selectionStorageKey = storageKey
        _storedLibraryId = State(initialValue: requestedPresentation?.libraryId ?? storedLibrarySelectionId(for: storageKey))
        _selectedTab = State(initialValue: requestedPresentation?.tab ?? .recommended)
        _selectedVideoScope = State(initialValue: requestedPresentation?.videoScope ?? .movie)
    }

    private var currentPresentationState: LibrariesTabPresentationState? {
        guard let libraryId = selectedLibraryId else { return nil }
        return LibrariesTabPresentationState(
            libraryId: libraryId,
            tab: selectedTab,
            videoScope: selectedVideoScope
        )
    }

    var body: some View {
        Group {
            if let activeLibrary {
                loadedContent(activeLibrary: activeLibrary)
            } else if let error, visibleLibraries.isEmpty {
                ErrorView(state: error, onRetry: { Task { await loadLibraries() } })
            } else if isLoading && visibleLibraries.isEmpty {
                Color.clear
            } else {
                EmptyStateView(
                    icon: "square.stack.3d.up",
                    title: AppLanguage.string(.libraryNoLibraries, locale: locale),
                    subtitle: AppLanguage.string(.libraryNoLibrariesVisibleBody, locale: locale)
                )
            }
        }
        .siloPageBackground()
        .task(id: libraryRootScopeID(
            fixedLibraryId: fixedLibraryId,
            authority: libraryAuthority
        )) {
            navPrefs.refresh()
            storedLibraryId = storedLibrarySelectionId(for: selectionStorageKey)
            // SwiftUI can preserve this view while a split-view selection
            // changes from one direct library root to another. Reconcile the
            // selection before awaiting I/O so the old library never renders
            // under the new destination.
            applyLibrarySelection()
            await loadLibraries()
        }
        .onChange(of: navPrefs.showAudiobooks) {
            applyLibrarySelection()
        }
        .onChange(of: requestedPresentationNonce) { _, _ in
            guard fixedLibraryId == nil, let presentation = requestedPresentation else { return }
            selectedTab = presentation.tab
            selectedVideoScope = presentation.videoScope
            storedLibraryId = presentation.libraryId
            if visibleLibraries.contains(where: { $0.id == presentation.libraryId }) {
                selectLibrary(presentation.libraryId)
            } else {
                applyLibrarySelection()
            }
        }
        .onChange(of: currentPresentationState, initial: true) { _, state in
            guard let state else { return }
            onPresentationStateChange?(state)
        }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) {
            notification in
            guard let response = notification.object as? LibrariesResponse else { return }
            acceptRefreshedLibraries(response)
        }
        // The top bar's library selector on macOS; iOS uses the native title menu and dock menu.
        .sheet(isPresented: $showPicker) {
            LibraryPickerSheet(
                libraries: visibleLibraries,
                scopedCategory: pickerScopeCategory,
                selectedLibraryId: selectedLibraryId,
                onSelect: selectLibrary
            )
        }
    }

    private func selectLibrary(_ id: Int) {
        selectedLibraryId = id
        #if os(iOS)
        // In the same update as the switch, so the new library's first frame
        // already has its full dock.
        if let library = visibleLibraries.first(where: { $0.id == id }) {
            showInDock(library)
        }
        #endif
        persistLibrarySelection(id)
        showPicker = false
        StartupContentPrefetcher.prefetchLibraryLanding(libraryId: id)
    }

    @ViewBuilder
    private func loadedContent(activeLibrary: Library) -> some View {
        #if os(iOS)
        if usesDockLayout {
            dockedContent(activeLibrary: activeLibrary)
        } else {
            tabbedContent(activeLibrary: activeLibrary)
        }
        #else
        tabbedContent(activeLibrary: activeLibrary)
        #endif
    }

    @ViewBuilder
    private func tabbedContent(activeLibrary: Library) -> some View {
        // Switch tab content directly here so we can hoist the tab selector
        // into a single `safeAreaInset` overlay shared by all three tabs.
        page(selectedTab, activeLibrary: activeLibrary)
            // Forces the whole tab subtree to reset when switching
            // libraries, so stale content never flashes on screen.
            .id("\(activeLibrary.id):\(videoScope(for: activeLibrary)?.rawValue ?? "all")")
            .environment(chromeScrollState)
            #if os(iOS)
            .environment(\.libraryPageDidRefresh) { countRefreshes += 1 }
            .environment(\.libraryPageFilteredCount, filteredCountReporter(for: selectedTab, library: activeLibrary))
            .siloRootLeadingTitleMenu(
                activeLibrary.name,
                subtitle: dockCaption(for: activeLibrary),
                isMenuEnabled: canSwitchLibraries
            ) {
                LibraryDockLibraryMenu(model: dock)
            }
            .siloToolbarColorSchemeDark()
            .siloRootToolbar(minimizesNavigationBar: false)
            .onAppear { configureDock(activeLibrary: activeLibrary) }
            .onChange(of: activeLibrary) { showInDock(activeLibrary) }
            .onChange(of: visibleLibraries) { dock.libraries = visibleLibraries }
            .task(id: "\(countKey(for: activeLibrary))#\(countRefreshes)") {
                await loadLibraryCount(activeLibrary, key: countKey(for: activeLibrary), authority: libraryAuthority)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    if activeLibrary.isMixedLibrary {
                        LibraryVideoScopePicker(selection: $selectedVideoScope)
                    }
                    LibraryPageTabSelector(selectedTab: $selectedTab, scrolls: true)
                        .padding(.top, SiloTheme.smallPadding)
                        .padding(.bottom, SiloTheme.smallPadding)
                }
                .background {
                    PageChromeGlass(scrollState: chromeScrollState)
                }
            }
            #else
            .safeAreaInset(edge: .top, spacing: 0) {
                topChrome(activeLibrary: activeLibrary)
                    .background {
                        PageChromeGlass(scrollState: chromeScrollState)
                    }
            }
            #endif
    }

    @ViewBuilder
    private func page(_ tab: LibraryPageTab, activeLibrary: Library) -> some View {
        switch tab {
        case .recommended:
            LibraryRecommendedView(libraryId: activeLibrary.id, mediaScope: videoScope(for: activeLibrary))
        case .library:
            BrowseView(libraryId: activeLibrary.id, title: nil, showsSearchShortcut: false, libraryType: activeLibrary.type, mediaScope: videoScope(for: activeLibrary))
        case .collections:
            LibraryCollectionsView(libraryId: activeLibrary.id, mediaScope: videoScope(for: activeLibrary))
        }
    }

    #if !os(iOS)
    @ViewBuilder
    private func topChrome(activeLibrary: Library) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            LibrariesTopBar(
                activeLibrary: activeLibrary,
                canSwitch: canSwitchLibraries,
                onLibraryTap: { showPicker = true },
                onSearch: { router.navigate(to: .search) },
                onOpenSettings: { router.navigate(to: .settings) },
                onOpenRequests: { router.navigate(to: .requestsHub) },
                onSwitchProfile: {
                    router.switchProfile()
                },
                onSignOut: { router.signOutAndReset() },
                chromeScrollState: chromeScrollState
            )
            .padding(.horizontal, SiloTheme.padding)
            .padding(.top, SiloTheme.smallPadding)
            .padding(.bottom, SiloTheme.smallPadding)

            if activeLibrary.isMixedLibrary {
                LibraryVideoScopePicker(selection: $selectedVideoScope)
            }
            LibraryPageTabSelector(selectedTab: $selectedTab, scrolls: true)
                .padding(.bottom, SiloTheme.padding)
        }
    }
    #endif

    #if os(iOS)
    // MARK: - iPhone & iPhone Duo dock layout

    /// iPhone (including every iPhone Duo pose: closed, open portrait, open
    /// landscape, and half-folded) shows one page at a time under the native
    /// navigation bar. Regular iPhones switch pages and libraries from the
    /// bottom `PageDock`, while iPhone Duo uses the native dynamic toolbar
    /// menu. iPad, Mac and Apple TV keep the header tab-selector layout.
    private var usesDockLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    private var usesToolbarSectionMenu: Bool {
        SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
            verticalToolbarEdge: verticalToolbarEdge,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
    }

    private var hostsBottomDock: Bool {
        isDockVisible && !usesToolbarSectionMenu
    }

    /// The tab bar hosts the dock in its bottom accessory slot on iOS 26.1+
    /// on regular iPhones while nothing is playing; otherwise the dock floats
    /// inside the page above the tab bar.
    private var dockIsInSlot: Bool {
        guard hostsBottomDock, PageDockHost.slotIsAvailable,
              let dockHost, dockHost.dock === dock else { return false }
        return !NowPlayingShelf.hasActiveAccessory(control: siloControl, audio: audioStore)
    }

    private func pageID(for library: Library) -> String {
        "\(library.id):\(videoScope(for: library)?.rawValue ?? "all")"
    }

    private func dockedContent(activeLibrary: Library) -> some View {
        let id = pageID(for: activeLibrary)
        return dockPages(activeLibrary: activeLibrary)
            // Forces every page to reset when switching libraries, so stale
            // content never flashes on screen.
            .id(id)
            .siloRootLeadingTitle(
                activeLibrary.name,
                subtitle: dockCaption(for: activeLibrary)
            )
            .siloToolbarColorSchemeDark()
            .siloRootToolbar(showsLeadingAction: usesToolbarSectionMenu) {
                librarySectionsToolbarMenu
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if activeLibrary.isMixedLibrary {
                    LibraryVideoScopePicker(selection: $selectedVideoScope)
                        .padding(.top, SiloTheme.smallPadding)
                        .padding(.bottom, SiloTheme.smallPadding)
                }
            }
            // Exactly one bottom dock shows on regular iPhones: in the tab
            // bar's accessory slot, or floating here. iPhone Duo uses the
            // dynamic toolbar menu instead.
            .floatingPageDock(dock, isShown: hostsBottomDock && !dockIsInSlot)
            .onAppear {
                configureDock(activeLibrary: activeLibrary)
                isDockVisible = true
                if !usesToolbarSectionMenu {
                    dockHost?.present(dock)
                }
            }
            .onDisappear {
                isDockVisible = false
                dockHost?.withdraw(dock)
            }
            .onChange(of: hostsBottomDock) { _, shouldHost in
                if shouldHost {
                    dockHost?.present(dock)
                } else {
                    dockHost?.withdraw(dock)
                }
            }
            .onChange(of: selectedTab, initial: true) {
                dock.selectedTab = selectedTab
                mountedTabs.insert(selectedTab)
                if selectedTab == .library, browseIsStale {
                    browseIsStale = false
                    browseReloadRequests += 1
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
                if mountedTabs.contains(.library) { browseIsStale = true }
            }
            .onChange(of: id) {
                browseIsStale = false
                mountedTabs = [selectedTab]
                for state in pageChromeStates.values { state.update(0) }
            }
            .onChange(of: activeLibrary) { showInDock(activeLibrary) }
            .onChange(of: visibleLibraries) { dock.libraries = visibleLibraries }
            .task(id: collectionPresenceKey(for: activeLibrary)) {
                await loadCollectionPresence(libraryId: activeLibrary.id, authority: libraryAuthority)
            }
            .task(id: "\(countKey(for: activeLibrary))#\(countRefreshes)") {
                await loadLibraryCount(activeLibrary, key: countKey(for: activeLibrary), authority: libraryAuthority)
            }
    }

    /// Native dynamic toolbar menu for switching library sections (Recommended,
    /// Browse, Collections) and libraries. Grouped into the primary toolbar
    /// action pill so it adapts with the system's horizontal and vertical
    /// Liquid Glass edge bars without crowding Closed Duo into overflow.
    private var librarySectionsToolbarMenu: some View {
        Menu {
            Section {
                Picker(selection: Binding(
                    get: { selectedTab },
                    set: { dock.select($0) }
                )) {
                    ForEach(dock.visibleTabs) { tab in
                        Label {
                            Text(tab.dockTitle)
                        } icon: {
                            Image(systemName: toolbarIcon(for: tab))
                        }
                        .tag(tab)
                    }
                } label: {
                    Text(verbatim: LibraryDockPendingText.sectionsLabel)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            if canSwitchLibraries {
                LibraryDockLibraryMenu(model: dock)
            }
        } label: {
            Label {
                Text(selectedTab.dockTitle)
            } icon: {
                Image(systemName: toolbarIcon(for: selectedTab))
            }
        }
        .menuOrder(.fixed)
    }

    /// Toolbar SF Symbol for each library section. Uses `rectangle.grid.1x2`
    /// for Recommended so the menu trigger stays distinct from the For You
    /// tab's `sparkles` glyph when both share the vertical edge rail.
    private func toolbarIcon(for tab: LibraryPageTab) -> String {
        switch tab {
        case .recommended: return "rectangle.grid.1x2"
        case .library: return "square.grid.3x3"
        case .collections: return "square.stack.3d.up"
        }
    }

    /// Every page shown so far, stacked; only the selected one is visible
    /// and reachable, so the others keep their scroll positions. The
    /// selected page comes first: the tab bar minimises with the first
    /// scroll view it finds in the tab.
    private func dockPages(activeLibrary: Library) -> some View {
        let ordered = [selectedTab] + LibraryPageTab.allCases.filter { $0 != selectedTab }
        return ZStack {
            ForEach(ordered) { tab in
                if tab == selectedTab || mountedTabs.contains(tab) {
                    let isSelected = tab == selectedTab
                    let claimLink = scrollClaimLinks[tab, default: LibraryPageScrollClaimLink()]
                    page(tab, activeLibrary: activeLibrary)
                        .environment(\.libraryPageScrollClaimLink, claimLink)
                        .background(LibraryPageScrollClaim(isActive: isSelected, link: claimLink))
                        .environment(pageChromeStates[tab] ?? chromeScrollState)
                        .environment(\.libraryPageScrollToTopRequest, scrollToTopRequests[tab, default: 0])
                        .environment(\.libraryPageReloadRequest, tab == .library ? browseReloadRequests : nil)
                        .environment(\.libraryPageDidRefresh) { countRefreshes += 1 }
                        .environment(\.libraryPageFilteredCount, filteredCountReporter(for: tab, library: activeLibrary))
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                        .zIndex(isSelected ? 1 : 0)
                }
            }
        }
    }

    /// On the Library page, how many titles its filters leave; otherwise
    /// the library's size once known, else its kind.
    private func dockCaption(for library: Library) -> LocalizedStringResource {
        let key = countKey(for: library)
        let count: Int?
        switch selectedTab == .library ? filteredCounts[key] : nil {
        case .exact(let filtered): count = filtered
        case .uncounted: count = nil
        case nil: count = libraryCounts[key]
        }
        if let count {
            return libraryCountLabel(count, library: library, scope: videoScope(for: library))
        }
        if library.isAudiobookLibrary { return .libraryKindAudiobooks }
        if library.isMixedLibrary { return .libraryKindMixed }
        if library.isSeriesLibrary { return .libraryKindSeries }
        if library.isMovieLibrary { return .libraryKindMovies }
        if library.isMusicLibrary { return .libraryKindMusic }
        return .libraryTypeGeneric
    }

    private func filteredCountReporter(
        for tab: LibraryPageTab,
        library: Library
    ) -> (@MainActor (BrowseViewModel.FilteredTotal?) -> Void)? {
        guard tab == .library else { return nil }
        let key = countKey(for: library)
        return { filteredCounts[key] = $0 }
    }

    /// Names a count by the acting server and profile as well as the library
    /// and scope, so a reused view never shows another session's count.
    private func countKey(for library: Library) -> String {
        "\(libraryRootScopeID(fixedLibraryId: fixedLibraryId, authority: libraryAuthority))|\(pageID(for: library))"
    }

    /// Put `library` in the dock with the sections it had last time, read
    /// synchronously, so the dock never gains or loses a segment while it's
    /// on screen.
    private func showInDock(_ library: Library) {
        dock.library = library
        dock.hasCollections = LibraryCollectionPresence.remembered(
            authority: libraryAuthority,
            libraryId: library.id
        )
        // A library without the Collections segment never opens on that
        // page, which would leave no segment selected.
        if !dock.hasCollections, selectedTab == .collections {
            selectedTab = .recommended
            dock.selectedTab = .recommended
        }
    }

    private func configureDock(activeLibrary: Library) {
        showInDock(activeLibrary)
        dock.selectedTab = selectedTab
        dock.onSelect = { tab in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                selectedTab = tab
            }
        }
        dock.onScrollToTop = { tab in
            scrollToTopRequests[tab, default: 0] += 1
        }
        dock.libraries = visibleLibraries
        dock.onPickLibrary = { selectLibrary($0) }
    }

    /// Whether the library has collections, from the server. It only
    /// updates the remembered answer, which the dock uses the next time the
    /// library opens; a page already on screen keeps its segments, and a
    /// Collections page with none shows its own empty state.
    /// The answer is kept only for the server and profile it was asked
    /// for: a switch while the request is out drops it.
    private func loadCollectionPresence(libraryId: Int, authority: MainTabLibraryAuthority?) async {
        guard let owner = await TokenStore.shared.captureOrdinaryRequestAuth(),
              let response = try? await SiloAPI.shared.libraryCollections(libraryId: libraryId),
              !Task.isCancelled,
              await SiloAPI.shared.isCurrentOwner(owner),
              !Task.isCancelled,
              authority == Self.currentAuthority() else { return }
        let resolved = response.resolvedSections
        ResponseCache.shared.set(resolved, for: "library:\(libraryId):collections")
        LibraryCollectionPresence.remember(
            resolved.contains { !$0.collections.isEmpty },
            authority: authority,
            libraryId: libraryId
        )
    }

    /// The server and profile active now, which a reply must still match.
    private static func currentAuthority() -> MainTabLibraryAuthority? {
        MainTabLibraryAuthority(
            serverId: ServerRegistry.shared.activeServerId,
            profileId: ServerRegistry.shared.activeProfileId
        )
    }

    private func collectionPresenceKey(for library: Library) -> String {
        "\(libraryAuthority?.serverId ?? "-"):\(libraryAuthority?.profileId ?? "-")|\(library.id)"
    }

    /// The library's exact size under its Movies/Series scope, for the
    /// header caption. A server that can't count exactly leaves the kind.
    /// Kept only for the server, profile and scope it was asked for: a
    /// switch while the request is out drops it.
    private func loadLibraryCount(_ library: Library, key: String, authority: MainTabLibraryAuthority?) async {
        var query = CatalogQueryBuilder.libraryProbe(libraryId: library.id)
        query.skipTotal = false
        query.type = videoScope(for: library)?.rawValue
        guard let owner = await TokenStore.shared.captureOrdinaryRequestAuth(),
              let page = try? await SiloAPI.shared.catalogPage(query),
              !Task.isCancelled,
              await SiloAPI.shared.isCurrentOwner(owner),
              !Task.isCancelled,
              authority == Self.currentAuthority(),
              countKey(for: library) == key else { return }
        // A count the server can no longer give exactly replaces the one
        // shown before with the kind alone.
        if page.response.totalExact != false, let total = page.response.total {
            libraryCounts[key] = total
        } else {
            libraryCounts[key] = nil
        }
    }
    #endif

    private func videoScope(for library: Library) -> LibraryVideoScope? {
        mixedLibraryVideoScope(libraryType: library.type, selection: selectedVideoScope)
    }

    private var activeLibrary: Library? {
        visibleLibraries.first(where: { $0.id == selectedLibraryId })
    }

    /// The media-type scope the picker opened under, if any. A direct-library
    /// root inherits its library's type since its siblings share it.
    /// Mixed-library roots have their own scope rather than inheriting either
    /// Movies or Series.
    private var pickerScopeCategory: LibraryMediaCategory? {
        guard let fixedLibraryId,
              let fixed = libraries.first(where: { $0.id == fixedLibraryId }),
              !fixed.isMixedLibrary
        else { return nil }
        return LibraryMediaCategory.allCases.first { $0.matches(fixed) }
    }

    /// The Mac and Open Duo sidebars list every library directly, so fixed
    /// direct-library roots suppress the redundant chevron picker.
    private var canSwitchLibraries: Bool {
        #if os(macOS)
        false
        #else
        fixedLibraryId == nil && visibleLibraries.count > 1
        #endif
    }

    private var visibleLibraries: [Library] {
        visibleLibrariesForRoot(
            libraries,
            fixedLibraryId: fixedLibraryId,
            showAudiobooks: navPrefs.showAudiobooks
        )
    }

    private func loadLibraries() async {
        // Hydrate from cache so a returning visit paints last-known
        // libraries instantly while the refresh runs.
        if libraries.isEmpty,
           let cached: LibrariesResponse = ResponseCache.shared.get(CacheKey.userLibraries) {
            libraries = cached.libraries
            applyLibrarySelection()
            onLibrariesLoaded?(libraryAuthority, cached.libraries)
        }
        if libraries.isEmpty {
            isLoading = true
        }
        error = nil
        do {
            let response = try await StartupContentPrefetcher.fetchUserLibraries()
            guard !Task.isCancelled else { return }
            acceptRefreshedLibraries(response)
        } catch {
            if libraries.isEmpty {
                self.error = ErrorState(error)
            }
        }
        isLoading = false
    }

    /// Apply library metadata refreshed elsewhere (for example Home pull to
    /// refresh) so retained tab instances cannot keep renamed or revoked
    /// libraries in their local state.
    private func acceptRefreshedLibraries(_ response: LibrariesResponse) {
        libraries = response.libraries
        error = nil
        isLoading = false
        applyLibrarySelection()
        onLibrariesLoaded?(libraryAuthority, response.libraries)
        if let selectedLibraryId {
            StartupContentPrefetcher.prefetchLibraryLanding(libraryId: selectedLibraryId)
        }
        #if os(iOS)
        countRefreshes += 1
        #endif
    }

    /// Preserve the stored selection if it still exists; otherwise fall
    /// back to the first available library.
    private func applyLibrarySelection() {
        let scopeID = libraryRootScopeID(
            fixedLibraryId: fixedLibraryId,
            authority: libraryAuthority
        )
        let resolved = resolvedLibraryIdForRoot(
            libraries,
            fixedLibraryId: fixedLibraryId,
            showAudiobooks: navPrefs.showAudiobooks,
            storedLibraryId: storedLibraryId,
            currentSelectionId: appliedScopeID == scopeID ? selectedLibraryId : nil
        )
        appliedScopeID = scopeID
        selectedLibraryId = resolved
        if let resolved { persistLibrarySelection(resolved) }
    }

    private func persistLibrarySelection(_ libraryId: Int) {
        if let selectionStorageKey {
            storedLibraryId = libraryId
            UserDefaults.standard.set(libraryId, forKey: selectionStorageKey)
        }
    }
}

#if !os(iOS)
// MARK: - Top Bar

/// Plex-style top bar: library selector on the left, shared action icons
/// (search / profile) on the right (macOS).
private struct LibrariesTopBar: View {
    let activeLibrary: Library
    let canSwitch: Bool
    let onLibraryTap: () -> Void
    let onSearch: () -> Void
    let onOpenSettings: () -> Void
    let onOpenRequests: () -> Void
    let onSwitchProfile: () -> Void
    let onSignOut: () -> Void
    let chromeScrollState: PageChromeScrollState

    var body: some View {
        HStack(spacing: 12) {
            SidebarToggleButton(chromeScrollState: chromeScrollState)

            LibrarySelectorButton(
                library: activeLibrary,
                canSwitch: canSwitch,
                onTap: onLibraryTap
            )
            .pageChromePill(
                scrollState: chromeScrollState,
                sideOutset: (leading: 10, trailing: 14)
            )
            // Keeps this pill clear of the sidebar button's.
            .padding(.leading, 8)

            Spacer(minLength: 8)

            TabTopBarActions(
                onSearch: onSearch,
                onOpenSettings: onOpenSettings,
                onOpenRequests: onOpenRequests,
                onSwitchProfile: onSwitchProfile,
                onSignOut: onSignOut,
                chromeScrollState: chromeScrollState
            )
        }
        .clearsWindowControls()
    }
}
#endif

/// Compact library selector: library name with a small chevron, stacked above
/// a secondary label. Tap opens the picker sheet.
private struct LibrarySelectorButton: View {
    let library: Library
    let canSwitch: Bool
    let onTap: () -> Void

    var body: some View {
        if canSwitch {
            Button(action: onTap) {
                label
            }
            .buttonStyle(.plain)
        } else {
            label
        }
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(library.name)
                    .font(.siloTitle)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
                if canSwitch {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.siloOnSurface)
                }
            }
            Text(typeLabel)
                .font(.siloCaption)
                .foregroundStyle(Color.siloSecondaryText)
                .lineLimit(1)
        }
    }

    // `library.type` is the server's library kind (data).
    private var typeLabel: LocalizedStringResource {
        if library.isAudiobookLibrary { return .libraryKindAudiobooks }
        if library.isMixedLibrary { return .libraryKindMixed }
        if library.isSeriesLibrary { return .libraryKindSeries }
        if library.type == "movies" { return .libraryKindMovies }
        if library.type == "music" { return .libraryKindMusic }
        return .libraryTypeGeneric
    }
}

// MARK: - Library Picker Sheet

/// Sheet listing all libraries available to the active profile. Used for
/// switching the active library from the Libraries tab.
private struct LibraryPickerSheet: View {
    let libraries: [Library]
    let scopedCategory: LibraryMediaCategory?
    let selectedLibraryId: Int?
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(tvOS)
        // tvOS does not support medium detents or presentation drags; render
        // as a full-screen focus-friendly list instead.
        content
        #else
        NavigationStack {
            content
                .toolbar {
                    #if os(macOS)
                    ToolbarItem {
                        Button(.commonDone) { dismiss() }
                    }
                    #else
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(.commonDone) { dismiss() }
                    }
                    #endif
                }
        }
        #if !os(macOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        #endif
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(libraries) { library in
                    LibraryPickerRow(
                        library: library,
                        scopedCategory: scopedCategory,
                        isSelected: library.id == selectedLibraryId,
                        onTap: { onSelect(library.id) }
                    )
                }
            }
            .padding(.horizontal, SiloTheme.padding)
            .padding(.vertical, SiloTheme.padding)
        }
        .siloSheetBackground()
        .navigationTitle(Text(.libraryLibraries))
    }
}

private struct LibraryPickerRow: View {
    let library: Library
    let scopedCategory: LibraryMediaCategory?
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.siloOnSurface.opacity(0.12))
                    Image(systemName: iconName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.siloOnSurface)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(library.name)
                        .font(.siloHeadline)
                        .foregroundColor(.siloOnSurface)
                    if let typeLabel {
                        Text(typeLabel)
                            .font(.siloCaption)
                            .foregroundColor(.siloSecondaryText)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.siloOnSurface)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: SiloTheme.cornerRadius)
                    .fill(isSelected ? Color.siloOnSurface.opacity(0.10) : Color.siloSurfaceElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: SiloTheme.cornerRadius)
                            .stroke(Color.siloOutline, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var iconName: String {
        if library.isAudiobookLibrary { return "book.closed.fill" }
        if library.isMixedLibrary { return "square.stack.3d.up.fill" }
        if library.isSeriesLibrary { return "tv.fill" }
        if library.type == "movies" { return "film.fill" }
        if library.type == "music" { return "music.note" }
        return "square.stack.3d.up.fill"
    }

    /// Nil when the caption would just repeat the media-type scope the picker
    /// opened under — every non-mixed library there shares that type. Mixed
    /// libraries keep their caption since they stand out from the scope.
    private var typeLabel: LocalizedStringResource? {
        if scopedCategory != nil && !library.isMixedLibrary { return nil }
        if library.isAudiobookLibrary { return .libraryTypeAudiobooks }
        if library.isMixedLibrary { return .libraryTypeMixed }
        if library.isSeriesLibrary { return .libraryTypeTv }
        if library.type == "movies" { return .libraryTypeMovies }
        if library.type == "music" { return .libraryTypeMusic }
        return .libraryTypeGeneric
    }
}

#if os(iOS)
/// Whether each library had collections the last time it loaded, by server,
/// acting profile and library, so the iPhone dock shows the right segments on
/// its first frame. The collections include the profile's own, so one
/// profile's answer never decides another's. Unknown libraries, including
/// entries saved without a profile, show Collections.
private enum LibraryCollectionPresence {
    private static let storageKey = "librariesTabHasCollections"

    private static func key(authority: MainTabLibraryAuthority?, libraryId: Int) -> String {
        "\(authority?.serverId ?? "none"):\(authority?.profileId ?? "none"):\(libraryId)"
    }

    static func remembered(authority: MainTabLibraryAuthority?, libraryId: Int, defaults: UserDefaults = .standard) -> Bool {
        let stored = defaults.dictionary(forKey: storageKey) as? [String: Bool]
        return stored?[key(authority: authority, libraryId: libraryId)] ?? true
    }

    static func remember(
        _ hasCollections: Bool,
        authority: MainTabLibraryAuthority?,
        libraryId: Int,
        defaults: UserDefaults = .standard
    ) {
        var stored = defaults.dictionary(forKey: storageKey) as? [String: Bool] ?? [:]
        let key = key(authority: authority, libraryId: libraryId)
        guard stored[key] != hasCollections else { return }
        stored[key] = hasCollections
        defaults.set(stored, forKey: storageKey)
    }
}

/// The library page (Recommended, Browse, Collections) the iPhone Duo last
/// showed, and for which library, kept for this run of the app. Only the
/// last library is kept: a library switch carries the page across as it
/// always has, and a copy of the Libraries tab built for another pose picks
/// the page up only for the library it was showing.
@MainActor
private enum LibraryPageMemory {
    private static var last: (key: String, page: LibraryPageTab)?

    private static func key(authority: MainTabLibraryAuthority?, libraryId: Int) -> String {
        "\(authority?.serverId ?? "none"):\(authority?.profileId ?? "none"):\(libraryId)"
    }

    static func page(authority: MainTabLibraryAuthority?, libraryId: Int) -> LibraryPageTab? {
        guard let last, last.key == key(authority: authority, libraryId: libraryId) else { return nil }
        return last.page
    }

    static func remember(_ page: LibraryPageTab, authority: MainTabLibraryAuthority?, libraryId: Int) {
        last = (key(authority: authority, libraryId: libraryId), page)
    }
}
#endif

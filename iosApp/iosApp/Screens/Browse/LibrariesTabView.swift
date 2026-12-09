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
    /// Sort, Filter and Shuffle for the header on the open iPhone Duo.
    @State private var browseControls = BrowseHeaderControls()
    @Environment(PageDockHost.self) private var dockHost: PageDockHost?
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(AudioPlaybackStore.self) private var audioStore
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
    #if os(iOS)
    @Environment(\.statusColumn) private var statusColumn
    @Environment(\.isSidebarLayout) private var isSidebarLayout
    @Environment(\.systemStatusBand) private var systemStatusBand
    @Environment(\.layoutDirection) private var layoutDirection
    #endif

    init(
        fixedLibraryId: Int? = nil,
        libraryAuthority: MainTabLibraryAuthority? = nil,
        onLibrariesLoaded: ((MainTabLibraryAuthority?, [Library]) -> Void)? = nil
    ) {
        self.fixedLibraryId = fixedLibraryId
        self.libraryAuthority = libraryAuthority
        self.onLibrariesLoaded = onLibrariesLoaded
        let storageKey = librarySelectionStorageKey(fixedLibraryId: fixedLibraryId)
        selectionStorageKey = storageKey
        _storedLibraryId = State(initialValue: storedLibrarySelectionId(for: storageKey))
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
        #if !os(macOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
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
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) {
            notification in
            guard let response = notification.object as? LibrariesResponse else { return }
            acceptRefreshedLibraries(response)
        }
        // The top bar's library selector; the iPhone dock uses a menu.
        .sheet(isPresented: $showPicker) {
            LibraryPickerSheet(
                libraries: visibleLibraries,
                scopedCategory: pickerScopeCategory,
                selectedLibraryId: selectedLibraryId,
                onSelect: selectLibrary
            )
        }
        #if os(iOS)
        .onChange(of: activeLibrary?.id, initial: true) { restoreDuoPage() }
        .onAppear { restoreDuoPage() }
        .onChange(of: selectedTab) { rememberDuoPage() }
        #endif
    }

    #if os(iOS)
    /// Folding, unfolding or turning the iPhone Duo can swap the sidebar
    /// shell for the tab shell, which builds this view afresh. Each pose's
    /// copy takes up the page the last one showed for the same library.
    /// Other iPhones never store a page, so they open on Recommended as
    /// before.
    private var remembersPageAcrossShells: Bool {
        statusColumn != nil || systemStatusBand != nil
    }

    private func restoreDuoPage() {
        guard remembersPageAcrossShells, let library = activeLibrary else { return }
        if let tab = LibraryPageMemory.page(authority: libraryAuthority, libraryId: library.id) {
            let tabs = LibraryDockModel.visibleTabs(hasCollections: LibraryCollectionPresence.remembered(
                authority: libraryAuthority,
                libraryId: library.id
            ))
            if tabs.contains(tab), tab != selectedTab { selectedTab = tab }
        }
        rememberDuoPage()
    }

    private func rememberDuoPage() {
        guard remembersPageAcrossShells, let library = activeLibrary else { return }
        LibraryPageMemory.remember(selectedTab, authority: libraryAuthority, libraryId: library.id)
    }
    #endif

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
        // Switch tab content directly here so we can hoist the top bar + tab
        // selector into a single `safeAreaInset` overlay shared by all three
        // tabs.
        page(selectedTab, activeLibrary: activeLibrary)
            // Forces the whole tab subtree to reset when switching
            // libraries, so stale content never flashes on screen.
            .id("\(activeLibrary.id):\(videoScope(for: activeLibrary)?.rawValue ?? "all")")
            .environment(chromeScrollState)
            #if os(iOS)
            .environment(\.browseHeaderControls, headerHoldsPageControls ? browseControls : nil)
            // Below the header the page runs under the open iPhone Duo's
            // landscape status area, which only reaches as low as the header.
            // The status area is on the physical right in both directions.
            .ignoresSafeArea(
                .container,
                edges: headerHoldsPageControls ? (layoutDirection == .rightToLeft ? .leading : .trailing) : []
            )
            // The open iPhone Duo's header shows the dock's segments, so it
            // reads whether the library has collections as the dock does.
            .task(id: headerHoldsPageControls ? collectionPresenceKey(for: activeLibrary) : nil) {
                guard headerHoldsPageControls else { return }
                await loadCollectionPresence(libraryId: activeLibrary.id, authority: libraryAuthority)
            }
            .onChange(of: headerHoldsPageControls ? activeLibrary.id : nil, initial: true) { _, libraryId in
                if libraryId != nil { showInDock(activeLibrary) }
            }
            #endif
            .safeAreaInset(edge: .top, spacing: 0) {
                topChrome(activeLibrary: activeLibrary)
                    // The title and tab selector share one rounded panel.
                    .pageChromeBacking(
                        scrollState: chromeScrollState,
                        outset: EdgeInsets(top: 0, leading: -8, bottom: -8, trailing: -8)
                    )
                    // Same scroll-driven glass as the Detail page chrome so
                    // the selector and actions stay legible over posters.
                    .background {
                        PageChromeGlass(scrollState: chromeScrollState)
                    }
            }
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

    @ViewBuilder
    private func topChrome(activeLibrary: Library) -> some View {
        if centersHeader {
            // The title and tabs center as one block, the title lined up
            // with the first tab, while they fit side by side.
            ViewThatFits(in: .horizontal) {
                headerStack(activeLibrary: activeLibrary, scrollsTabs: false)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity)
                headerStack(activeLibrary: activeLibrary, scrollsTabs: true)
            }
        } else {
            headerStack(activeLibrary: activeLibrary, scrollsTabs: true)
        }
    }

    private func headerStack(activeLibrary: Library, scrollsTabs: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(iOS)
            if headerHoldsPageControls {
                bandHeaderRow(
                    activeLibrary: activeLibrary,
                    // The same segments the dock and the open portrait
                    // header show for this library, fixed when it opens
                    // (`showInDock`), so a tap never redraws them without
                    // the page it selected.
                    tabs: dock.library?.id == activeLibrary.id
                        ? dock.visibleTabs
                        : LibraryDockModel.visibleTabs(hasCollections: LibraryCollectionPresence.remembered(
                            authority: libraryAuthority,
                            libraryId: activeLibrary.id
                        )),
                    selection: selectedTab,
                    onSelect: { tab in selectedTab = tab },
                    chromeScrollState: chromeScrollState
                )
                if activeLibrary.isMixedLibrary {
                    LibraryVideoScopePicker(selection: $selectedVideoScope)
                }
            } else {
                classicHeaderStack(activeLibrary: activeLibrary, scrollsTabs: scrollsTabs)
            }
            #else
            classicHeaderStack(activeLibrary: activeLibrary, scrollsTabs: scrollsTabs)
            #endif
        }
    }

    @ViewBuilder
    private func classicHeaderStack(activeLibrary: Library, scrollsTabs: Bool) -> some View {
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
        .padding(.top, centersHeader ? SiloTheme.padding : SiloTheme.smallPadding)
        .padding(.bottom, SiloTheme.smallPadding)

        if activeLibrary.isMixedLibrary {
            LibraryVideoScopePicker(selection: $selectedVideoScope)
        }
        LibraryPageTabSelector(selectedTab: $selectedTab, scrolls: scrollsTabs)
            .padding(.bottom, SiloTheme.padding)
    }

    #if os(iOS)
    /// The open iPhone Duo's library header: one row in the band beside the
    /// status area, with the library's name, the page switcher, and the
    /// Browse page's Sort and Filter, in place of a header over a separate
    /// tab row or a dock above the tab bar. The status area leaves the row
    /// too little room in portrait for Search, Remote and Profile as well;
    /// they show only where they fit, and stay on the other root pages.
    private var headerHoldsPageControls: Bool {
        systemStatusBand != nil
    }

    private func bandHeaderRow(
        activeLibrary: Library,
        tabs: [LibraryPageTab],
        selection: LibraryPageTab,
        onSelect: @escaping (LibraryPageTab) -> Void,
        chromeScrollState: PageChromeScrollState
    ) -> some View {
        LibraryBandHeaderRow(
            library: activeLibrary,
            canSwitch: canSwitchLibraries,
            onLibraryTap: { showPicker = true },
            tabs: tabs,
            selection: selection,
            onSelect: onSelect,
            controls: browseControls,
            showsPageControls: selection == .library,
            chromeScrollState: chromeScrollState,
            actions: {
                TabTopBarActions(
                    onSearch: { router.navigate(to: .search) },
                    onOpenSettings: { router.navigate(to: .settings) },
                    onOpenRequests: { router.navigate(to: .requestsHub) },
                    onSwitchProfile: { router.switchProfile() },
                    onSignOut: { router.signOutAndReset() },
                    chromeScrollState: chromeScrollState
                )
            }
        )
        .systemStatusBandHeaderRow()
        .padding(.horizontal, SiloTheme.padding)
        .padding(.top, SiloTheme.smallPadding)
        .padding(.bottom, SiloTheme.smallPadding)
    }
    #endif

    #if os(iOS)
    // MARK: - iPhone dock layout

    /// iPhone in tab layout (including the folded iPhone Duo cover screen)
    /// shows one page at a time under a plain header and switches pages from
    /// the dock. Open iPhone Duo sidebar, iPad, Mac and Apple TV keep the
    /// header tab-selector layout.
    private var usesDockLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !isSidebarLayout
    }

    private func pageID(for library: Library) -> String {
        "\(library.id):\(videoScope(for: library)?.rawValue ?? "all")"
    }

    private func dockedContent(activeLibrary: Library) -> some View {
        let id = pageID(for: activeLibrary)
        let chrome = pageChromeStates[selectedTab] ?? chromeScrollState
        return dockPages(activeLibrary: activeLibrary)
            // Forces every page to reset when switching libraries, so stale
            // content never flashes on screen.
            .id(id)
            .environment(\.browseHeaderControls, headerHoldsPageControls ? browseControls : nil)
            .safeAreaInset(edge: .top, spacing: 0) {
                Group {
                    if headerHoldsPageControls {
                        VStack(alignment: .leading, spacing: 0) {
                            bandHeaderRow(
                                activeLibrary: activeLibrary,
                                tabs: dock.visibleTabs,
                                selection: dock.selectedTab,
                                onSelect: { dock.select($0) },
                                chromeScrollState: chrome
                            )
                            if activeLibrary.isMixedLibrary {
                                LibraryVideoScopePicker(selection: $selectedVideoScope)
                            }
                        }
                    } else {
                        dockHeader(activeLibrary: activeLibrary)
                    }
                }
                .background {
                    PageChromeGlass(scrollState: chrome)
                }
            }
            // Exactly one dock shows: here, or in the tab bar's slot. The
            // open iPhone Duo's header holds the switcher instead.
            .floatingPageDock(dock, isShown: !dockIsInSlot && !headerHoldsPageControls)
            .onAppear {
                configureDock(activeLibrary: activeLibrary)
                isDockVisible = true
                if !headerHoldsPageControls { dockHost?.present(dock) }
            }
            .onDisappear {
                isDockVisible = false
                dockHost?.withdraw(dock)
            }
            // Folding or unfolding moves the switcher between the header and
            // the dock, so the tab bar hosts the dock only while it shows.
            .onChange(of: isDockVisible && !headerHoldsPageControls) { _, hostsDock in
                if hostsDock {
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
                // As when every switch built the page afresh: Browse on
                // screen is left as it is, and reads again the next time it
                // is switched to. A page not yet built reads afresh anyway.
                if mountedTabs.contains(.library) { browseIsStale = true }
            }
            .onChange(of: id) {
                // The new library's pages start at their tops, read afresh.
                browseIsStale = false
                mountedTabs = [selectedTab]
                for state in pageChromeStates.values { state.update(0) }
            }
            .onChange(of: activeLibrary) { showInDock(activeLibrary) }
            .onChange(of: visibleLibraries) { dock.libraries = visibleLibraries }
            .task(id: collectionPresenceKey(for: activeLibrary)) {
                await loadCollectionPresence(libraryId: activeLibrary.id, authority: libraryAuthority)
            }
            // Read each time the library becomes active and after a refresh;
            // a newer read cancels an older one before it can land.
            .task(id: "\(countKey(for: activeLibrary))#\(countRefreshes)") {
                await loadLibraryCount(activeLibrary, key: countKey(for: activeLibrary), authority: libraryAuthority)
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

    /// The library's name with its size, the shared actions, and the
    /// Movies/Series switch of a mixed library.
    private func dockHeader(activeLibrary: Library) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: activeLibrary.name)
                        .font(.siloTitle)
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(1)
                    Text(dockCaption(for: activeLibrary))
                        .font(.siloCaption)
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .pageChromeBacking(
                    scrollState: pageChromeStates[selectedTab] ?? chromeScrollState,
                    outset: EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
                )
                .pageChromeTitleFadesOut(scrollState: pageChromeStates[selectedTab] ?? chromeScrollState)

                Spacer(minLength: 8)

                TabTopBarActions(
                    onSearch: { router.navigate(to: .search) },
                    onOpenSettings: { router.navigate(to: .settings) },
                    onOpenRequests: { router.navigate(to: .requestsHub) },
                    onSwitchProfile: { router.switchProfile() },
                    onSignOut: { router.signOutAndReset() },
                    chromeScrollState: pageChromeStates[selectedTab] ?? chromeScrollState
                )
            }
            .systemStatusBandHeaderRow()
            .padding(.horizontal, SiloTheme.padding)
            .padding(.top, SiloTheme.smallPadding + (statusColumn == nil ? 0 : 6))
            .padding(.bottom, SiloTheme.smallPadding)

            if activeLibrary.isMixedLibrary {
                LibraryVideoScopePicker(selection: $selectedVideoScope)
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

    /// The tab bar shows the dock in its accessory slot (iOS 26.1 and
    /// later) unless a now-playing bar holds the slot or navigation lives in
    /// the folded iPhone Duo status column.
    private var dockIsInSlot: Bool {
        guard statusColumn == nil, PageDockHost.slotIsAvailable, isDockVisible,
              let dockHost, dockHost.dock === dock else { return false }
        return !NowPlayingShelf.hasActiveAccessory(control: siloControl, audio: audioStore)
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

    /// The iPhone Duo's cover screen moves the header actions into the
    /// status column, leaving the title and tabs alone in a rounded panel.
    private var centersHeader: Bool {
        #if os(iOS)
        statusColumn != nil
        #else
        false
        #endif
    }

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

// MARK: - Top Bar

/// Plex-style top bar: library selector on the left, shared action icons
/// (search / profile) on the right.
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
        .systemStatusBandHeaderRow()
    }
}

#if os(iOS)
/// The open iPhone Duo's one-row library header: the library's name (which
/// opens the library picker), the page switcher, the Browse page's Sort and
/// Filter, and Search, Remote and Profile where the row has room for them.
private struct LibraryBandHeaderRow<Actions: View>: View {
    let library: Library
    let canSwitch: Bool
    let onLibraryTap: () -> Void
    let tabs: [LibraryPageTab]
    let selection: LibraryPageTab
    let onSelect: (LibraryPageTab) -> Void
    let controls: BrowseHeaderControls
    /// Sort and Filter act on the Browse page; elsewhere they keep their
    /// room, hidden, so the switcher never moves.
    let showsPageControls: Bool
    let chromeScrollState: PageChromeScrollState
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(showsActions: true)
            row(showsActions: false)
        }
    }

    private func row(showsActions: Bool) -> some View {
        HStack(spacing: 8) {
            SidebarToggleButton(chromeScrollState: chromeScrollState)
            title
            Spacer(minLength: 0)
            LibraryBandSwitch(tabs: tabs, selection: selection, onSelect: onSelect)
            Spacer(minLength: 0)
            pageControls
            if showsActions {
                actions()
            }
        }
    }

    private var title: some View {
        // The sidebar lists every library itself, so there it is a plain title.
        Group {
            if canSwitch {
                Button(action: onLibraryTap) { titleLabel }
                    .buttonStyle(.plain)
            } else {
                titleLabel
            }
        }
        .accessibilityAddTraits(.isHeader)
        .pageChromePill(scrollState: chromeScrollState, sideOutset: (leading: 10, trailing: 14))
    }

    private var titleLabel: some View {
        HStack(spacing: 6) {
            // The row is shared with the switcher, so a long name shrinks a
            // little before it truncates.
            Text(verbatim: library.name)
                .rootPageTitleFont()
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if canSwitch {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
        .frame(minHeight: SiloTheme.topBarIconHitSize)
        .contentShape(Rectangle())
    }

    private var pageControls: some View {
        let isShown = showsPageControls && controls.viewModel != nil
        return HStack(spacing: 8) {
            Menu {
                if let viewModel = controls.viewModel {
                    BrowseSortMenuItems(viewModel: viewModel)
                }
                if let shuffle = controls.shuffle {
                    Section {
                        Button(action: shuffle) {
                            Label {
                                Text(.libraryShufflePill)
                            } icon: {
                                Image(systemName: "shuffle")
                            }
                        }
                    }
                }
            } label: {
                circleIcon("arrow.up.arrow.down")
            }
            .menuOrder(.fixed)
            .accessibilityLabel(Text(.librarySortBy))

            Button(action: controls.requestFilters) {
                circleIcon("line.3.horizontal.decrease")
                    .overlay(alignment: .topTrailing) {
                        let count = controls.viewModel?.filterState.activeFacetCount ?? 0
                        if count > 0 {
                            Text(verbatim: "\(count)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.siloBackground)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.siloOnSurface))
                                .fixedSize()
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.libraryFilterPill))
        }
        .opacity(isShown ? 1 : 0)
        .allowsHitTesting(isShown)
        .accessibilityHidden(!isShown)
    }

    private func circleIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color.siloOnSurface)
            .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
            .siloGlass(in: Circle())
            .contentShape(Circle())
    }
}

/// The library's pages (Recommended, Browse, Collections) as one capsule
/// of segments, for the open iPhone Duo's header row.
private struct LibraryBandSwitch: View {
    let tabs: [LibraryPageTab]
    let selection: LibraryPageTab
    let onSelect: (LibraryPageTab) -> Void

    @Namespace private var fill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                segment(tab)
            }
        }
        .padding(4)
        .siloGlass(in: Capsule())
        .fixedSize()
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: selection)
    }

    private func segment(_ tab: LibraryPageTab) -> some View {
        let isSelected = tab == selection
        return Button {
            onSelect(tab)
        } label: {
            // Each segment is as wide as its label in the selected weight, so
            // none moves when the selection does.
            ZStack {
                Text(tab.dockTitle)
                    .font(.siloCaption.weight(.bold))
                    .hidden()
                Text(tab.dockTitle)
                    .font(.siloCaption.weight(isSelected ? .bold : .semibold))
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            // Grows with larger text rather than clipping it.
            .frame(minHeight: 32)
            .foregroundStyle(isSelected ? Color.siloBackground : Color.siloOnSurface)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color.siloOnSurface)
                        .matchedGeometryEffect(id: "selection", in: fill)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tab.dockTitle))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

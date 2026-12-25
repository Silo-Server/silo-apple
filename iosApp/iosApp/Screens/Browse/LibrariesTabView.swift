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
        case .movies: return LibraryIcon.movies
        case .series: return LibraryIcon.series
        case .audiobooks: return LibraryIcon.books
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
func mixedLibraryVideoScope(libraryType: String, selection: LibraryMediaScope) -> LibraryMediaScope? {
    SiloMediaType.isMixedLibrary(libraryType) ? selection : nil
}

struct LibraryVideoScopePicker: View {
    @Binding var selection: LibraryMediaScope

    var body: some View {
        Picker(selection: $selection) {
            Text(.filtersValueMovie).tag(LibraryMediaScope.movie)
            Text(.filtersValueSeries).tag(LibraryMediaScope.series)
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
    let videoScope: LibraryMediaScope
}

/// Root of the Libraries tab.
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
    @State private var selectedVideoScope: LibraryMediaScope = .movie
    @State private var isLoading = true
    @State private var error: ErrorState?
    @State private var navPrefs = AppNavPreferences.shared
    /// Feeds the glass strip behind the hoisted top chrome. Tab content reads
    /// it from the environment so each tab's ScrollView can report its offset.
    @State private var chromeScrollState = PageChromeScrollState()
    #if os(iOS)
    /// The iPhone dock layout keeps every page it has shown alive, so each
    /// keeps its scroll position, and gives each its own chrome state, so
    /// the header's glass follows the page on screen.
    @State private var hasCollections = true
    @State private var mountedTabs: Set<LibraryPageTab> = []
    @State private var pageChromeStates: [LibraryPageTab: PageChromeScrollState] = Dictionary(
        uniqueKeysWithValues: LibraryPageTab.allCases.map { ($0, PageChromeScrollState()) }
    )
    @State private var scrollToTopRequests: [LibraryPageTab: Int] = [:]
    /// Browse stays mounted while hidden; a title changed meanwhile marks it
    /// for a reload the next time it is selected.
    @State private var browseReloadRequests = 0
    @State private var browseIsStale = false
    /// Exact sizes by server, profile, library and Movies/Series scope, for
    /// the header caption.
    @State private var libraryCounts: [String: Int] = [:]
    /// Titles the Browse page's filters leave, by the same keys, while its
    /// filters or letter narrow the list.
    @State private var filteredCounts: [String: BrowseViewModel.FilteredTotal] = [:]
    /// Bumped when a page or the library list is refreshed, to read the
    /// header's count again.
    @State private var countRefreshes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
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
            } else {
                placeholder
                    #if os(iOS)
                    .siloRootLeadingTitle(AppTab.libraries.title)
                    .siloToolbarColorSchemeDark()
                    .siloRootToolbar()
                    #endif
            }
        }
        .siloPageBackground()
        .task(id: libraryRootScopeID(
            fixedLibraryId: fixedLibraryId,
            authority: libraryAuthority
        )) {
            navPrefs.refresh()
            storedLibraryId = requestedPresentation?.libraryId ?? storedLibrarySelectionId(for: selectionStorageKey)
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
            guard let presentation = requestedPresentation else { return }
            if let fixedLibraryId, fixedLibraryId != presentation.libraryId { return }
            selectedTab = presentation.tab
            selectedVideoScope = presentation.videoScope
            if fixedLibraryId == nil {
                storedLibraryId = presentation.libraryId
                if visibleLibraries.contains(where: { $0.id == presentation.libraryId }) {
                    selectLibrary(presentation.libraryId)
                } else {
                    applyLibrarySelection()
                }
            }
        }
        .onChange(of: currentPresentationState, initial: true) { _, state in
            guard let state else { return }
            onPresentationStateChange?(state)
        }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) {
            notification in
            guard let response = (notification.object as? StartupContentPrefetcher.LibraryUpdate)?.current else { return }
            acceptRefreshedLibraries(response)
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if let error, visibleLibraries.isEmpty {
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

    private func selectLibrary(_ id: Int) {
        selectedLibraryId = id
        #if os(iOS)
        // In the same update as the switch, so the new library's first frame
        // already has its full dock.
        if let library = visibleLibraries.first(where: { $0.id == id }) {
            updateSections(for: library)
        }
        #endif
        persistLibrarySelection(id)
        StartupContentPrefetcher.prefetchLibraryLanding(libraryId: id)
    }

    @ViewBuilder
    private func loadedContent(activeLibrary: Library) -> some View {
        #if os(iOS)
        dockedContent(activeLibrary: activeLibrary)
        #else
        page(selectedTab, activeLibrary: activeLibrary)
            // Forces the whole tab subtree to reset when switching
            // libraries, so stale content never flashes on screen.
            .id("\(activeLibrary.id):\(videoScope(for: activeLibrary)?.rawValue ?? "all")")
            .environment(chromeScrollState)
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
            LibraryRecommendedView(
                libraryId: activeLibrary.id,
                mediaScope: videoScope(for: activeLibrary),
                collectionScope: .ofCollections(in: activeLibrary, view: videoScope(for: activeLibrary))
            )
        case .library:
            #if os(tvOS)
            TVLibraryGridView(
                libraryId: activeLibrary.id,
                libraryName: activeLibrary.name,
                libraryType: activeLibrary.type,
                mediaScope: videoScope(for: activeLibrary),
                showsHeader: false
            )
            #else
            BrowseView(libraryId: activeLibrary.id, title: nil, showsSearchShortcut: false, libraryType: activeLibrary.type, mediaScope: videoScope(for: activeLibrary))
            #endif
        case .collections:
            #if os(tvOS)
            TVLibraryCollectionsView(library: activeLibrary, mediaScope: videoScope(for: activeLibrary), onMoveUp: nil)
            #else
            LibraryCollectionsView(
                libraryId: activeLibrary.id,
                mediaScope: .ofCollections(in: activeLibrary, view: videoScope(for: activeLibrary))
            )
            #endif
        }
    }

    #if !os(iOS)
    @ViewBuilder
    private func topChrome(activeLibrary: Library) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            LibrariesTopBar(
                activeLibrary: activeLibrary,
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
    // MARK: - iOS library menu

    private var isPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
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
            .siloRootToolbar(minimizesNavigationBar: isPhone) {
                librarySectionsToolbarMenu
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if activeLibrary.isMixedLibrary {
                    LibraryVideoScopePicker(selection: $selectedVideoScope)
                        .padding(.top, SiloTheme.smallPadding)
                        .padding(.bottom, SiloTheme.smallPadding)
                }
            }
            .onChange(of: selectedTab, initial: true) {
                guard isPhone else { return }
                mountedTabs.insert(selectedTab)
                if selectedTab == .library, browseIsStale {
                    browseIsStale = false
                    browseReloadRequests += 1
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
                if mountedTabs.contains(.library) { browseIsStale = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: .metadataItemDidChange)) { note in
                // Only phones remember hidden tabs. A visible iPad grid needs the same reload.
                guard selectedTab == .library, let event = note.object as? MetadataItemChangeEvent,
                      event.libraryId == nil || event.libraryId == activeLibrary.id else { return }
                browseIsStale = false
                browseReloadRequests += 1
            }
            .onChange(of: id) {
                browseIsStale = false
                mountedTabs = isPhone ? [selectedTab] : []
                for state in pageChromeStates.values { state.update(0) }
            }
            .onChange(of: activeLibrary, initial: true) { updateSections(for: activeLibrary) }
            .task(id: collectionPresenceKey(for: activeLibrary)) {
                guard isPhone else { return }
                await loadCollectionPresence(libraryId: activeLibrary.id, authority: libraryAuthority)
            }
            .task(id: "\(countKey(for: activeLibrary))#\(countRefreshes)") {
                await loadLibraryCount(activeLibrary, key: countKey(for: activeLibrary), authority: libraryAuthority)
            }
    }

    private var librarySectionsToolbarMenu: some View {
        SectionToolbarMenu(
            title: selectedTab.dockTitle,
            systemImage: toolbarIcon(for: selectedTab),
            usesAccessibilitySize: typeSize.isAccessibilitySize
        ) { close in
            Section {
                Picker(selection: Binding(
                    get: { selectedTab },
                    set: { tab in
                        if selectedTab == tab {
                            scrollToTopRequests[tab, default: 0] += 1
                        } else {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                selectedTab = tab
                            }
                        }
                        close()
                    }
                )) {
                    ForEach(LibraryPageTab.allCases.filter { $0 != .collections || hasCollections }) { tab in
                        Label(tab.dockTitle, systemImage: toolbarIcon(for: tab))
                            .tag(tab)
                    }
                } label: {
                    Text(.libraryPageA11YSections)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            let choices = switchableLibraries
            if choices.count > 1, let selectedLibraryId {
                LibraryDockLibraryMenu(libraries: choices, selectedID: selectedLibraryId) { id in
                    close()
                    guard id != selectedLibraryId, switchableLibraries.contains(where: { $0.id == id }) else { return }
                    if fixedLibraryId != nil {
                        router.activeDestinationID = .library(id)
                    } else {
                        selectLibrary(id)
                    }
                }
            }
        }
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

    /// iPad mounts only the selected page so Collections refreshes on return.
    /// iPhone keeps visited pages mounted to preserve their scroll positions.
    /// Put the selected page first so its scroll view drives tab bar minimization.
    private func dockPages(activeLibrary: Library) -> some View {
        let ordered = [selectedTab] + LibraryPageTab.allCases.filter { $0 != selectedTab }
        return ZStack {
            ForEach(ordered) { tab in
                if tab == selectedTab || mountedTabs.contains(tab) {
                    let isSelected = tab == selectedTab
                    page(tab, activeLibrary: activeLibrary)
                        .environment(pageChromeStates[tab] ?? chromeScrollState)
                        .environment(\.libraryPageScrollToTopRequest, scrollToTopRequests[tab, default: 0])
                        .environment(\.libraryPageReloadRequest, tab == .library ? browseReloadRequests : nil)
                        .environment(\.libraryPageRefreshCount, $countRefreshes)
                        .environment(\.libraryPageFilteredCount, filteredCountBinding(for: tab, library: activeLibrary))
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
        if library.isAudiobookLibrary { return .settingsManifestSearchMediaScopeOptionBook }
        if library.isMixedLibrary { return .libraryKindMixed }
        if library.isSeriesLibrary { return .libraryKindSeries }
        if library.isMovieLibrary { return .libraryKindMovies }
        if library.isMusicLibrary { return .libraryKindMusic }
        return .libraryTypeGeneric
    }

    private func filteredCountBinding(
        for tab: LibraryPageTab,
        library: Library
    ) -> Binding<BrowseViewModel.FilteredTotal?>? {
        guard tab == .library else { return nil }
        return $filteredCounts[countKey(for: library)]
    }

    /// Names a count by the acting server and profile as well as the library
    /// and scope, so a reused view never shows another session's count.
    private func countKey(for library: Library) -> String {
        "\(libraryRootScopeID(fixedLibraryId: fixedLibraryId, authority: libraryAuthority))|\(pageID(for: library))"
    }

    /// Keep the available pages stable while a library is open.
    private func updateSections(for library: Library) {
        hasCollections = !isPhone || LibraryCollectionPresence.remembered(
            authority: libraryAuthority,
            libraryId: library.id
        )
        if !hasCollections, selectedTab == .collections {
            selectedTab = .recommended
        }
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
        var query = CatalogQueryBuilder.libraryProbe(
            libraryId: library.id, mediaType: .from(libraryType: library.type)
        )
        query.skipTotal = false
        if let scope = videoScope(for: library) { query.type = scope.rawValue }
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

    private func videoScope(for library: Library) -> LibraryMediaScope? {
        mixedLibraryVideoScope(libraryType: library.type, selection: selectedVideoScope)
    }

    private var activeLibrary: Library? {
        visibleLibraries.first(where: { $0.id == selectedLibraryId })
    }

    #if os(iOS)
    /// The menu mirrors the sidebar even when the current page is a direct
    /// library destination and the sidebar has been collapsed.
    private var switchableLibraries: [Library] {
        visibleLibrariesForRoot(libraries, fixedLibraryId: nil, showAudiobooks: navPrefs.showAudiobooks)
    }
    #endif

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

/// Library header title on macOS.
private struct LibrariesTopBar: View {
    let activeLibrary: Library
    let chromeScrollState: PageChromeScrollState

    var body: some View {
        HStack(spacing: 12) {
            LibrarySelectorButton(library: activeLibrary)
                .pageChromePill(
                    scrollState: chromeScrollState,
                    sideOutset: (leading: 10, trailing: 14)
                )
                .padding(.leading, 8)

            Spacer(minLength: 8)
        }
        .clearsWindowControls()
    }
}
#endif

/// Library title and kind subtitle shown in the macOS library header.
private struct LibrarySelectorButton: View {
    let library: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(library.name)
                .font(.siloTitle)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
            Text(typeLabel)
                .font(.siloCaption)
                .foregroundStyle(Color.siloSecondaryText)
                .lineLimit(1)
        }
    }

    // `library.type` is the server's library kind (data).
    private var typeLabel: LocalizedStringResource {
        if library.isAudiobookLibrary { return .settingsManifestSearchMediaScopeOptionBook }
        if library.isMixedLibrary { return .libraryKindMixed }
        if library.isSeriesLibrary { return .libraryKindSeries }
        if library.isMovieLibrary { return .libraryKindMovies }
        if library.type == "music" { return .libraryKindMusic }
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
#endif

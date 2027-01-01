#if os(tvOS)
import SwiftUI

/// Grid + letter-rail view for a single library on tvOS.
///
/// Can be entered either from the landing page (with a pre-applied filter,
/// e.g. genre=Action) or directly (`TVLibraryFilter.none`) for a full browse.
/// The letter rail always sits on the right and modifies `namePrefix` on the
/// current filter, so "Action / T" is a valid composite state.
struct TVLibraryGridView: View {
    let libraryId: Int
    let libraryName: String
    let libraryType: String
    let mediaScope: LibraryVideoScope?
    let initialFilter: CatalogFilterState
    let subtitle: String?
    /// Pushed full-screen entries render the big library header; Skyline
    /// pill embeds hide it — the top bar + pill row already say where the
    /// user is.
    let showsHeader: Bool
    /// The A–Z jump rail only makes sense for title-sorted browsing; the
    /// Recently Added pill turns it off.
    let showsAlphabetRail: Bool
    /// Top inset before the first content. Pushed entries keep the compact
    /// default; pill embeds pass the Skyline chrome clearance.
    let topContentInset: CGFloat
    /// Focus hand-down token from the root shell. Embedded Browse tabs use this
    /// to land on the control row after the top menu hands focus to content.
    let focusRequest: Int
    /// Deferred focus claims are dropped while the top menu is focused so async
    /// page work never yanks focus back into Browse.
    let isTopMenuFocused: Bool
    /// Boundary hand-up from the control row to the root top menu. Nil for
    /// pushed grid routes where the root menu is not visible.
    let onTopMenuFocusRequest: (() -> Void)?

    @State private var modelSlot = LazyModel<TVLibraryGridViewModel>()
    @State private var openPanel: TVBrowsePanel? = nil
    @State private var controlFocusRequest = 0
    @State private var gridFocusRequest = 0
    @State private var lastShellFocusRequest = 0
    @State private var scroll = TVLibraryScroll()
    @State private var shuffleLauncher = ShuffleLauncher()

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    init(
        libraryId: Int,
        libraryName: String,
        libraryType: String,
        mediaScope: LibraryVideoScope? = nil,
        initialFilter: CatalogFilterState = .none,
        subtitle: String? = nil,
        showsHeader: Bool = true,
        showsAlphabetRail: Bool = true,
        topContentInset: CGFloat = SiloTheme.smallPadding,
        focusRequest: Int = 0,
        isTopMenuFocused: Bool = false,
        onTopMenuFocusRequest: (() -> Void)? = nil
    ) {
        self.libraryId = libraryId
        self.libraryName = libraryName
        self.libraryType = libraryType
        self.mediaScope = mediaScope
        self.initialFilter = initialFilter
        self.subtitle = subtitle
        self.showsHeader = showsHeader
        self.showsAlphabetRail = showsAlphabetRail
        self.topContentInset = topContentInset
        self.focusRequest = focusRequest
        self.isTopMenuFocused = isTopMenuFocused
        self.onTopMenuFocusRequest = onTopMenuFocusRequest
    }

    private var viewModel: TVLibraryGridViewModel {
        modelSlot.value {
            TVLibraryGridViewModel(
                libraryId: libraryId,
                libraryType: libraryType,
                mediaScope: mediaScope,
                initialFilter: initialFilter
            )
        }
    }

    /// A library shuffle has no media type, so the Movies or Series view of
    /// a mixed library would shuffle titles of both types.
    private var canShuffle: Bool {
        mediaScope == nil
            && ShuffleAvailability.isShuffleLibraryType(libraryType)
            && ShuffleFeatureStore.shared.supports(.library)
    }

    var body: some View {
        // Center the rail in the grid's trailing inset. Expanding a letter
        // leaves every poster and its native focus target in place.
        ZStack(alignment: .trailing) {
            gridColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusSection()

            if showsAlphabetRail, viewModel.filter.sort == .title {
                TVAlphabetRail(
                    selected: viewModel.filter.namePrefix,
                    availableLetters: viewModel.availableLetters
                ) { prefix in
                    Task { await viewModel.jumpToPrefix(prefix) }
                }
                .frame(width: SiloTheme.safePadding)
            }
        }
        .environment(\.browseLibraryId, libraryId)
        .tvFocusCover(item: openPanel) { panel in
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                panelOverlay(panel)
            }
        }
        .siloBackground()
        .task {
            await viewModel.loadInitial()
            await viewModel.loadFacetsIfNeeded()
        }
        .task(id: viewModel.letterIndexQuery) {
            guard showsAlphabetRail, viewModel.filter.namePrefix == nil else { return }
            await viewModel.loadLetterIndex()
        }
        .onDisappear { viewModel.cancelPosterPrefetch() }
    }

    @ViewBuilder
    private func panelOverlay(_ panel: TVBrowsePanel) -> some View {
        switch panel {
        case .sort:
            TVBrowseSortPanel(
                options: CatalogSortKey.available(
                    for: CatalogSortKey.sortMediaType(viewModel.mediaType, filter: viewModel.filter),
                    shownRatingSources: RatingSourcesStore.shared.shown,
                    current: viewModel.filter.sort
                ),
                current: viewModel.filter.sort,
                order: viewModel.filter.effectiveOrder,
                onSelect: { key in
                    if let key { Task { await viewModel.setSort(key) } }
                    openPanel = nil
                },
                onClose: { openPanel = nil }
            )
        case .filter:
            TVBrowseFilterPanel(
                mediaType: viewModel.mediaType,
                facets: viewModel.facets ?? CatalogFacets(),
                initial: viewModel.filter,
                preserveEnabled: viewModel.preserveEnabled,
                onApply: { state in Task { await viewModel.applyFilter(state) } },
                onPreserveChange: { viewModel.setPreserveEnabled($0) },
                onClose: { openPanel = nil }
            )
        }
    }

    // MARK: - Grid column

    private var gridColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                if showsHeader {
                    header
                        .padding(.horizontal, SiloTheme.safePadding)
                        .padding(.top, topContentInset)
                } else {
                    Color.clear
                        .frame(height: topContentInset)
                }

                TVBrowseControlRow(
                    sortLabel: viewModel.filter.sort.label,
                    sortDirection: viewModel.filter.sort.directionLabel(for: viewModel.filter.effectiveOrder),
                    filterCount: viewModel.filter.activeFacetCount,
                    focusRequest: controlFocusRequest,
                    onMoveUp: onTopMenuFocusRequest,
                    onMoveDown: claimGridFocus,
                    onSort: { openPanel = .sort },
                    onFilter: { openPanel = .filter },
                    onShuffle: canShuffle ? {
                        shuffleLauncher.start(ShuffleScopeRequest(kind: .library, id: String(libraryId)), router: router)
                    } : nil,
                    isShuffleStarting: shuffleLauncher.isStarting
                )
                .padding(.horizontal, SiloTheme.safePadding)
                .shuffleFailureAlert(shuffleLauncher)

                if viewModel.items.isEmpty && viewModel.isLoading {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(), spacing: 40),
                            count: AdaptiveColumns.tvPosterCount(
                                standardCount: 6,
                                posterSize: UICustomizationPreferences.shared.cardPresentation.posterSize
                            )
                        ),
                        spacing: 60
                    ) {
                        ForEach(0..<12, id: \.self) { _ in
                            PosterSkeletonCard(aspect: viewModel.mediaType == .audiobook ? .square : .poster)
                        }
                    }
                    .padding(.horizontal, SiloTheme.safePadding)
                } else if let error = viewModel.error, viewModel.items.isEmpty {
                    ErrorView(state: error, onRetry: { Task { await viewModel.loadInitial() } })
                } else if viewModel.items.isEmpty {
                    // A full-width focus section: the centered Clear filters
                    // button sits outside the straight-down path from the
                    // left-aligned Sort/Filter pills, so Down only finds it
                    // by entering this section.
                    emptyState
                        .frame(maxWidth: .infinity, minHeight: 400)
                        .focusSection()
                } else {
                    TVCatalogGrid(
                        items: viewModel.items,
                        isLoading: viewModel.isLoading,
                        hasMore: viewModel.hasMore,
                        onItemTap: { item in
                            router.navigate(to: .itemDetail(browseItem: item, libraryId: libraryId))
                        },
                        onNearEnd: { _ in
                            Task { await viewModel.loadMoreIfNeeded() }
                        },
                        aspectOverride: viewModel.pager == nil ? nil : (viewModel.mediaType == .audiobook ? .square : .poster),
                        focusRequest: gridFocusRequest,
                        onRowVisibilityChange: { range, isVisible in
                            viewModel.setPosterRowVisibility(range, isVisible: isVisible)
                        },
                        pager: viewModel.pager,
                        pageRevision: viewModel.pageRevision,
                        libraryScroll: scroll
                    )
                    .padding(.horizontal, SiloTheme.safePadding)
                }
            }
            .padding(.bottom, 48)
        }
        .scrollTargetBehavior(TVLibraryLanding(scroll: scroll))
        .modifier(TVMenuEntryScroll(request: focusRequest, isTopMenuFocused: isTopMenuFocused, onReady: noteShellFocusRequest))
    }

    // MARK: - Focus routing

    private func noteShellFocusRequest(_ request: Int) {
        guard request > 0, request != lastShellFocusRequest else { return }
        lastShellFocusRequest = request
        guard !isTopMenuFocused else { return }
        controlFocusRequest += 1
    }

    private func claimGridFocus() {
        guard !viewModel.items.isEmpty else { return }
        gridFocusRequest += 1
    }

    // MARK: - Empty state

    /// An empty library has nothing to act on, so it stays inert; the
    /// control row and letter rail keep the page focusable. Filters that
    /// match nothing add one native Clear filters button, which Down from the
    /// control row and Left from the letter rail both reach through the
    /// focus engine.
    @ViewBuilder
    private var emptyState: some View {
        switch viewModel.emptyReason {
        case .libraryEmpty:
            EmptyStateView(
                icon: LibraryIcon.forMediaType(libraryType),
                title: AppLanguage.string(.libraryEmpty, locale: locale),
                subtitle: AppLanguage.string(.libraryEmptyBody, locale: locale)
            )
        case .noFilterMatches:
            TVNoFilterMatchesView(onClear: clearFilters)
        }
    }

    private func clearFilters() {
        // The reload removes this button, so hand focus to the control row's
        // first pill instead of leaving the focus engine to guess.
        controlFocusRequest += 1
        Task { await viewModel.clearFilters() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(libraryName)
                .font(.system(size: 64, weight: .bold))
                .foregroundColor(.siloOnSurface)

            if let prefix = viewModel.filter.namePrefix {
                // "#" is the rail's number-or-symbol prefix (data).
                Text(prefix == "#" ? LocalizedStringResource.libraryStartsWithSymbol : .libraryStartsWithLetter(prefix))
                    .font(.siloHeadline)
                    .foregroundColor(.siloSecondaryText)
            } else if let subtitle {
                Text(subtitle)
                    .font(.siloHeadline)
                    .foregroundColor(.siloSecondaryText)
            } else if let total = totalLabel {
                Text(total)
                    .font(.siloHeadline)
                    .foregroundColor(.siloSecondaryText)
            }
        }
    }

    private var totalLabel: LocalizedStringResource? {
        guard !viewModel.items.isEmpty else { return nil }
        if let total = viewModel.pager?.total { return .libraryTitleCount(count: total, LocaleFormat.groupedCount(total)) }
        let count = viewModel.items.count
        return viewModel.hasMore
            ? .libraryTitleCountMore(count: count, LocaleFormat.groupedCount(count))
            : .libraryTitleCount(count: count, LocaleFormat.groupedCount(count))
    }
}

/// During a held direction tvOS releases card focus and scrolls the page
/// freely. It restores focus after deceleration, sometimes asking for a
/// second, short scroll even though the chosen poster is already visible.
@MainActor
final class TVLibraryScroll {
    private var start: CFTimeInterval?
    private var origin: CGFloat = 0
    private var previousY: CGFloat = 0
    private var lastStep: CGFloat = 0
    private var coasting = false
    private var landing: CGFloat?
    private var adjusting = false

    func leftGrid(at y: CGFloat, time: CFTimeInterval) {
        landing = nil
        start = time
        origin = y
        previousY = y
        lastStep = 0
        coasting = false
    }

    func reset() {
        start = nil
        landing = nil
    }

    func landed(at y: CGFloat, visible: Bool, time: CFTimeInterval) {
        defer { start = nil }
        guard let start, visible, time - start > 0.4, abs(y - origin) > 500 else { landing = nil; return }
        landing = y
    }

    func target(for proposed: CGFloat) -> CGFloat {
        defer { landing = nil }
        guard let landing, abs(landing - proposed) < 105 else { return proposed }
        return landing
    }

    // The native index advances by relative steps during a hold. On release
    // tvOS animates to an absolute destination. Adding distance during that
    // animation would overshoot it and then rebound on the following frame.
    func advance(_ page: UIScrollView, time: CFTimeInterval) {
        guard let start, !coasting, !adjusting else { return }
        let y = page.contentOffset.y
        let distance = y - previousY
        guard distance != 0 else { return }
        previousY = y
        let elapsed = time - start
        guard elapsed > 0.4, abs(y - origin) > page.bounds.height else { return }
        guard abs(distance) >= 20, abs(distance) < page.bounds.height / 2,
              lastStep == 0 || (lastStep * distance > 0 && abs(distance) >= abs(lastStep) * 0.95) else {
            coasting = true
            return
        }
        // Wait for a pair of steady steps. A long frame is not a speedup.
        let prior = lastStep
        lastStep = distance
        guard prior != 0, abs(distance) <= abs(prior) * 1.1 else { return }
        let extra = distance * min(0.5, (elapsed - 0.4) * 0.4)
        let next = y + extra
        guard next > 0, next < page.contentSize.height - page.bounds.height else { return }
        adjusting = true
        page.bounds.origin.y = next
        previousY = page.contentOffset.y
        adjusting = false
    }
}

private struct TVLibraryLanding: ScrollTargetBehavior {
    let scroll: TVLibraryScroll

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            target.rect.origin.y = scroll.target(for: target.rect.minY)
        }
    }
}
#endif

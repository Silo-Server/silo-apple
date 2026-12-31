#if os(tvOS)
import Foundation
import Observation

/// tvOS library grid state. Shares cursor paging, filter transitions, and
/// queries with Browse, with tvOS-specific artwork prefetch and page sizing.
@Observable
@MainActor
final class TVLibraryGridViewModel {
    // MARK: - Observable state

    var items: [BrowseItem] = []
    var isLoading: Bool = false
    var isRefreshing: Bool = false
    var error: ErrorState? = nil
    var hasMore: Bool = true
    /// Why the grid is empty. Read only when a finished load left `items`
    /// empty; set before that load finishes so the wrong message never shows.
    private(set) var emptyReason: BrowseEmptyReason = .libraryEmpty
    private(set) var filter: CatalogFilterState
    /// Live facet vocabulary for the filter panel (loaded lazily).
    private(set) var facets: CatalogFacets?
    private var indexedLetters: (query: APIv2CatalogQuery, index: APIv2CatalogLetters?, fetchedAt: UInt64)?
    private var letterIndexRead = 0
    // Freeze the runs for one selection. A refresh of the rail while a title
    // is open must not change the positions of a partially loaded grid.
    private var letterRuns: ArraySlice<Range<Int>> = []
    private var letterOwner: CapturedOrdinaryRequestAuth?

    /// The rail keeps prefix selection for directional focus. Ask the same
    /// index as Browse which letters have results, before applying a prefix.
    var letterIndexQuery: APIv2CatalogQuery? {
        guard filter.sort == .title else { return nil }
        var allLetters = filter
        allLetters.namePrefix = nil
        return query(for: allLetters, limit: 1)
    }

    private var currentIndex: APIv2CatalogLetters? {
        guard let indexedLetters, indexedLetters.query == letterIndexQuery else { return nil }
        return indexedLetters.index
    }

    // A personal-state change can shift every seek position in a filtered
    // list without changing the query, even while the rail stays mounted.
    private var letterIndexInvalidated: Bool {
        guard let indexedLetters, indexedLetters.index != nil else { return false }
        return ResponseCache.shared.wasInvalidated(currentCacheKey, after: indexedLetters.fetchedAt)
    }

    var availableLetters: [String]? {
        // Do not offer a literal prefix while the first index is in flight.
        guard indexedLetters?.query == letterIndexQuery else { return [] }
        return indexedLetters?.index?.letters.map(\.letter)
    }

    func loadLetterIndex() async {
        guard let query = letterIndexQuery else { return }
        letterIndexRead += 1
        let read = letterIndexRead
        let token = ResponseCache.shared.writeToken
        do {
            let index = try await api.catalogLetters(query)
            guard read == letterIndexRead, query == letterIndexQuery, !Task.isCancelled else { return }
            indexedLetters = (query, index, token)
        } catch {
            guard read == letterIndexRead, query == letterIndexQuery, !Task.isCancelled else { return }
            if indexedLetters?.query != query || letterIndexInvalidated {
                indexedLetters = (query, nil, token)
            }
        }
    }

    // MARK: - Private state

    private let libraryId: Int
    private let mediaScope: LibraryVideoScope?
    /// Media family — picks the sort/facet vocabulary in the panels.
    let mediaType: BrowseMediaType
    /// Whether to send the `type` media-scope param (video libraries only;
    /// audiobook/music libraries are scoped by `library_id`).
    private let sendsType: Bool
    private static let pageSize = CatalogPositionPager.pageSize
    // The first page still owns the entry row and the cursor fallback.
    private(set) var pager: CatalogPositionPager?
    private(set) var pageRevision = 0

    private let api: SiloAPI
    /// Where the next page starts; `nil` before the live page 1 arrives and
    /// after the last page. A cached page 1 has no continuation.
    private var continuation: APIv2CatalogContinuation?
    /// A non-empty `items` is a cached page 1 that no live page has replaced
    /// yet. Not kept up to date while `items` is empty.
    private var showsCachedFirstPage = false
    /// Warm-ups in flight by poster URL, kept with the size they were
    /// started at so stopping one targets the same request.
    @ObservationIgnored private var prefetchedPosters: [String: CardArtwork] = [:]
    @ObservationIgnored private var visiblePosterRows: [Int: Range<Int>] = [:]
    private var generation: Int = 0

    init(
        libraryId: Int,
        libraryType: String,
        mediaScope: LibraryVideoScope? = nil,
        initialFilter: CatalogFilterState = .none,
        api: SiloAPI = .shared
    ) {
        self.api = api
        self.libraryId = libraryId
        self.mediaScope = mediaScope
        self.mediaType = BrowseMediaType.from(libraryType: mediaScope?.rawValue ?? libraryType)
        self.sendsType = Self.sendsType(libraryType: libraryType)
        // A non-default initial filter (a deep-linked landing tap) wins;
        // otherwise restore the persisted per-library state.
        if !initialFilter.isDefault {
            self.filter = initialFilter
        } else {
            self.filter = Self.savedFilter(libraryId: libraryId, mediaScope: mediaScope)
        }
        facets = FacetLoader.shared.cachedFacets(libraryId: libraryId)
        hydratePage1FromCache()
    }

    private var currentCacheKey: String {
        CacheKey.tvLibrary(libraryId: libraryId, filterKey: (mediaScope.map { "type=\($0.rawValue)|" } ?? "") + filter.cacheKeyFragment)
    }

    // MARK: - First page

    /// The filter a grid opened without a deep-linked filter starts with.
    /// A mixed library's Movies and Series views keep separate filters.
    static func savedFilter(libraryId: Int, mediaScope: LibraryVideoScope? = nil) -> CatalogFilterState {
        BrowsePrefsStore.shared.savedState(libraryId: libraryId, mediaScope: mediaScope?.rawValue) ?? .none
    }

    /// Page 1 for `filter`. The startup prefetch sends this same query and
    /// caches the result under the key the grid hydrates from.
    static func firstPageQuery(libraryId: Int, libraryType: String, filter: CatalogFilterState) -> APIv2CatalogQuery {
        CatalogQueryBuilder.build(
            filter,
            libraryId: libraryId,
            mediaType: BrowseMediaType.from(libraryType: libraryType),
            limit: pageSize,
            includeType: sendsType(libraryType: libraryType)
        )
    }

    private static func sendsType(libraryType: String) -> Bool {
        SiloMediaType.isSeries(libraryType) || SiloMediaType.isMovieLibrary(libraryType)
    }

    private func hydratePage1FromCache() {
        guard items.isEmpty,
              let cached: CatalogResponse = ResponseCache.shared.get(currentCacheKey) else {
            return
        }
        items = cached.items
        hasMore = cached.hasMore ?? false
        showsCachedFirstPage = true
    }

    // MARK: - Public API

    /// Loads page 1 when the grid comes on screen. An empty grid loads, and
    /// a cached page is refetched behind what is showing. A grid that
    /// already holds a live page is left alone, so coming back from a title
    /// page never cuts a paged list back to page 1.
    func loadInitial() async {
        if items.isEmpty {
            await reload()
        } else if showsCachedFirstPage {
            // Not `reload()`: it empties the grid when the cache entry has
            // been invalidated since this page was shown.
            generation += 1
            await fetchPage(reset: true)
        }
    }

    func loadMoreIfNeeded() async {
        guard pager == nil, hasMore, !isLoading, !isRefreshing else { return }
        if !letterRuns.isEmpty, letterIndexInvalidated {
            // Restart the letter instead of appending at an obsolete offset.
            await reload()
            return
        }
        // Without a continuation the grid shows a cached page 1 whose refresh
        // failed; `fetchPage` starts over from page 1 instead of guessing a cursor.
        await fetchPage(reset: false)
    }

    /// Only the index knows which titles sort under a symbol or folded
    /// initial. A server without it can still match literal A–Z prefixes.
    func jumpToPrefix(_ letter: String?) async {
        guard letter != "#" || currentIndex?.position(of: "#") != nil else { return }
        filter.namePrefix = letter
        await reload()
    }

    /// Replace the full filter/sort set. Persists it and resets pagination.
    func applyFilter(_ newFilter: CatalogFilterState) async {
        guard newFilter != filter else { return }
        filter = newFilter
        // An indexed letter only has meaning in the title order it came from.
        if filter.sort != .title { filter.namePrefix = nil }
        BrowsePrefsStore.shared.saveState(filter, libraryId: libraryId, mediaScope: mediaScope?.rawValue)
        await reload(refreshIndex: filter.namePrefix != nil)
    }

    /// Clears every filter facet and the letter-rail prefix, keeping the sort.
    func clearFilters() async {
        await applyFilter(filter.clearingFilters())
    }

    func setSort(_ key: CatalogSortKey) async {
        await applyFilter(filter.selectingSort(key))
    }

    func loadFacetsIfNeeded() async {
        if facets != nil { return }
        facets = try? await FacetLoader.shared.facets(libraryId: libraryId)
    }

    var preserveEnabled: Bool { BrowsePrefsStore.shared.preserveEnabled(libraryId: libraryId, mediaScope: mediaScope?.rawValue) }

    func setPreserveEnabled(_ enabled: Bool) {
        BrowsePrefsStore.shared.setPreserveEnabled(enabled, libraryId: libraryId, mediaScope: mediaScope?.rawValue)
        if enabled {
            BrowsePrefsStore.shared.saveState(filter, libraryId: libraryId, mediaScope: mediaScope?.rawValue)
        }
    }

    func setPosterRowVisibility(_ range: Range<Int>, isVisible: Bool) {
        guard !range.isEmpty else { return }
        if isVisible {
            visiblePosterRows[range.lowerBound] = range
        } else {
            visiblePosterRows.removeValue(forKey: range.lowerBound)
        }
        refreshPosterPrefetch()
    }

    /// Data can change while the same row positions remain visible.
    private func refreshPosterPrefetch() {
        guard let row = visiblePosterRows.values.first else {
            pager?.show(0..<0)
            stopPosterPrefetchRequests()
            return
        }
        var first = row.lowerBound
        var last = row.upperBound
        var widestRow = row.count
        for range in visiblePosterRows.values.dropFirst() {
            first = min(first, range.lowerBound)
            last = max(last, range.upperBound)
            widestRow = max(widestRow, range.count)
        }
        pager?.show(first..<last)
        let nearbyCount = widestRow * ArtworkLookahead.rowsAhead
        prefetchPosters(in: (first - nearbyCount)..<(last + nearbyCount))
    }

    private func prefetchPosters(in range: Range<Int>) {
        // Keep one bounded window around the visible rows. Visible cells still
        // request their own resized image through the same coalescing
        // pipeline; the warmed decode only lets that first frame paint.
        var desiredByURL: [String: CardArtwork] = [:]
        var fresh: [CardArtwork] = []
        for index in range.clamped(to: 0..<(pager?.total ?? items.count)).prefix(48) {
            guard let item = index < items.count ? items[index] : pager?.item(at: index) else { continue }
            guard let url = item.posterUrl, !url.isEmpty, desiredByURL[url] == nil else { continue }
            let aspect: MediaCardAspect = item.isAudiobook ? .square : .poster
            let size = TVMediaCard.artworkSize(cardWidth: SiloTheme.posterCardWidth, aspect: aspect)
            let artwork = CardArtwork(url: url, pointSize: size)
            desiredByURL[url] = artwork
            if prefetchedPosters[url]?.pointSize != size { fresh.append(artwork) }
        }
        let stale = prefetchedPosters.values.filter { desiredByURL[$0.url]?.pointSize != $0.pointSize }
        prefetchedPosters = desiredByURL
        PosterImageCache.stopPrefetchingArtwork(stale)
        PosterImageCache.prefetchArtwork(fresh)
    }

    func cancelPosterPrefetch() {
        pager?.show(0..<0)
        stopPosterPrefetchRequests()
        visiblePosterRows.removeAll()
    }

    private func stopPosterPrefetchRequests() {
        PosterImageCache.stopPrefetchingArtwork(Array(prefetchedPosters.values))
        prefetchedPosters.removeAll()
    }

    // MARK: - Fetch logic

    private func reload(refreshIndex: Bool = false) async {
        // A cache-backed reload can preserve the grid's row identities and
        // visibility. Cancel old URLs without discarding that geometry.
        stopPosterPrefetchRequests()
        generation += 1
        stopPaging()
        items = []
        continuation = nil
        hasMore = true
        error = nil
        letterOwner = nil
        letterRuns = []
        if refreshIndex || (filter.namePrefix != nil && letterIndexInvalidated) {
            let revision = generation
            isLoading = true
            await loadLetterIndex()
            guard revision == generation else { return }
        }
        if let letter = filter.namePrefix, let index = currentIndex, !letterIndexInvalidated {
            letterRuns = index.ranges(for: letter)[...]
            // The selected letter may have disappeared under a new filter.
            if letterRuns.isEmpty {
                hasMore = false
                isLoading = false
                isRefreshing = false
                emptyReason = .noFilterMatches
                return
            }
        } else {
            if filter.namePrefix == "#" { filter.namePrefix = nil }
            hydratePage1FromCache()
        }
        refreshPosterPrefetch()
        await fetchPage(reset: true)
    }

    private func query(for filter: CatalogFilterState, limit: Int) -> APIv2CatalogQuery {
        CatalogQueryBuilder.build(
            filter,
            libraryId: libraryId,
            mediaType: mediaType,
            limit: limit,
            includeType: sendsType,
            enforcedScope: mediaScope
        )
    }

    /// A seek reads the same sorted and filtered query at an absolute position.
    /// A letter filter can span several disjoint runs and keeps its own paging.
    private func startPaging(from first: CatalogListPage) {
        guard filter.namePrefix == nil, first.response.totalExact == true,
              let total = first.response.total, total > Self.pageSize, total <= 10_000_000,
              items.count == Self.pageSize, let continuation else { return }
        let owner = first.auth
        let request = continuation.query
        let firstID = items.first?.contentId
        let pager = CatalogPositionPager(total: total) { [weak self, api] start, limit in
            guard let self else { throw CancellationError() }
            var query = request
            query.seek = start
            query.skipTotal = true
            query.limit = min(limit, total - start)
            do {
                guard await api.isCurrentOwner(owner) else { throw HTTPError.requestIdentityChanged }
                let page = try await api.catalogPage(query)
                try Task.checkCancellation()
                guard owner.sameCredentialIdentity(as: page.auth) else { throw HTTPError.requestIdentityChanged }
                // An older server may ignore seek. A shorter list can also
                // invalidate the positions. Never fill a slot with page one.
                guard page.response.items.count == query.limit,
                      start == 0 || page.response.items.first?.contentId != firstID else {
                    throw APIv2Error.incompleteCatalogRead
                }
                return page.response.items
            } catch {
                try Task.checkCancellation()
                switch error {
                case HTTPError.requestIdentityChanged, HTTPError.authorityChanged:
                    self.stopPaging()
                    self.items = []
                    self.hasMore = false
                    self.continuation = nil
                    self.indexedLetters = nil
                    self.error = ErrorState(error)
                default:
                    // Cancelling a pager also cancels this read. Resume the
                    // original cursor in its own task, only for this list.
                    if Self.requiresCursor(error) {
                        let generation = self.generation
                        self.stopPaging()
                        Task { [weak self] in
                            guard let self, generation == self.generation else { return }
                            await self.loadMoreIfNeeded()
                        }
                    }
                }
                throw error
            }
        }
        pager.seed(items)
        pager.onChange = { [weak self] in
            self?.pageRevision += 1
            self?.refreshPosterPrefetch()
        }
        self.pager = pager
    }

    private static func requiresCursor(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.incompleteCatalogRead, APIv2Error.invalidCatalogQuery: return true
        case APIv2Error.problem(let problem): return [400, 422, 501].contains(problem.status)
        case APIv2Error.httpStatus(let status): return [400, 422, 501].contains(status)
        default: return false // Retry transient failures while visible.
        }
    }

    private func stopPaging() {
        pager?.cancel()
        pager = nil
    }

    private func fetchPage(reset: Bool) async {
        let myGeneration = generation
        let writeToken = ResponseCache.shared.writeToken
        let nextPage = reset ? nil : continuation
        let run = letterRuns.first
        isRefreshing = run == nil && nextPage == nil && !items.isEmpty
        isLoading = !isRefreshing
        error = nil
        defer {
            // A superseded fetch leaves the flags to the one that replaced
            // it; clearing them would show "No titles match" mid-load.
            if myGeneration == generation {
                isLoading = false
                isRefreshing = false
            }
        }

        do {
            let page: CatalogListPage
            let replacesItems: Bool
            if let run {
                var request = query(for: filter, limit: min(Self.pageSize, run.count))
                request.namePrefix = nil
                request.seek = run.lowerBound
                request.skipTotal = true
                page = try await api.catalogPage(request)
                if let letterOwner, !(await api.isCurrentOwner(letterOwner)) {
                    throw HTTPError.requestIdentityChanged
                }
                replacesItems = reset
            } else {
                (page, replacesItems) = try await CatalogListPage.read(after: nextPage, api: api) {
                    try await api.catalogPage(query(for: filter, limit: Self.pageSize))
                }
            }

            // Discard if another reload superseded us while we awaited.
            guard await api.isCurrentOwner(page.auth) else { throw HTTPError.requestIdentityChanged }
            guard myGeneration == generation, !Task.isCancelled else { return }

            if replacesItems {
                // Settled before an empty page replaces what is showing:
                // the view shows the empty state once `items` is empty and
                // no load is running.
                if page.response.items.isEmpty {
                    let reason = await BrowseEmptyReason.classify(
                        filter: filter, libraryId: libraryId, mediaScope: mediaScope, api: api
                    )
                    guard myGeneration == generation else { return }
                    emptyReason = reason
                }
                items = page.response.items
                showsCachedFirstPage = false
                if run == nil {
                    ResponseCache.shared.set(page.response, for: currentCacheKey, fetchedAt: writeToken)
                }
            } else {
                items.append(contentsOf: page.response.items)
            }
            if let run {
                // Reusing a seek response's cursor would repeat the same page.
                letterOwner = page.auth
                let count = page.response.items.count
                if count < run.count, count > 0 {
                    letterRuns[letterRuns.startIndex] = (run.lowerBound + count)..<run.upperBound
                } else {
                    letterRuns.removeFirst()
                }
                hasMore = count > 0 && !letterRuns.isEmpty
            } else {
                continuation = page.continuation
                hasMore = page.continuation != nil
                if replacesItems { startPaging(from: page) }
            }
            refreshPosterPrefetch()
        } catch {
            guard myGeneration == generation, !Task.isCancelled else { return }
            switch error {
            case HTTPError.requestIdentityChanged, HTTPError.authorityChanged:
                items = []
                continuation = nil
                letterRuns = []
                letterOwner = nil
                indexedLetters = nil
                hasMore = false
            default:
                break
            }
            if items.isEmpty {
                self.error = ErrorState(error)
            }
        }
    }
}

private extension APIv2CatalogLetters {
    // A title sort can put Eagle and Élite in separate runs under E.
    func ranges(for letter: String) -> [Range<Int>] {
        runs.indices.compactMap { i in
            guard runs[i].letter == letter else { return nil }
            let start = runs[i].position
            let end = i + 1 < runs.count ? runs[i + 1].position : total
            guard start >= 0, start < end, end <= total else { return nil }
            return start..<end
        }
    }
}
#endif

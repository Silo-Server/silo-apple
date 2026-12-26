import Foundation

/// Loads the user's watch history through the v2 catalog `source=history`
/// list. The server fences the cursor at the first page, so paging stays
/// consistent while the user scrolls.
@Observable
@MainActor
class HistoryViewModel {
    var items: [BrowseItem] = []
    var isLoading = false
    var error: ErrorState?
    var hasMore = true

    /// Exact catalog total when the server computed one; `nil` once we can
    /// only show a lower bound.
    private(set) var totalItems: Int?

    /// Where the next page starts; `nil` before the live first page arrives
    /// and after the last page. A cached first page has no continuation.
    private var continuation: APIv2CatalogContinuation?
    private let pageSize = 60
    private var generation = 0
    /// A card near the end asked for the next page, which hasn't arrived. Cards
    /// that stay on screen don't ask again, so the next refresh loads it.
    private var isNextPageDue = false
    /// What the last refresh read, to tell what changed since; `nil` while only
    /// a cached first page shows.
    private var lastRefresh: (token: UInt64, page: CatalogListPage)?
    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    /// "523 items" when the exact total is known, otherwise a lower bound such
    /// as "60+ items" while more pages remain.
    var countLabel: LocalizedStringResource {
        let count = totalItems ?? items.count
        let isLowerBound = totalItems == nil && hasMore
        return isLowerBound ? .collectionsItemCountMore(count: count, LocaleFormat.groupedCount(count)) : .collectionsItemCount(count: count, LocaleFormat.groupedCount(count))
    }

    /// `keepsPlace` is for a page that comes back from a title's page: a list
    /// that still starts the same keeps its later pages, and one that changed,
    /// as after a title was watched, is read again as far down as it was.
    func load(reset: Bool, keepsPlace: Bool = false) async {
        if reset {
            // Supersede an in-flight page before checking its loading flag.
            generation += 1
            if !keepsPlace { isNextPageDue = false }
        } else {
            isNextPageDue = hasMore
            if isLoading || !hasMore { return }
        }
        let requestGeneration = generation

        // Cold start: surface the cached first page instantly so the grid
        // doesn't blank while the network call runs.
        if reset, items.isEmpty,
           let cached: CatalogResponse = ResponseCache.shared.get(CacheKey.history) {
            apply(firstPage: cached)
        }

        isLoading = true
        error = nil
        defer {
            if requestGeneration == generation { isLoading = false }
        }

        // Leave the live continuation untouched until the call succeeds: if a
        // reset fails we keep the current page and its continuation. A
        // load-more without a continuation (only a cached first page is on
        // screen) starts over from the first page instead of appending.
        let nextPage = reset ? nil : continuation
        let token = ResponseCache.shared.writeToken

        do {
            let page: CatalogListPage
            if let nextPage {
                page = try await api.nextCatalogPage(nextPage)
            } else {
                page = try await api.catalogPage(.history(limit: pageSize))
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if nextPage != nil, !page.startsOver {
                items.append(contentsOf: page.response.items)
                advance(with: page)
                isNextPageDue = false
                return
            }

            let refreshed = try await page.refreshing(
                items, since: reset && !keepsPlace ? nil : lastRefresh, wantsMore: !reset, api: api
            ) { requestGeneration == generation }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if let last = refreshed.last {
                apply(firstPage: refreshed.read.page.response)
                continuation = last.continuation
                hasMore = last.continuation != nil
            }
            items = refreshed.items
            lastRefresh = refreshed.read
            ResponseCache.shared.set(refreshed.read.page.response, for: CacheKey.history, fetchedAt: token)
            if !reset { isNextPageDue = false }
        } catch let err {
            // Only surface an error when there's nothing on screen; otherwise
            // keep the current page (and continuation) so the user can retry.
            // Leaving the page while it loads is not a failure.
            guard requestGeneration == generation, !Task.isCancelled else { return }
            // A cursor from before the profile's PIN was checked again is dead.
            if nextPage != nil, case HTTPError.requestIdentityChanged = err {
                continuation = nil
                isLoading = false
                return await load(reset: false)
            }
            if items.isEmpty {
                error = ErrorState(err)
            }
        }
        if reset, isNextPageDue {
            isLoading = false
            await load(reset: false)
        }
    }

    /// Replaces the items and totals with a freshly-fetched (or cached) first
    /// page. The continuation is set by the caller: a cached page has none.
    private func apply(firstPage response: CatalogResponse) {
        items = response.items
        hasMore = response.hasMore ?? false
        // `total` is only authoritative when the server computed it; a
        // `total_exact == false` response carries an estimate we must ignore.
        totalItems = response.totalExact == false ? nil : response.total
    }

    /// Folds a later page into the paging state without discarding a
    /// previously known-exact total.
    private func advance(with page: CatalogListPage) {
        if page.response.totalExact != false {
            totalItems = page.response.total
        }
        continuation = page.continuation
        hasMore = page.continuation != nil
    }
}

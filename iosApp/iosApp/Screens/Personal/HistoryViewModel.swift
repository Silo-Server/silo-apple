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

    /// The last exact total, or the number of loaded cards at the end of
    /// a traversal. A missing total means we can only show a lower bound.
    private(set) var totalItems: Int?

    /// History can be invalidated without changing the cursor.
    @ObservationIgnored private var countedAt: UInt64 = 0

    /// Where the next page starts; `nil` before the live first page arrives
    /// and after the last page. A cached first page has no continuation.
    private var continuation: APIv2CatalogContinuation?
    private let pageSize = 60
    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    /// "523 items" when the exact total is known, otherwise a lower bound such
    /// as "60+ items" while more pages remain.
    var countLabel: LocalizedStringResource {
        let count = totalItems ?? items.count
        let isLowerBound = totalItems == nil && hasMore
        return isLowerBound ? .collectionsItemCountMore(count: count, LocaleFormat.integer(count)) : .collectionsItemCount(count: count, LocaleFormat.integer(count))
    }

    func load(reset: Bool) async {
        guard !isLoading else { return }

        // Cold start: surface the cached first page instantly so the grid
        // doesn't blank while the network call runs.
        if reset, items.isEmpty,
           let cached: CatalogResponse = ResponseCache.shared.get(CacheKey.history) {
            apply(firstPage: cached)
        }

        guard reset || hasMore else { return }

        isLoading = true
        error = nil

        // Leave the live continuation untouched until the call succeeds: if a
        // reset fails we keep the current page and its continuation. A
        // load-more without a continuation (only a cached first page is on
        // screen) starts over from the first page instead of appending.
        let nextPage = reset ? nil : continuation
        let cache = ResponseCache.shared
        let token = cache.writeToken

        do {
            let page: CatalogListPage
            if let nextPage {
                let skipTotal = totalItems != nil && !cache.wasInvalidated(CacheKey.history, after: countedAt)
                page = try await api.nextCatalogPage(nextPage, skipTotal: skipTotal)
            } else {
                page = try await api.catalogPage(.history(limit: pageSize))
            }
            if nextPage != nil, !page.startsOver {
                items.append(contentsOf: page.response.items)
                advance(with: page)
            } else {
                apply(firstPage: page.response)
                continuation = page.continuation
                hasMore = page.continuation != nil
                cache.set(page.response, for: CacheKey.history, fetchedAt: token)
            }
            if page.response.totalExact == true { countedAt = token }
            if hasMore, let totalItems,
               totalItems <= items.count || cache.wasInvalidated(CacheKey.history, after: countedAt) {
                self.totalItems = nil
            }
        } catch let err {
            // Only surface an error when there's nothing on screen; otherwise
            // keep the current page (and continuation) so the user can retry.
            if items.isEmpty {
                error = ErrorState(err)
            }
        }

        isLoading = false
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

    /// The cursor fences new plays, but titles can leave while paging.
    /// When the last page has no count, report the cards we actually loaded.
    private func advance(with page: CatalogListPage) {
        continuation = page.continuation
        hasMore = page.continuation != nil
        if page.response.totalExact == true {
            totalItems = page.response.total
        } else if !hasMore {
            totalItems = items.count
        }
    }
}

import Foundation

/// Pages one personal collection, kept with the profile that requested it.
/// `items` holds what has been read so far. It is the whole collection only
/// once `hasMore` is false.
@Observable
@MainActor
final class CollectionDetailViewModel {
    private(set) var items: [BrowseItem] = []
    private(set) var isLoading = false
    private(set) var error: ErrorState?
    private(set) var hasMore = true

    /// The grid asked for its next page and didn't get it. It asks only once
    /// per card, so the row under the cards offers Retry, or on Apple TV asks
    /// again.
    var nextPageFailed: Bool { wantsMore && hasMore && !isLoading && !items.isEmpty }

    private struct CachedPage {
        let owner: CapturedOrdinaryRequestAuth
        let response: CatalogResponse
    }

    /// The outcome of reading one or more pages.
    private struct Batch {
        /// The cache's write token when the read began.
        let token: UInt64
        /// `cards` replace those on screen instead of following them.
        var replaces: Bool
        /// `cards` are the first page again, and the later ones still stand.
        var keepsLaterPages = false
        var cards: [BrowseItem] = []
        /// How many of `cards` came with the first page, if they include it.
        var firstPageCount = 0
        var total: Int?
        var listSize: Int?
        var next: APIv2CatalogContinuation?
    }

    private let api: SiloAPI
    private let tokens: TokenStore
    private var collectionId: String?
    private var owner: CapturedOrdinaryRequestAuth?
    private var continuation: APIv2CatalogContinuation?
    /// How many titles the collection shows, if that is known exactly.
    private(set) var total: Int?
    /// The exact size the server gave, with the books this app leaves out.
    private var listSize: Int?
    /// How many of `items` came with the first page.
    private var firstPageCount = 0
    private var generation = 0
    /// The cache's write token when the read that filled `items` began, to
    /// tell whether a change on this device has outdated them since.
    private var readToken: UInt64 = 0
    /// The grid asks for the next page once, as a card near the end appears.
    /// The ask stays open until the page is there, through a refresh or a
    /// failed read.
    private var wantsMore = false

    init(api: SiloAPI = .shared, tokens: TokenStore = .shared) {
        self.api = api
        self.tokens = tokens
    }

    /// Shows the collection, or checks it again when its page comes back from
    /// a title. Later pages stay as they are if nothing seems to have changed.
    func open(_ id: String) async {
        await readFromTop(id, keepsLaterPages: true)
    }

    /// Reads every page on screen again.
    func refresh(_ id: String) async {
        await readFromTop(id, keepsLaterPages: false)
    }

    func loadMore() async {
        guard let collectionId, hasMore else { return }
        wantsMore = true
        guard !isLoading else { return }
        // Cached cards have no live cursor, so their next page starts at the top.
        guard continuation != nil else { return await refresh(collectionId) }
        await read(collectionId, fromTop: false)
    }

    private func readFromTop(_ id: String, keepsLaterPages: Bool) async {
        // Supersede an in-flight page.
        generation += 1
        if collectionId != id {
            clear()
            collectionId = id
        }
        if await read(id, fromTop: true, keepsLaterPages: keepsLaterPages), wantsMore {
            await loadMore()
        }
    }

    /// Whether the read finished and its cards are on screen.
    @discardableResult
    private func read(_ id: String, fromTop: Bool, keepsLaterPages: Bool = false) async -> Bool {
        let myGeneration = generation
        isLoading = true
        error = nil
        defer {
            if myGeneration == generation { isLoading = false }
        }

        do {
            guard let requestOwner = await tokens.captureOrdinaryRequestAuth() else {
                throw HTTPError.requestIdentityChanged
            }
            guard myGeneration == generation, !Task.isCancelled else { return false }
            if let owner, !owner.sameCredentialIdentity(as: requestOwner) { clear() }
            owner = requestOwner
            if items.isEmpty { showCachedPage(id, for: requestOwner) }

            // A change made here while pages were read, such as a title marked
            // watched, can be missing from them, so read them once more.
            for isLastTry in [false, true] {
                guard let batch = try await fetch(id, for: requestOwner, fromTop: fromTop,
                                                  keepsLaterPages: keepsLaterPages) else { return false }
                // Without cards on screen, outdated ones beat an empty page.
                if !isOutdated(id, since: batch.token) || (isLastTry && items.isEmpty) {
                    show(batch)
                    return true
                }
            }
            return false
        } catch {
            guard myGeneration == generation, !Task.isCancelled else { return false }
            if case HTTPError.requestIdentityChanged = error { clear() }
            if case HTTPError.authorityChanged = error { clear() }
            if items.isEmpty { self.error = ErrorState(error) }
            return false
        }
    }

    /// Reads pages from the top or after the last one, until there are enough
    /// new cards. Nil once another read has replaced this one.
    private func fetch(_ id: String, for requestOwner: CapturedOrdinaryRequestAuth,
                       fromTop: Bool, keepsLaterPages: Bool) async throws -> Batch? {
        let myGeneration = generation
        let start = fromTop ? nil : continuation
        var batch = Batch(token: ResponseCache.shared.writeToken, replaces: start == nil, total: total,
                          listSize: listSize, next: start)
        var seen = Set(batch.replaces ? [] : items.map(\.id))
        // The grid asks again only once a few new cards have appeared, and a
        // page can be short or empty. Cards on screen are replaced with more
        // than there were, so it keeps its place. An empty page shows the
        // first cards it can get.
        let enoughFromTop = items.isEmpty ? 1 : items.count + catalogGridLoadMoreLead
        var enough = batch.replaces ? enoughFromTop : catalogGridLoadMoreLead
        var restarted = false
        repeat {
            let (page, isFirstPage) = try await CatalogListPage.read(after: batch.next, api: api) {
                try await api.catalogPage(.collectionItems(kind: .userCollections, collectionId: id, limit: 60))
            }
            let stillOwnsRequest = await api.isCurrentOwner(requestOwner)
            guard myGeneration == generation, !Task.isCancelled else { return nil }
            // The request captured its own owner, so check that one as well.
            guard stillOwnsRequest, page.auth.sameCredentialIdentity(as: requestOwner) else {
                throw HTTPError.requestIdentityChanged
            }

            if page.startsOver {
                // The collection was edited between two pages. Don't loop
                // forever if every fresh cursor is rejected.
                if restarted { throw APIv2Error.invalidCatalogContinuation }
                restarted = true
                batch.replaces = true
                enough = enoughFromTop
            }
            if isFirstPage {
                batch.cards = []
                seen = []
                batch.total = Self.exactTotal(page.response)
                batch.listSize = page.response.listSize
                ResponseCache.shared.set(CachedPage(owner: requestOwner, response: page.response),
                                         for: CacheKey.catalogCollectionItems(id), fetchedAt: batch.token)
            } else if page.response.leavesOutBooks {
                // A later page can be the first to leave out a book.
                batch.total = nil
            }
            batch.cards += page.response.items.filter { seen.insert($0.id).inserted }
            batch.next = page.continuation
            if isFirstPage { batch.firstPageCount = batch.cards.count }
            if keepsLaterPages, isFirstPage, !restarted, firstPageStands(batch, of: id) {
                batch.keepsLaterPages = batch.cards.count < items.count
                break
            }
        } while batch.next != nil && batch.cards.count < enough
        return batch
    }

    private func show(_ batch: Batch) {
        if batch.keepsLaterPages {
            items.replaceSubrange(..<batch.cards.count, with: batch.cards)
            return
        }
        let shown = items.count
        if batch.replaces {
            items = batch.cards
            firstPageCount = batch.firstPageCount
            readToken = batch.token
        } else {
            items += batch.cards
        }
        total = batch.total
        listSize = batch.listSize
        continuation = batch.next
        hasMore = batch.next != nil
        if !hasMore || items.count >= shown + catalogGridLoadMoreLead {
            wantsMore = false
        } else if items.count < catalogGridLoadMoreLead {
            // Too few cards for the grid to ask a second time.
            wantsMore = true
        }
    }

    /// Whether the list on screen still begins and ends like the collection:
    /// this device changed nothing since it was read, and the first page and
    /// the exact size are the same. A change further down that keeps the size,
    /// such as a reorder on another device, shows only after a refresh.
    private func firstPageStands(_ batch: Batch, of id: String) -> Bool {
        guard !batch.cards.isEmpty, batch.next != nil, let listSize, batch.listSize == listSize else { return false }
        return !isOutdated(id, since: readToken)
            && batch.cards.map(\.id) == items.prefix(firstPageCount).map(\.id)
    }

    private func isOutdated(_ id: String, since token: UInt64) -> Bool {
        ResponseCache.shared.wasInvalidated(CacheKey.catalogCollectionItems(id), after: token)
    }

    private func showCachedPage(_ id: String, for requestOwner: CapturedOrdinaryRequestAuth) {
        guard let cached: CachedPage = ResponseCache.shared.get(CacheKey.catalogCollectionItems(id)),
              cached.owner.sameCredentialIdentity(as: requestOwner) else { return }
        var seen: Set<String> = []
        items = cached.response.items.filter { seen.insert($0.id).inserted }
        firstPageCount = items.count
        total = Self.exactTotal(cached.response)
        listSize = cached.response.listSize
        hasMore = cached.response.hasMore ?? false
        readToken = ResponseCache.shared.writeToken
    }

    private static func exactTotal(_ response: CatalogResponse) -> Int? {
        response.totalExact == false ? nil : response.total
    }

    private func clear() {
        items = []
        firstPageCount = 0
        continuation = nil
        total = nil
        listSize = nil
        hasMore = true
        wantsMore = false
    }
}

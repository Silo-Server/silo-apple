import Foundation

/// Keeps collection pages with the library, media scope and profile that requested them.
@Observable
@MainActor
final class LibraryCollectionDetailViewModel {
    private(set) var items: [BrowseItem] = []
    private(set) var isLoading = false
    private(set) var error: ErrorState?
    private(set) var hasMore = true
    private(set) var totalItems: Int?

    private struct Selection: Equatable {
        let libraryId: Int
        let collectionId: String
        let kind: LibraryCollectionKind
        let mediaScope: LibraryMediaScope?

        var cacheKey: String {
            CacheKey.catalogCollectionItems(collectionId)
                + ".library-\(libraryId).kind-\(kind.rawValue).type-\(mediaScope?.rawValue ?? "all")"
        }
    }

    private struct CachedPage {
        let owner: CapturedOrdinaryRequestAuth
        let response: CatalogResponse
    }

    private let api: SiloAPI
    private let tokens: TokenStore
    private var selection: Selection?
    private var owner: CapturedOrdinaryRequestAuth?
    private var continuation: APIv2CatalogContinuation?
    /// The exact size the server gave, with the books this app leaves out.
    private var listSize: Int?
    private var generation = 0

    init(api: SiloAPI = .shared, tokens: TokenStore = .shared) {
        self.api = api
        self.tokens = tokens
    }

    /// `keepsLaterPages` is for a page that comes back from a title: with
    /// `reset`, it reads only the first page if nothing seems to have changed.
    /// A refresh reads every page on screen again.
    func load(libraryId: Int, collectionId: String, kind: LibraryCollectionKind,
              mediaScope: LibraryMediaScope?, reset: Bool, keepsLaterPages: Bool = false) async {
        let requested = Selection(libraryId: libraryId, collectionId: collectionId,
                                  kind: kind, mediaScope: mediaScope)
        let selectionChanged = selection != requested
        let resetsPage = reset || selectionChanged
        if resetsPage {
            // Supersede an in-flight page before checking its loading flag.
            generation += 1
            selection = requested
            // Refreshing the same selection keeps every visible page if the
            // network fails. A different selection cannot reuse those rows.
            if selectionChanged { clearPage() }
        } else if isLoading || !hasMore {
            return
        }
        let requestGeneration = generation
        isLoading = true
        error = nil
        defer {
            if requestGeneration == generation { isLoading = false }
        }

        do {
            guard let requestOwner = await tokens.captureOrdinaryRequestAuth() else {
                throw HTTPError.requestIdentityChanged
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if let owner, !owner.sameCredentialIdentity(as: requestOwner) { clearPage() }
            owner = requestOwner
            if resetsPage, items.isEmpty,
               let cached: CachedPage = ResponseCache.shared.get(requested.cacheKey),
               cached.owner.sameCredentialIdentity(as: requestOwner) {
                items = cached.response.items
                totalItems = cached.response.totalExact == false ? nil : cached.response.total
                listSize = cached.response.listSize
                hasMore = cached.response.hasMore ?? false
            }

            // Cached rows have no live cursor. Their next load starts at page one.
            let nextPage = resetsPage ? nil : continuation
            var page: CatalogListPage
            if let nextPage {
                page = try await api.nextCatalogPage(nextPage)
            } else {
                var query = APIv2CatalogQuery.collectionItems(
                    kind: kind, collectionId: collectionId, limit: 60
                )
                query.type = mediaScope?.rawValue
                if mediaScope != nil { query.libraryId = String(libraryId) }
                page = try await api.catalogPage(query)
            }
            let stillOwnsRequest = await api.isCurrentOwner(requestOwner)
            guard requestGeneration == generation, !Task.isCancelled else { return }
            guard stillOwnsRequest else { throw HTTPError.requestIdentityChanged }

            if nextPage != nil, !page.startsOver {
                items.append(contentsOf: page.response.items)
            } else {
                ResponseCache.shared.set(CachedPage(owner: requestOwner, response: page.response),
                                         for: requested.cacheKey)
                var cards = page.response.items
                if resetsPage, keepsLaterPages, laterPagesStillStand(after: page) {
                    items.replaceSubrange(0..<cards.count, with: cards)
                    return
                }
                // A list shorter than the one on screen would leave the viewer
                // scrolled past its end.
                var restarted = page.startsOver
                while cards.count < items.count, let next = page.continuation {
                    page = try await api.nextCatalogPage(next)
                    let stillOwnsRequest = await api.isCurrentOwner(requestOwner)
                    guard requestGeneration == generation, !Task.isCancelled else { return }
                    guard stillOwnsRequest else { throw HTTPError.requestIdentityChanged }
                    if page.startsOver {
                        // The collection was edited between two pages. Don't loop
                        // forever if every fresh cursor is rejected.
                        if restarted { throw APIv2Error.invalidCatalogContinuation }
                        restarted = true
                        cards = page.response.items
                    } else {
                        cards += page.response.items
                    }
                }
                items = cards
            }
            totalItems = page.response.totalExact == false ? nil : page.response.total
            listSize = page.response.listSize
            continuation = page.continuation
            hasMore = page.continuation != nil
        } catch {
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if case HTTPError.requestIdentityChanged = error { clearPage() }
            if case HTTPError.authorityChanged = error { clearPage() }
            if items.isEmpty { self.error = ErrorState(error) }
        }
    }

    /// `first` is the first page again and nothing in it or in the size has
    /// changed, so the pages read after it need no second read.
    private func laterPagesStillStand(after first: CatalogListPage) -> Bool {
        let cards = first.response.items
        guard cards.count < items.count, first.continuation != nil,
              let size = first.response.listSize, size == listSize else { return false }
        return cards.map(\.contentId) == items.prefix(cards.count).map(\.contentId)
    }

    private func clearPage() {
        items = []
        continuation = nil
        totalItems = nil
        listSize = nil
        hasMore = true
    }
}

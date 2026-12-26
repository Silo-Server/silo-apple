import Foundation

/// Pages one Home or library row from the catalog's `section` source, kept
/// with the profile that requested it.
@Observable
@MainActor
final class SectionCatalogViewModel {
    private(set) var items: [BrowseItem] = []
    private(set) var isLoading = false
    private(set) var error: ErrorState?
    /// The server no longer offers the row: it was removed or hidden, or its
    /// library is no longer accessible.
    private(set) var isUnavailable = false
    private(set) var hasMore = true
    private(set) var totalItems: Int?
    /// The collection behind a collection row, for Shuffle. Section reads
    /// don't name it, so it comes from the profile's layout.
    private(set) var shuffleScope: ShuffleScopeRequest?
    private(set) var isFindingShuffleScope = false

    private let api: SiloAPI
    private let tokens: TokenStore
    private var target: SectionCatalogTarget?
    private var shuffleLookup: Task<ShuffleScopeRequest?, Never>?
    private var owner: CapturedOrdinaryRequestAuth?
    private var continuation: APIv2CatalogContinuation?
    private var generation = 0

    init(api: SiloAPI = .shared, tokens: TokenStore = .shared) {
        self.api = api
        self.tokens = tokens
    }

    /// Loads `requested` unless it is already shown, as when the page comes
    /// back from a card's detail page.
    func open(_ requested: SectionCatalogTarget) async {
        if target == requested, !items.isEmpty || isUnavailable { return }
        await load(requested, reset: true)
    }

    /// Finds the collection the row lists, beside the page's first titles. A
    /// failed read drops the last answer, since the row may list another
    /// collection by now. Refreshing the page reads again.
    private func findShuffleScope(_ requested: SectionCatalogTarget, owner: CapturedOrdinaryRequestAuth) {
        // A shuffle has no media type, so a Movies or Series view of a mixed
        // library would shuffle titles the page leaves out.
        guard ShuffleFeatureStore.isPlatformSupported, requested.isCollection,
              requested.mediaScope == nil else { return }
        let scope: ProfileSectionsScope = switch requested.scope {
        case .home: .home
        case .library(let id): .library(id)
        }
        isFindingShuffleScope = true
        shuffleLookup = Task { [api] in
            let rows = try? await api.profileSectionSettings(scope: scope, auth: owner)
            return rows?.first { $0.id == requested.sectionId && !$0.hidden }?.shuffleScope
        }
    }

    /// Only a successful replacement page can publish its lookup. A slow
    /// settings request should never hold up the cards.
    private func publishShuffleScope() {
        guard let lookup = shuffleLookup else { return }
        Task { [weak self] in
            let scope = await lookup.value
            guard let self, shuffleLookup == lookup else { return }
            shuffleScope = scope
            isFindingShuffleScope = false
            shuffleLookup = nil
        }
    }

    private func cancelShuffleLookup() {
        shuffleLookup?.cancel()
        shuffleLookup = nil
        shuffleScope = nil
        isFindingShuffleScope = false
    }

    func load(_ requested: SectionCatalogTarget, reset: Bool) async {
        let targetChanged = target != requested
        var replacesPage = reset || targetChanged
        if replacesPage {
            // Supersede an in-flight page before checking its loading flag.
            generation += 1
            target = requested
            cancelShuffleLookup()
            // Refreshing the same row keeps the visible cards if the network
            // fails. A different row cannot reuse them.
            if targetChanged { clearPage() }
        } else if isLoading || !hasMore {
            return
        }
        let requestGeneration = generation
        isLoading = true
        error = nil
        var didLoad = false
        defer {
            if requestGeneration == generation {
                if replacesPage && !didLoad { cancelShuffleLookup() }
                isLoading = false
            }
        }

        do {
            guard let requestOwner = await tokens.captureOrdinaryRequestAuth() else {
                throw HTTPError.requestIdentityChanged
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if let owner, !owner.sameCredentialIdentity(as: requestOwner) {
                clearPage()
                replacesPage = true
            }
            owner = requestOwner
            if replacesPage { findShuffleScope(requested, owner: requestOwner) }

            var nextPage = replacesPage ? nil : continuation
            var loaded: [BrowseItem] = []
            var page: CatalogListPage
            // A media scope can thin a page to a few cards or none. Read on
            // until the load has enough cards to move the grid's load-more
            // trigger onto a new card, or the row ends.
            repeat {
                if let nextPage {
                    page = try await api.nextCatalogPage(nextPage)
                } else {
                    page = try await api.catalogPage(.sectionItems(requested, limit: 60))
                }
                // Every page, so a profile switch stops the read before it
                // follows the continuation.
                let stillOwnsRequest = await api.isCurrentOwner(requestOwner)
                guard requestGeneration == generation, !Task.isCancelled else { return }
                guard stillOwnsRequest else { throw HTTPError.requestIdentityChanged }
                if page.startsOver {
                    loaded = []
                    replacesPage = true
                    // The cursor may have been rejected because the row
                    // now points at a different collection.
                    cancelShuffleLookup()
                    findShuffleScope(requested, owner: requestOwner)
                }
                // Section reads take no type overlay, so a Movies or Series
                // view filters the row's cards here.
                loaded += page.response.items.filter { requested.mediaScope?.contains($0.type) ?? true }
                nextPage = page.continuation
            } while loaded.count < catalogGridLoadMoreLead && nextPage != nil

            didLoad = true
            if replacesPage {
                items = loaded
                publishShuffleScope()
            } else {
                items.append(contentsOf: loaded)
            }
            // A filtered page's total counts every type.
            totalItems = requested.mediaScope == nil && page.response.totalExact != false ? page.response.total : nil
            continuation = page.continuation
            hasMore = page.continuation != nil
            isUnavailable = false
        } catch {
            guard requestGeneration == generation, !Task.isCancelled else { return }
            var error = error
            // A failure read for a profile that is no longer active says
            // nothing about this row for the current one.
            if let owner {
                let stillOwnsRequest = await api.isCurrentOwner(owner)
                guard requestGeneration == generation, !Task.isCancelled else { return }
                if !stillOwnsRequest { error = HTTPError.requestIdentityChanged }
            }
            if case HTTPError.requestIdentityChanged = error { clearPage() }
            if case HTTPError.authorityChanged = error { clearPage() }
            if Self.isNotFound(error) {
                clearPage()
                hasMore = false
                isUnavailable = true
                return
            }
            if items.isEmpty { self.error = ErrorState(error) }
        }
    }

    private static func isNotFound(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.httpStatus(404): true
        case APIv2Error.problem(let problem): problem.status == 404
        default: false
        }
    }

    private func clearPage() {
        cancelShuffleLookup()
        items = []
        continuation = nil
        totalItems = nil
        hasMore = true
    }
}

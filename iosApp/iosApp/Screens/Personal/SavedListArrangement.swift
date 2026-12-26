import Foundation

/// The sort and filters picked for a saved list.
struct SavedListArrangement: Codable, Equatable {
    /// Nil keeps the list's own order, most recently saved first.
    var sort: CatalogSortKey?
    /// Nil uses the sort's default direction.
    var order: CatalogSortOrder?
    /// The filters and how they combine. Its own sort is unused.
    var filters = CatalogFilterState()

    var isDefault: Bool { sort == nil && !filters.hasActiveFilters }

    var effectiveOrder: CatalogSortOrder { order ?? sort?.defaultOrder ?? .desc }

    /// Picking the current sort again flips its direction.
    func selectingSort(_ key: CatalogSortKey?) -> Self {
        var next = self
        next.order = key != nil && key == sort ? effectiveOrder.flipped : nil
        next.sort = key
        return next
    }

    /// The catalog query whose results `arrange` applies. The order is only
    /// meaningful when a sort is picked: without one the server uses the sort
    /// the profile saved on the web.
    func query(for kind: APIv2PersonalListKind) -> APIv2CatalogQuery {
        var query = CatalogQueryBuilder.build(
            filters, libraryId: nil, mediaType: .mixed, limit: 100, includeType: false
        )
        query.source = kind.rawValue
        query.sort = sort?.field
        query.order = effectiveOrder.rawValue
        query.skipTotal = true
        return query
    }

    /// `items`, the whole list in its own order, narrowed and ordered by the
    /// ids the catalog returned for `query(for:)`. The catalog doesn't return
    /// saved episodes, so a sort alone puts whatever it left out at the end
    /// instead of dropping it.
    func arrange(_ items: [BrowseItem], matching ids: [String]) -> [BrowseItem] {
        if isDefault { return items }
        guard sort != nil else {
            let matches = Set(ids)
            return items.filter { matches.contains($0.contentId) }
        }
        var remaining = Dictionary(items.map { ($0.contentId, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = ids.compactMap { remaining.removeValue(forKey: $0) }
        guard !filters.hasActiveFilters else { return sorted }
        return sorted + items.filter { remaining.removeValue(forKey: $0.contentId) != nil }
    }
}

extension SiloAPI {
    /// The ids of every title in the saved list that `arrangement` matches,
    /// in its order.
    @MainActor
    func savedListMatches(_ kind: APIv2PersonalListKind, arrangement: SavedListArrangement) async throws -> [String] {
        var ids: [String] = []
        var continuation: APIv2CatalogContinuation?
        // The server lists at most 10,000 saved titles.
        for _ in 1...100 {
            try Task.checkCancellation()
            let (page, replacesItems) = try await CatalogListPage.read(after: continuation, api: self) {
                try await self.catalogPage(arrangement.query(for: kind))
            }
            if replacesItems { ids = [] }
            ids.append(contentsOf: page.response.items.map(\.contentId))
            guard let next = page.continuation else { return ids }
            continuation = next
        }
        throw APIv2Error.incompletePersonalList
    }
}

#if os(tvOS)
import Foundation
import Observation

/// The sort and filters on an Apple TV saved list, and the titles they match.
@Observable
@MainActor
final class TVSavedListModel {
    private(set) var arrangement: SavedListArrangement
    /// The filter choices the saved titles have. Nil until a read succeeds.
    private(set) var facets: CatalogFacets?
    /// The current arrangement could not be read, so there is nothing to show.
    private(set) var error: ErrorState?
    /// The last answer, kept with the arrangement it was for so the grid
    /// holds still until the next one lands.
    private var matches: (arrangement: SavedListArrangement, ids: [String])?
    /// Counts loads, so a reply overtaken by a later load is dropped.
    private var loadGeneration = 0

    private let kind: APIv2PersonalListKind
    private let api: SiloAPI
    private let prefs: BrowsePrefsStore

    init(kind: APIv2PersonalListKind, api: SiloAPI = .shared, prefs: BrowsePrefsStore = .shared) {
        self.kind = kind
        self.api = api
        self.prefs = prefs
        arrangement = prefs.savedArrangement(for: kind) ?? SavedListArrangement()
    }

    /// The titles to show, or nil while there is nothing to hold until the
    /// next answer: no answer yet, or one that matched nothing.
    func visibleItems(_ items: [BrowseItem]) -> [BrowseItem]? {
        if arrangement.isDefault { return items }
        guard let matches else { return nil }
        let held = matches.arrangement.arrange(items, matching: matches.ids)
        return held.isEmpty && isRearranging ? nil : held
    }

    /// The grid still shows the arrangement before this one.
    var isRearranging: Bool {
        guard !arrangement.isDefault, error == nil, let matches else { return false }
        return matches.arrangement != arrangement
    }

    func setArrangement(_ next: SavedListArrangement) {
        guard next != arrangement else { return }
        // The list in its own order needs no answer, so hold that instead.
        if arrangement.isDefault { matches = (arrangement, []) }
        arrangement = next
        error = nil
        prefs.saveArrangement(next, for: kind)
    }

    func setFilters(_ filters: CatalogFilterState) {
        var next = arrangement
        next.filters = filters
        setArrangement(next)
    }

    func clearFilters() {
        setFilters(arrangement.filters.clearingFilters())
    }

    func loadMatches() async {
        let wanted = arrangement
        guard !wanted.isDefault else { return }
        loadGeneration += 1
        let generation = loadGeneration
        error = nil
        do {
            let ids = try await api.savedListMatches(kind, arrangement: wanted)
            guard generation == loadGeneration, wanted == arrangement, !Task.isCancelled else { return }
            matches = (wanted, ids)
        } catch {
            guard generation == loadGeneration, wanted == arrangement, !Task.isCancelled,
                  !(error is CancellationError) else { return }
            // A failed refresh keeps the answer already showing.
            if matches?.arrangement != wanted { self.error = ErrorState(error) }
        }
    }

    func loadFacets() async {
        guard let filters = try? await api.catalogFilters(libraryId: nil, source: kind.rawValue),
              !Task.isCancelled else { return }
        facets = CatalogFacets(filters)
    }

    /// Reads the choices again when no earlier read got through.
    func loadFacetsIfMissing() async {
        if facets == nil { await loadFacets() }
    }

    var preserveEnabled: Bool { prefs.preserveEnabled(for: kind) }

    func setPreserveEnabled(_ enabled: Bool) {
        prefs.setPreserveEnabled(enabled, for: kind)
        if enabled { prefs.saveArrangement(arrangement, for: kind) }
    }
}
#endif

import Foundation

/// Client-facing superset of the server's `/catalog/filters` response,
/// normalized to non-optional arrays so the UI can read options without
/// unwrapping. Technical facets (resolution / audio / subtitle language)
/// are empty when the request skipped them (`skip_technical=true`).
struct CatalogFacets {
    var genres: [String] = []
    var studios: [String] = []
    var networks: [String] = []
    var countries: [String] = []
    var contentRatings: [String] = []
    var originalLanguages: [String] = []
    var authors: [String] = []
    var narrators: [String] = []
    var series: [String] = []
    var resolutions: [String] = []
    var audioLanguages: [String] = []
    var subtitleLanguages: [String] = []

    init() {}

    init(_ f: APIv2CatalogFilters) {
        genres = f.genres
        studios = f.studios
        networks = f.networks
        countries = f.countries
        contentRatings = f.contentRatings
        originalLanguages = f.originalLanguages
        authors = f.authors
        narrators = f.narrators
        series = f.series
        resolutions = f.technical?.resolutions ?? []
        audioLanguages = f.technical?.audioLanguages ?? []
        subtitleLanguages = f.technical?.subtitleLanguages ?? []
    }

    /// The server-provided option list for a facet. Fixed-vocabulary facets
    /// (decade / dynamic range / watch status) return `[]` — the UI supplies
    /// their values directly.
    func options(for facet: CatalogFacet) -> [String] {
        switch facet {
        case .genre: return genres
        case .contentRating: return contentRatings
        case .studio: return studios
        case .network: return networks
        case .country: return countries
        case .resolution: return resolutions
        case .audioLanguage: return audioLanguages
        case .subtitleLanguage: return subtitleLanguages
        case .originalLanguage: return originalLanguages
        case .author: return authors
        case .narrator: return narrators
        case .seriesName: return series
        case .itemType, .decade, .dynamicRange, .watchStatus: return []
        }
    }

    /// The decade chips offered in the UI (newest first).
    static let decadeLadder: [Int] = [2020, 2010, 2000, 1990, 1980, 1970, 1960]

    /// The option values for a facet — fixed vocab for derived facets,
    /// server vocab otherwise. Values are data: they are stored and sent to
    /// the server. `watchStatus` is hidden without a profile.
    func optionValues(for facet: CatalogFacet, hasProfile: Bool) -> [String] {
        switch facet {
        case .itemType:
            return ["movie", "series"]
        case .decade:
            return Self.decadeLadder.map(String.init)
        case .dynamicRange:
            return ["hdr", "dolby_vision"]
        case .watchStatus:
            guard hasProfile else { return [] }
            return WatchStatusFilter.allCases.map(\.rawValue)
        default:
            return options(for: facet)
        }
    }

    /// (value, label) options for a facet, labelled in `locale`.
    func optionPairs(for facet: CatalogFacet, hasProfile: Bool, locale: Locale) -> [(value: String, label: String)] {
        optionValues(for: facet, hasProfile: hasProfile).map {
            ($0, CatalogFilterState.chipLabel(facet: facet, value: $0, locale: locale))
        }
    }
}

/// Loads and caches the per-library facet vocabulary, coalescing concurrent
/// requests like `StartupContentPrefetcher`. Filters change rarely, so a
/// cached value is returned without revalidation for the session.
@MainActor
final class FacetLoader {
    static let shared = FacetLoader()

    private struct Request: Hashable, Sendable {
        let key: String
        let revision: UInt64
    }

    private let inFlight = MetadataSingleFlight<Request, APIv2CatalogFilters>()

    func facets(libraryId: Int?, includeTechnical: Bool = true) async throws -> CatalogFacets {
        let key = CacheKey.catalogFilters(libraryId: libraryId, includeTechnical: includeTechnical)
        if let cached: APIv2CatalogFilters = ResponseCache.shared.get(key) {
            return CatalogFacets(cached)
        }
        return CatalogFacets(try await fetch(libraryId: libraryId, includeTechnical: includeTechnical, key: key))
    }

    /// Returns a cached facet set synchronously if present (for instant
    /// sheet/panel open), else `nil`.
    func cachedFacets(libraryId: Int?, includeTechnical: Bool = true) -> CatalogFacets? {
        let key = CacheKey.catalogFilters(libraryId: libraryId, includeTechnical: includeTechnical)
        guard let cached: APIv2CatalogFilters = ResponseCache.shared.get(key) else { return nil }
        return CatalogFacets(cached)
    }

    private func fetch(libraryId: Int?, includeTechnical: Bool, key: String) async throws -> APIv2CatalogFilters {
        let cache = ResponseCache.shared
        let request = Request(key: key, revision: cache.invalidationToken(for: key))
        let result = try await inFlight.value(for: request) {
            try await SiloAPI.shared.catalogFilters(libraryId: libraryId, includeTechnical: includeTechnical)
        }
        guard !cache.wasInvalidated(key, after: request.revision) else { throw CancellationError() }
        cache.set(result, for: key)
        return result
    }
}

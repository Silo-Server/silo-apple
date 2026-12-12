import Foundation

// MARK: - Wire enums

/// A string enum that decodes an unrecognized wire value as `fallback`
/// instead of failing the whole payload.
protocol FallbackDecodable: RawRepresentable<String>, Decodable {
    static var fallback: Self { get }
}

extension FallbackDecodable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .fallback
    }
}

/// Media type for the requests domain (TMDB-shaped: movies + series only).
/// `.all` exists solely as a search-filter query value; the server never
/// returns it on a result. Unrecognized values decode as `.unknown` so a
/// future server addition can't fail the whole payload.
enum RequestMediaType: String, Codable, Hashable, CaseIterable, Identifiable, FallbackDecodable {
    case movie
    case series
    case all
    case unknown

    var id: Self { self }

    static var fallback: Self { .unknown }

    var displayName: String {
        switch self {
        case .movie: "Movie"
        case .series: "Series"
        case .all: "All"
        case .unknown: "Title"
        }
    }
}

/// Lifecycle status of a request (or of one fulfillment target). `failed`
/// only appears on targets; requests express failure via `outcome`.
enum RequestStatus: String, Codable, Hashable, FallbackDecodable {
    case pending
    case approved
    case queued
    case downloading
    case completed
    case failed
    case unknown

    static var fallback: Self { .unknown }
}

/// Terminal-vs-active axis, orthogonal to `RequestStatus`: a declined or
/// cancelled request keeps its last status but flips its outcome.
enum RequestOutcome: String, Codable, Hashable, FallbackDecodable {
    case active
    case declined
    case cancelled
    case failed
    case unknown

    static var fallback: Self { .unknown }
}

/// The one state the server says to show a user for a request (v2 `state`),
/// derived from its status, outcome, servers and library presence. It is
/// what `status` and `outcome` can't say on their own: a finished download
/// the library hasn't picked up yet is `processing`, not `available`. Older
/// servers omit it, so the models carry it as optional; an unrecognized
/// value decodes as `.unknown`, and both mean "fall back to `status` and
/// `outcome`".
enum RequestUserState: String, Codable, Hashable, FallbackDecodable {
    case pending
    case approved
    case processing
    /// Some of a season request's seasons are in the library, not all.
    case partiallyAvailable = "partially_available"
    case available
    case declined
    case cancelled
    case failed
    case unknown

    static var fallback: Self { .unknown }
}

enum RequestAvailability: String, Codable, Hashable, FallbackDecodable {
    case missing
    case available
    case unknown

    static var fallback: Self { .unknown }
}

// MARK: - Feature status

/// `GET /api/v2/requests/status` — drives every entry point's visibility.
/// The contract requires `allowed`; it decodes as optional so a response
/// that omits it fails closed ("not allowed") instead of failing to decode.
struct RequestsFeatureStatus: Decodable {
    let requestsEnabled: Bool
    let state: String
    let allowed: Bool?
    /// The server offers `PUT`/`DELETE /api/v2/requests/follows/…`, so a
    /// viewer can ask to hear when someone else's request lands. Absent on
    /// older servers, which reads as unsupported.
    var followSupported: Bool? = nil
    /// The server offers `DELETE /api/v2/requests/{id}`, so a viewer can
    /// remove their own failed request. Absent on older servers, which
    /// reads as unsupported.
    var removeFailedSupported: Bool? = nil

    /// The feature is on and this profile may use it. A blocked account sees
    /// `requests_enabled: true` with `allowed: false`.
    var isAvailable: Bool {
        requestsEnabled && allowed == true && state == "available"
    }
}

// MARK: - Search / discover results

/// The compact per-item request state embedded on every search/discover/
/// detail result, computed server-side for the signed-in user — the client
/// never has to reason about duplicates or quotas itself.
struct RequestState: Codable, Hashable {
    let status: RequestStatus?
    /// The active request's user-facing state; absent on older servers.
    let state: RequestUserState?
    let requestable: Bool
    /// Raw server token (`already_requested`, `quota_exceeded`, …) when not
    /// requestable. Translated to copy via `RequestErrorCopy` — never
    /// rendered verbatim.
    let reason: String?
    let requestId: String?
    /// The viewer hears when the title becomes available: they requested it
    /// or follow it. Absent on older servers.
    var following: Bool? = nil
    /// The viewing profile made the active request, so there is nothing to
    /// follow. Absent on older servers.
    var requestedByViewer: Bool? = nil
}

/// One TMDB search/discover result annotated with this server's
/// availability + request state.
struct RequestMediaResult: Codable, Identifiable, Hashable {
    let mediaType: RequestMediaType
    let tmdbId: Int
    let title: String
    let year: Int?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let voteAverage: Double?
    let availability: RequestAvailability
    let libraryContentId: String?
    /// Mutable so a follow toggle can patch the viewer's state in place.
    var request: RequestState

    var id: String { "\(mediaType.rawValue):\(tmdbId)" }
}

struct RequestMediaPage: Codable {
    let page: Int
    let totalPages: Int
    let totalResults: Int
    let results: [RequestMediaResult]
}

/// One row of titles from `GET /api/v2/requests/discover`. The six built-in
/// rows keep their keys (`trending_movies`, `popular_series`, …); a row an
/// admin added has an opaque key.
struct RequestDiscoverySection: Codable, Identifiable {
    let key: String
    let title: String
    let page: Int
    let totalPages: Int
    let totalResults: Int
    let results: [RequestMediaResult]
    /// The provider page to ask for next when the server read more than one
    /// to fill this one (a rating limit, or a row that leaves out titles the
    /// library has); past `totalPages` when that read reached the end.
    /// Absent when `page + 1` applies.
    let nextPage: Int?

    var id: String { key }
}

/// One row of the server's Discover layout, in page order.
struct RequestDiscoverRowRef: Codable, Hashable {
    let key: String
    /// `tmdb_chart`, `tmdb_discover`, `tmdb_list` or `mdblist` for a row of
    /// titles; `studios`, `networks` or `genres` for a brand row the apps do
    /// not draw. The server may add more.
    let type: String
    let title: String
}

/// The Discover page: the title rows with their first page, and, from a
/// server with an admin-defined layout, every row in order.
struct RequestDiscoverLayout {
    let sections: [RequestDiscoverySection]
    /// Empty from a server without layouts.
    let rowOrder: [RequestDiscoverRowRef]
}

// MARK: - A person's titles missing from the library

/// `GET /api/v2/capabilities/person-missing-titles`. Older servers have no
/// such capability; the person page then shows only its library titles.
struct PersonMissingTitlesCapability: Decodable {
    let state: String
    let allowed: Bool?

    /// The contract requires `allowed`; like `RequestsFeatureStatus`, a
    /// response without it fails closed.
    var isAvailable: Bool { state == "available" && allowed == true }
}

/// `GET /api/v2/catalog/people/{id}/missing-titles`: the person's movies and
/// series the library does not have, newest first and undated titles last,
/// read page by page.
struct PersonMissingTitles: Decodable {
    /// False when the person has no TMDB ID; `items` is then empty.
    let tmdbLinked: Bool
    var items: [PersonMissingTitle]
    /// The latest page's envelope. Absent before cursor paging, a single page.
    var page: APIv2Page? = nil

    /// Where the next page starts; nil on the last page.
    var nextCursor: String? {
        guard let page, page.hasMore, let next = page.nextCursor, !next.isEmpty else { return nil }
        return next
    }
}

/// One title of `PersonMissingTitles`: a discovery result plus the roles the
/// person had on it (characters and crew jobs).
struct PersonMissingTitle: Decodable, Identifiable, Hashable {
    /// Mutable so a request sent from the card can patch its state in place.
    var result: RequestMediaResult
    let roles: [String]

    var id: String { result.id }

    private enum CodingKeys: String, CodingKey {
        case roles
    }

    init(from decoder: Decoder) throws {
        result = try RequestMediaResult(from: decoder)
        roles = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([String].self, forKey: .roles) ?? []
    }

    /// The roles on one line, such as "Rachel, Executive Producer".
    var rolesLine: String? {
        let named = roles.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return named.isEmpty ? nil : named.joined(separator: ", ")
    }

    /// Whether the card opens the title's request page. While requests are
    /// off that page answers 409, and before the status is known the card
    /// stays inert rather than guess.
    func opensRequestPage(_ access: PersonMissingRequestsAccess) -> Bool {
        access == .on
    }

    /// Whether the card offers one-tap Request.
    func offersRequest(_ access: PersonMissingRequestsAccess) -> Bool {
        access == .on && result.request.requestable
    }

    /// The card's request badge. "Requests are off" is said once above the
    /// list, so a title that is only unrequestable for that reason shows none.
    var cardProgress: RequestProgress? {
        let request = result.request
        if request.reason == RequestState.requestsDisabledReason, request.status == nil, request.state == nil {
            return nil
        }
        return RequestProgress(availability: result.availability, request: request)
    }
}

extension RequestState {
    /// `reason` when requests are turned off on the server.
    static let requestsDisabledReason = "requests_disabled"
}

// MARK: - Detail

/// Full TMDB detail for a requestable title, annotated like `RequestMediaResult`.
/// The wire payload also carries a `cast` array — not modeled until a
/// requests surface renders it.
struct RequestMediaDetail: Codable {
    let mediaType: RequestMediaType
    let tmdbId: Int
    let imdbId: String?
    let tvdbId: Int?
    let title: String
    let tagline: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let year: Int?
    let runtime: Int?
    let genres: [String]?
    let voteAverage: Double?
    let voteCount: Int?
    let contentRating: String?
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let networks: [String]?
    let director: String?
    let creators: [String]?
    let recommendations: [RequestMediaResult]?
    let availability: RequestAvailability
    let libraryContentId: String?
    /// Mutable so a follow toggle can patch the viewer's state in place.
    var request: RequestState
}

// MARK: - Request records

/// One fulfillment of a request against a single integration at a single
/// quality; a request fans out to one target per resolved quality.
struct RequestTarget: Codable, Hashable {
    let quality: String?
    let status: RequestStatus
    let lastError: String?
}

/// Full request record from `/api/v2/requests/mine` and the create/cancel
/// responses.
struct MediaRequest: Codable, Identifiable, Hashable {
    let id: String
    let mediaType: RequestMediaType
    let tmdbId: Int
    let title: String
    let year: Int?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let status: RequestStatus
    let outcome: RequestOutcome
    /// What to show the user; absent on older servers.
    let state: RequestUserState?
    let targets: [RequestTarget]?
    let libraryContentId: String?
    let lastError: String?
    let createdAt: Date
    let updatedAt: Date
    let completedAt: Date?
    /// When an admin (or auto-approval) approved it; drives the detail
    /// page's stage timestamps. Defaulted so fixtures can omit it.
    var approvedAt: Date? = nil
    /// Who asked for it. Admin lists show the requester; `/requests/mine`
    /// always names the signed-in user.
    var requestedByUserId: String? = nil
    var requestedByProfileId: String? = nil

    /// Mirrors the server's rule for removing a failed request: it failed
    /// and delivered nothing. One that delivered a quality before failing
    /// stays as the record of that copy.
    var isRemovable: Bool {
        outcome == .failed && !(targets ?? []).contains { $0.status == .completed }
    }
}

// MARK: - Mutations

struct CreateRequestInput: Encodable {
    let mediaType: RequestMediaType
    let tmdbId: Int
    let tvdbId: Int?
    let imdbId: String?
    let title: String
    let year: Int?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
}

struct CancelRequestBody: Encodable {
    let reason: String?
}

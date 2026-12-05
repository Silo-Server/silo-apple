import Foundation

enum APIv2PersonalListKind: String, Hashable {
    case favorites
    case watchlist
    case notInterested = "not-interested"
}

/// Personal list pages carry cards and cursor state, never catalog totals or windows.
struct APIv2PersonalListPage: Decodable {
    let items: [BrowseItem]
    let page: APIv2Page
}

/// `GET /api/v2/capabilities/not-interested`. Settings lists the marks only
/// when the server reports the feature available to this profile.
struct APIv2NotInterestedCapability: Decodable, Equatable, Sendable {
    let state: String
    let allowed: Bool?

    var isAvailable: Bool { state == "available" && allowed != false }
}

/// One page of the profile's Not interested titles, newest mark first.
/// `nextCursor` is nil on the last page.
struct NotInterestedPage: Equatable, Sendable {
    let items: [BrowseItem]
    let nextCursor: String?
}

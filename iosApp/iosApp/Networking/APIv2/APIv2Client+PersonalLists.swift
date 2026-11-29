import Foundation

extension APIv2Client {
    /// Every item on the acting profile's favorites or watchlist, newest
    /// first. All pages keep the first page's owner; a list longer than the
    /// page budget throws rather than showing a truncated list as complete.
    func personalListItems(kind: APIv2PersonalListKind, artwork: [String: String],
                           auth: CapturedOrdinaryRequestAuth) async throws -> CatalogResponse {
        var items: [BrowseItem] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 1...100 {
            let page = try await personalListPage(kind: kind, artwork: artwork, cursor: cursor, auth: auth)
            items.append(contentsOf: page.items)
            guard page.page.hasMore else {
                guard page.page.nextCursor?.isEmpty != false else { throw APIv2Error.invalidPersonalListContinuation }
                return CatalogResponse(completeItems: items)
            }
            // Empty or duplicate-only pages still advance through the raw list.
            guard let next = page.page.nextCursor, !next.isEmpty, seen.insert(next).inserted else {
                throw APIv2Error.invalidPersonalListContinuation
            }
            cursor = next
        }
        throw APIv2Error.incompletePersonalList
    }

    /// One page of the profile's Not interested titles from
    /// `/api/v2/not-interested`. A page that says there is more must name
    /// a cursor, or the list could never continue.
    func notInterestedPage(artwork: [String: String], cursor: String?,
                           auth: CapturedOrdinaryRequestAuth) async throws -> NotInterestedPage {
        let page = try await personalListPage(kind: .notInterested, artwork: artwork, cursor: cursor,
                                              limit: Self.notInterestedPageSize, auth: auth)
        guard page.page.hasMore else { return NotInterestedPage(items: page.items, nextCursor: nil) }
        guard let next = page.page.nextCursor, !next.isEmpty, next != cursor else {
            throw APIv2Error.invalidPersonalListContinuation
        }
        return NotInterestedPage(items: page.items, nextCursor: next)
    }

    static let notInterestedPageSize = 50

    /// `GET /api/v2/capabilities/not-interested`.
    func notInterestedCapability(auth: CapturedOrdinaryRequestAuth) async throws -> APIv2NotInterestedCapability {
        let raw = try await collectionRequest("GET", path: "/api/v2/capabilities/not-interested", status: 200, auth: auth)
        return try HTTPClient.makeJSONDecoder().decode(APIv2NotInterestedCapability.self, from: raw.data)
    }

    private func personalListPage(kind: APIv2PersonalListKind, artwork: [String: String], cursor: String?,
                                  limit: Int = 200,
                                  auth: CapturedOrdinaryRequestAuth) async throws -> APIv2PersonalListPage {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        var query = artwork
        query["limit"] = String(limit)
        if let cursor { query["cursor"] = cursor }
        let path = "/api/v2/\(kind.rawValue)"
        let requestQuery = query
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: requestQuery, requestIdentity: identity,
                    expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(APIv2PersonalListPage.self, from: response.data)
    }
}

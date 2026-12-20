import Foundation

/// One page of the favorites picker's cards (`GET /recommendations/taste-seed/items`),
/// most recognizable first.
struct TasteSeedPage: Equatable {
    let items: [BrowseItem]
    let nextCursor: String?
}

extension APIv2Client {
    /// The server allows 1 to 60 cards a page.
    static let tasteSeedPageLimit = 1...60
    /// The most titles one `POST /recommendations/taste-seed` may carry.
    static let tasteSeedBatchLimit = 200

    func tasteSeedItems(cursor: String?, limit: Int, artwork: [String: String],
                        auth: CapturedOrdinaryRequestAuth) async throws -> TasteSeedPage {
        guard Self.tasteSeedPageLimit.contains(limit) else { throw APIv2Error.incompleteCatalogRead }
        var query = artwork
        query["limit"] = String(limit)
        if let cursor, !cursor.isEmpty { query["cursor"] = cursor }
        let raw = try await profileCatalogRead(path: "/api/v2/recommendations/taste-seed/items",
                                               query: query, auth: auth)
        let collection = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url)
            .decode(APIv2CatalogReadCollection<BrowseItem>.self, from: raw.data)
        guard collection.items.allSatisfy({ !$0.contentId.isEmpty }) else {
            throw APIv2Error.incompleteCatalogRead
        }
        let next = collection.page?.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
        return TasteSeedPage(items: collection.items, nextCursor: next)
    }

    /// Adds `ids` to the acting profile's favorites and queues a taste
    /// refresh. Returns how many favorites the server created; titles that
    /// were already favorites don't count.
    func submitTasteSeed(ids: [String], auth: CapturedOrdinaryRequestAuth) async throws -> Int {
        guard !ids.isEmpty, ids.count <= Self.tasteSeedBatchLimit,
              let profile = auth.profileId, !profile.isEmpty else {
            throw HTTPError.requestIdentityChanged
        }
        try await gate()
        guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        struct Body: Encodable { let itemIds: [String] }
        struct Result: Decodable { let added: Int }
        let data = try Self.snakeCaseEncoder.encode(Body(itemIds: ids))
        let raw = try await sendProfileRequest("POST", path: "/api/v2/recommendations/taste-seed", body: data,
                                               identity: Self.requestIdentity(auth, profile: profile), auth: auth)
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let result = try HTTPClient.makeJSONDecoder().decode(Result.self, from: raw.data)
        guard (0...ids.count).contains(result.added) else { throw APIv2Error.incompleteCatalogRead }
        return result.added
    }
}

import Foundation

/// TV channels (`/api/v2/tv`). Every operation is profile scoped: it needs a
/// selected profile and runs under the owner captured at its start.
///
/// The four writes are idempotent: repeating one leaves the same state.
extension APIv2Client {
    // MARK: getTVCapabilities

    func liveTVCapabilities() async throws -> LiveTVCapabilities {
        try await liveTVCall("GET", path: "/api/v2/tv/capabilities", status: 200)
    }

    // MARK: listTVChannels / getTVChannel

    /// Limits a list to the channels this app can play. The Mac has only the
    /// scheduled player, and a source can list many thousands of live channels.
    private static func playableModes(_ query: [String: String] = [:]) -> [String: String] {
        #if os(macOS)
        query.merging(["mode": "scheduled"]) { $1 }
        #else
        query
        #endif
    }

    func liveTVChannelPage(cursor: String? = nil) async throws -> LiveTVChannelList {
        try await liveTVCall("GET", path: "/api/v2/tv/channels",
                             query: Self.playableModes(cursor.map { ["cursor": $0] } ?? [:]), status: 200)
    }

    /// Channel stepping needs the original order across modes and pages.
    /// The store applies the platform and profile's playback capabilities.
    func liveTVChannels() async throws -> LiveTVChannelList {
        try await LiveTVGuideLoader.restarting { try await readLiveTVChannels() }
    }

    private func readLiveTVChannels() async throws -> LiveTVChannelList {
        var list = try await liveTVChannelPage()
        var items = list.items
        var seen = Set<String>()
        while list.page?.hasMore == true {
            guard let cursor = list.page?.nextCursor, seen.insert(cursor).inserted else {
                throw LiveTVGuideLoader.ReadError.pagingDidNotEnd
            }
            try Task.checkCancellation()
            let next = try await liveTVChannelPage(cursor: cursor)
            guard next.lineupRevision == list.lineupRevision else { throw LiveTVGuideLoader.ReadError.revisionChanged }
            list = next
            items += list.items
        }
        return LiveTVChannelList(items: items, lineupRevision: list.lineupRevision)
    }

    func liveTVGroups(cursor: String?) async throws -> LiveTVGroupPage {
        var query = ["limit": "100"]
        query["cursor"] = cursor
        return try await liveTVCall("GET", path: "/api/v2/tv/groups", query: query, status: 200)
    }

    /// Reads one channel, also one the profile hid from its own lists.
    func liveTVChannel(id: String) async throws -> LiveTVChannel {
        try await liveTVCall("GET", path: "/api/v2/tv/channels/\(try catalogPathSegment(id))", status: 200)
    }

    // MARK: listTVCollections

    func liveTVCollections(includeHidden: Bool) async throws -> LiveTVCollectionList {
        try await liveTVCall(
            "GET", path: "/api/v2/tv/collections",
            query: includeHidden ? ["include_hidden": "true"] : [:], status: 200
        )
    }

    // MARK: getTVGuide

    func liveTVGuidePage(_ query: LiveTVGuideQuery) async throws -> LiveTVGuidePage {
        var parameters = [
            "start": Self.liveTVInstant(query.start),
            "end": Self.liveTVInstant(query.end),
            "limit": String(query.limit),
        ]
        if let cursor = query.cursor { parameters["cursor"] = cursor }
        query.listing?.apply(to: &parameters)
        if let collectionId = query.collectionId { parameters["collection_id"] = collectionId }
        if query.favoritesOnly { parameters["favorites_only"] = "true" }
        if query.includeSummary {
            parameters["include"] = "summary"
            if let width = query.backdropWidth { parameters["backdrop_width"] = String(width) }
        }
        return try await liveTVCall("GET", path: "/api/v2/tv/guide", query: Self.playableModes(parameters), status: 200)
    }

    func liveTVHomeRows() async throws -> [LiveTVHomeRow] {
        struct Rows: Decodable { let items: [LiveTVHomeRow] }
        let rows: Rows = try await liveTVCall("GET", path: "/api/v2/tv/home-rows", status: 200)
        return rows.items
    }

    // MARK: getTVOnNow

    func liveTVOnNowPage(_ query: LiveTVOnNowQuery) async throws -> LiveTVOnNowPage {
        var parameters = ["limit": String(query.limit)]
        if let channelId = query.channelId {
            parameters["channel_id"] = channelId
            if let count = query.upcoming { parameters["upcoming"] = String(count) }
        } else {
            if let cursor = query.cursor { parameters["cursor"] = cursor }
            query.listing?.apply(to: &parameters)
            if let collectionId = query.collectionId { parameters["collection_id"] = collectionId }
            if query.favoritesOnly { parameters["favorites_only"] = "true" }
            parameters = Self.playableModes(parameters)
        }
        if let width = query.backdropWidth { parameters["backdrop_width"] = String(width) }
        return try await liveTVCall("GET", path: "/api/v2/tv/on-now", query: parameters, status: 200)
    }

    // MARK: getTVProgram

    /// One program whole, with the catalog item its slot plays. `sizesArtwork`
    /// only where the capabilities say the read takes sizes.
    func liveTVProgram(id: String, sizesArtwork: Bool) async throws -> LiveTVProgramDetails {
        try await liveTVCall(
            "GET", path: "/api/v2/tv/programs/\(try catalogPathSegment(id))",
            query: sizesArtwork ? ["poster_width": "352", "backdrop_width": "640"] : [:], status: 200
        )
    }

    // MARK: tuneTVChannel

    func tuneLiveTVChannel(id: String) async throws -> LiveTVTune {
        try await liveTVCall(
            "POST", path: "/api/v2/tv/channels/\(try catalogPathSegment(id))/tune", status: 200
        )
    }

    // MARK: addTVFavorite / removeTVFavorite

    func setLiveTVFavorite(channelId: String, favorite: Bool) async throws {
        _ = try await liveTVSend(
            favorite ? "PUT" : "DELETE",
            path: "/api/v2/tv/favorites/\(try catalogPathSegment(channelId))", status: 204
        )
    }

    // MARK: hideTVCollection / showTVCollection

    func setLiveTVCollectionHidden(collectionId: String, hidden: Bool) async throws {
        _ = try await liveTVSend(
            hidden ? "PUT" : "DELETE",
            path: "/api/v2/tv/hidden-collections/\(try catalogPathSegment(collectionId))", status: 204
        )
    }

    // MARK: Transport

    private static func liveTVInstant(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func liveTVCall<T: Decodable>(
        _ method: String, path: String, query: [String: String] = [:], status: Int
    ) async throws -> T {
        let response = try await liveTVSend(method, path: path, query: query, status: status)
        // The server's own artwork URLs are root-relative: resolve them
        // against the server that answered, as every catalog read does.
        return try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(T.self, from: response.data)
    }

    private func liveTVSend(
        _ method: String, path: String, query: [String: String] = [:], status: Int
    ) async throws -> HTTPRawResponse {
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        try await gate()
        let identity = Self.requestIdentity(auth, profile: profile)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, query: query,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard response.statusCode == status else { throw APIv2Error.httpStatus(response.statusCode) }
        return response
    }
}

import Foundation

/// Media requests (`/api/v2/requests`). Every operation is profile scoped:
/// it needs a selected profile, sends `X-Profile-Id` (and the profile proof
/// when one is held), and runs under the owner captured at the start.
///
/// Follow and unfollow are naturally idempotent: repeating one leaves the
/// same state, so a lost answer is safe to send again.
///
/// Create, cancel and remove are `non_retryable` in the contract. None is replayed
/// after an uncertain outcome; the callers re-read server state instead. An
/// owner change once a mutation has captured its owner is uncertain too: the
/// response is discarded, but the server may already have acted.
extension APIv2Client {
    // MARK: getRequestStatus

    func requestsStatus(expectedIdentity: HTTPRequestIdentity? = nil) async throws -> RequestsFeatureStatus {
        try await requestsCall("GET", path: "/api/v2/requests/status", status: 200, expectedIdentity: expectedIdentity)
    }

    // MARK: searchRequestMedia

    func searchRequestMedia(query: String, mediaType: RequestMediaType, page: Int) async throws -> RequestMediaPage {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIv2RequestsError.emptySearchQuery
        }
        let type: String
        switch mediaType {
        case .movie, .series, .all: type = mediaType.rawValue
        case .unknown: throw APIv2RequestsError.unsupportedMediaType
        }
        return try await requestsCall("GET", path: "/api/v2/requests/search",
            query: ["q": query, "media_type": type, "page": String(max(page, 1))], status: 200)
    }

    // MARK: listDiscoverSections

    func requestDiscoverLayout() async throws -> RequestDiscoverLayout {
        let collection: APIv2DiscoverSectionCollection = try await requestsCall(
            "GET", path: "/api/v2/requests/discover", status: 200)
        return RequestDiscoverLayout(sections: collection.items, rowOrder: collection.rowOrder ?? [])
    }

    // MARK: getDiscoverRow

    /// One page of a row of the server's Discover layout, for its See all page.
    func requestDiscoverRow(key: String, page: Int) async throws -> RequestDiscoverySection {
        let escaped = try catalogPathSegment(key)
        return try await requestsCall("GET", path: "/api/v2/requests/discover/rows/\(escaped)",
            query: ["page": String(max(page, 1))], status: 200)
    }

    // MARK: getRequestMediaDetail

    func requestMediaDetail(mediaType: RequestMediaType, tmdbId: Int) async throws -> RequestMediaDetail {
        let type = try Self.requestableMediaType(mediaType)
        return try await requestsCall("GET", path: "/api/v2/requests/detail/\(type)/\(tmdbId)", status: 200)
    }

    func requestOptions(mediaType: RequestMediaType, tmdbId: Int, seasons: [Int]) async throws -> RequestOffer {
        let type = try Self.requestableMediaType(mediaType)
        let query = seasons.isEmpty ? [:] : ["seasons": seasons.map(String.init).joined(separator: ",")]
        return try await requestsCall("GET", path: "/api/v2/requests/options/\(type)/\(tmdbId)", query: query, status: 200)
    }

    func pendingRequestOptions(id: String) async throws -> RequestOffer {
        let path = "/api/v2/requests/\(try catalogPathSegment(id))/options"
        return try await requestsCall("GET", path: path, status: 200)
    }

    func updateRequestOptions(id: String, settings: RequestSettings) async throws -> MediaRequest {
        let path = "/api/v2/requests/\(try catalogPathSegment(id))/options"
        return try await requestsCall("POST", path: path, body: try Self.sortedSnakeCaseEncoder.encode(settings), status: 200)
    }

    func followRequestSelection(id: String, following: Bool) async throws {
        let path = "/api/v2/requests/selections/\(try catalogPathSegment(id))/follow"
        _ = try await requestsSend(following ? "PUT" : "DELETE", path: path, status: 204)
    }

    // MARK: createRequest (non_retryable)

    func createRequest(_ input: CreateRequestInput) async throws -> MediaRequest {
        _ = try Self.requestableMediaType(input.mediaType)
        return try await requestsCall("POST", path: "/api/v2/requests", body: try Self.sortedSnakeCaseEncoder.encode(input), status: 201)
    }

    /// Sends the request only for `owner`, the owner of the read that
    /// offered it; nothing is sent once another owner acts.
    func createRequest(_ input: CreateRequestInput, owner: CapturedOrdinaryRequestAuth) async throws -> MediaRequest {
        _ = try Self.requestableMediaType(input.mediaType)
        return try await requestsCall("POST", path: "/api/v2/requests", body: try Self.sortedSnakeCaseEncoder.encode(input), status: 201,
                                      owner: owner)
    }

    // MARK: listMyRequests

    /// The acting profile's own requests, up to 100 pages (see `requestList`).
    func myRequests() async throws -> [MediaRequest] {
        try await requestList(path: "/api/v2/requests/mine", maxPages: 100)
    }

    // MARK: cancelRequest (non_retryable)

    func cancelRequest(id: String, reason: String?, selection: Bool = false) async throws -> MediaRequest {
        let base = selection ? "/api/v2/requests/selections" : "/api/v2/requests"
        let path = "\(base)/\(try catalogPathSegment(id))/cancel"
        return try await requestsCall("POST", path: path, body: try Self.sortedSnakeCaseEncoder.encode(CancelRequestBody(reason: reason)), status: 200)
    }

    // MARK: removeFailedRequest (non_retryable)

    /// `DELETE /api/v2/requests/{id}`: deletes the viewer's failed request
    /// that delivered nothing. Answers 204 with no body, or 409 `conflict`
    /// once the request was retried, completed, or delivered a copy.
    func removeFailedRequest(id: String) async throws {
        let path = "/api/v2/requests/\(try catalogPathSegment(id))"
        _ = try await requestsSend("DELETE", path: path, status: 204)
    }

    // MARK: followRequestMedia / unfollowRequestMedia (naturally idempotent)

    /// `PUT /api/v2/requests/follows/{media_type}/{tmdb_id}`: hear when a
    /// title someone else requested becomes available. Answers the title's
    /// request state for the viewer. With `owner`, it is sent only for the
    /// owner of the read that offered it.
    func followRequestMedia(
        mediaType: RequestMediaType, tmdbId: Int, catalogSeasonId: String? = nil,
        owner: CapturedOrdinaryRequestAuth? = nil
    ) async throws -> RequestState {
        let type = try Self.requestableMediaType(mediaType)
        let query = catalogSeasonId.map { ["catalog_season_id": $0] } ?? [:]
        return try await requestsCall("PUT", path: "/api/v2/requests/follows/\(type)/\(tmdbId)",
                                      query: query, status: 200, owner: owner)
    }

    /// `DELETE /api/v2/requests/follows/{media_type}/{tmdb_id}`. Answers 204
    /// with no body. With `owner`, as for `followRequestMedia`.
    func unfollowRequestMedia(
        mediaType: RequestMediaType, tmdbId: Int, catalogSeasonId: String? = nil,
        owner: CapturedOrdinaryRequestAuth? = nil
    ) async throws {
        let type = try Self.requestableMediaType(mediaType)
        let query = catalogSeasonId.map { ["catalog_season_id": $0] } ?? [:]
        _ = try await requestsSend("DELETE", path: "/api/v2/requests/follows/\(type)/\(tmdbId)",
                                   query: query, status: 204, owner: owner)
    }

    /// Follows `page.next_cursor` under one owner captured at the start. A
    /// failed page, a missing or repeated cursor, or the page bound fails the
    /// whole load instead of returning a partial list.
    private func requestList(path: String, maxPages: Int) async throws -> [MediaRequest] {
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(),
              let profile = auth.profileId else { throw HTTPError.requestIdentityChanged }
        let identity = Self.requestIdentity(auth, profile: profile)
        var records: [MediaRequest] = []
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0..<maxPages {
            try await gate()
            try await requireRequestsAccess(identity)
            var query = ["limit": "50"]
            if let cursor { query["cursor"] = cursor }
            let requestQuery = query
            let raw = try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(method: "GET", path: path,
                        query: requestQuery, requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
                }
            }
            guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
            let response = try HTTPClient.makeJSONDecoder().decode(APIv2RequestsPage.self, from: raw.data)
            records.append(contentsOf: response.items)
            guard let page = response.page, page.hasMore else { return records }
            guard let next = page.nextCursor, !next.isEmpty, seen.insert(next).inserted else {
                throw APIv2Error.incompleteRequestList
            }
            cursor = next
        }
        throw APIv2Error.incompleteRequestList
    }

    // MARK: Transport

    private func requestsCall<T: Decodable>(_ method: String, path: String, query: [String: String] = [:],
                                            body: Data? = nil, status: Int,
                                            owner: CapturedOrdinaryRequestAuth? = nil,
                                            expectedIdentity: HTTPRequestIdentity? = nil) async throws -> T {
        let response = try await requestsSend(method, path: path, query: query, body: body, status: status,
                                              owner: owner, expectedIdentity: expectedIdentity)
        return try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(T.self, from: response.data)
    }

    /// A view task can survive a dismissal or wait behind a profile switch.
    /// Recheck the live grant after the dispatch gate, including each page.
    private func requireRequestsAccess(_ identity: HTTPRequestIdentity) async throws {
        guard tokenStore === TokenStore.shared else { return }
        guard await RequestsFeatureStore.shared.permits(identity) else {
            throw HTTPError.requestIdentityChanged
        }
    }

    /// Sends one profile-scoped call and requires `status`; the caller reads
    /// the body, if there is one. With `owner`, it is sent only while that
    /// owner still acts.
    private func requestsSend(_ method: String, path: String, query: [String: String] = [:],
                              body: Data? = nil, status: Int,
                              owner: CapturedOrdinaryRequestAuth? = nil,
                              expectedIdentity: HTTPRequestIdentity? = nil) async throws -> HTTPRawResponse {
        let origin = tokenStore.ownerSnapshot
        try await gate()
        guard var auth = await tokenStore.captureOrdinaryRequestAuth(), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        if let owner {
            guard owner.sameCredentialIdentity(as: auth) else { throw APIv2OwnerChangedBeforeDispatch() }
            auth = owner
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        try Self.requireSettingsIdentity(expectedIdentity, matches: identity)
        if path != "/api/v2/requests/status" {
            guard origin.matches(auth) else { throw HTTPError.requestIdentityChanged }
            try await requireRequestsAccess(identity)
        }
        let response: HTTPRawResponse
        do {
            response = try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(method: method, path: path, query: query, body: body,
                        requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
                }
            }
        } catch HTTPError.authorityChanged where method != "GET" {
            throw APIv2RequestsError.outcomeUnknownOwnerChanged
        } catch HTTPError.requestIdentityChanged where method != "GET" {
            // Raised both just before the bytes leave and after the response
            // arrives, so it cannot prove the mutation was never sent.
            throw APIv2RequestsError.outcomeUnknownOwnerChanged
        }
        guard response.statusCode == status else { throw APIv2Error.httpStatus(response.statusCode) }
        return response
    }

    private static func requestableMediaType(_ type: RequestMediaType) throws -> String {
        switch type {
        case .movie, .series: return type.rawValue
        case .all, .unknown: throw APIv2RequestsError.unsupportedMediaType
        }
    }
}

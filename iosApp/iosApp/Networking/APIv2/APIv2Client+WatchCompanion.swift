import Foundation

/// Watch Companion (`docs/playback-api.md` in silo-server): recaps of earlier
/// episodes and of the video so far, and the last lines spoken.
///
/// Only `requestRecap` can spend the server's AI budget, so it runs for
/// something the viewer opened and never on its own. The other calls read what
/// is stored. Each names the owner the panel was opened by: after a profile
/// switch it is refused instead of answering for someone else.
extension APIv2Client {
    /// A server without the endpoint offers nothing, which is an answer. Any
    /// other failure throws, so the caller keeps what it knew.
    func watchCompanionCapability() async throws -> WatchCompanionCapability {
        do {
            let data = try await settingsRead("/api/v2/capabilities/watch-companion", profileRequired: true)
            return try HTTPClient.makeJSONDecoder().decode(APIv2WatchCompanionCapability.self, from: data).value
        } catch APIv2Error.problem(let problem) where problem.status == 404 {
            return .unavailable
        } catch APIv2Error.httpStatus(404) {
            return .unavailable
        }
    }

    /// Where the recaps of a file stand. With `titlePage` the server takes the
    /// profile's resume point and `fileId` may be left out; a player names the
    /// file and, for So far, the point.
    func watchCompanion(
        contentId: String, fileId: Int?, titlePage: Bool, at seconds: Int? = nil,
        opensLastSeason: Bool = false, original: Bool = false,
        language: String, auth: CapturedOrdinaryRequestAuth
    ) async throws -> WatchCompanionRead {
        var query = ["app_language": language]
        query["file_id"] = fileId.map(String.init)
        if titlePage { query["title_page"] = "true" }
        query["at"] = seconds.map(String.init)
        if opensLastSeason { query["open"] = "last_season" }
        if original { query["original"] = "true" }
        return try await companionCall("GET", contentId, "companion", query: query, auth: auth).value
    }

    /// With `recapped`, the episodes Previously on covers. Otherwise the ones
    /// before them, newest first, a page at a time.
    func watchCompanionEarlier(
        contentId: String, fileId: Int, recapped: Bool = false, cursor: String? = nil,
        original: Bool = false, language: String, auth: CapturedOrdinaryRequestAuth
    ) async throws -> WatchEarlierPage {
        var query = ["file_id": String(fileId)]
        query["cursor"] = cursor
        if recapped {
            query["recapped"] = "true"
            query["app_language"] = language
            if original { query["original"] = "true" }
        }
        return try await companionCall("GET", contentId, "companion/earlier", query: query, auth: auth).value
    }

    /// The lines that ended in the 30 seconds before `seconds`.
    func watchDialogueLines(
        contentId: String, fileId: Int, at seconds: Int, language: String?,
        auth: CapturedOrdinaryRequestAuth
    ) async throws -> WatchDialogueLines {
        var query = ["file_id": String(fileId), "at": String(seconds)]
        query["language"] = language
        return try await companionCall("GET", contentId, "dialogue/lines", query: query, auth: auth).value
    }

    /// Asks for a recap, or for the translation of one that is stored. The
    /// server returns a stored one, joins one being written, or starts it.
    func requestRecap(
        contentId: String, _ request: APIv2WatchRecapRequest, auth: CapturedOrdinaryRequestAuth
    ) async throws -> WatchRecapReceipt {
        let body = try Self.sortedSnakeCaseEncoder.encode(request)
        let answer: (value: WatchRecapSection, retryAfter: Double?) = try await companionCall(
            "POST", contentId, "companion/recaps", body: body, auth: auth
        )
        return WatchRecapReceipt(section: answer.value, retryAfter: answer.retryAfter)
    }

    private func companionCall<Value: Decodable>(
        _ method: String, _ contentId: String, _ suffix: String,
        query: [String: String] = [:], body: Data? = nil, auth: CapturedOrdinaryRequestAuth
    ) async throws -> (value: Value, retryAfter: Double?) {
        try await gate()
        let path = "/api/v2/watch/\(try catalogPathSegment(contentId))/\(suffix)"
        do {
            let identity = try await checkedProfileIdentity(auth)
            let raw = try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(
                        method: method, path: path, query: query, body: body, requestIdentity: identity,
                        acceptedStatuses: Self.companionRefusals, expectedAccount: auth.account, expectedAuth: auth
                    )
                }
            }
            try Task.checkCancellation()
            if let refusal = Self.companionRefusal(raw) { throw refusal }
            return (try HTTPClient.makeJSONDecoder().decode(Value.self, from: raw.data), Self.retryAfter(raw))
        } catch HTTPError.requestIdentityChanged, HTTPError.authorityChanged {
            throw WatchCompanionError.denied
        }
    }

    private static let companionRefusals: Set<Int> = [403, 404, 409, 422, 429, 503]

    private static func retryAfter(_ raw: HTTPRawResponse) -> Double? {
        raw.header("retry-after").flatMap(Double.init).flatMap(WatchCompanionNumber.wait)
    }

    private static func companionRefusal(_ raw: HTTPRawResponse) -> WatchCompanionError? {
        switch raw.statusCode {
        case 200...299: nil
        case 409: .off
        case 422: .refused
        case 429, 503:
            // A server that names no wait still gets one.
            .busy(retryAfter: retryAfter(raw) ?? 5)
        default: .denied
        }
    }
}

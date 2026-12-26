import Foundation

struct IssueStatus: Decodable {
    let state: String
    let allowed: Bool?
    let categories: [String]?
    let commentsSupported: Bool?
    let sharedWithTracker: Bool?
    let trackerCategories: [String]?
    let commentsSharedWithTracker: Bool?

    var available: Bool { state == "available" && allowed == true }

    var choices: [IssueCategory] {
        var seen = Set<IssueCategory>()
        return (categories ?? []).map(IssueCategory.init(wire:)).filter { seen.insert($0).inserted }
    }

    /// Until a category is chosen a restricted tracker has no definite audience.
    func shares(_ category: IssueCategory?) -> Bool? {
        guard sharedWithTracker == true else { return false }
        guard let scope = trackerCategories, !scope.isEmpty else { return true }
        return category.map { scope.contains($0.rawValue) }
    }
}

enum IssueCategory: String, Encodable, CaseIterable {
    case video, audio, subtitles, metadata, version, other

    init(wire: String) { self = Self(rawValue: wire) ?? .other }
}

struct IssueSubmission: Encodable, Equatable {
    struct Target: Encodable, Equatable {
        enum Kind: String, Codable { case movie, series, season, episode }
        let kind: Kind
        let contentId: String
    }

    struct Observations: Encodable, Equatable {
        let subtitleDelayMs: Int?
        let droppedFrames: Int?
        let decodeEngine: String?
    }

    var submissionId = UUID().uuidString
    let target: Target
    let category: IssueCategory
    let description: String?
    let mediaFileId: String?
    let positionMs: Int64?
    let playbackSessionId: String?
    let clientObservations: Observations?
}

struct IssueConfirmation: Decodable {
    let id: String
}

#if !os(tvOS)
struct IssueReport: Decodable, Identifiable {
    struct Details: Decodable {
        struct Target: Decodable {
            let kind: String
            let title: String?
            let seasonNumber: Int?
            let episodeNumber: Int?
            let episodeTitle: String?
        }

        struct Version: Decodable {
            let label: String?
            let fileId: String?
        }

        let target: Target
        let version: Version?
        let description: String?
        let resolutionNote: String?
        let positionMs: Int64?
        let playbackAttached: Bool?
        let commentsSharedWithTracker: Bool?
        let activity: [Activity]?
    }

    struct Activity: Decodable, Identifiable {
        let id: String
        let kind: String
        let author: String
        let authorName: String?
        let body: String?
        let statusTo: String?
        let createdAt: Date
    }

    let id: String
    let status: String
    let category: IssueCategory
    let createdAt: Date
    let updatedAt: Date
    let resolvedAt: Date?
    let details: Details?

    private enum Keys: CodingKey { case id, status, category, receipt, createdAt, updatedAt, resolvedAt }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        id = try values.decode(String.self, forKey: .id)
        guard Self.validID(id) else { throw APIv2Error.invalidCatalogQuery }
        status = try values.decode(String.self, forKey: .status)
        category = IssueCategory(wire: try values.decode(String.self, forKey: .category))
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        resolvedAt = try values.decodeIfPresent(Date.self, forKey: .resolvedAt)
        // A receipt can still contain empty or obsolete title fields. Never retain them.
        details = try values.decode(Bool.self, forKey: .receipt) ? nil : Details(from: decoder)
    }

    static func validID(_ id: String) -> Bool {
        id != "status" && CatalogPathSegment.encode(id) == id && !id.contains("\\")
    }
}

enum IssueUpdate {
    case commented, withdrawn
    case report(IssueReport)
}

enum IssueAction: Equatable {
    case comment(String, disclosed: Bool)
    case resolve, reopen, withdraw
}

#endif
enum IssueFailure: Error {
    case quota, later, missing, conflict, invalid, disabled, forbidden

    static func classify(_ error: Error, probing: Bool = false) -> IssueFailure? {
        if let failure = error as? IssueFailure { return failure }
        let code: Int
        switch error {
        case APIv2Error.problem(let problem):
            if ["capability_disabled", "capability_not_configured", "capability_unsupported"].contains(problem.identifier) {
                return .disabled
            }
            code = problem.status
        case APIv2Error.httpStatus(let status): code = status
        case APIv2Error.serverUpdateRequired: return .disabled
        default: return nil
        }
        switch code {
        case 403: return probing ? .disabled : .forbidden
        case 404: return probing ? .disabled : .missing
        case 409: return .conflict
        case 422: return .invalid
        default: return nil
        }
    }
}

extension APIv2Client {
    func issueStatus(auth: CapturedOrdinaryRequestAuth) async throws -> IssueStatus {
        try await issueRequest(auth, suffix: "/status").decoded()
    }

    func createIssue(_ input: IssueSubmission, auth: CapturedOrdinaryRequestAuth) async throws -> IssueConfirmation {
        guard !input.target.contentId.isEmpty else { throw IssueFailure.invalid }
        return try await issueRequest(auth, "POST", suffix: "", body: Self.sortedSnakeCaseEncoder.encode(input),
                                      status: 201, canHitQuota: true).decoded()
    }

    #if !os(tvOS)
    func issues(status: String?, cursor: String?, auth: CapturedOrdinaryRequestAuth) async throws
        -> APIv2CatalogReadCollection<IssueReport> {
        var query = ["limit": "30"]
        query["status"] = status
        query["cursor"] = cursor
        return try await issueRequest(auth, suffix: "", query: query).decoded()
    }

    func issue(_ id: String, auth: CapturedOrdinaryRequestAuth) async throws -> IssueReport {
        guard IssueReport.validID(id) else { throw IssueFailure.invalid }
        let result: IssueReport = try await issueRequest(auth, suffix: "/" + id).decoded()
        guard result.id == id else { throw IssueFailure.missing }
        return result
    }

    func updateIssue(_ id: String, action: IssueAction, auth: CapturedOrdinaryRequestAuth) async throws -> IssueUpdate {
        guard IssueReport.validID(id) else { throw IssueFailure.invalid }
        let path = "/" + id
        switch action {
        case .comment(let text, let disclosed):
            struct Comment: Encodable {
                let body: String
                let trackerDisclosureShown: Bool?
            }
            let body = Comment(body: text, trackerDisclosureShown: disclosed ? true : nil)
            _ = try await issueRequest(auth, "POST", suffix: path + "/comments",
                                       body: Self.sortedSnakeCaseEncoder.encode(body), status: 201)
            return .commented
        case .withdraw:
            _ = try await issueRequest(auth, "DELETE", suffix: path, status: 204)
            return .withdrawn
        case .resolve, .reopen:
            let suffix = action == .resolve ? "/resolve" : "/reopen"
            let result: IssueReport = try await issueRequest(auth, "POST", suffix: path + suffix,
                                                             canHitQuota: action == .reopen).decoded()
            guard result.id == id else { throw IssueFailure.missing }
            return .report(result)
        }
    }

    #endif
    private func issueRequest(
        _ auth: CapturedOrdinaryRequestAuth, _ method: String = "GET", suffix: String,
        query: [String: String] = [:], body: Data? = nil, status: Int = 200, canHitQuota: Bool = false
    ) async throws -> HTTPRawResponse {
        try await gate()
        let identity = try await checkedProfileIdentity(auth)
        let raw = try await sendProfileRequest(method, path: "/api/v2/issues" + suffix, query: query,
            body: body, identity: identity, auth: auth, acceptedStatuses: [429])
        if raw.statusCode == 429 {
            throw canHitQuota && raw.header("retry-after") == nil ? IssueFailure.quota : IssueFailure.later
        }
        guard raw.statusCode == status else { throw APIv2Error.httpStatus(raw.statusCode) }
        return raw
    }
}

private extension HTTPRawResponse {
    func decoded<T: Decodable>() throws -> T {
        try HTTPClient.makeJSONDecoder().decode(T.self, from: data)
    }
}

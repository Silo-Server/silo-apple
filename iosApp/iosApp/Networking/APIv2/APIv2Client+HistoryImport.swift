import Foundation

// Personal watch history import and watch services (contract C3, item F).
// Every call names the acting profile; the server enforces the same policy
// the screen reads.

/// `GET /history-imports/capability`.
struct HistoryImportCapability: Decodable, Equatable {
    let state: String
    let allowed: Bool
    let embyCustomServer: Bool?
    /// The server reports a per-profile import policy (`GET /history-imports/policy`).
    let personalImportPolicy: Bool?

    var isAvailable: Bool { allowed && state == "available" }
}

/// `GET /history-imports/policy` for the acting profile.
struct HistoryImportPolicy: Decodable, Equatable {
    struct Provider: Decodable, Equatable {
        let key: String
        let displayName: String
        let allowed: Bool
    }

    /// `off`, `admin_sources` or `own_servers`.
    let personalImports: String
    let adminSourcesAllowed: Bool
    let ownServersAllowed: Bool
    let watchProviders: [Provider]
    let childProfile: Bool?
}

/// A server an administrator set up to import from.
struct HistoryImportSource: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    /// `plex` or `emby`.
    let sourceType: String
    let hasAdminToken: Bool
    let enabled: Bool
}

struct HistoryImportPlexPin: Decodable, Equatable {
    let sessionId: String
    let pinCode: String
    let authUrl: String
    let expiresAt: String
}

struct HistoryImportPlexServer: Decodable, Equatable, Identifiable {
    let name: String
    let clientIdentifier: String
    let owned: Bool
    var id: String { clientIdentifier }
}

struct HistoryImportPlexStatus: Decodable, Equatable {
    let authenticated: Bool
    let servers: [HistoryImportPlexServer]
}

struct HistoryImportEmbyServer: Decodable, Equatable, Identifiable {
    let serverId: String
    let name: String
    var id: String { serverId }
}

struct HistoryImportEmbyConnect: Decodable, Equatable {
    let connectSessionId: String
    let servers: [HistoryImportEmbyServer]
}

/// `POST /history-imports/runs`. Only the fields one way of signing in uses
/// are sent.
struct HistoryImportRunRequest: Encodable, Equatable {
    var profileId: String
    var source: String
    var sourceId: String?
    var username: String?
    var password: String?
    var plexSessionId: String?
    var plexServerId: String?
    var connectSessionId: String?
    var serverId: String?
    var embyBaseUrl: String?
    var jellyfinBaseUrl: String?
    var jellyfinUsername: String?
    var jellyfinPassword: String?

    init(profileId: String, source: String) {
        self.profileId = profileId
        self.source = source
    }
}

struct HistoryImportRun: Decodable, Equatable {
    struct Unmatched: Decodable, Equatable {
        let kind: String
        let title: String
        let year: Int?
        let reason: String
    }

    let id: String
    let status: String
    let terminal: Bool
    let sourceType: String
    let fetched: Int
    let matched: Int
    let unmatched: Int
    let progressUpdated: Int
    let historyCreated: Int
    let watchlistAdded: Int
    let favoritesImported: Int
    let ratingsImported: Int
    let skipped: Int
    let warnings: [String]
    let unmatchedSamples: [Unmatched]
    let errorMessage: String?
}

/// A watch service (Trakt, Simkl, MDBList and other plugins).
struct WatchProviderSummary: Decodable, Equatable {
    struct Capabilities: Decodable, Equatable {
        let importWatched: Bool
        let importProgress: Bool
        let importFavorites: Bool
        let importWatchlist: Bool
        let importRatings: Bool
    }

    struct ConfigField: Decodable, Equatable {
        let key: String
        let required: Bool
    }

    let key: String
    let displayName: String
    let capabilities: Capabilities
    let connectionConfigSchema: [ConfigField]?
}

/// This profile's connection to a watch service.
struct WatchProviderConnection: Decodable, Equatable {
    /// `device_code` or `api_key`.
    let authMethod: String
    let connected: Bool
    let displayName: String
    let providerUsername: String?
    let importWatchedEnabled: Bool
    let importProgressEnabled: Bool
    let importFavoritesEnabled: Bool
    let importWatchlistEnabled: Bool
    let importRatingsEnabled: Bool
    let capabilities: WatchProviderSummary.Capabilities
    /// The administrator set the service up; a device-code service without
    /// it can't connect.
    let credentialsConfigured: Bool?

    var importsAnything: Bool {
        importWatchedEnabled || importProgressEnabled || importFavoritesEnabled
            || importWatchlistEnabled || importRatingsEnabled
    }
}

/// `GET /watch-providers/{p}/connection/settings`: the switches, under the
/// entity tag the PATCH needs.
struct WatchProviderSettings: Decodable, Equatable {
    let importWatchedEnabled: Bool
    let importProgressEnabled: Bool
    let importFavoritesEnabled: Bool
    let importWatchlistEnabled: Bool
    let importRatingsEnabled: Bool
}

struct WatchProviderDeviceAuth: Decodable, Equatable {
    let id: String
    let userCode: String
    let verificationUrl: String
    let intervalSeconds: Int
    let expiresAt: String
}

struct WatchProviderSyncRun: Decodable, Equatable {
    let id: String
    let status: String
    let inboundWatchedImported: Int
    let inboundProgressImported: Int
    let inboundFavoritesImported: Int
    let inboundWatchlistImported: Int
    let inboundRatingsImported: Int
    let error: String?
    let completedAt: String?
}

extension APIv2Client {
    // MARK: Reads

    func historyImportCapability(auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportCapability {
        try await historyGet("/api/v2/history-imports/capability", auth: auth).0
    }

    func historyImportPolicy(auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportPolicy {
        try await historyGet("/api/v2/history-imports/policy", auth: auth).0
    }

    func historyImportSources(auth: CapturedOrdinaryRequestAuth) async throws -> [HistoryImportSource] {
        struct Page: Decodable { let items: [HistoryImportSource] }
        let page: Page = try await historyGet("/api/v2/history-imports/sources", auth: auth).0
        return page.items
    }

    func historyImportRun(id: String, auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportRun {
        try await historyGet("/api/v2/history-imports/runs/\(try catalogPathSegment(id))", auth: auth).0
    }

    func watchProviders(auth: CapturedOrdinaryRequestAuth) async throws -> [WatchProviderSummary] {
        struct Page: Decodable { let items: [WatchProviderSummary] }
        let page: Page = try await historyGet("/api/v2/watch-providers", auth: auth).0
        return page.items
    }

    func watchProviderConnection(_ provider: String, auth: CapturedOrdinaryRequestAuth) async throws -> WatchProviderConnection {
        try await historyGet("/api/v2/watch-providers/\(try catalogPathSegment(provider))/connection", auth: auth).0
    }

    /// The import switches and the entity tag a change to them needs.
    func watchProviderSettings(_ provider: String, auth: CapturedOrdinaryRequestAuth) async throws
        -> (settings: WatchProviderSettings, etag: String?) {
        try await historyGet("/api/v2/watch-providers/\(try catalogPathSegment(provider))/connection/settings", auth: auth)
    }

    func watchProviderSyncRuns(_ provider: String, auth: CapturedOrdinaryRequestAuth) async throws -> [WatchProviderSyncRun] {
        struct Page: Decodable { let items: [WatchProviderSyncRun] }
        let page: Page = try await historyGet(
            "/api/v2/watch-providers/\(try catalogPathSegment(provider))/sync-runs", auth: auth).0
        return page.items
    }

    // MARK: Sign-ins and runs

    func historyImportPlexPin(auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportPlexPin {
        try await historySend("POST", "/api/v2/history-imports/plex/auth/pin", body: Optional<String>.none, auth: auth)
    }

    func historyImportPlexCheck(sessionId: String, auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportPlexStatus {
        struct Body: Encodable { let sessionId: String }
        return try await historySend("POST", "/api/v2/history-imports/plex/auth/check",
                                     body: Body(sessionId: sessionId), auth: auth)
    }

    func historyImportEmbyConnect(username: String, password: String,
                                  auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportEmbyConnect {
        struct Body: Encodable { let username: String; let password: String }
        return try await historySend("POST", "/api/v2/history-imports/emby-connect/login",
                                     body: Body(username: username, password: password), auth: auth)
    }

    /// Answers 202 with the queued run.
    func startHistoryImport(_ request: HistoryImportRunRequest, auth: CapturedOrdinaryRequestAuth) async throws -> HistoryImportRun {
        try await historySend("POST", "/api/v2/history-imports/runs", body: request, expect: [200, 201, 202], auth: auth)
    }

    func watchProviderDeviceCode(_ provider: String, auth: CapturedOrdinaryRequestAuth) async throws -> WatchProviderDeviceAuth {
        try await historySend("POST", "/api/v2/watch-providers/\(try catalogPathSegment(provider))/auth/device-code",
                              body: Optional<String>.none, auth: auth)
    }

    func watchProviderPoll(_ provider: String, authSessionId: String,
                           auth: CapturedOrdinaryRequestAuth) async throws -> WatchProviderConnection {
        struct Body: Encodable { let authSessionId: String }
        return try await historySend("POST", "/api/v2/watch-providers/\(try catalogPathSegment(provider))/auth/poll",
                                     body: Body(authSessionId: authSessionId), auth: auth)
    }

    func watchProviderAPIKey(_ provider: String, apiKey: String,
                             auth: CapturedOrdinaryRequestAuth) async throws -> WatchProviderConnection {
        struct Body: Encodable { let apiKey: String }
        return try await historySend("POST", "/api/v2/watch-providers/\(try catalogPathSegment(provider))/auth/api-key",
                                     body: Body(apiKey: apiKey), auth: auth)
    }

    /// Turns on every import the service can do, under the settings' tag.
    func enableWatchProviderImports(_ provider: String, capabilities: WatchProviderSummary.Capabilities, etag: String,
                                    auth: CapturedOrdinaryRequestAuth) async throws {
        struct Body: Encodable {
            let importWatchedEnabled: Bool?
            let importProgressEnabled: Bool?
            let importFavoritesEnabled: Bool?
            let importWatchlistEnabled: Bool?
            let importRatingsEnabled: Bool?
        }
        func on(_ supported: Bool) -> Bool? { supported ? true : nil }
        let body = Body(importWatchedEnabled: on(capabilities.importWatched),
                        importProgressEnabled: on(capabilities.importProgress),
                        importFavoritesEnabled: on(capabilities.importFavorites),
                        importWatchlistEnabled: on(capabilities.importWatchlist),
                        importRatingsEnabled: on(capabilities.importRatings))
        let _: IgnoredBody = try await historySend(
            "PATCH", "/api/v2/watch-providers/\(try catalogPathSegment(provider))/connection",
            body: body, headers: ["If-Match": try Self.entityTag(etag)], auth: auth)
    }

    /// Starts a sync; returns the run it queued.
    func syncWatchProvider(_ provider: String, auth: CapturedOrdinaryRequestAuth) async throws -> WatchProviderSyncRun {
        struct Output: Decodable { let run: WatchProviderSyncRun }
        let output: Output = try await historySend(
            "POST", "/api/v2/watch-providers/\(try catalogPathSegment(provider))/sync",
            body: Optional<String>.none, expect: [200, 202], auth: auth)
        return output.run
    }

    // MARK: Transport

    private struct IgnoredBody: Decodable {}

    private func historyGet<T: Decodable>(_ path: String, auth: CapturedOrdinaryRequestAuth) async throws -> (T, String?) {
        let raw = try await profileCatalogRead(path: path, query: [:], auth: auth)
        return (try HTTPClient.makeJSONDecoder().decode(T.self, from: raw.data), Self.header("ETag", in: raw))
    }

    private func historySend<T: Decodable, B: Encodable>(
        _ method: String, _ path: String, body: B?, headers: [String: String] = [:],
        expect: Set<Int> = [200], auth: CapturedOrdinaryRequestAuth
    ) async throws -> T {
        try await gate()
        let identity = try await checkedProfileIdentity(auth)
        let data = try body.map { try Self.snakeCaseEncoder.encode($0) }
        let raw = try await sendProfileRequest(method, path: path, body: data, headers: headers,
                                               identity: identity, auth: auth)
        guard expect.contains(raw.statusCode) else { throw APIv2Error.httpStatus(raw.statusCode) }
        if T.self == IgnoredBody.self, let empty = IgnoredBody() as? T { return empty }
        return try HTTPClient.makeJSONDecoder().decode(T.self, from: raw.data)
    }

    private static func header(_ name: String, in raw: HTTPRawResponse) -> String? {
        raw.headers.first { ($0.key as? String)?.caseInsensitiveCompare(name) == .orderedSame }?.value as? String
    }
}

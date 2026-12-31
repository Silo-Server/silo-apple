import Foundation

struct LiveTVStreamSession: Decodable, Sendable {
    struct Inventory: Decodable, Sendable {
        let captions: [String]
    }
    /// What the source sends, once the session is ready.
    struct Playback: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            /// `hdr10` or `hlg`; nil for SDR.
            var dynamicRange: String?
            var frameRate: Double?
            var interlaced: Bool?

            /// How often a TV shows a picture of this source, `smooth` with one
            /// for each field. Twice as often shows 25 and 30 a second as well,
            /// and keeps the app's own movement smooth.
            func screenRate(smooth: Bool) -> Double? {
                guard var rate = frameRate, rate > 0 else { return nil }
                if interlaced == true, smooth { rate *= 2 }
                return (24.5...30.5).contains(rate) ? rate * 2 : rate
            }
        }
        var source: Source?
    }
    /// What a start was refused for after it was answered `starting`: the
    /// problem its request would have been answered with.
    struct Refusal: Decodable, Sendable {
        let type: String
        var code: String?
        var retryAfterSeconds: Int?
    }
    let id: String
    let channelId: String
    let state: String
    let heartbeatIntervalSeconds: Int
    let timeshiftWindowSeconds: Int
    var masterUrl: String?
    /// What the session was given, once it is ready: `hls`, or `direct` with
    /// `streamUrl` in place of `masterUrl`. Older servers leave it out.
    var delivery: String?
    var streamUrl: String?
    var endReason: String?
    var refusal: Refusal?
    var inventory: Inventory?
    var playback: Playback?

    /// The server closes the session of a pause that lasts longer: than the
    /// channel keeps, or than half an hour where it keeps nothing.
    var pauseLimit: TimeInterval { timeshiftWindowSeconds > 0 ? TimeInterval(timeshiftWindowSeconds) : 30 * 60 }

    var isDirect: Bool { delivery == "direct" }

    /// Delivery has its own grant. Only pass the server's own path to a player.
    /// The path is rooted at the server, which may itself be saved with a path.
    func media(on server: String) throws -> URL {
        guard let path = isDirect ? streamUrl : masterUrl, path.hasPrefix("/api/v2/tv/live/s/"),
              path.hasSuffix(isDirect ? "/stream.ts" : "/master.m3u8"), !path.contains(".."),
              var origin = URLComponents(string: server), origin.host != nil,
              ["http", "https"].contains(origin.scheme) else { throw URLError(.badURL) }
        origin.user = nil
        origin.password = nil
        origin.query = nil
        origin.fragment = nil
        let prefix = origin.percentEncodedPath.split(separator: "/").map { "/" + $0 }.joined()
        origin.path = path
        origin.percentEncodedPath = prefix + origin.percentEncodedPath
        guard let url = origin.url else { throw URLError(.badURL) }
        return url
    }
}

/// How often the picture of a session ran dry, and for how long, since the
/// session began. Totals, so that a repeated heartbeat counts nothing twice.
struct LiveTVStalls {
    /// A shorter stop is nothing a viewer notices.
    static let shortest: TimeInterval = 0.25
    private var count = 0
    private var stalled: TimeInterval = 0
    private var since: Date?

    mutating func begin(at now: Date) { since = since ?? now }

    mutating func end(at now: Date) {
        (count, stalled) = sum(at: now)
        since = nil
    }

    /// With the stall that still goes on.
    func totals(at now: Date) -> (count: Int, milliseconds: Int) {
        let sum = sum(at: now)
        return (min(sum.count, 100_000), min(Int((sum.stalled * 1000).rounded()), 86_400_000))
    }

    private func sum(at now: Date) -> (count: Int, stalled: TimeInterval) {
        guard let since, now.timeIntervalSince(since) >= Self.shortest else { return (count, stalled) }
        return (count + 1, stalled + now.timeIntervalSince(since))
    }
}

struct LiveTVHeartbeat: Encodable, Equatable {
    let isPaused: Bool
    /// Left out for a server that does not know them.
    var stallCount: Int?
    var stalledMs: Int?

    private enum CodingKeys: String, CodingKey {
        case isPaused = "is_paused", stallCount = "stall_count", stalledMs = "stalled_ms"
    }
}

/// Each operation stays with the profile which opened the player, even if a
/// delayed response arrives after a server or profile change.
struct LiveTVStreamService {
    let server: String
    /// The same attempt sent again answers the session it made, if any, and
    /// takes no second stream.
    var start: (_ channel: String, _ replacing: String?, _ attempt: String, _ forms: LiveTVForms) async throws -> LiveTVStreamSession
    var read: (_ id: String) async throws -> LiveTVStreamSession
    var heartbeat: (_ id: String, _ beat: LiveTVHeartbeat) async throws -> LiveTVStreamSession
    var stop: (_ id: String) async throws -> Void
    /// As `stop`, for a viewer who goes to another channel: the server closes
    /// the old one's connection at once and keeps it for nobody.
    var release: ((_ id: String) async throws -> Void)?
    var reportsStalls: @MainActor () -> Bool = { false }
    /// `lastResort`: the server has the channel in no other form.
    var forms: @MainActor (_ lastResort: Bool) -> LiveTVForms = { _ in LiveTVForms() }

    /// Names this app's one live player, so that a new start cancels the
    /// unfinished one before it.
    private static let playerInstanceID = UUID().uuidString

    @MainActor
    static func connect(_ api: APIv2Client = SiloAPI.shared.apiV2Client) async throws -> Self {
        let owner = try await api.captureRequestOwner()
        guard owner.profileId != nil else { throw HTTPError.requestIdentityChanged }
        let installation = try await api.playbackCapabilities(auth: owner).requireAvailable()
        // The access token changes while a channel plays. Its last stop needs the newest.
        var login = owner
        func session(_ method: String, _ path: String, body: Data? = nil) async throws -> LiveTVStreamSession {
            let response = try await api.ownedRequest(method: method, path: "/api/v2/tv/" + path, body: body, auth: owner)
            login = await api.tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: owner) ?? login
            return try HTTPClient.makeJSONDecoder().decode(LiveTVStreamSession.self, from: response.data)
        }
        func end(_ id: String, query: [String: String] = [:]) async throws {
            let path = "/api/v2/tv/sessions/\(try api.catalogPathSegment(id))"
            do {
                _ = try await api.ownedRequest(method: "DELETE", path: path, query: query, auth: owner)
            } catch {
                guard await api.wasReplaced(owner, after: error) else { throw error }
                try await api.http.finishOutgoing(method: "DELETE", path: path, auth: login)
            }
        }
        return Self(server: owner.account.serverURL, start: { channel, replacing, attempt, forms in
            // No rewind length is asked for: the server gives all it allows.
            var payload: [String: Any] = [
                "installation_id": installation, "player_instance_id": playerInstanceID,
                "attempt_id": attempt, "client_capabilities": forms.capabilities
            ]
            payload["replace_session_id"] = replacing
            return try await session(
                "POST", "channels/\(try api.catalogPathSegment(channel))/session",
                body: JSONSerialization.data(withJSONObject: payload)
            )
        }, read: { id in
            try await session("GET", "sessions/\(try api.catalogPathSegment(id))")
        }, heartbeat: { id, beat in
            try await session("POST", "sessions/\(try api.catalogPathSegment(id))/heartbeat",
                              body: JSONEncoder().encode(beat))
        }, stop: { try await end($0) }, release: { try await end($0, query: ["release": "true"]) },
           reportsStalls: { LiveTVFeatureStore.shared.reportsStalls }, forms: LiveTVForms.now(lastResort:))
    }
}

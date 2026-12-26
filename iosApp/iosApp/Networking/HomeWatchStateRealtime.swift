import Foundation

/// One connection serves the foreground session. A mounted Home consumes
/// watch-state invalidations without owning the lifetime of the socket.
@MainActor
enum HomeWatchStateRealtime {
    private nonisolated static let wireProtocol = "silo.events.v2"
    private static let changed = Notification.Name("silo.watchStateInvalidated")

    /// The foreground session owns this state. A recovery during negotiation
    /// belongs to the next subscription, even if a connection attempt fails.
    @MainActor
    private final class Connection {
        var recoveryID: Int?
        var wait: Task<Void, Never>?

        func waitToConnect(seconds: Int) async -> Bool {
            let pause = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            wait = pause
            await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
            if wait == pause { wait = nil }
            return pause.isCancelled
        }
    }

    private static weak var connecting: Connection?

    static func serverIsBack(recoveryID: Int) {
        connecting?.recoveryID = recoveryID
        connecting?.wait?.cancel()
        // A server may answer HTTP but never accept the socket. Send the
        // refresh now and tag a later subscription with the same recovery.
        NotificationCenter.default.post(name: changed, object: recoveryID)
    }

    /// A nil ID is an independent watch-state change or subscription.
    static func observe(onChange: (Int?) -> Void) async {
        for await notification in NotificationCenter.default.notifications(named: changed) {
            guard !Task.isCancelled else { break }
            onChange(notification.object as? Int)
        }
    }

    struct Frame: Decodable {
        struct Change: Decodable {
            let profileID: String?
            let key: String?
            let scope: String?
            enum CodingKeys: String, CodingKey { case profileID = "profile_id", key, scope }
        }
        let type: String
        let requiredAction: String?
        let channels: [String]?
        let channel: String?
        let event: String?
        let eventID: String?
        let data: Change?
        enum CodingKeys: String, CodingKey {
            case type, channels, channel, event, data
            case eventID = "event_id"
            case requiredAction = "required_action"
        }

        func isWatchStateChange(profileID: String) -> Bool {
            type == "event" && channel == "user_state" && event == "user_state.changed"
                && data?.profileID == profileID
        }

        func setting(profileID: String) -> SettingKey? {
            guard type == "event", channel == "user_settings", event == "user_settings.changed",
                  let key = data?.key, let scope = data?.scope else { return nil }
            switch scope {
            case "profile", "profile_client", "profile_device", "profile_library", "profile_series":
                guard data?.profileID == profileID else { return nil }
            case "default", "account":
                guard data?.profileID == nil || data?.profileID == profileID else { return nil }
            default:
                return nil
            }
            return SettingKey(rawValue: key)
        }
    }

    private struct Capability: Decodable {
        let state: String
        let allowed: Bool?
        let channels: [String]
        let maxRequestedChannels: Int
    }

    private enum Signal {
        case subscribed(Set<String>)
        case event(Frame)
        case renew
        case disconnected(accessChanged: Bool)
    }

    /// Track both generations during the short overlap. A retiring socket's
    /// close callback must never reconnect or invalidate its successor.
    static func run(configuration: SessionConfiguration, generation: UInt64) async {
        let connection = Connection()
        connecting = connection
        let tokens = TokenStore.shared
        guard await HTTPClient.shared.waitForRequestDispatchOpen(),
              let owner = await tokens.captureOrdinaryRequestAuth(),
              let profile = owner.profileId, owner.credentialOwner != .temporary,
              configuration.generation == generation, let selected = configuration.owner,
              selected.serverId == owner.account.serverId, selected.localAccountId == owner.account.localAccountId,
              selected.profileId == profile else { return }
        let api = SiloAPI.shared.apiV2Client
        var channels = ["user_state"]
        var negotiationFailures = 0
        var gap = false
        while !Task.isCancelled {
            do {
                let capability: Capability = try await tokens.withOwnerFence(owner) {
                    try await api.requestGet("/api/v2/events/capabilities")
                }
                let isOffered = capability.state == "available" && capability.allowed != false
                channels = isOffered ? ["user_state", "user_settings"].filter(capability.channels.contains) : []
                channels = Array(channels.prefix(max(0, capability.maxRequestedChannels)))
                break
            } catch let error as APIv2Error where error.indicatesMissingEndpoint {
                break
            } catch {
                guard tokens.ownerSnapshot.matches(owner), generation == configuration.generation else { return }
                gap = true
                let wasCutShort = await connection.waitToConnect(seconds: 1 << min(negotiationFailures, 5))
                negotiationFailures = wasCutShort ? 0 : negotiationFailures + 1
            }
        }
        guard !Task.isCancelled, generation == configuration.generation else { return }
        guard !channels.isEmpty else { return }
        let options = URLSessionConfiguration.ephemeral
        options.httpCookieStorage = nil
        options.httpShouldSetCookies = false
        options.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: options, delegate: SocketDelegate(), delegateQueue: nil)
        let (signals, output) = AsyncStream<(UUID, Signal)>.makeStream()
        var reads = [UUID: Task<Void, Never>]()
        var current: (id: UUID, channels: Set<String>)?
        var recent = [String]()
        var failures = 0
        var lastAccessChange: ContinuousClock.Instant?
        defer {
            output.finish()
            for read in reads.values { read.cancel() }
            session.invalidateAndCancel()
        }
        func connect(delay: Int = 0) {
            let id = UUID()
            reads[id] = Task {
                // A request sent as the server comes back can still be lost. The
                // next one must not wait as long as the outage had made it.
                if delay > 0, await connection.waitToConnect(seconds: delay) { failures = 0 }
                guard !Task.isCancelled else { return }
                await readSocket(session: session, owner: owner, profile: profile, channels: channels) {
                    output.yield((id, $0))
                }
            }
        }
        connect()
        for await (id, signal) in signals {
            guard !Task.isCancelled, generation == configuration.generation,
                  tokens.ownerSnapshot.matches(owner) else { break }
            guard reads[id] != nil else { continue }
            switch signal {
            case .subscribed(let subscribed):
                if let old = current, old.id != id {
                    if !old.channels.isSubset(of: subscribed) { gap = true }
                    reads.removeValue(forKey: old.id)?.cancel()
                } else if subscribed.contains("user_state") {
                    NotificationCenter.default.post(name: changed, object: connection.recoveryID)
                }
                connection.recoveryID = nil
                if connecting === connection { connecting = nil }
                failures = 0
                current = (id, subscribed)
                if gap { configuration.invalidateSettings(afterGap: true) }
                gap = false
            case .renew:
                if id == current?.id, reads.count == 1 { connect() }
            case .event(let frame):
                guard let current, current.id == id, let channel = frame.channel,
                      current.channels.contains(channel) else { continue }
                if let eventID = frame.eventID, !eventID.isEmpty {
                    let key = channel + "/" + eventID
                    if recent.contains(key) { continue }
                    recent.append(key)
                    if recent.count > 256 { recent.removeFirst() }
                }
                if frame.isWatchStateChange(profileID: profile) {
                    NotificationCenter.default.post(name: changed, object: nil)
                } else if let key = frame.setting(profileID: profile) {
                    configuration.invalidateSettings(keys: [key])
                }
            case .disconnected(let accessChanged):
                reads[id] = nil
                // `current` is nil until the first subscription.
                if accessChanged || current == nil || current?.id == id {
                    current = nil
                    // Edits can land before the next subscription.
                    gap = true
                }
                if current == nil { connecting = connection }
                if accessChanged {
                    for read in reads.values { read.cancel() }
                    reads.removeAll()
                    let immediate = lastAccessChange.map { ContinuousClock.now - $0 > .seconds(10) } ?? true
                    lastAccessChange = .now
                    // Enforce access immediately, even if reconnecting takes time.
                    configuration.invalidateSettings(keys: [.uiDisabledLibraryIds], accessChanged: true)
                    // The server can change the library or language scope
                    // without ending this login. Recheck before minting a ticket.
                    let verified = try? await tokens.withOwnerFence(owner) {
                        try await SiloAPI.shared.currentUser()
                    }
                    guard !Task.isCancelled, configuration.generation == generation,
                          tokens.ownerSnapshot.matches(owner) else { return }
                    connect(delay: immediate && verified != nil ? 0 : 5)
                } else if reads.isEmpty {
                    connect(delay: 1 << min(failures, 5))
                    failures = min(5, failures + 1)
                }
            }
        }
    }

    private static func readSocket(session: URLSession, owner: CapturedOrdinaryRequestAuth, profile: String,
                                   channels: [String], emit: @escaping (Signal) -> Void) async {
        var socket: URLSessionWebSocketTask?
        var changed = false
        defer {
            if !Task.isCancelled { emit(.disconnected(accessChanged: changed || socket?.closeCode.rawValue == 4001)) }
            socket?.cancel(with: .goingAway, reason: nil)
        }
        do {
            guard let live = await TokenStore.shared.currentOrdinaryRequestAuth(matchingIdentityOf: owner) else { return }
            let requested = ContinuousClock.now
            let ticket = try await SiloAPI.shared.apiV2Client.homeWatchStateTicket(owner: live, profileID: profile)
            let endpoint = try ticket.endpoint(serverURL: live.account.serverURL, channels: channels)
            try Task.checkCancellation()
            let connection = session.webSocketTask(with: endpoint, protocols: [wireProtocol, "silo.ticket.\(ticket.ticket)"])
            socket = connection
            connection.maximumMessageSize = 64 * 1024
            let clock = ContinuousClock()
            let opened = clock.now
            let expires = opened + .seconds(ticket.maxConnectionSeconds)
            let renew = expires - ticket.renewalLead(ticketLatency: opened - requested)
            connection.resume()
            let deadline = Task {
                // The server enforces an absolute lifetime. Timer coalescing
                // over several minutes can consume the entire overlap window.
                try await clock.sleep(until: renew, tolerance: .milliseconds(100))
                emit(.renew)
                try await clock.sleep(until: expires, tolerance: .milliseconds(100))
                connection.cancel(with: .goingAway, reason: nil)
            }
            defer { deadline.cancel() }
            try await withTaskCancellationHandler {
                var subscribed = false
                while !Task.isCancelled {
                    let message = try await connection.receive()
                    guard case .string(let text) = message,
                          let frame = try? JSONDecoder().decode(Frame.self, from: Data(text.utf8)) else { continue }
                    if frame.type == "access_changed" { changed = true; return }
                    if frame.type == "hello", frame.requiredAction != "none" {
                        let json = try JSONEncoder().encode(channels)
                        try await connection.send(.string("{\"type\":\"subscribe\",\"channels\":\(String(decoding: json, as: UTF8.self))}"))
                    } else if frame.type == "subscribed", !subscribed {
                        let active = Set(frame.channels ?? []).intersection(channels)
                        guard !active.isEmpty else { return }
                        subscribed = true
                        emit(.subscribed(active))
                    } else if subscribed && frame.type == "event" {
                        emit(.event(frame))
                    }
                }
            } onCancel: {
                connection.cancel(with: .goingAway, reason: nil)
            }
        } catch {
            // The owning loop handles disconnects and backoff.
        }
    }

    struct Ticket: Decodable {
        let ticket: String
        let expiresIn: Int
        let maxConnectionSeconds: Int
        let `protocol`: String

        func renewalLead(ticketLatency: Duration) -> Duration {
            let budget = min(Duration.seconds(30), max(.seconds(20), ticketLatency * 3))
            return min(.seconds(maxConnectionSeconds) / 4, budget)
        }

        func endpoint(serverURL: String, channels: [String] = ["user_state"]) throws -> URL {
            let tokenCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
            guard `protocol` == HomeWatchStateRealtime.wireProtocol, (1...30).contains(expiresIn),
                  (1...300).contains(maxConnectionSeconds), !ticket.isEmpty,
                  ticket.unicodeScalars.allSatisfy(tokenCharacters.contains),
                  var url = URLComponents(string: serverURL), ["http", "https"].contains(url.scheme),
                  url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw URLError(.badServerResponse)
            }
            url.scheme = url.scheme == "https" ? "wss" : "ws"
            url.percentEncodedPath = url.percentEncodedPath.split(separator: "/").map { "/" + $0 }.joined()
                + "/api/v2/events/ws"
            url.queryItems = [URLQueryItem(name: "channels", value: channels.joined(separator: ","))]
            guard let endpoint = url.url else { throw URLError(.badURL) }
            return endpoint
        }
    }

    private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate {
        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didOpenWithProtocol selected: String?) {
            if selected != "silo.events.v2" { webSocketTask.cancel(with: .protocolError, reason: nil) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

extension APIv2Client {
    fileprivate func homeWatchStateTicket(owner: CapturedOrdinaryRequestAuth,
                                          profileID: String) async throws -> HomeWatchStateRealtime.Ticket {
        try await gate()
        let identity = Self.requestIdentity(owner, profile: profileID)
        let response = try await tokenStore.withOwnerFence(owner) {
            try await mapErrors {
                try await http.requestData(method: "POST", path: "/api/v2/events/ws-ticket",
                    requestIdentity: identity, expectedAccount: owner.account, expectedAuth: owner)
            }
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(HomeWatchStateRealtime.Ticket.self, from: response.data)
    }
}

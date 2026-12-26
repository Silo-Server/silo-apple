import Foundation

/// A frame of the events socket's `tv` channel. No event names a channel, a
/// collection or a program; each carries the receiving profile's lineup
/// revision, or nil when the server could not read it.
struct LiveTVEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The subscribe snapshot, a reconnect included.
        case snapshot
        case guideChanged
        case collectionsChanged
        case sessionEnded(String, String?)
    }

    let kind: Kind
    let lineupRevision: String?
}

/// What a client does about one event, given the revision of the lists it holds.
struct LiveTVEventDecision: Equatable {
    /// Reload the channel list and the collections.
    var reloadLineup = false
    /// Drop guide pages and cursors and read the guide and on-now again.
    var reloadGuide = false
    /// Tune again whatever is playing: the client was away and a schedule may
    /// have changed meanwhile.
    var verifyTune = false
    /// Tell the tuner the schedule may have changed. It tunes only when
    /// nothing is playing or the lineup changed.
    var scheduleMayHaveChanged = false
    var lineupChanged = false

    /// - A snapshot: compare the revision, and drop guide pages and re-tune
    ///   whatever it is.
    /// - `tv.guide_changed`: reload the lists when the revision differs or is
    ///   nil; drop guide pages even when it is the same.
    /// - `tv.collections_changed`: only a different revision changes anything.
    ///   That also covers the echo of this profile's own favorite or hide
    ///   write, whose revision the write's own reload already holds.
    ///
    /// A `tv.guide_changed` is never taken for such an echo, however soon
    /// after a write it arrives: the server folds a schedule rebuild into
    /// the same event, and dropping it would leave the guide stale.
    static func decide(_ event: LiveTVEvent, heldRevision: String?) -> LiveTVEventDecision {
        let lineupChanged = event.lineupRevision == nil || event.lineupRevision != heldRevision
        var decision = LiveTVEventDecision()
        decision.lineupChanged = lineupChanged
        switch event.kind {
        case .sessionEnded: return decision
        case .snapshot:
            decision.reloadLineup = lineupChanged
            decision.reloadGuide = true
            decision.verifyTune = true
        case .guideChanged:
            decision.reloadLineup = lineupChanged
            decision.reloadGuide = true
            decision.scheduleMayHaveChanged = true
        case .collectionsChanged:
            guard lineupChanged else { return LiveTVEventDecision() }
            decision.reloadLineup = true
            decision.reloadGuide = true
            decision.scheduleMayHaveChanged = true
        }
        return decision
    }
}

/// The `tv` channel of the events socket. Runs until its task is cancelled,
/// reconnecting with a doubling wait; every (re)subscribe delivers a snapshot.
@MainActor
enum LiveTVRealtime {
    nonisolated private static let wireProtocol = "silo.events.v2"
    nonisolated private static let channel = "tv"

    static func observe(onEvent: @escaping @MainActor (LiveTVEvent) -> Void) async {
        let tokens = TokenStore.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration, delegate: SocketDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var retrySeconds = 1
        while !Task.isCancelled {
            guard let owner = await tokens.captureOrdinaryRequestAuth(),
                  let profileID = owner.profileId, !profileID.isEmpty,
                  owner.credentialOwner != .temporary else {
                // No profile yet (a switch is under way): look again shortly
                // instead of giving up for as long as the screen stays up.
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                continue
            }
            do {
                let ticket = try await SiloAPI.shared.apiV2Client.liveTVEventsTicket(owner: owner, profileID: profileID)
                try Task.checkCancellation()
                guard await tokens.currentOrdinaryRequestAuth(matchingIdentityOf: owner) != nil else { continue }
                let endpoint = try ticket.endpoint(serverURL: owner.account.serverURL)
                let socket = session.webSocketTask(with: endpoint, protocols: [wireProtocol, "silo.ticket.\(ticket.ticket)"])
                socket.maximumMessageSize = 64 * 1024
                socket.resume()
                let deadline = Task {
                    try await Task.sleep(for: .seconds(ticket.maxConnectionSeconds))
                    socket.cancel(with: .goingAway, reason: nil)
                }
                defer {
                    deadline.cancel()
                    socket.cancel(with: .goingAway, reason: nil)
                }
                try await withTaskCancellationHandler {
                    while !Task.isCancelled {
                        let message = try await socket.receive()
                        guard case .string(let text) = message,
                              let frame = try? JSONDecoder().decode(Frame.self, from: Data(text.utf8)) else { continue }
                        guard await tokens.currentOrdinaryRequestAuth(matchingIdentityOf: owner) != nil,
                              !Task.isCancelled else { return }
                        if frame.type == "hello", frame.requiredAction != "none" {
                            try await socket.send(.string(#"{"type":"subscribe","channels":["tv"]}"#))
                        } else if frame.type == "hello" || frame.type == "subscribed" {
                            retrySeconds = 1
                        }
                        if let event = frame.event(channel: channel) {
                            retrySeconds = 1
                            onEvent(event)
                        }
                    }
                } onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                }
            } catch {
                // The guide and the tuner keep working from their own reads
                // while the socket is unavailable.
            }
            do { try await Task.sleep(for: .seconds(retrySeconds)) } catch { return }
            retrySeconds = min(retrySeconds * 2, 30)
        }
    }

    struct Frame: Decodable {
        struct Body: Decodable {
            let lineupRevision: String?
            let sessionId: String?
            let reason: String?
            enum CodingKeys: String, CodingKey {
                case lineupRevision = "lineup_revision", sessionId = "session_id", reason
            }
        }

        let type: String
        let requiredAction: String?
        let channel: String?
        let event: String?
        let data: Body?

        enum CodingKeys: String, CodingKey {
            case type, channel, event, data
            case requiredAction = "required_action"
        }

        /// The TV event this frame carries, if it is one.
        func event(channel expected: String) -> LiveTVEvent? {
            guard channel == expected else { return nil }
            switch (type, event) {
            case ("snapshot", _):
                return LiveTVEvent(kind: .snapshot, lineupRevision: data?.lineupRevision)
            case ("event", "tv.session_ended"):
                guard let id = data?.sessionId else { return nil }
                return LiveTVEvent(kind: .sessionEnded(id, data?.reason), lineupRevision: nil)
            case ("event", "tv.guide_changed"):
                return LiveTVEvent(kind: .guideChanged, lineupRevision: data?.lineupRevision)
            case ("event", "tv.collections_changed"):
                return LiveTVEvent(kind: .collectionsChanged, lineupRevision: data?.lineupRevision)
            default:
                return nil
            }
        }
    }

    struct Ticket: Decodable {
        let ticket: String
        let expiresIn: Int
        let maxConnectionSeconds: Int
        let `protocol`: String

        func endpoint(serverURL: String) throws -> URL {
            let tokenCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
            guard `protocol` == LiveTVRealtime.wireProtocol, (1...30).contains(expiresIn),
                  (1...300).contains(maxConnectionSeconds), !ticket.isEmpty,
                  ticket.unicodeScalars.allSatisfy(tokenCharacters.contains),
                  var url = URLComponents(string: serverURL), ["http", "https"].contains(url.scheme),
                  url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw URLError(.badServerResponse)
            }
            url.scheme = url.scheme == "https" ? "wss" : "ws"
            url.percentEncodedPath = url.percentEncodedPath.split(separator: "/").map { "/" + $0 }.joined()
                + "/api/v2/events/ws"
            url.queryItems = [URLQueryItem(name: "channels", value: LiveTVRealtime.channel)]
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
    fileprivate func liveTVEventsTicket(
        owner: CapturedOrdinaryRequestAuth, profileID: String
    ) async throws -> LiveTVRealtime.Ticket {
        try await gate()
        let identity = Self.requestIdentity(owner, profile: profileID)
        let response = try await tokenStore.withOwnerFence(owner) {
            try await mapErrors {
                try await http.requestData(method: "POST", path: "/api/v2/events/ws-ticket",
                    requestIdentity: identity, expectedAccount: owner.account, expectedAuth: owner)
            }
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(LiveTVRealtime.Ticket.self, from: response.data)
    }
}

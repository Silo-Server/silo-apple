import Foundation

struct WatchPartyClientMessage: Encodable, Sendable {
    let type: String
    var sessionId: String? = nil
    var commandId: String? = nil
    var action: String? = nil
    var positionSeconds: Double? = nil
    var isPaused: Bool? = nil
    var isReady: Bool? = nil
    var ready: Bool? = nil
    var clientSentAt: Date? = nil
    var preparation: Bool?
    var transitionId: String?
    var autoAdvance: Bool?
    var guestControlPolicy: WatchPartyGuestControlPolicy?
    var guestsCanSeek: Bool?
    var resume: Bool?
    var intent: String?
    var contentId: String?
    var hidden: Bool?
    var requestId: String?

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }()

    func encoded() throws -> String {
        String(decoding: try Self.encoder.encode(self), as: UTF8.self)
    }
}

struct WatchPartyControlResult: Decodable, Equatable, Sendable {
    let requestId: String
    let action: String
    let ok: Bool
}

/// The room may reply before URLSession resumes the sender. Keep the first
/// receipt and allow older servers to finish through a read of room state.
@MainActor
final class WatchPartyControlReceipt {
    enum Outcome { case accepted, rejected, dropped, unconfirmed }

    let id = UUID().uuidString
    private let action: String
    private let replies = AsyncStream<Outcome>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var writeStarted = false
    private var returnedUnconfirmed = false

    init(action: String) { self.action = action }

    func receive(_ result: WatchPartyControlResult) {
        guard result.requestId == id, result.action == action else { return }
        replies.continuation.yield(result.ok ? .accepted : .rejected)
        replies.continuation.finish()
    }

    func willWrite() { writeStarted = true }

    /// A failed send after handoff does not establish whether the server
    /// applied the frame. A late callback can require another picker read.
    @discardableResult
    func didWrite(_ sent: Bool) -> Bool {
        if sent { writeStarted = true } else { close() }
        return returnedUnconfirmed
    }

    func close() { replies.continuation.finish() }

    func outcome(timeout: Duration = .seconds(2)) async -> Outcome {
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            close()
        }
        defer { timer.cancel() }
        for await result in replies.stream { return result }
        guard writeStarted else { return .dropped }
        returnedUnconfirmed = true
        return .unconfirmed
    }
}

enum WatchPartyServerMessage: Decodable {
    case controlResult(WatchPartyControlResult)
    case snapshot(WatchPartyRoom)
    case transport(WatchPartyTransportCommand)
    case activity(WatchPartyActivity)
    case suggestions([WatchPartySuggestion])
    /// `receivedAt` is this device's clock when the frame was decoded, before
    /// it queues behind other room frames for the session.
    case pong(client: Date, received: Date, sent: Date, receivedAt: Date)
    case closed(String)
    case connectionReplaced(reason: String?)
    case error(code: String, message: String)
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type, room, command, suggestions, clientSentAt, serverReceivedAt, serverSentAt, reason, code, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "party_result": self = .controlResult(try WatchPartyControlResult(from: decoder))
        case "snapshot": self = .snapshot(try c.decode(WatchPartyRoom.self, forKey: .room))
        case "room_activity": self = .activity(try WatchPartyActivity(from: decoder))
        case "transport_command": self = .transport(try c.decode(WatchPartyTransportCommand.self, forKey: .command))
        case "suggestions_update": self = .suggestions(try c.decode([WatchPartySuggestion].self, forKey: .suggestions))
        case "pong": self = .pong(client: try c.decode(Date.self, forKey: .clientSentAt),
                                  received: try c.decode(Date.self, forKey: .serverReceivedAt),
                                  sent: try c.decode(Date.self, forKey: .serverSentAt), receivedAt: Date())
        case "room_closed": self = .closed(try c.decodeIfPresent(String.self, forKey: .reason) ?? "ended")
        case "connection_replaced": self = .connectionReplaced(reason: try c.decodeIfPresent(String.self, forKey: .reason))
        case "error": self = .error(code: try c.decode(String.self, forKey: .code), message: try c.decode(String.self, forKey: .message))
        default: self = .unknown
        }
    }
}

enum WatchPartySocketError: Error {
    case invalidURL, unsupportedProtocol, closed
}

/// A room connection is separate from the player's playback-control socket.
/// Each instance uses a fresh, single-use ticket and has exactly one receiver.
@MainActor
final class WatchPartySocket: NSObject, URLSessionWebSocketDelegate {
    enum Event { case opened, message(WatchPartyServerMessage) }
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<Event, Error>.Continuation?
    private var artworkServerURL: URL?

    func connect(serverURL: String, roomId: String, ticket: WatchPartySocketTicket) throws -> AsyncThrowingStream<Event, Error> {
        close()
        guard ticket.protocol == "silo.room.v2" else { throw WatchPartySocketError.unsupportedProtocol }
        guard var url = URLComponents(string: serverURL), ["https", "http"].contains(url.scheme),
              url.host != nil, url.user == nil, url.password == nil,
              let roomPath = roomId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) else {
            throw WatchPartySocketError.invalidURL
        }
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        url.percentEncodedPath = WatchPartyLobbyPolicy.basePath(url.percentEncodedPath)
            + "/api/v2/watch-together/rooms/\(roomPath)/ws"
        url.query = nil
        url.fragment = nil
        guard let endpoint = url.url else { throw WatchPartySocketError.invalidURL }
        let stream = AsyncThrowingStream<Event, Error>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            self.continuation = continuation
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let socket = session.webSocketTask(with: endpoint, protocols: ["silo.room.v2", "silo.ticket.\(ticket.ticket)"])
        self.session = session
        artworkServerURL = URL(string: serverURL)
        task = socket
        socket.resume()
        return stream
    }

    /// Negotiation publishes `opened` before any room frames enter the stream.
    private func startReceiving(_ socket: URLSessionWebSocketTask) {
        guard receiver == nil, task === socket else { return }
        let decoder = HTTPClient.makeJSONDecoder(artworkServerURL: artworkServerURL)
        receiver = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    let frame = try await socket.receive()
                    guard let self, self.task === socket else { return }
                    let data: Data
                    switch frame {
                    case .data(let bytes): data = bytes
                    case .string(let value): data = Data(value.utf8)
                    @unknown default: continue
                    }
                    let message = try decoder.decode(WatchPartyServerMessage.self, from: data)
                    if case .dropped = self.continuation?.yield(.message(message)) {
                        throw WatchPartySocketError.closed
                    }
                }
            } catch {
                guard let self, self.task === socket else { return }
                self.continuation?.finish(throwing: error)
            }
        }
    }

    func send(_ message: WatchPartyClientMessage, willWrite: (() -> Void)? = nil) async throws {
        guard let task, receiver != nil else { throw WatchPartySocketError.closed }
        let frame = try message.encoded()
        willWrite?()
        try await task.send(.string(frame))
    }

    func close() {
        receiver?.cancel()
        receiver = nil
        continuation?.finish()
        continuation = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        artworkServerURL = nil
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        Task { @MainActor [weak self] in
            guard let self, self.task === webSocketTask else { return }
            guard `protocol` == "silo.room.v2" else {
                self.continuation?.finish(throwing: WatchPartySocketError.unsupportedProtocol)
                self.task?.cancel(with: .protocolError, reason: nil)
                return
            }
            self.continuation?.yield(.opened)
            self.startReceiving(webSocketTask)
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                               didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor [weak self] in
            guard let self, self.task === webSocketTask else { return }
            // Once receiving, drain the final queued frame before finishing.
            // A replacement frame followed immediately by closure must not be
            // lost to this delegate callback racing the receive continuation.
            guard self.receiver == nil else { return }
            self.continuation?.finish(throwing: WatchPartySocketError.closed)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.task === task else { return }
            guard self.receiver == nil else { return }
            // A refused upgrade never calls didOpen, so it has no receive loop
            // to report its failure. Task completion must release that waiter.
            self.continuation?.finish(throwing: error ?? WatchPartySocketError.closed)
        }
    }
}

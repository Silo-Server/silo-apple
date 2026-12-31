import Foundation
import Network

/// A loopback listener that keeps the request lines it is sent and answers
/// each request one of two ways: with a status and a whole body, or with a
/// body it promises in full, sends for a while and then drops. A real
/// listener, because where a request goes (to its host, or to a proxy) is
/// decided below `URLProtocol`, and so is what a connection that closes in
/// the middle of a body looks like to URLSession.
final class LoopbackHTTPListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SiloTests.LoopbackHTTPListener")
    private let listener: NWListener
    private let status: Int
    private let body: Data
    /// When set, the body is promised at this length and sent a piece at a
    /// time for this long; then the connection closes under it.
    private let cut: (declaredLength: Int, after: TimeInterval)?
    private let headers: [String: String]
    /// Another answer for request lines that contain a text.
    private let exceptions: [String: (status: Int, body: Data)]
    /// Request lines that contain this text get no answer.
    private let silence: String?
    private var connections: [NWConnection] = []
    private var lines: [String] = []
    private var startContinuation: CheckedContinuation<Int, Error>?

    init(status: Int, body: Data = Data(), headers: [String: String] = [:],
         except exceptions: [String: (status: Int, body: Data)] = [:], silentFor silence: String? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.status = status
        self.body = body
        cut = nil
        self.headers = headers
        self.exceptions = exceptions
        self.silence = silence
    }

    /// Answers `200` and promises `declaredLength` bytes, sends `piece`
    /// every 50 ms for `seconds`, then closes the connection: a transfer cut
    /// off before its end.
    init(sending piece: Data, for seconds: TimeInterval, of declaredLength: Int, headers: [String: String] = [:]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        status = 200
        body = piece
        cut = (declaredLength, seconds)
        self.headers = headers
        exceptions = [:]
        silence = nil
    }

    /// Starts listening and returns the port.
    func start() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.startContinuation = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.startContinuation?.resume(returning: Int(self.listener.port?.rawValue ?? 0))
                        self.startContinuation = nil
                    case .failed(let error), .waiting(let error):
                        self.startContinuation?.resume(throwing: error)
                        self.startContinuation = nil
                    default:
                        break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.connections.append(connection)
                    connection.start(queue: self.queue)
                    self.receive(connection, accumulated: Data())
                }
                self.listener.start(queue: self.queue)
            }
        }
    }

    /// The request lines received so far, in order.
    func requestLines() -> [String] {
        queue.sync { lines }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self else { return }
            var accumulated = accumulated
            if let data { accumulated.append(data) }
            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: accumulated[..<headerEnd.lowerBound], as: UTF8.self)
                let line = header.components(separatedBy: "\r\n").first ?? ""
                self.lines.append(line)
                if let silence = self.silence, line.contains(silence) { return }
                let (status, body) = self.exceptions.first { line.contains($0.key) }?.value ?? (self.status, self.body)
                let length = self.cut?.declaredLength ?? body.count
                let extra = self.headers.map { "\($0.key): \($0.value)\r\n" }.joined()
                let head = "HTTP/1.1 \(status) Status\r\nContent-Length: \(length)\r\n\(extra)Connection: close\r\n\r\n"
                guard let cut = self.cut else {
                    connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
                self.sendPieces(on: connection, until: .now() + cut.after)
            } else if error != nil || complete || accumulated.count > 65_536 {
                connection.cancel()
            } else {
                self.receive(connection, accumulated: accumulated)
            }
        }
    }

    private func sendPieces(on connection: NWConnection, until end: DispatchTime) {
        guard DispatchTime.now() < end else { connection.cancel(); return }
        connection.send(content: body, completion: .contentProcessed { _ in })
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            self?.sendPieces(on: connection, until: end)
        }
    }
}

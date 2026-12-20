import CommonCrypto
import CryptoKit
import Foundation
import Network

struct SyncFrame {
    let encKey: Data
    let macKey: SymmetricKey
    let prefix: Data
    let inbox: Bool

    init(key: Data, salt: Data, label: String, inbox: Bool = false) {
        self.inbox = inbox
        let enc = inbox ? "silo-sync-v1.inbox.enc.\(label)" : "enc \(label)"
        let mac = inbox ? "silo-sync-v1.inbox.mac.\(label)" : "mac \(label)"
        self.encKey = SyncCrypto.derive(key, salt, enc)
        self.macKey = SymmetricKey(data: SyncCrypto.derive(key, salt, mac))
        self.prefix = Data((mac + "\0").utf8)
    }

    private func crypt(_ input: Data, iv: Data, encrypt: Bool) throws -> Data {
        var output = Data(count: input.count + kCCBlockSizeAES128)
        var size = 0
        let result = output.withUnsafeMutableBytes { buffer in
            input.withUnsafeBytes { bytes in
                iv.withUnsafeBytes { vector in
                    encKey.withUnsafeBytes { key in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding), key.baseAddress, key.count, vector.baseAddress,
                                bytes.baseAddress, bytes.count, buffer.baseAddress, buffer.count, &size)
                    }
                }
            }
        }
        guard result == kCCSuccess else { throw SyncFailure.malformed }
        return output.prefix(size)
    }

    func seal(_ message: SyncJSON, number: Int) throws -> Data {
        guard (1...9_007_199_254_740_991).contains(number) else { throw SyncFailure.malformed }
        var plain = try message.syncData
        if inbox {
            guard plain.count <= 1_983 else { throw SyncFailure.tooLarge }
            plain.append(Data(repeating: 32, count: 1_983 - plain.count))
        }
        let iv = try Data.syncRandom(16)
        let body = try Data.syncBE(UInt64(number)) + iv + crypt(plain, iv: iv, encrypt: true)
        let frame = body + Data(HMAC<SHA256>.authenticationCode(for: prefix + body, using: macKey))
        guard frame.count <= 16_384 else { throw SyncFailure.tooLarge }
        return frame
    }

    func open(_ frame: Data) throws -> (Int, SyncJSON) {
        guard let message = try open(frame, after: 0) else { throw SyncFailure.malformed }
        return message
    }

    /// Authenticate the sequence before reading the JSON. A duplicate cannot
    /// end an active exchange, even when its payload is no longer understood.
    func open(_ frame: Data, after last: Int) throws -> (Int, SyncJSON)? {
        guard frame.count >= 72, frame.count <= 16_384, !inbox || frame.count == 2_040,
              (frame.count - 56).isMultiple(of: 16) else { throw SyncFailure.identity }
        let body = frame.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(frame.suffix(32), authenticating: prefix + body, using: macKey)
        else { throw SyncFailure.identity }
        let counter = body.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard counter <= 9_007_199_254_740_991 else { throw SyncFailure.malformed }
        guard Int(counter) > last else { return nil }
        let plain = try crypt(Data(body.dropFirst(24)), iv: Data(body.dropFirst(8).prefix(16)), encrypt: false)
        guard !inbox || plain.count == 1_983 else { throw SyncFailure.malformed }
        return try (Int(counter), plain.syncObject)
    }
}

enum SyncPairIntent: String {
    case tv, device, page
}

/// The delay applies to new opens on each refused origin, including rotated QR codes.
/// A local listener and existing sessions remain usable.
struct SyncRelayOpenDelay {
    private var deadlines = [String: ContinuousClock.Instant]()

    func waiting(_ base: String, now: ContinuousClock.Instant = .now) -> Bool {
        remaining(base, now: now) != nil
    }

    /// The whole seconds left before a new open on `base`, rounded up.
    func remaining(_ base: String, now: ContinuousClock.Instant = .now) -> Int? {
        guard let deadline = deadlines[base], deadline > now else { return nil }
        let left = now.duration(to: deadline).components
        return Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0)
    }

    mutating func refused(_ base: String, limit: SyncRelayLimit, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        let deadline = now.advanced(by: .seconds(limit.seconds))
        if let existing = deadlines[base], existing >= deadline { return }
        deadlines[base] = deadline
    }
}

@MainActor
final class SyncRelay {
    private static var openDelay = SyncRelayOpenDelay()
    nonisolated static let prefix = "https://siloserver.org/pair#v2."
    let id: Data
    let key: Data
    let sender: Bool
    let transport: SyncTransport
    private var sent = 0
    private(set) var received = 0
    private var acknowledged = 0
    private(set) var address: SyncLANAddress?
    private var direct: SyncLANSocket?
    private var listener: SyncLANListener?
    private var opening: Task<Int, Error>?
    private var expiryTimer: Task<Void, Never>?
    private var expireSelection: (() -> Void)?
    private var after = 0
    private var buffer = [SyncJSON]()
    /// When the relay last said this session ends. Throttled reads never wait past it.
    private var sessionEnd: ContinuousClock.Instant?
    /// Before the relay reports an expiry, a session lasts at most seven minutes.
    private var throttleLimit: ContinuousClock.Instant?
    static let sessionLifetime: Duration = .seconds(420)

    private let receive: @MainActor (SyncTransport, [String: String]) async throws -> SyncJSON

    init(scanned: String? = nil, receive: @escaping @MainActor (SyncTransport, [String: String]) async throws -> SyncJSON = {
        try await $0.request("GET", "/v1/receive", headers: $1)
    }) throws {
        self.receive = receive
        transport = try SyncTransport(SyncServices.selected.relay)
        sender = scanned != nil
        if let scanned {
            guard scanned.hasPrefix(Self.prefix), scanned.utf8.count <= 213 else { throw SyncFailure.malformed }
            let parts = scanned.dropFirst(Self.prefix.count).split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw SyncFailure.malformed }
            id = try Data(syncEncoded: String(parts[0]), length: 16)
            key = try Data(syncEncoded: String(parts[1]), length: 32)
            address = SyncLANAddress(String(parts[2]))
        } else {
            id = try .syncRandom(16)
            key = try .syncRandom()
        }
    }

    private func token(_ side: String) -> Data { SyncCrypto.derive(key, id, "relay " + side) }
    private var headers: [String: String] {
        ["Pair-Session": id.syncEncoded, "Pair-Token": token(sender ? "s" : "r").syncEncoded]
    }

    private func expire(after seconds: Int) {
        sessionEnd = .now.advanced(by: .seconds(min(300, seconds)))
        guard let expireSelection else { return }
        expiryTimer?.cancel()
        expiryTimer = Task {
            do {
                try await Task.sleep(for: .seconds(min(300, seconds)))
                expireSelection()
            } catch {}
        }
    }

    func start(directly: Bool = true) async throws -> String {
        let fields = ["receiver": token("r").syncHash.syncEncoded, "sender": token("s").syncHash.syncEncoded]
        let open = Task { [transport, id] in
            if let wait = Self.openDelay.remaining(transport.origin) { throw Self.refused(for: wait) }
            do {
                let response = try await transport.request("POST", "/v1/open", headers: ["Pair-Session": id.syncEncoded], body: fields)
                return try response.syncNumber("expires_in")
            } catch let limit as SyncRelayLimit {
                Self.openDelay.refused(transport.origin, limit: limit)
                throw Self.refused(for: Self.openDelay.remaining(transport.origin) ?? limit.seconds)
            }
        }
        opening = open
        if directly { listener = try? SyncLANListener() }
        let endpoint = await listener?.start()
        if endpoint == nil {
            listener?.stop()
            listener = nil
            _ = try await withTaskCancellationHandler { try await open.value } onCancel: { open.cancel() }
        }
        try Task.checkCancellation()
        return Self.prefix + id.syncEncoded + "." + key.syncEncoded + "." + (endpoint ?? "")
    }

    /// Shows when the relay accepts another code, like other rate limits.
    private static func refused(for seconds: Int) -> SyncFailure {
        .rateLimited(until: Date(timeIntervalSinceNow: TimeInterval(seconds)))
    }

    static func selection(_ frame: Data, codec: SyncFrame, route: String) throws -> Data {
        let (seq, object) = try codec.open(frame)
        guard seq == 1, try object.syncNumber("v") == 2, try object.syncNumber("version") == 2,
              try object.syncNumber("ack") == 0, object["type"] as? String == "select",
              object["route"] as? String == route else { throw SyncFailure.malformed }
        return try object.syncBytes("nonce", 16)
    }

    /// Before the first valid select each candidate is independent, including
    /// the relay cursor. Only the winning connection inherits sequence state.
    func acceptSelection(claim: @escaping () -> Bool = { true }) async throws -> Data {
        let codec = SyncFrame(key: key, salt: id, label: "s2r")
        let selection = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        func commit(_ frame: Data, socket: SyncLANSocket?) -> Bool {
            guard received == 0,
                  let nonce = try? Self.selection(frame, codec: codec, route: socket == nil ? "relay" : "qr"), claim()
            else { return false }
            received = 1
            direct = socket
            listener?.stop(keeping: socket)
            selection.continuation.yield(nonce)
            selection.continuation.finish()
            return true
        }
        listener?.onFrame = { socket, frame in commit(frame, socket: socket) }
        expireSelection = { selection.continuation.finish(throwing: SyncFailure.pairExpired) }
        expire(after: 120)
        let poll = Task {
            do {
                if let opening { expire(after: try await opening.value) }
                var delay = 1
                while !Task.isCancelled, received == 0 {
                    do {
                        let frame = try await relayFrame()
                        if commit(frame, socket: nil) { return }
                        delay = 1
                    } catch where Self.retryReceive(error) {
                        try await Task.sleep(for: .seconds(delay))
                        delay = min(8, delay * 2)
                    }
                }
            } catch {
                if listener == nil { selection.continuation.finish(throwing: error) }
            }
        }
        defer {
            poll.cancel()
            opening?.cancel()
            expiryTimer?.cancel()
            expireSelection = nil
            listener?.stop(keeping: direct)
            listener = nil
        }
        for try await nonce in selection.stream { return nonce }
        throw CancellationError()
    }

    private static func retryReceive(_ error: Error) -> Bool {
        if case .server(let status) = error as? SyncFailure { return status == 429 || (500...599).contains(status) }
        guard let url = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(url.code)
    }

    #if !os(tvOS)
    func sendGrants(_ reply: SyncGrantReply, id: String? = nil) async throws {
        for fields in reply.frames(id: id) {
            try Task.checkCancellation()
            try await send("grants", fields)
        }
    }
    #endif

    func send(_ type: String, _ fields: SyncJSON = [:]) async throws {
        try await send(type, fields) { frame in
            _ = try await self.transport.request("POST", "/v1/send", headers: self.headers, body: ["frame": frame])
        }
    }

    func send(_ type: String, _ fields: SyncJSON, post: (String) async throws -> Void) async throws {
        var message = fields
        message["type"] = type
        message["ack"] = received
        message["v"] = 2
        let codec = SyncFrame(key: key, salt: id, label: sender ? "s2r" : "r2s")
        let bytes = try codec.seal(message, number: sent + 1)
        sent += 1
        if let direct {
            try await direct.send(bytes)
            return
        }
        // The relay may have queued an unanswered send. Keep its sealed bytes
        // and sequence within this conversation so the reader drops repeats.
        // A new conversation requires fresh player keys and fresh approval.
        let frame = bytes.syncEncoded
        var attempts = 0
        while true {
            try Task.checkCancellation()
            attempts += 1
            do {
                try await post(frame)
                return
            } catch let error as URLError where attempts < 3 && [
                .timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed
            ].contains(error.code) {
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func relayFrame() async throws -> Data {
        while true {
            try Task.checkCancellation()
            if buffer.isEmpty {
                var request = headers
                request["Pair-After"] = String(after)
                let response: SyncJSON
                do { response = try await receive(transport, request) }
                catch let limit as SyncRelayLimit {
                    // A throttled poll keeps its position, before and after selection.
                    let end = sessionEnd ?? throttleLimit ?? .now.advanced(by: Self.sessionLifetime)
                    if sessionEnd == nil { throttleLimit = end }
                    let wake = ContinuousClock.now.advanced(by: .seconds(limit.seconds))
                    guard wake < end else { throw SyncFailure.pairExpired }
                    try await Task.sleep(until: wake, clock: .continuous)
                    continue
                }
                if let remaining = try? response.syncNumber("expires_in") { expire(after: remaining) }
                buffer = try response.syncObjects("frames")
                if buffer.isEmpty { continue }
            }
            let entry = buffer.removeFirst()
            let position = try entry.syncNumber("position")
            guard position > after else { continue }
            after = position
            if let frame = try? entry.syncBytes("frame") { return frame }
        }
    }

    func next(_ expected: String? = nil) async throws -> SyncJSON {
        let codec = SyncFrame(key: key, salt: id, label: sender ? "r2s" : "s2r")
        while true {
            try Task.checkCancellation()
            let opened: (Int, SyncJSON)?
            if let direct {
                opened = try codec.open(await direct.receive(), after: received)
            } else {
                let frame = try await relayFrame()
                do { opened = try codec.open(frame, after: received) }
                catch SyncFailure.identity { continue }
            }
            guard let (seq, object) = opened else { continue }
            let type = try object.syncString("type")
            let ack = try object.syncNumber("ack")
            guard seq == received + 1, try object.syncNumber("v") == 2, (acknowledged...sent).contains(ack),
                  type != "done" || ack == sent else { throw SyncFailure.malformed }
            if !sender, expected == "listKey", type == "cancel", object["reason"] as? String == "declined" {
                // Only the authenticated acknowledgement of our deviceInfo permits early close.
                if direct == nil, sent == 2, ack == sent { try? await close() }
                throw SyncFailure.cancelled
            }
            guard expected == nil || type == expected else { throw SyncFailure.malformed }
            received = seq
            acknowledged = ack
            return object
        }
    }

    static func validateHello(_ hello: SyncJSON, nonce: String, expected: String?) throws {
        let intent = try hello.syncString("intent")
        // App grants require their own signed request and explicit app route.
        guard hello["selectNonce"] as? String == nonce,
              try hello.syncNumber("ack") == 1,
              (hello["supportedVersions"] as? [Int])?.contains(2) == true,
              expected.map({ $0 == intent }) ?? (SyncPairIntent(rawValue: intent) != nil)
        else { throw SyncFailure.identity }
    }

    private func handshake(_ intent: String?) async throws -> SyncJSON {
        let nonce = try Data.syncRandom(16).syncEncoded
        try await send("select", ["version": 2, "route": direct == nil ? "relay" : "qr", "nonce": nonce])
        let hello = try await next("hello")
        try Self.validateHello(hello, nonce: nonce, expected: intent)
        return hello
    }

    func select(_ intent: String?) async throws -> SyncJSON {
        guard sender, sent == 0, received == 0 else { throw SyncFailure.changed }
        if let address, let port = NWEndpoint.Port(rawValue: address.port) {
            let socket = SyncLANSocket(NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp))
            do {
                let connectTimer = socket.deadline(3)
                defer { connectTimer.cancel() }
                try await socket.open()
                connectTimer.cancel()
                direct = socket
                let helloTimer = socket.deadline(5)
                defer { helloTimer.cancel() }
                return try await handshake(intent)
            } catch SyncLANSocket.Failure.disconnected {
                socket.connection.cancel()
                try Task.checkCancellation()
                // Once a write starts the receiver may have committed to
                // this socket and stopped polling the relay.
                guard sent == 0 else { throw SyncFailure.pairExpired }
                direct = nil
            }
        }
        do { return try await handshake(intent) }
        catch SyncFailure.server(let status) where status == 404 || status == 410 { throw SyncFailure.pairExpired }
    }

    func close() async throws {
        if let direct { direct.connection.cancel(); return }
        try await transport.request("POST", "/v1/close", headers: headers, body: [:])
    }

    func closeAfterPageDone() async throws {
        let done = try await next("done")
        guard try done.syncNumber("ack") == sent else { throw SyncFailure.changed }
        try await close()
    }

    func finish() async throws {
        try await send("done")
        if sender {
            let response = try await next("done")
            guard try response.syncNumber("ack") == sent else { throw SyncFailure.malformed }
            try await close()
        }
    }
}

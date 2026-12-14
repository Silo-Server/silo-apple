#if os(tvOS) || os(iOS)
import Foundation

/// Translate between the TV coordinator and a QR session that has already
/// accepted select. The sequence number comes only from the sealed frame.
@MainActor
final class SyncLANReceiver: PairingChannel {
    private let relay: SyncRelay
    private let nonce: Data?
    private var reader: Task<Void, Never>?
    private let messages = AsyncThrowingStream<PairingMessage, Error>.makeStream()

    init(relay: SyncRelay, nonce: Data) {
        self.relay = relay
        self.nonce = nonce
    }

    init(relay: SyncRelay, greeting: PairingMessage) {
        self.relay = relay
        nonce = nil
        messages.continuation.yield(greeting)
        startReading()
    }

    var stream: AsyncThrowingStream<PairingMessage, Error> { messages.stream }

    func send(_ message: PairingMessage) async throws {
        guard case let .found(_, body) = message else { throw SyncFailure.malformed }
        var object = try JSONEncoder().encode(message).syncObject
        object["seq"] = nil
        if case .hello = body {
            guard let nonce else { throw SyncFailure.malformed }
            object["intent"] = "tv"
            #if os(iOS)
            object["tvPlatform"] = "ios"
            #endif
            object["selectNonce"] = nonce.syncEncoded
        }
        try await relay.send(object.syncString("type"), object)
        if case .hello = body { startReading() }
    }

    private func startReading() {
        reader = Task { [relay, messages] in
            do {
                while !Task.isCancelled {
                    var fields = try await relay.next()
                    fields["seq"] = relay.received
                    let inbound = try JSONDecoder().decode(PairingMessage.self, from: fields.syncData)
                    messages.continuation.yield(inbound)
                    if fields["type"] as? String == "done" {
                        if relay.sender { try? await relay.close() }
                        break
                    }
                }
                messages.continuation.finish()
            } catch { messages.continuation.finish(throwing: error) }
        }
    }

    func queue(_ message: PairingMessage) async {
        do { try await send(message) }
        catch { await close() }
    }

    func close() async {
        reader?.cancel()
        messages.continuation.finish()
    }

    func closeGracefully(goodbye: PairingMessage) async {
        try? await send(goodbye)
        await close()
    }
}
#endif

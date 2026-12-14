import Foundation

struct SyncLANHeader: Codable, Equatable, Sendable {
    var v = 2
    let seq: Int
    let ack: Int
    var binding: String?
    var accountId: String?
    var joinId: String?
    var storeURL: String?
}

struct SyncLANInbox: Codable, Equatable, Sendable {
    let storeURL: String
    let inboxId: String
    let inboxKey: String
    let readerToken: String
}

/// Discovery begins with the v1 hello. It consumes sequence one only if
/// the phone selects v2. Each later request waits for its peer's response.
@MainActor
final class SyncLANFound: PairingChannel {
    let channel: any PairingChannel
    private(set) var v2 = false
    private(set) var incoming: SyncLANHeader?
    private var sent = 0
    private var received = 0
    private var selected = false
    private var offeredLegacy = false
    private var binding: String?
    private var account: String?
    private var join: String?
    private var storeURL: String?

    init(_ channel: any PairingChannel, sealed: Bool = false) {
        self.channel = channel
        if sealed {
            v2 = true
            selected = true
            received = 1
        }
    }

    /// On QR the sender already wrote select before it received the greeting.
    func resumeSender() throws {
        guard selected, v2, !offeredLegacy, received == 1, sent == 0 else { throw SyncFailure.malformed }
        sent = 1
    }

    // The greeting is shared by both protocols. Never change versions
    // after sending select or for a sealed QR conversation.
    func chooseLegacy() throws {
        guard offeredLegacy, v2, sent == 0, received == 1 else { throw SyncFailure.malformed }
        v2 = false
        received = 0
    }

    func scope(account: String, join: String?, storeURL: String? = nil) {
        // A saved login outside Sync still joins the local group. Only a
        // Sync membership can cause the sender to create a hosted inbox.
        self.storeURL = join == nil ? nil : storeURL
        self.account = account
        self.join = join ?? "0000-01-01T00:00:00.000Z"
    }

    func bind(_ value: String) { binding = value }

    func accept(_ message: PairingMessage) throws -> PairingMessage? {
        switch message {
        case let .hello(_, _, _, versions):
            guard !selected, sent == 0 else { throw SyncFailure.malformed }
            selected = true
            offeredLegacy = versions.contains(1)
            if versions.contains(2) { v2 = true; received = 1 }
            return message
        case let .found(header, payload):
            if !selected {
                guard payload == .select, sent == 1 else { throw SyncFailure.malformed }
                selected = true
                v2 = true
            }
            guard v2 else { throw SyncFailure.malformed }
            guard header.seq > received else { return nil }
            guard header.seq == received + 1, header.ack == sent else { throw SyncFailure.malformed }
            if payload == .select {
                guard received == 0 else { throw SyncFailure.malformed }
            }
            received = header.seq
            incoming = header
            return payload
        default:
            guard !v2 else { throw SyncFailure.malformed }
            selected = true
            return message
        }
    }

    private func frame(_ message: PairingMessage) -> PairingMessage {
        sent += 1
        guard v2 else { return message }
        defer { binding = nil; account = nil; join = nil; storeURL = nil }
        return .found(SyncLANHeader(seq: sent, ack: received, binding: binding, accountId: account, joinId: join, storeURL: storeURL), message)
    }

    func send(_ message: PairingMessage) async throws { try await channel.send(frame(message)) }
    func queue(_ message: PairingMessage) async { await channel.queue(frame(message)) }
    func close() async { await channel.close() }
    func closeGracefully(goodbye: PairingMessage) async { await channel.closeGracefully(goodbye: frame(goodbye)) }
}

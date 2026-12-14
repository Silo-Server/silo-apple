import Foundation

/// A TV slot owns just the sessions that pairing established. Both the
/// join and the local credential epoch change on a subsequent sign-in.
struct SyncTVSlot: Codable, Identifiable {
    struct Scope: Codable, Equatable {
        let server: String
        let account: String
        let join: String

        init(_ fields: SyncJSON, serverKey: String = "serverId") throws {
            server = try fields.syncString(serverKey)
            account = try fields.syncString("accountId")
            join = try fields.syncString("joinId")
            _ = try SyncTVSlot.parseTime(join)
        }
    }

    struct Saved: Codable {
        let scope: Scope
        let server: String
        let account: String
        let epoch: UUID
    }

    struct Offer: Codable, Identifiable {
        let scope: Scope
        let position: Int
        let name: String
        let endpoint: String
        let code: String
        let fingerprint: String
        let expiry: Date
        var id: String { fingerprint }
    }

    let id: String
    var store: String
    let inbox: Data
    let key: Data
    let token: Data
    var sessions: [Saved]
    var secrets: [String: Data]
    var offers = [Offer]()
    var removed = [Scope]()
    var after = 0
    var highest = 0
    var lastAck = 0
    var through: Int {
        guard let pending = offers.map(\.position).min() else { return after }
        return max(lastAck, pending - 1)
    }
    var pendingThrough: Int?
    var note = 0
    var pendingAck: String?

    static func parseTime(_ text: String) throws -> Date {
        if text == "0000-01-01T00:00:00.000Z" { return .distantPast }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard text.utf8.count == 24, let time = formatter.date(from: text), formatter.string(from: time) == text
        else { throw SyncFailure.malformed }
        return time
    }

    var headers: [String: String] {
        ["X-Silo-Device-Id": id, "X-Silo-Device-Name": SyncPlatform.name, "X-Silo-Device-Platform": SyncPlatform.id]
    }

    var reader: [String: String] { ["Sync-Inbox-Token": token.syncEncoded] }
    var path: String { "/v1/inboxes/" + inbox.syncEncoded }

    mutating func refill() throws {
        while secrets.count < 16 {
            let secret = try Data.syncRandom()
            secrets[secret.syncHash.syncEncoded] = secret
        }
    }

    /// Apply all entries before offering a sign-in. A following removal in
    /// this batch cancels an invitation even if the clock has moved.
    mutating func process(_ object: SyncJSON, now: Date) throws {
        let scope = try Scope(object)
        let issued = try Self.parseTime(object.syncString("issuedAt"))
        switch try object.syncString("type") {
        case "removeServer":
            if !removed.contains(scope) { removed.append(scope) }
            offers.removeAll { $0.scope == scope }
        case "addServer":
            let expiry = try Self.parseTime(object.syncString("expiresAt"))
            let fingerprint = try object.syncBytes("fingerprint", 32).syncEncoded
            guard expiry > issued, expiry.timeIntervalSince(issued) <= 30 * 86400, expiry > now,
                  secrets[fingerprint] != nil, !removed.contains(scope),
                  !sessions.contains(where: { $0.scope == scope }),
                  !offers.contains(where: { $0.id == fingerprint || $0.scope == scope }) else { return }
            let endpoints = try object.syncObjects("endpoints").compactMap { $0["url"] as? String }
            guard let address = endpoints.first(where: { (try? SyncTransport($0)) != nil })
            else { throw SyncFailure.malformed }
            offers.append(try Offer(scope: scope, position: after, name: object.syncString("serverName"), endpoint: address,
                                    code: object.syncString("deviceCode"), fingerprint: fingerprint, expiry: expiry))
        default: throw SyncFailure.malformed
        }
    }
}

#if os(tvOS)
import SwiftUI

@MainActor @Observable
final class SyncTVInboxes {
    static let shared = SyncTVInboxes()
    private let keychain = SharedKeychain().withAudience(.userIndependent)
    private let storage = "silo.sync.tv.inboxes"
    private(set) var slots = [SyncTVSlot]()
    private(set) var working = false
    var failed = false

    private func load() throws {
        guard let text = try keychain.getChecked(storage) else { slots = []; return }
        slots = try JSONDecoder().decode([SyncTVSlot].self, from: Data(syncEncoded: text))
    }

    // A phone with a local list can pair several sessions without opening
    // a hosted inbox. Record the same ownership boundary without reader keys.
    private let localGroupsKey = "silo.sync.tv.localGroups"

    private func localGroups() throws -> [String: [SyncTVSlot.Saved]] {
        guard let text = try keychain.getChecked(localGroupsKey) else { return [:] }
        return try JSONDecoder().decode([String: [SyncTVSlot.Saved]].self, from: Data(syncEncoded: text))
    }

    func registerLocalGroup(id: String, sessions: [SyncTVSlot.Saved]) throws {
        let live = Set(try AccountStore.shared.accounts().compactMap(\.epoch))
        var groups = try localGroups().mapValues { $0.filter { live.contains($0.epoch) } }.filter { !$0.value.isEmpty }
        groups[id] = sessions
        guard try keychain.set(JSONEncoder().encode(groups).syncEncoded, for: localGroupsKey)
        else { throw SyncFailure.storage }
    }

    func profileMembers() throws -> [SyncTVMember] {
        try load()
        let accounts = try AccountStore.shared.accounts()
        return try SyncTVMember.members(slots: slots, local: localGroups(), accounts: accounts).filter {
            $0.origin.hasPrefix("https://") && ServerRegistry.shared.entry(matching: $0.server)?.verifiedServerId == $0.scope.server
        }
    }

    private func put(_ slot: SyncTVSlot) throws {
        var updated = slots.filter { $0.id != slot.id }
        updated.append(slot)
        guard try keychain.set(JSONEncoder().encode(updated).syncEncoded, for: storage)
        else { throw SyncFailure.storage }
        slots = updated
    }

    func register(_ message: SyncJSON, id: String, sessions: [SyncTVSlot.Saved]) throws -> [String] {
        guard !working, !sessions.isEmpty else { throw SyncFailure.changed }
        try load()
        var slot = try SyncTVSlot(id: id, store: message.syncString("storeURL"), inbox: message.syncBytes("inboxId", 32),
                                  key: message.syncBytes("inboxKey", 32), token: message.syncBytes("readerToken", 32),
                                  sessions: sessions, secrets: [:])
        _ = try SyncTransport(slot.store)
        guard slot.store == SyncServices.selected.store else { throw SyncFailure.identity }
        guard !slots.contains(where: { $0.id == id || $0.inbox == slot.inbox }) else { throw SyncFailure.changed }
        try slot.refill()
        try put(slot)
        return slot.secrets.keys.sorted()
    }

    func refresh() async {
        guard !working else { return }
        working = true
        failed = false
        defer { working = false }
        do { try load() } catch { failed = true; return }
        for slot in slots {
            do { try await fetch(slot) } catch { failed = true }
        }
    }

    private func acknowledge(_ slot: inout SyncTVSlot, _ transport: SyncTransport) async throws {
        guard let note = slot.pendingAck, let through = slot.pendingThrough else { return }
        try await transport.request("POST", slot.path + "/ack?v=2", headers: slot.reader,
                                    body: ["through": through, "note": note])
        slot.pendingAck = nil
        slot.pendingThrough = nil
        slot.lastAck = through
        try put(slot)
    }

    private func fetch(_ original: SyncTVSlot) async throws {
        var slot = original
        let transport = try SyncTransport(slot.store)
        try await acknowledge(&slot, transport)
        let result = try await transport.request("GET", slot.path + "?after=\(slot.after)&v=2", headers: slot.reader)
        let entries = try result.syncObjects("entries")
        let codec = SyncFrame(key: slot.key, salt: slot.inbox, label: "entry", inbox: true)
        for entry in entries {
            let position = try entry.syncNumber("position")
            guard position > slot.after else { continue }
            slot.after = position
            guard let (number, object) = try? codec.open(entry.syncBytes("entry", 2040)), number > slot.highest else { continue }
            try? slot.process(object, now: Date())
            slot.highest = number
        }
        slot.offers.removeAll { $0.expiry <= Date() }
        // Persist the tombstones and cursor before side effects. If sign-out
        // fails the next foreground still retries it, even on an empty read.
        try put(slot)
        for session in slot.sessions where slot.removed.contains(session.scope) {
            if let saved = try AccountStore.shared.account(session.account, onServer: session.server),
               saved.epoch == session.epoch, saved.serverUserId == session.scope.account {
                let result = await AccountSessions.signOut(account: session.account, onServer: session.server)
                if case .refused = result { throw SyncFailure.storage }
            }
            slot.sessions.removeAll { $0.scope == session.scope }
            try put(slot)
        }
        if slot.through > slot.lastAck {
            try await sendNote(&slot, transport)
        }
    }

    private func sendNote(_ slot: inout SyncTVSlot, _ transport: SyncTransport) async throws {
        try slot.refill()
        slot.note += 1
        slot.pendingThrough = slot.through
        let note = SyncFrame(key: slot.key, salt: slot.inbox, label: "note", inbox: true)
        slot.pendingAck = try note.seal(["type": "fingerprints", "fingerprints": slot.secrets.keys.sorted()],
                                        number: slot.note).syncEncoded
        try put(slot)
        try await acknowledge(&slot, transport)
    }

    func decide(_ id: String, offer: SyncTVSlot.Offer, accept: Bool) async {
        guard !working else { return }
        await refresh()
        guard !failed, var slot = slots.first(where: { $0.id == id }),
              slot.offers.contains(where: { $0.id == offer.id && $0.scope == offer.scope }), offer.expiry > Date(),
              let secret = slot.secrets[offer.fingerprint] else { return }
        working = true
        defer { working = false }
        do {
            if accept {
                let saved = try await Self.signIn(offer.endpoint, scope: offer.scope, name: offer.name,
                                                   deviceCode: offer.code, secret: secret, headers: slot.headers)
                slot.sessions.append(saved)
            }
            slot.offers.removeAll { $0.id == offer.id }
            slot.secrets[offer.fingerprint] = nil
            try await sendNote(&slot, SyncTransport(slot.store))
        } catch { failed = true }
    }

    static func signIn(_ address: String, scope: SyncTVSlot.Scope, name: String?, deviceCode: String,
                       secret: Data, headers: [String: String]) async throws -> SyncTVSlot.Saved {
        let transport = try SyncTransport(address)
        let check = try await transport.request("GET", ServerIdentity.identityPath)
        guard check["server_id"] as? String == scope.server else { throw SyncFailure.identity }
        for _ in 0..<60 {
            let result = try await transport.request("POST", "/api/v2/auth/device/poll", headers: headers,
                body: ["device_code": deviceCode, "binding_secret": secret.syncEncoded])
            if result["status"] as? String == "pending" {
                try await Task.sleep(for: .seconds(min(10, max(1, result["poll_after"] as? Int ?? 3))))
                continue
            }
            guard result["status"] as? String == "approved", result["temporary"] as? Bool != true,
                  let tokens = result["tokens"] as? SyncJSON, let user = tokens["user"] as? SyncJSON,
                  user["id"] as? String == scope.account else { throw SyncFailure.identity }
            let localID = ServerRegistry.serverId(for: address)
            let savedID = ServerRegistry.shared.entry(matching: localID)?.id ?? localID
            guard try !AccountStore.shared.accounts(onServer: savedID).contains(where: {
                $0.isSignedIn && $0.serverUserId == scope.account
            }) else { throw SyncFailure.changed }
            let credentials = try ReceiverPairingCoordinator.PersistedPairing(
                url: address, fetchedName: name, verifiedServerId: scope.server, accessToken: tokens.syncString("access_token"),
                refreshToken: tokens.syncString("refresh_token"), accountID: scope.account, username: user.syncString("username"))
            guard let committed = await ReceiverPairingCoordinator.persistServer(credentials),
                  let epoch = try AccountStore.shared.account(committed.localAccountId, onServer: committed.serverId)?.epoch
            else { throw SyncFailure.storage }
            return SyncTVSlot.Saved(scope: scope, server: committed.serverId, account: committed.localAccountId, epoch: epoch)
        }
        throw SyncFailure.unavailable
    }
}
#endif

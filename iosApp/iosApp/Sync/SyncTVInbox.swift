import Foundation

/// A TV slot owns just the sessions that pairing established. Both the
/// join and the local credential epoch change on a subsequent sign-in.
struct SyncTVSlot: Codable, Identifiable, Equatable {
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

    struct Saved: Codable, Equatable {
        let scope: Scope
        let server: String
        let account: String
        var epoch: UUID
    }

    struct Offer: Codable, Identifiable, Equatable {
        let scope: Scope
        let position: Int
        let name: String
        let endpoint: String
        let code: String
        let fingerprint: String
        let expiry: Date
        var accountName: String?
        // Older builds filtered routes before saving. Even an empty list of
        // alternatives cannot prove that the original offer had one endpoint.
        var alternatives: [String]?
        var validatedSingleRoute: Bool?
        var isSingleHTTPSRoute: Bool {
            validatedSingleRoute == true && alternatives?.isEmpty != false && (try? SyncTransport(endpoint).destination) == endpoint
        }
        var label: String { name + " · " + (accountName ?? scope.account) }
        var id: String { fingerprint }
    }

    let id: String
    var store: String
    let inbox: Data
    var key: Data
    var token: Data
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
    struct Retired: Codable, Equatable {
        let secret: Data
        let until: Date
    }

    // Another phone may still have an in-flight entry for a refreshed
    // fingerprint. Keep it for redemption only, never advertise it again.
    var retired: [String: Retired]?
    var declined: [String]?
    var needsNote: Bool?
    var logouts: [Logout]?
    var removedNames: [String]?
    var closed: Bool?
    struct Logout: Codable, Equatable {
        let origin: String
        var token: String
        let epoch: UUID
        var refresh: String?
    }

    var hasPendingWork: Bool {
        !offers.isEmpty || pendingAck != nil || needsNote == true || logouts?.isEmpty == false ||
            sessions.contains { removed.contains($0.scope) }
    }

    static func offerRoute(_ entry: SyncJSON) throws -> String {
        let routes = try entry.syncObjects("endpoints")
        guard routes.count == 1 else { throw SyncFailure.malformed }
        let url = try routes[0].syncString("url")
        guard try SyncTransport(url).destination == url else { throw SyncFailure.malformed }
        return url
    }

    mutating func retire(_ offer: Offer, declinedByViewer: Bool = false) {
        retire(fingerprint: offer.id, decline: declinedByViewer)
    }

    private mutating func retire(fingerprint: String, decline: Bool) {
        offers.removeAll { $0.id == fingerprint }
        secrets[fingerprint] = nil
        retired?[fingerprint] = nil
        needsNote = true
        if decline {
            declined = Array(((declined ?? []).filter { $0 != fingerprint } + [fingerprint]).suffix(16))
        }
    }

    mutating func closeReader() {
        closed = true
        offers.removeAll()
        secrets.removeAll()
        retired = nil
        key.removeAll()
        token.removeAll()
        pendingThrough = nil
        pendingAck = nil
        needsNote = nil
    }

    mutating func consume(_ entries: [SyncJSON], now: Date) throws {
        let codec = SyncFrame(key: key, salt: inbox, label: "entry", inbox: true)
        var refresh = Set<String>()
        for entry in entries {
            let position = try entry.syncNumber("position")
            guard position > after else { continue }
            after = position
            guard let (number, object) = try? codec.open(entry.syncBytes("entry", 2040)), number > highest else { continue }
            if object["type"] as? String == "refreshFingerprints" {
                guard let hashes = object["fingerprints"] as? [String], (1...16).contains(hashes.count),
                      Set(hashes).count == hashes.count, hashes.allSatisfy({ (try? Data(syncEncoded: $0, length: 32)) != nil }),
                      let issued = try? Self.parseTime(object.syncString("issuedAt")),
                      let expiry = try? Self.parseTime(object.syncString("expiresAt")),
                      expiry > issued, expiry > now, expiry.timeIntervalSince(issued) <= 2_592_000 else { continue }
                refresh.formUnion(hashes)
                needsNote = true
            } else {
                do { try process(object, now: now) } catch { continue }
            }
            highest = number
        }
        for offer in offers where offer.expiry <= now { retire(offer) }
        let held = Set(offers.map(\.id))
        var previous = (retired ?? [:]).filter { held.contains($0.key) || $0.value.until > now }
        // An invitation can be delayed for its entire lifetime. At capacity,
        // defer further rotations instead of discarding a still usable secret.
        for fingerprint in refresh.subtracting(held).sorted() {
            guard previous.count < 64 else { break }
            guard let secret = secrets.removeValue(forKey: fingerprint) else { continue }
            previous[fingerprint] = Retired(secret: secret, until: now.addingTimeInterval(2_592_000))
        }
        retired = previous.isEmpty ? nil : previous
    }

    var noteBody: SyncJSON {
        var body: SyncJSON = ["type": "fingerprints", "fingerprints": secrets.keys.sorted()]
        body["declined"] = declined
        return body
    }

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
            for offer in offers where offer.scope == scope { retire(offer) }
        case "addServer":
            let expiry = try Self.parseTime(object.syncString("expiresAt"))
            let fingerprint = try object.syncBytes("fingerprint", 32).syncEncoded
            guard expiry > issued, expiry.timeIntervalSince(issued) <= 30 * 86400, expiry > now,
                  secrets[fingerprint] != nil || (retired?[fingerprint]?.until ?? .distantPast) > now,
                  !removed.contains(scope),
                  !sessions.contains(where: { $0.scope == scope }),
                  !offers.contains(where: { $0.id == fingerprint }) else { return }
            guard let address = try? Self.offerRoute(object) else {
                retire(fingerprint: fingerprint, decline: true)
                return
            }
            let next = try Offer(scope: scope, position: after, name: object.syncString("serverName"), endpoint: address,
                                 code: object.syncString("deviceCode"), fingerprint: fingerprint, expiry: expiry,
                                 accountName: ServerIdentity.usable(object["accountName"] as? String),
                                 validatedSingleRoute: true)
            for prior in offers where prior.scope == scope { retire(prior, declinedByViewer: true) }
            offers.append(next)
        default: throw SyncFailure.malformed
        }
    }
}

#if os(tvOS) || os(iOS)
import SwiftUI
import os

/// All writers serialize with the account record and index commit. A second
/// reader instance must also compare its snapshot before replacing the keychain item.
struct SyncTVReaderStorage: Sendable {
    let keychain: SharedKeychain
    private let key = "silo.sync.tv.inboxes"

    init(keychain: SharedKeychain) { self.keychain = keychain }

    func read() throws -> [SyncTVSlot] {
        try keychain.getChecked(key).map {
            try JSONDecoder().decode([SyncTVSlot].self, from: Data(syncEncoded: $0))
        } ?? []
    }

    func replace(_ expected: [SyncTVSlot], with updated: [SyncTVSlot]) throws {
        try AccountStore.withCredentialLock {
            guard try read() == expected else { throw SyncFailure.changed }
            guard try keychain.set(JSONEncoder().encode(updated).syncEncoded, for: key) else { throw SyncFailure.storage }
        }
    }
}

@MainActor @Observable
final class SyncTVInboxes {
    static let shared = SyncTVInboxes()
    typealias Request = @MainActor (SyncTransport, String, String, [String: String], SyncJSON?) async throws -> SyncJSON
    typealias Persist = @MainActor (ReceiverPairingCoordinator.PersistedPairing) async -> ReceiverPairingCoordinator.CommittedAccount?
    private let persist: Persist
    private let keychain: SharedKeychain
    private let request: Request

    init(keychain: SharedKeychain = SharedKeychain().withAudience(.userIndependent),
         persist: @escaping Persist = ReceiverPairingCoordinator.persistServer,
         request: @escaping Request = { transport, method, path, headers, body in
             try await transport.request(method, path, headers: headers, body: body)
         }) {
        self.keychain = keychain
        self.storage = SyncTVReaderStorage(keychain: keychain)
        self.persist = persist
        self.request = request
    }

    private let storage: SyncTVReaderStorage
    private(set) var slots = [SyncTVSlot]()
    private var processing = Set<String>()
    @ObservationIgnored private var waiters = [String: [CheckedContinuation<Void, Never>]]()
    private var decisions = [String: Set<String>]()

    func deciding(_ id: String, offer: SyncTVSlot.Offer) -> Bool {
        decisions[id]?.contains(offer.id) == true
    }

    // Hand the reader directly to the next confirmed decision. A foreground
    // refresh may skip busy readers, but it must never displace a viewer.
    private func release(_ id: String) {
        if let next = waiters[id]?.first {
            waiters[id]?.removeFirst()
            if waiters[id]?.isEmpty == true { waiters[id] = nil }
            next.resume()
        } else {
            processing.remove(id)
        }
    }

    var working: Bool { !processing.isEmpty }
    private var failures = Set<String>()
    var failed: Bool { !failures.isEmpty }
    private(set) var offerEnded = false
    var removals: [String] { Set(slots.flatMap { $0.removedNames ?? [] }).sorted() }
    var hasPendingWork: Bool { failed || slots.contains(where: \.hasPendingWork) }
    // The credential commit runs on TokenStore, independently of the main actor.
    private let generations = OSAllocatedUnfairLock(initialState: [String: UUID]())

    private func generation(_ id: String) -> UUID? {
        generations.withLock { $0[id] }
    }

    private func load() throws {
        let previous = slots
        let change = try AccountStore.withCredentialLock {
            try loadLocked(previous: previous)
        }
        // Keep observation outside the credential lock. No actor hop can
        // occur between the durable update and publishing its result.
        guard let change else { return }
        slots = change.loaded
        if change.retired { offerEnded = true }
    }

    private func loadLocked(previous: [SyncTVSlot]) throws -> (loaded: [SyncTVSlot], retired: Bool)? {
        let saved = try storage.read()
        guard saved != previous else { return nil }
        var loaded = saved
        var retired = false
        for index in loaded.indices {
            for offer in loaded[index].offers where !offer.isSingleHTTPSRoute {
                loaded[index].retire(offer, declinedByViewer: true)
                retired = true
            }
        }
        if retired { try storage.replace(saved, with: loaded) }
        let readerIDs = Set(loaded.map(\.id))
        let changed = loaded.filter { !previous.contains($0) }.map(\.id)
        generations.withLock { current in
            current = current.filter { id, _ in readerIDs.contains(id) }
            for id in changed { current[id] = UUID() }
        }
        return (loaded, retired)
    }

    // A phone with a local list can pair several sessions without opening
    // a hosted inbox. Record the same ownership boundary without reader keys.
    private let localGroupsKey = "silo.sync.tv.localGroups"

    private func localGroups() throws -> [String: [SyncTVSlot.Saved]] {
        guard let text = try keychain.getChecked(localGroupsKey) else { return [:] }
        return try JSONDecoder().decode([String: [SyncTVSlot.Saved]].self, from: Data(syncEncoded: text))
    }

    func registerLocalGroup(id: String, sessions: [SyncTVSlot.Saved]) throws {
        let accounts = try AccountStore.shared.accounts()
        var groups = try localGroups().mapValues { group in
            group.filter { session in
                accounts.contains { $0.serverId == session.server && $0.localAccountId == session.account &&
                    ($0.epoch == session.epoch || $0.needsSignIn) }
            }
        }.filter { !$0.value.isEmpty }
        groups[id] = sessions.isEmpty ? nil : sessions
        guard try keychain.set(JSONEncoder().encode(groups).syncEncoded, for: localGroupsKey)
        else { throw SyncFailure.storage }
    }

    func pairedEpoch(server: String, account: String, join: String) throws -> UUID? {
        try load()
        let groups = try localGroups()
        let known = slots.flatMap { slot in slot.sessions.filter { !slot.removed.contains($0.scope) } } + groups.values.flatMap { $0 }
        for row in try AccountStore.shared.accounts() where row.isSignedIn && row.serverUserId == account {
            guard let epoch = row.epoch, ServerRegistry.shared.entry(matching: row.serverId)?.verifiedServerId == server else { continue }
            if let owner = row.tvOwner, owner.server == server, owner.account == account, owner.join == join { return epoch }
            if known.contains(where: { $0.epoch == epoch && $0.scope.server == server && $0.scope.account == account &&
                $0.scope.join == join }) { return epoch }
        }
        return nil
    }

    /// The account write is the commit point. Rebuild the reader's secondary
    /// index after a relaunch or a fresh pairing, matching the pairing
    /// stored with the credentials instead of inferring one from the username.
    private func reconcileInstalls() throws {
        var groups = try localGroups()
        for row in try AccountStore.shared.accounts() where row.isSignedIn {
            guard let owner = row.tvOwner, let epoch = row.epoch, owner.account == row.serverUserId,
                  ServerRegistry.shared.entry(matching: row.serverId)?.verifiedServerId == owner.server else { continue }
            let scope = try SyncTVSlot.Scope(["serverId": owner.server, "accountId": owner.account, "joinId": owner.join])
            let saved = SyncTVSlot.Saved(scope: scope, server: row.serverId, account: row.localAccountId, epoch: epoch)
            if var slot = slots.first(where: { $0.id == owner.pairing }) {
                guard !slot.sessions.contains(saved) else { continue }
                slot.sessions.removeAll { $0.scope == scope }
                slot.sessions.append(saved)
                for offer in slot.offers where offer.scope == scope { slot.retire(offer) }
                try put(slot)
            } else if groups[owner.pairing]?.contains(saved) != true {
                var next = groups[owner.pairing] ?? []
                next.removeAll { $0.scope == scope }
                next.append(saved)
                try registerLocalGroup(id: owner.pairing, sessions: next)
                groups[owner.pairing] = next
            }
        }
    }

    func profileMembers() throws -> [SyncTVMember] {
        try load()
        try reconcileInstalls()
        let accounts = try AccountStore.shared.accounts()
        let hosted = Set(slots.map(\.id))
        let local = try localGroups().filter { !hosted.contains($0.key) }
        return SyncTVMember.members(slots: slots, local: local, accounts: accounts).filter {
            $0.origin.hasPrefix("https://") && ServerRegistry.shared.entry(matching: $0.server)?.verifiedServerId == $0.scope.server
        }
    }

    private func put(_ slot: SyncTVSlot) throws {
        let previous = slots
        var updated = previous.filter { $0.id != slot.id }
        updated.append(slot)
        try AccountStore.withCredentialLock {
            try storage.replace(previous, with: updated)
            generations.withLock { $0[slot.id] = UUID() }
        }
        slots = updated
    }

    func register(_ message: SyncJSON, id: String, sessions: [SyncTVSlot.Saved], approvedStore: String?) throws -> [String] {
        guard !sessions.isEmpty else { throw SyncFailure.changed }
        try load()
        var slot = try SyncTVSlot(id: id, store: message.syncString("storeURL"), inbox: message.syncBytes("inboxId", 32),
                                  key: message.syncBytes("inboxKey", 32), token: message.syncBytes("readerToken", 32),
                                  sessions: sessions, secrets: [:])
        _ = try SyncTransport(slot.store)
        guard slot.store == (approvedStore ?? SyncServices.selected.store) else { throw SyncFailure.identity }
        guard !slots.contains(where: { $0.id == id || $0.inbox == slot.inbox }) else { throw SyncFailure.changed }
        try slot.refill()
        slot.needsNote = true
        try put(slot)
        // The reader is durable. A redundant local index is filtered by
        // profileMembers and must not suppress the fingerprint reply.
        try? registerLocalGroup(id: id, sessions: [])
        return slot.secrets.keys.sorted()
    }

    // Startup, foreground and opening Accounts perform full reads. Only known
    // work schedules a retry while active, waking sooner for an expiring offer.
    func retryPending(wait: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) async {
        while !Task.isCancelled, hasPendingWork {
            let now = Date()
            // A reader still processing an overdue offer must not hide another deadline.
            let remaining = slots.flatMap(\.offers).map { $0.expiry.timeIntervalSince(now) }
                .filter { $0 > 0 }.min() ?? 60
            let delay = min(60, remaining)
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, hasPendingWork else { return }
            await refresh(pendingOnly: true)
        }
    }

    func refresh(pendingOnly: Bool = false) async {
        let readAll = !pendingOnly || failures.contains("storage")
        do { try load(); try reconcileInstalls(); failures.remove("storage") }
        catch { failures.insert("storage"); return }
        failures.formIntersection(slots.map(\.id))
        for id in slots.map(\.id) {
            if Task.isCancelled { return }
            guard let slot = slots.first(where: { $0.id == id }),
                  readAll || failures.contains(id) || slot.hasPendingWork,
                  processing.insert(id).inserted else { continue }
            await update(slot)
            release(id)
        }
    }

    private func update(_ original: SyncTVSlot) async {
        var slot = original
        do {
            // A committed removal has priority over another mailbox request.
            try await removeSessions(&slot)
            if slot.closed != true {
                do { try await fetch(&slot) }
                catch SyncFailure.server(404) {
                    slot.closeReader()
                    try put(slot)
                }
            }
            failures.remove(slot.id)
        } catch { failures.insert(slot.id) }
        if var latest = slots.first(where: { $0.id == slot.id }) { await retryLogouts(&latest) }
    }

    // A late 404 can close a reader just as a late success can advance it.
    // Check both outcomes against the reader that issued this request.
    private func readerRequest(_ id: String, _ transport: SyncTransport, _ method: String, _ path: String,
                               _ headers: [String: String], _ body: SyncJSON?) async throws -> SyncJSON {
        let before = generation(id)
        let response: SyncJSON
        do { response = try await request(transport, method, path, headers, body) }
        catch {
            guard before == generation(id) else { throw SyncFailure.changed }
            throw error
        }
        guard before == generation(id) else { throw SyncFailure.changed }
        return response
    }

    private func acknowledge(_ slot: inout SyncTVSlot, _ transport: SyncTransport) async throws {
        guard let note = slot.pendingAck, let through = slot.pendingThrough else { return }
        _ = try await readerRequest(slot.id, transport, "POST", slot.path + "/ack?v=2", slot.reader,
                                    ["through": through, "note": note])
        slot.pendingAck = nil
        slot.pendingThrough = nil
        slot.lastAck = through
        try put(slot)
    }

    private func fetch(_ slot: inout SyncTVSlot) async throws {
        let now = Date()
        if slot.offers.contains(where: { $0.expiry <= now }) {
            for offer in slot.offers where offer.expiry <= now { slot.retire(offer) }
            try put(slot)
            offerEnded = true
        }
        let transport = try SyncTransport(slot.store)
        try await acknowledge(&slot, transport)
        let result = try await readerRequest(slot.id, transport, "GET", slot.path + "?after=\(slot.after)&v=2", slot.reader, nil)
        let hadExpired = slot.offers.contains { $0.expiry <= Date() }
        try slot.consume(result.syncObjects("entries"), now: Date())
        if hadExpired { offerEnded = true }
        try put(slot)
        try await removeSessions(&slot)
        if slot.through > slot.lastAck || slot.needsNote == true {
            try await sendNote(&slot, transport)
        }
    }

    private func removeSessions(_ slot: inout SyncTVSlot) async throws {
        for session in slot.sessions where slot.removed.contains(session.scope) {
            if let saved = try AccountStore.shared.account(session.account, onServer: session.server),
               saved.epoch == session.epoch, saved.serverUserId == session.scope.account {
                if let token = saved.accessToken, !(slot.logouts ?? []).contains(where: { $0.epoch == session.epoch }) {
                    var jobs = slot.logouts ?? []
                    jobs.append(.init(origin: saved.origin, token: token, epoch: session.epoch, refresh: saved.refreshToken))
                    slot.logouts = jobs
                    let name = (saved.username ?? session.scope.account) + " · " + saved.origin
                    slot.removedNames = Array(((slot.removedNames ?? []) + [name]).suffix(16))
                    try put(slot)
                }
                let before = generation(slot.id)
                let result = await AccountSessions.signOut(account: session.account, onServer: session.server,
                                                           pairedLogin: saved)
                guard before == generation(slot.id) else { throw SyncFailure.changed }
                if result == .refused || result == .localOnly,
                   try AccountStore.shared.account(session.account, onServer: session.server)?.epoch == session.epoch {
                    throw SyncFailure.storage
                }
            }
            slot.sessions.removeAll { $0.epoch == session.epoch }
            try put(slot)
        }
    }

    private func retryLogouts(_ slot: inout SyncTVSlot) async {
        for var job in slot.logouts ?? [] {
            var before = generation(slot.id)
            do {
                let transport = try SyncTransport(SyncWireAddress.typed(job.origin))
                do {
                    if let refresh = job.refresh, MediaAccessTokenExpiry.isExpired(job.token, now: Date()) {
                        let pair = try await request(transport, "POST", "/api/v2/auth/refresh", slot.headers,
                                                     ["refresh_token": refresh])
                        guard before == generation(slot.id),
                              let index = slot.logouts?.firstIndex(where: { $0.epoch == job.epoch }) else { return }
                        job.token = try pair.syncString("access_token")
                        job.refresh = try pair.syncString("refresh_token")
                        slot.logouts?[index] = job
                        try put(slot)
                        before = generation(slot.id)
                    }
                    _ = try await request(transport, "POST", "/api/v2/auth/logout", ["Authorization": "Bearer " + job.token], nil)
                } catch SyncFailure.server(401) {}
                guard before == generation(slot.id) else { return }
                slot.logouts?.removeAll { $0.epoch == job.epoch }
                try put(slot)
            } catch {
                guard before == generation(slot.id) else { return }
                failures.insert(slot.id)
                // A failed write can leave a local job changed but uncommitted.
                guard let current = slots.first(where: { $0.id == slot.id }) else { return }
                slot = current
            }
        }
    }

    private func sendNote(_ slot: inout SyncTVSlot, _ transport: SyncTransport) async throws {
        try slot.refill()
        slot.note += 1
        slot.pendingThrough = slot.through
        let note = SyncFrame(key: slot.key, salt: slot.inbox, label: "note", inbox: true)
        slot.pendingAck = try note.seal(slot.noteBody, number: slot.note).syncEncoded
        slot.needsNote = false
        try put(slot)
        try await acknowledge(&slot, transport)
    }

    func decide(_ id: String, offer: SyncTVSlot.Offer, accept: Bool) async {
        guard decisions[id, default: []].insert(offer.id).inserted else { return }
        if !processing.insert(id).inserted {
            await withCheckedContinuation { waiters[id, default: []].append($0) }
        }
        defer {
            decisions[id]?.remove(offer.id)
            if decisions[id]?.isEmpty == true { decisions[id] = nil }
            release(id)
        }
        guard !Task.isCancelled,
              var slot = slots.first(where: { $0.id == id && $0.closed != true }),
              slot.offers.contains(offer) else { return }
        do {
            // Re-read only this reader before acting on a prompt that may be stale.
            do { try await fetch(&slot) }
            catch SyncFailure.server(404) { slot.closeReader(); try put(slot); return }
            guard slot.offers.contains(offer),
                  offer.expiry > Date(), let secret = slot.secrets[offer.fingerprint] ?? slot.retired?[offer.id]?.secret else { return }
            if accept {
                offerEnded = false
                guard let before = generation(id) else { return }
                let isCurrent: @Sendable () -> Bool = { [generations, storage, expected = slot] in
                    // saveSignIn holds the credential lock through both writes.
                    // Check durable state too, even if this instance has not reloaded.
                    guard generations.withLock({ $0[id] == before }) else { return false }
                    return (try? storage.read().first { $0.id == id }) == expected
                }
                do {
                    let saved = try await TVPairingWriteExpectation.$isCurrent.withValue(isCurrent) {
                        try await redeem(offer, slot: slot, secret: secret)
                    }
                    guard isCurrent() else { try load(); return }
                    slot.sessions.append(saved)
                } catch {
                    guard isCurrent() else { try load(); return }
                    guard case OfferFailure.ended = error else { throw error }
                    offerEnded = true
                }
            }
            slot.retire(offer, declinedByViewer: !accept)
            try put(slot)
            try await sendNote(&slot, SyncTransport(slot.store))
            failures.remove(id)
        } catch { failures.insert(id) }
    }

    private enum OfferFailure: Error { case ended }

    private func redeem(_ offer: SyncTVSlot.Offer, slot: SyncTVSlot, secret: Data) async throws -> SyncTVSlot.Saved {
        guard offer.isSingleHTTPSRoute else { throw SyncFailure.identity }
        return try await signIn(offer.endpoint, scope: offer.scope, name: offer.name, deviceCode: offer.code, secret: secret,
                                headers: slot.headers, owner: slot.id)
    }

    private func signIn(_ address: String, scope: SyncTVSlot.Scope, name: String?, deviceCode: String,
                       secret: Data, headers: [String: String], owner: String) async throws -> SyncTVSlot.Saved {
        let transport = try SyncTransport(address)
        let check = try await readerRequest(owner, transport, "GET", ServerIdentity.identityPath, [:], nil)
        guard check["server_id"] as? String == scope.server else { throw SyncFailure.identity }
        do {
            let result: SyncJSON
            do {
                result = try await readerRequest(owner, transport, "POST", "/api/v2/auth/device/poll", headers,
                    ["device_code": deviceCode, "binding_secret": secret.syncEncoded])
            } catch SyncFailure.server(404), SyncFailure.server(410) { throw OfferFailure.ended }
            if let status = result["status"] as? String, ["consumed", "denied", "expired", "canceled"].contains(status) {
                throw OfferFailure.ended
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
            let association = TVAccountOwnership(pairing: owner, server: scope.server, account: scope.account, join: scope.join)
            let installed = await TVAccountOwnership.$installing.withValue(association) {
                await persist(credentials)
            }
            guard let committed = installed, let epoch = committed.epoch else { throw SyncFailure.storage }
            return SyncTVSlot.Saved(scope: scope, server: committed.serverId, account: committed.localAccountId, epoch: epoch)
        }
    }
}
#endif

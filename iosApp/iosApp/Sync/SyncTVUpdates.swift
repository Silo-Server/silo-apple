#if !os(tvOS)
import CryptoKit
import Foundation

struct SyncPairedTV: Identifiable {
    let id: String
    let name: String
    let platform: String
    let inbox: SyncJSON

    init?(_ object: SyncJSON) {
        guard object["kind"] as? String == "tv", let id = object["id"] as? String,
              let inbox = object["inbox"] as? SyncJSON else { return nil }
        self.id = id
        self.name = object["name"] as? String ?? "TV"
        self.platform = object["platform"] as? String ?? "tv"
        self.inbox = inbox
    }

    static func changeInbox(_ list: inout SyncJSON, id: String, inboxID: String,
                            _ apply: (inout SyncJSON, inout SyncJSON) throws -> Void) throws {
        var devices = try list.syncObjects("devices")
        guard let index = devices.firstIndex(where: { $0["id"] as? String == id }),
              var inbox = devices[index]["inbox"] as? SyncJSON, inbox["id"] as? String == inboxID
        else { throw SyncFailure.changed }
        try apply(&inbox, &devices[index])
        devices[index]["inbox"] = inbox
        list["devices"] = devices
    }
}

struct SyncTVOffer: Codable, Equatable {
    let tv: String
    let inboxID: String
    let server: String
    let account: String
    let address: String
    let approval: String
    let expiry: Date
    let body: Data
    var delivered = false
    var position: Int?

    // The connection used for preapproval may have upgraded an HTTP base to TLS.
    static func endpoint(for server: SyncTransport, account: SyncAccount) throws -> [String: String] {
        let url = server.destination
        guard try SyncTransport(url).destination == url else { throw SyncFailure.identity }
        let kind = account.routes?.first { $0.url == server.base }?.kind ?? "public"
        return ["url": url, "kind": kind]
    }

    // An inbox carries a URL, not the phone's deployment key. Check a
    // pin-authenticated destination with the TV's normal HTTPS policy
    // before spending a fingerprint or asking for an approval.
    static func checkTVTrust(_ destination: String, serverID: String, proof: SyncAddress.Proof?,
                             identify: (SyncTransport) async throws -> String = {
                                 try await $0.request("GET", ServerIdentity.identityPath).syncString("server_id")
                             }) async throws {
        switch proof {
        case .validated: return
        case .matched:
            let tv = try SyncTransport(destination)
            guard try await identify(tv) == serverID else { throw SyncFailure.identity }
        default: throw SyncFailure.identity
        }
    }

    var matchesApproval: Bool {
        guard let entry = try? body.syncObject, entry["type"] as? String == "addServer",
              entry["serverId"] as? String == server, entry["accountId"] as? String == account else { return false }
        return (try? SyncTVSlot.offerRoute(entry)) == address
    }

    enum DeliveryError: Error { case staleFrame }

    static func replayNumber(_ sealed: Data, codec: SyncFrame, message: SyncJSON) throws -> Int {
        guard let (number, saved) = try? codec.open(sealed),
              try saved.syncData == message.syncData else { throw DeliveryError.staleFrame }
        return number
    }
}

extension SyncStore {
    var pairedTVs: [SyncPairedTV] { devices.compactMap(SyncPairedTV.init) }

    var pendingNotices: [SyncJSON] {
        guard let removed = (try? vault?.list["removed"]) as? SyncJSON,
              let accounts = removed["accounts"] as? [SyncJSON] else { return [] }
        return accounts.flatMap { $0["tv_notices"] as? [SyncJSON] ?? [] }.filter { $0["settled_at"] == nil }
    }

    func invite(_ tv: SyncPairedTV, account: SyncAccount, pin: String = "") async throws {
        try await refresh()
        guard verifiedAccounts.contains(where: { $0.id == account.id && $0.join == account.join }),
              let remote = vault?.remote else { throw SyncFailure.changed }
        let (server, auth) = try await removalSession(account)
        let endpoint = try SyncTVOffer.endpoint(for: server, account: account)
        try await SyncTVOffer.checkTVTrust(server.destination, serverID: account.server, proof: server.proof)
        let capability = try await server.request("GET", "/api/v2/auth/device/capability")
        guard capability["preapprove"] as? Bool == true else { throw SyncFailure.unsupported }
        guard let main = try await mainProfileHeaders(server: server, session: auth, pin: pin)
        else { throw SyncFailure.profilePINRequired }
        let session = try await server.request("GET", "/api/v2/auth/keys/session", headers: main)
        try SyncSignIn.requireEnrollmentAccess(session)
        guard session["approve"] as? Bool == true else { throw SyncFailure.profilePINRequired }
        let id = try tv.inbox.syncBytes("id", 32)
        let status = try await SyncTransport(remote.store).request("GET", "/v1/inboxes/" + id.syncEncoded + "/status",
                                                                    headers: remote.headers)
        let note = try readTVNote(tv: tv, status: status)
        var fingerprint = ""
        // Spend the one-use fingerprint in a conditional list update before
        // seeking approval, so two phones cannot send the same secret twice.
        do {
            try await edit { list, _ in
                guard try SyncAccount.all(list.syncObjects("servers")).contains(where: {
                    $0.id == account.id && $0.join == account.join
                }) else { throw SyncFailure.changed }
                try SyncPairedTV.changeInbox(&list, id: tv.id, inboxID: id.syncEncoded) { inbox, device in
                    if let (counter, data) = note, counter > (inbox["last_note"] as? Int ?? 0),
                       data["type"] as? String == "fingerprints", let values = data["fingerprints"] as? [String],
                       values.count <= 16, values.allSatisfy({ (try? Data(syncEncoded: $0, length: 32)) != nil }) {
                        inbox["last_note"] = counter
                        inbox["fingerprints"] = values
                    }
                    var used = Set(inbox["used_fingerprints"] as? [String] ?? [])
                    guard let available = (inbox["fingerprints"] as? [String])?.first(where: { !used.contains($0) })
                    else { throw SyncFailure.unavailable }
                    fingerprint = try Data(syncEncoded: available, length: 32).syncEncoded
                    used.insert(fingerprint)
                    inbox["used_fingerprints"] = used.sorted()
                    var refs = device["tv_bindings"] as? [SyncJSON] ?? []
                    refs.append(["binding": fingerprint, "server_id": account.server, "account_id": account.account,
                                 "join_id": account.join])
                    device["tv_bindings"] = refs
                    var servers = Set(device["servers"] as? [String] ?? [])
                    servers.insert(account.server)
                    device["servers"] = servers.sorted()
                }
                return [:]
            }
        } catch SyncFailure.unavailable {
            try await requestNewSecrets(tv: tv)
            throw SyncFailure.unavailable
        }
        // No approval can be created until its precise binding has a
        // durable withdrawal job. A missing reply is resolved by listing
        // this account's outstanding approvals, never by repeating the POST.
        guard var snapshot = vault else { throw SyncFailure.storage }
        var reservations = snapshot.tvReservations ?? [:]
        let reservation: SyncJSON = ["tv": tv.id, "inbox": id.syncEncoded, "account": account.id, "join": account.join,
                                      "record": remote.record.syncEncoded, "store": remote.store]
        let pending = try reservation.syncData
        reservations[fingerprint] = pending
        snapshot.tvReservations = reservations
        try save(snapshot)
        let result = try await server.request("POST", "/api/v2/auth/device/preapprove", headers: main, body: [
            "binding": fingerprint, "device_name": tv.name, "device_platform": tv.platform
        ])
        let formatter = ISO8601DateFormatter()
        let text = try result.syncString("expires_at")
        let expiry = try formatter.date(from: text) ?? SyncTVSlot.parseTime(text)
        let approval = try result.syncString("id")
        guard UUID(uuidString: approval) != nil else { throw SyncFailure.malformed }
        guard var state = vault, state.remote?.record == remote.record, state.tvReservations?[fingerprint] == pending
        else { throw SyncFailure.changed }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = Date()
        let deadline = min(now.addingTimeInterval(2_592_000), expiry)
        let body: SyncJSON = ["type": "addServer", "serverId": account.server, "accountId": account.account,
                              "joinId": account.join, "serverName": account.name, "accountName": account.username,
                              "issuedAt": formatter.string(from: now),
                              "expiresAt": formatter.string(from: deadline), "fingerprint": fingerprint,
                              "deviceCode": try result.syncString("device_code"),
                              "endpoints": [endpoint]]
        let payload: Data
        do { payload = try Self.fitTVOffer(body) }
        catch SyncFailure.tooLarge {
            // The exact approved endpoint must fit. A failed withdrawal keeps
            // the reservation for a later retry, including across a restart.
            try await resolveReservation(fingerprint, data: pending)
            throw SyncFailure.tooLarge
        }
        let offer = SyncTVOffer(tv: tv.id, inboxID: id.syncEncoded, server: account.server, account: account.account,
                                address: server.destination, approval: approval, expiry: deadline, body: payload)
        var offers = state.tvOffers ?? [:]
        offers[approval] = offer
        state.tvOffers = offers
        state.tvReservations?[fingerprint] = nil
        try save(state)
        try await deliverTVUpdates()
    }

    static func fitTVOffer(_ message: SyncJSON) throws -> Data {
        _ = try SyncTVSlot.offerRoute(message)
        let data = try message.syncData
        guard data.count <= 1_983 else { throw SyncFailure.tooLarge }
        return data
    }

    func deliverTVUpdates() async throws {
        try await rekey()
        guard vault?.remote != nil else { return }
        var failure: Error?
        func attempt(_ operation: () async throws -> Void) async throws {
            try Task.checkCancellation()
            do { try await operation() } catch { failure = failure ?? error }
        }
        try await attempt { try await settleTVReaders() }
        for notice in pendingNotices {
            try await attempt { try await deliverNotice(notice) }
        }
        for (fingerprint, data) in vault?.tvReservations ?? [:] {
            try await attempt { try await resolveReservation(fingerprint, data: data) }
        }
        for (id, offer) in vault?.tvOffers ?? [:] {
            try await attempt { try await deliverOffer(id, offer: offer, withdraw: withdrawTVApproval) }
        }
        if let failure { throw failure }
    }

    private func deliverNotice(_ notice: SyncJSON) async throws {
        let tvID = try notice.syncString("tv_id")
        let inboxID = try notice.syncString("inbox_id")
        let id = try notice.syncString("id")
        var receipt: TVReceipt?
        if let tv = pairedTVs.first(where: { $0.id == tvID && $0.inbox["id"] as? String == inboxID }) {
            let entry: SyncJSON = try ["type": "removeServer", "serverId": notice.syncString("server_id"),
                                       "accountId": notice.syncString("account_id"), "joinId": notice.syncString("join_id"),
                                       "issuedAt": notice.syncString("issued_at")]
            do { receipt = try await writeEntry(entry, tv: tv, retention: "until_ack", job: id) }
            catch SyncFailure.server(404) { receipt = nil }
        }
        try await edit(revoking: true) { list, _ in
            guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
            var records = try removed.syncObjects("accounts")
            for i in records.indices {
                guard var notices = records[i]["tv_notices"] as? [SyncJSON],
                      let n = notices.firstIndex(where: { $0["id"] as? String == id }) else { continue }
                notices[n]["delivered_position"] = receipt?.position
                notices[n]["settled_at"] = SyncPlatform.now
                records[i]["tv_notices"] = notices
            }
            removed["accounts"] = records
            list["removed"] = removed
            if let number = receipt?.number {
                try SyncPairedTV.changeInbox(&list, id: tvID, inboxID: inboxID) { inbox, _ in
                    inbox["last_entry"] = max(number, inbox["last_entry"] as? Int ?? 0)
                }
            }
            return [:]
        }
        try clearTVEntry(id)
    }

    private func resolveReservation(_ fingerprint: String, data: Data) async throws {
        let draft = try data.syncObject
        guard let remote = vault?.remote, draft["store"] as? String == remote.store,
              draft["record"] as? String == remote.record.syncEncoded else { throw SyncFailure.changed }
        if let account = verifiedAccounts.first(where: {
            $0.id == draft["account"] as? String && $0.join == draft["join"] as? String
        }) {
            let (server, auth) = try await removalSession(account)
            let path = "/api/v2/auth/device/preapprovals"
            let waiting = try await server.request("GET", path, headers: auth)
            for id in try SyncTVRemoval.matchingIDs(waiting.syncObjects("items"), bindings: [fingerprint]) {
                do { try await server.request("DELETE", path + "/" + id, headers: auth) }
                catch SyncFailure.server(404) {}
            }
        } else { throw SyncFailure.changed }
        if let tv = pairedTVs.first(where: {
            $0.id == draft["tv"] as? String && $0.inbox["id"] as? String == draft["inbox"] as? String
        }) {
            try await requestNewSecrets(tv: tv, replacing: [fingerprint])
        }
        guard var state = vault, state.remote?.record == remote.record, state.tvReservations?[fingerprint] == data
        else { throw SyncFailure.changed }
        state.tvReservations?[fingerprint] = nil
        try save(state)
    }

    private func requestNewSecrets(tv: SyncPairedTV, replacing: [String]? = nil) async throws {
        let used = Set(tv.inbox["used_fingerprints"] as? [String] ?? [])
        let active = Set((vault?.tvOffers ?? [:]).values.compactMap { try? $0.body.syncObject.syncString("fingerprint") })
        let candidates = replacing ?? (tv.inbox["fingerprints"] as? [String] ?? [])
        let hashes = candidates.filter { used.contains($0) && !active.contains($0) }
        guard !hashes.isEmpty else { return }
        let expiry = ISO8601DateFormatter()
        expiry.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let job = "refresh/" + tv.id + "/" + Data(hashes.joined().utf8).syncHash.syncEncoded
        let fields: SyncJSON = ["type": "refreshFingerprints", "issuedAt": SyncPlatform.now,
            "expiresAt": expiry.string(from: Date().addingTimeInterval(86_400)), "fingerprints": hashes]
        _ = try await writeEntry(fields, tv: tv, retention: "offer", job: job)
        try clearTVEntry(job)
    }

    private func readTVNote(tv: SyncPairedTV, status: SyncJSON) throws -> (Int, SyncJSON)? {
        guard var state = vault else { throw SyncFailure.storage }
        let id = try tv.inbox.syncBytes("id", 32)
        let codec = try SyncFrame(key: tv.inbox.syncBytes("key", 32), salt: id, label: "note", inbox: true)
        let saved = try state.tvNotes?[id.syncEncoded].map { try codec.open($0) }
        guard let text = status["note"] as? String else { return saved }
        let bytes = try Data(syncEncoded: text, length: 2040)
        let fresh = try codec.open(bytes)
        guard fresh.0 > (saved?.0 ?? 0), fresh.0 >= (tv.inbox["last_note"] as? Int ?? 0),
              fresh.1["type"] as? String == "fingerprints" else { return saved }
        var notes = state.tvNotes ?? [:]
        notes[id.syncEncoded] = bytes
        state.tvNotes = notes
        try save(state)
        return fresh
    }

    private func withdrawTVApproval(_ account: SyncAccount, id: String) async throws {
        let (server, headers) = try await removalSession(account)
        do {
            try await server.request("DELETE", "/api/v2/auth/device/preapprovals/" + id, headers: headers)
        } catch SyncFailure.server(404) {}
    }

    func deliverOffer(_ id: String, offer: SyncTVOffer,
                      withdraw: (SyncAccount, String) async throws -> Void) async throws {
        guard let remote = vault?.remote, vault?.tvOffers?[id] == offer, id == offer.approval,
              UUID(uuidString: id) != nil else { throw SyncFailure.changed }
        let tv = pairedTVs.first { $0.id == offer.tv && $0.inbox["id"] as? String == offer.inboxID }
        let entry = try offer.body.syncObject
        let account = verifiedAccounts.first {
            $0.server == offer.server && $0.account == offer.account && $0.join == entry["joinId"] as? String
        }
        if let tv, account != nil, offer.expiry > Date(), offer.matchesApproval {
            do {
                if !offer.delivered {
                    let receipt = try await writeEntry(entry, tv: tv, retention: "offer", job: id)
                    try await edit { list, _ in
                        try SyncPairedTV.changeInbox(&list, id: tv.id, inboxID: offer.inboxID) { inbox, _ in
                            inbox["last_entry"] = max(receipt.number, inbox["last_entry"] as? Int ?? 0)
                        }
                        return [:]
                    }
                    guard var state = vault else { throw SyncFailure.storage }
                    state.tvOffers?[id]?.delivered = true
                    state.tvOffers?[id]?.position = receipt.position
                    state.tvSealedEntries?[id] = nil
                    try save(state)
                    return
                }
                let status = try await SyncTransport(remote.store).request("GET", "/v1/inboxes/\(offer.inboxID)/status",
                                                                          headers: remote.headers)
                let note = try readTVNote(tv: tv, status: status)
                let declines = note?.1["declined"] as? [String] ?? []
                let fingerprint = try entry.syncString("fingerprint")
                if !offer.handled(status: status, declines: declines, fingerprint: fingerprint) { return }
            } catch SyncFailure.server(404), SyncTVOffer.DeliveryError.staleFrame {}
        }
        if offer.expiry > Date() {
            guard let account else { throw SyncFailure.changed }
            try await withdraw(account, id)
        }
        guard var state = vault, state.remote?.record == remote.record, state.tvOffers?[id] == offer
        else { throw SyncFailure.changed }
        state.tvOffers?[id] = nil
        state.tvSealedEntries?[id] = nil
        try save(state)
    }

    private struct TVReceipt {
        let number: Int
        let position: Int
    }

    private func clearTVEntry(_ job: String) throws {
        guard var state = vault, state.tvSealedEntries?[job] != nil else { return }
        state.tvSealedEntries?[job] = nil
        try save(state)
    }

    private func writeEntry(_ message: SyncJSON, tv: SyncPairedTV, retention: String, job: String) async throws -> TVReceipt {
        guard let remote = vault?.remote else { throw SyncFailure.changed }
        let transport = try SyncTransport(remote.store)
        let id = try tv.inbox.syncBytes("id", 32)
        let codec = try SyncFrame(key: tv.inbox.syncBytes("key", 32), salt: id, label: "entry", inbox: true)
        let path = "/v1/inboxes/" + id.syncEncoded
        var number = max(Int(Date().timeIntervalSince1970 * 1000), try tv.inbox.syncNumber("last_entry") + 1)
        for _ in 0..<3 {
            guard var state = vault, state.remote?.record == remote.record else { throw SyncFailure.changed }
            let sealed: Data
            if let stored = state.tvSealedEntries?[job] {
                sealed = stored
                if message["type"] as? String == "addServer" {
                    number = try SyncTVOffer.replayNumber(stored, codec: codec, message: message)
                } else {
                    number = try codec.open(stored).0
                }
            } else {
                sealed = try codec.seal(message, number: number)
                var pending = state.tvSealedEntries ?? [:]
                pending[job] = sealed
                state.tvSealedEntries = pending
                try save(state)
            }
            do {
                let reply = try await transport.request("PUT", path + "/entries", headers: remote.headers,
                    body: ["entry": sealed.syncEncoded, "retention": retention])
                let position = try reply.syncNumber("position")
                guard position > 0 else { throw SyncFailure.malformed }
                return TVReceipt(number: number, position: position)
            } catch SyncFailure.server(409) {
                let status = try await transport.request("GET", path + "/status", headers: remote.headers)
                number = max(number + 1, try status.syncNumber("last_entry") + 1)
                try clearTVEntry(job)
            }
        }
        throw SyncFailure.changed
    }
}

extension SyncTVOffer {
    func handled(status: SyncJSON, declines: [String], fingerprint: String) -> Bool {
        if declines.contains(fingerprint) { return true }
        if let position, let through = try? status.syncNumber("acknowledged_through") { return through >= position }
        return (try? status.syncNumber("waiting")) == 0
    }
}
#endif

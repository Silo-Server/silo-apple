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

struct SyncTVOffer: Codable {
    let tv: String
    let inboxID: String
    let server: String
    let account: String
    let address: String
    let approval: String
    let expiry: Date
    let body: Data
    var delivered = false
}

extension SyncStore {
    var pairedTVs: [SyncPairedTV] { devices.compactMap(SyncPairedTV.init) }

    var pendingNotices: [SyncJSON] {
        guard let removed = (try? vault?.list["removed"]) as? SyncJSON,
              let accounts = removed["accounts"] as? [SyncJSON] else { return [] }
        return accounts.flatMap { $0["tv_notices"] as? [SyncJSON] ?? [] }.filter { $0["settled_at"] == nil }
    }

    static func recordRemoval(_ account: SyncAccount, in list: inout SyncJSON, at timestamp: String = SyncPlatform.now) throws {
        var servers = try list.syncObjects("servers")
        guard let index = servers.firstIndex(where: { $0["server_id"] as? String == account.server }),
              var removed = list["removed"] as? SyncJSON else { throw SyncFailure.changed }
        var accounts = try servers[index].syncObjects("accounts")
        guard let j = accounts.firstIndex(where: {
            $0["account_id"] as? String == account.account && $0["added_at"] as? String == account.join
        }) else { throw SyncFailure.changed }
        let old = accounts.remove(at: j)
        servers[index]["accounts"] = accounts
        list["servers"] = servers
        var records = try removed.syncObjects("accounts")
        let i = records.firstIndex { $0["id"] as? String == account.id } ?? records.count
        if i == records.count { records.append(["id": account.id]) }
        let time = max(timestamp, account.join)
        records[i]["at"] = time
        var ids = Set(records[i]["person_key_ids"] as? [String] ?? [])
        ids.formUnion(old["retired_person_key_ids"] as? [String] ?? [])
        if let point = try? old.syncBytes("person_public_key", 65) { ids.insert(point.syncHash.prefix(16).syncEncoded) }
        if !ids.isEmpty { records[i]["person_key_ids"] = ids.sorted() }
        var notices = records[i]["tv_notices"] as? [SyncJSON] ?? []
        for tv in try list.syncObjects("devices").compactMap(SyncPairedTV.init) {
            let inbox = try tv.inbox.syncBytes("id", 32).syncEncoded
            let scope = [tv.id, inbox, account.server, account.account, account.join]
            let data = try JSONSerialization.data(withJSONObject: scope, options: [.withoutEscapingSlashes])
            let id = String(decoding: data, as: UTF8.self)
            if !notices.contains(where: { $0["id"] as? String == id }) {
                notices.append(["id": id, "tv_id": tv.id, "inbox_id": inbox, "server_id": account.server,
                                "account_id": account.account, "join_id": account.join, "issued_at": time])
            }
        }
        if !notices.isEmpty { records[i]["tv_notices"] = notices }
        removed["accounts"] = records
        list["removed"] = removed
    }

    func removeFromSync(_ account: SyncAccount) async throws {
        try await removeFromSync([account], server: nil)
    }

    func removeFromSync(_ targets: [SyncAccount], server: String?) async throws {
        try await edit(revoking: true) { list, _ in
            for account in targets { try Self.recordRemoval(account, in: &list) }
            if let server {
                var rows = try list.syncObjects("servers")
                guard let i = rows.firstIndex(where: { $0["server_id"] as? String == server }),
                      try rows[i].syncObjects("accounts").isEmpty, var removed = list["removed"] as? SyncJSON
                else { throw SyncFailure.changed }
                let row = rows.remove(at: i)
                var records = try removed.syncObjects("servers").filter { $0["id"] as? String != server }
                records.append(["id": server, "at": max(SyncPlatform.now, row["added_at"] as? String ?? "")])
                removed["servers"] = records
                list["removed"] = removed
                list["servers"] = rows
            }
            return [:]
        }
        guard var state = vault else { throw SyncFailure.storage }
        for account in targets {
            state.keys[account.id] = nil
            state.pending[account.id] = nil
        }
        try save(state)
        try await settleDepartures()
        try await deliverTVUpdates()
    }

    func invite(_ tv: SyncPairedTV, account: SyncAccount) async throws {
        guard let local = try AccountStore.shared.accounts().first(where: {
            $0.isSignedIn && account.contains($0.origin) && $0.serverUserId == account.account
        }), let token = local.accessToken, let remote = vault?.remote else { throw SyncFailure.identity }
        let id = try tv.inbox.syncBytes("id", 32)
        let status = try await SyncTransport(remote.store).request("GET", "/v1/inboxes/" + id.syncEncoded + "/status",
                                                                    headers: remote.headers)
        let codec = try SyncFrame(key: tv.inbox.syncBytes("key", 32), salt: id, label: "note", inbox: true)
        let note = try (status["note"] as? String).map { try codec.open(Data(syncEncoded: $0, length: 2040)) }
        var fingerprint = ""
        // Spend the one-use fingerprint in a conditional list update before
        // seeking approval, so two phones cannot send the same secret twice.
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
        let server = try await account.connect(key: false, preferred: local.origin)
        let auth = await Self.sessionHeaders(local, token: token)
        let result = try await server.request("POST", "/api/v2/auth/device/preapprove", headers: auth, body: [
            "binding": fingerprint, "device_name": tv.name, "device_platform": tv.platform
        ])
        let formatter = ISO8601DateFormatter()
        let text = try result.syncString("expires_at")
        let expiry = try formatter.date(from: text) ?? SyncTVSlot.parseTime(text)
        let approval = try result.syncString("id")
        guard UUID(uuidString: approval) != nil, var state = vault else { throw SyncFailure.malformed }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = Date()
        let deadline = min(now.addingTimeInterval(2_592_000), expiry)
        let body: SyncJSON = ["type": "addServer", "serverId": account.server, "accountId": account.account,
                              "joinId": account.join, "serverName": account.name, "issuedAt": formatter.string(from: now),
                              "expiresAt": formatter.string(from: deadline), "fingerprint": fingerprint,
                              "deviceCode": try result.syncString("device_code"),
                              "endpoints": [["url": account.address, "kind": "public"]]]
        let offer = try SyncTVOffer(tv: tv.id, inboxID: id.syncEncoded, server: account.server, account: account.account,
                                    address: account.address, approval: approval, expiry: deadline, body: body.syncData)
        var offers = state.tvOffers ?? [:]
        offers[approval] = offer
        state.tvOffers = offers
        try save(state)
        try await deliverTVUpdates()
    }

    func deliverTVUpdates() async throws {
        try await rekey()
        guard let remote = vault?.remote else { return }
        let transport = try SyncTransport(remote.store)
        for notice in pendingNotices {
            let tvID = try notice.syncString("tv_id")
            let inboxID = try notice.syncString("inbox_id")
            let id = try notice.syncString("id")
            var number: Int?
            if let tv = pairedTVs.first(where: { $0.id == tvID && $0.inbox["id"] as? String == inboxID }) {
                let entry: SyncJSON = try ["type": "removeServer", "serverId": notice.syncString("server_id"),
                                           "accountId": notice.syncString("account_id"), "joinId": notice.syncString("join_id"),
                                           "issuedAt": notice.syncString("issued_at")]
                do { number = try await writeEntry(entry, tv: tv, retention: "until_ack") }
                catch SyncFailure.server(404) { number = nil }
            }
            try await edit(revoking: true) { list, _ in
                guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
                var records = try removed.syncObjects("accounts")
                for i in records.indices {
                    guard var notices = records[i]["tv_notices"] as? [SyncJSON],
                          let n = notices.firstIndex(where: { $0["id"] as? String == id }) else { continue }
                    notices[n]["settled_at"] = SyncPlatform.now
                    records[i]["tv_notices"] = notices
                }
                removed["accounts"] = records
                list["removed"] = removed
                if let number {
                    try SyncPairedTV.changeInbox(&list, id: tvID, inboxID: inboxID) { inbox, _ in
                        inbox["last_entry"] = max(number, inbox["last_entry"] as? Int ?? 0)
                    }
                }
                return [:]
            }
        }
        for (id, offer) in vault?.tvOffers ?? [:] {
            let tv = pairedTVs.first { $0.id == offer.tv && $0.inbox["id"] as? String == offer.inboxID }
            let entry = try offer.body.syncObject
            let held = accounts.contains {
                $0.server == offer.server && $0.account == offer.account && $0.join == entry["joinId"] as? String
            }
            if let tv, held, offer.expiry > Date() {
                if !offer.delivered {
                    let number = try await writeEntry(entry, tv: tv, retention: "offer")
                    guard var state = vault else { throw SyncFailure.storage }
                    state.tvOffers?[id]?.delivered = true
                    try save(state)
                    try await edit { list, _ in
                        try SyncPairedTV.changeInbox(&list, id: tv.id, inboxID: offer.inboxID) { inbox, _ in
                            inbox["last_entry"] = max(number, inbox["last_entry"] as? Int ?? 0)
                        }
                        return [:]
                    }
                    continue
                }
                let status = try await transport.request("GET", "/v1/inboxes/\(offer.inboxID)/status", headers: remote.headers)
                if try status.syncNumber("waiting") > 0 { continue }
            }
            if offer.expiry > Date() {
                guard let local = try AccountStore.shared.accounts().first(where: {
                    $0.isSignedIn && $0.origin == offer.address && $0.serverUserId == offer.account
                }), let token = local.accessToken else { continue }
                do {
                    try await SyncTransport(offer.address).request("DELETE", "/api/v2/auth/device/preapprovals/" + id,
                                                                 headers: ["Authorization": "Bearer " + token])
                } catch SyncFailure.server(404) {}
            }
            guard var state = vault else { throw SyncFailure.storage }
            state.tvOffers?[id] = nil
            try save(state)
        }
    }

    private func writeEntry(_ message: SyncJSON, tv: SyncPairedTV, retention: String) async throws -> Int {
        guard let remote = vault?.remote else { throw SyncFailure.changed }
        let transport = try SyncTransport(remote.store)
        let id = try tv.inbox.syncBytes("id", 32)
        let codec = try SyncFrame(key: tv.inbox.syncBytes("key", 32), salt: id, label: "entry", inbox: true)
        let path = "/v1/inboxes/" + id.syncEncoded
        var number = max(Int(Date().timeIntervalSince1970 * 1000), try tv.inbox.syncNumber("last_entry") + 1)
        for _ in 0..<3 {
            let body = try ["entry": codec.seal(message, number: number).syncEncoded, "retention": retention]
            do {
                try await transport.request("PUT", path + "/entries", headers: remote.headers, body: body)
                return number
            } catch SyncFailure.server(409) {
                let status = try await transport.request("GET", path + "/status", headers: remote.headers)
                number = max(number + 1, try status.syncNumber("last_entry") + 1)
            }
        }
        throw SyncFailure.changed
    }
}
#endif

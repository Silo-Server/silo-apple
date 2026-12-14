#if !os(tvOS)
import Foundation

struct SyncTVRemoval: Identifiable {
    let id: String
    let name: String
    let hashes: [String]
    let bindings: [SyncJSON]
    let deviceIDs: Set<String>
    let servers: [String: Set<String>]

    init(_ record: SyncJSON, current: Set<String>) throws {
        id = try record.syncString("id")
        name = record["name"] as? String ?? id
        let settled = record["settled"] as? [String: String] ?? [:]
        let reopened = record["reopened"] as? [String: String] ?? [:]
        func pending(_ id: String) -> Bool { (settled[id] ?? "") <= (reopened[id] ?? "") }
        hashes = (record["reader_token_hashes"] as? [String] ?? []).filter(pending)
        let refs = record["tv_bindings"] as? [SyncJSON] ?? []
        bindings = refs
        deviceIDs = Set(record.mergeStrings("tv_device_ids"))
        var todo = [String: Set<String>]()
        for server in record["servers"] as? [String] ?? [] where current.contains(server) {
            var marks = Set(deviceIDs.map { server + "/" + $0 })
            if marks.isEmpty { marks.insert(server) }
            for ref in refs where ref["server_id"] as? String == server {
                marks.insert(server + "/binding/" + (try ref.syncBytes("binding", 32).syncEncoded))
            }
            let missing = marks.filter(pending)
            if !missing.isEmpty { todo[server] = missing }
        }
        servers = todo
    }

    func fingerprints(_ account: SyncAccount) throws -> Set<String> {
        let refs = bindings.filter {
            $0["server_id"] as? String == account.server && $0["account_id"] as? String == account.account &&
                $0["join_id"] as? String == account.join
        }
        return try Set(refs.map { try $0.syncBytes("binding", 32).syncEncoded })
    }

    static func matchingIDs(_ items: [SyncJSON], bindings: Set<String>) throws -> Set<String> {
        var ids = Set<String>()
        for item in items {
            guard let binding = item["binding"] as? String, bindings.contains(binding) else { continue }
            let id = try item.syncString("id")
            guard UUID(uuidString: id) != nil else { throw SyncFailure.identity }
            ids.insert(id)
        }
        return ids
    }
}

/// A detached departure owns its own token. A live membership or an
/// observer must still have the exact login that authorized the read.
@MainActor
struct SyncPairingAuthority {
    let account: SyncAccount
    let departure: SyncDeparture?
    let login: Account?
    let revision: UUID
    let record: String
    let list: Data

    init(state: SyncVault, account: SyncAccount, headers: [String: String], departure: SyncDeparture? = nil) throws {
        self.account = account
        self.departure = departure
        record = state.id
        list = state.listBytes
        revision = TokenStore.shared.selectionRevision
        if let token = departure?.access {
            guard headers["Authorization"] == "Bearer " + token else { throw SyncFailure.changed }
            login = nil
        } else {
            guard let current = try AccountStore.shared.accounts().first(where: {
                $0.isSignedIn && account.contains($0.origin) && $0.serverUserId == account.account &&
                    $0.accessToken.map { "Bearer " + $0 } == headers["Authorization"]
            }), current.epoch != nil else { throw SyncFailure.changed }
            let currentJoin = try SyncAccount.all(state.list.syncObjects("servers")).first { $0.id == account.id }?.join
            guard currentJoin == (departure == nil ? account.join : nil) else { throw SyncFailure.changed }
            login = current
        }
    }

    func validate(_ state: SyncVault?) throws {
        try Task.checkCancellation()
        guard let state, state.id == record, state.listBytes == list,
              TokenStore.shared.selectionRevision == revision else { throw SyncFailure.changed }
        if let departure {
            guard let current = state.departures?[departure.id], current.sameWork(as: departure),
                  current.access == departure.access, state.publication == nil else { throw SyncFailure.changed }
        }
        if let login {
            guard let current = try AccountStore.shared.account(login.id, onServer: login.serverId),
                  current.credentials == login.credentials, current.origin == login.origin,
                  current.serverUserId == account.account, state.unverified?[account.id] != account.join
            else { throw SyncFailure.changed }
        }
    }
}

extension SyncStore {
    func legacyReviewNeeded(_ id: String) -> Bool {
        vault?.legacyTVReviews?.contains(id) == true
    }

    var pendingTVRemovals: [SyncTVRemoval] {
        guard let list = try? vault?.list, let removed = list["removed"] as? SyncJSON,
              let records = removed["devices"] as? [SyncJSON] else { return [] }
        let current = Set(servers.compactMap { $0["server_id"] as? String })
        return records.compactMap { try? SyncTVRemoval($0, current: current) }
            .filter { !$0.hashes.isEmpty || !$0.servers.isEmpty }
    }

    func removeTV(_ target: SyncAccessEntry) async throws {
        try await refresh()
        guard target.kind == "tv", let state = vault else { throw SyncFailure.changed }
        let id = target.id
        let tv = try target.confirmedDevice(in: state.list)
        let hasOpener = try vault?.list.syncObjects("openers").contains {
            $0["type"] as? String == "app-key" && $0["device"] as? String == id
        } == true
        if tv["token_hash"] != nil || tv["wrap_key"] != nil || hasOpener ||
            !(tv["keys"] as? [SyncJSON] ?? []).isEmpty || !(tv["past_keys"] as? [SyncJSON] ?? []).isEmpty {
            try await rekey(removing: target)
        } else {
            try await edit(revoking: true) { list, state in
                _ = try target.confirmedDevice(in: list)
                try SyncDeviceRemoval.apply(to: &list, own: state.id, removing: id, openers: [],
                                            now: SyncPlatform.now, cleanTV: true)
                return [:]
            }
        }
        try await settleRemovedDevices()
        try await deliverTVUpdates()
    }

    func settleRemovedTVs() async throws {
        try await rekey()
        for removal in pendingTVRemovals {
            try Task.checkCancellation()
            var authorities = [SyncPairingAuthority]()
            var done = Set<String>()
            var manual = false
            if let remote = vault?.remote {
                let transport = try SyncTransport(remote.store)
                for hash in removal.hashes {
                    do {
                        _ = try Data(syncEncoded: hash, length: 32)
                        try await transport.request("DELETE", remote.path + "/inboxes", headers: remote.headers,
                                                    body: ["reader_token_hash": hash])
                        done.insert(hash)
                    } catch { continue }
                }
            }
            for (server, marks) in removal.servers {
                let refs = removal.bindings.filter { $0["server_id"] as? String == server }
                let members = accounts.filter { $0.server == server }
                var complete = !members.isEmpty
                for account in members {
                    let bindings = try removal.fingerprints(account)
                    do {
                        let (transport, headers) = try await removalSession(account)
                        let legacy: Set<String>? = bindings.isEmpty ? removal.deviceIDs : nil
                        guard let state = vault else { throw SyncFailure.changed }
                        let authority = try SyncPairingAuthority(state: state, account: account, headers: headers)
                        let confirmed = try await endPairing(server: transport, headers: headers, bindings: bindings,
                                                             legacy: legacy, authority: authority)
                        authorities.append(authority)
                        if !confirmed {
                            manual = true
                            complete = false
                        }
                        done.formUnion(bindings.map { server + "/binding/" + $0 }.filter { marks.contains($0) })
                    } catch { complete = false }
                }
                // Bindings for an account that left are handled by sign-out
                // for that join. Never change a later join or a manual session.
                if complete {
                    for ref in refs {
                        guard let binding = ref["binding"] as? String else { continue }
                        let mark = server + "/binding/" + binding
                        if marks.contains(mark), !done.contains(mark) { complete = false }
                    }
                }
                if complete { done.formUnion(marks) }
            }
            for authority in authorities { try authority.validate(vault) }
            if var state = vault {
                var reviews = state.legacyTVReviews ?? []
                if manual { reviews.insert(removal.id) }
                else if removal.servers.values.allSatisfy({ $0.isSubset(of: done) }) { reviews.remove(removal.id) }
                if reviews != (state.legacyTVReviews ?? []) {
                    state.legacyTVReviews = reviews.isEmpty ? nil : reviews
                    try save(state)
                }
            }
            if !done.isEmpty {
                try await edit(revoking: true) { list, state in
                    for authority in authorities { try authority.validate(state) }
                    guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
                    var records = try removed.syncObjects("devices")
                    guard let i = records.firstIndex(where: { $0["id"] as? String == removal.id })
                    else { throw SyncFailure.changed }
                    var saved = records[i]["settled"] as? [String: String] ?? [:]
                    let reopened = records[i]["reopened"] as? [String: String] ?? [:]
                    for key in done where (saved[key] ?? "") <= (reopened[key] ?? "") {
                        saved[key] = try SyncDeviceWork.stamp(after: reopened[key])
                    }
                    records[i]["settled"] = saved
                    removed["devices"] = records
                    list["removed"] = removed
                    return [:]
                }
            }
        }
    }

    /// A missing ID means an old pairing cannot be distinguished from a
    /// manual login. An ID match alone never authorizes a session deletion.
    func endPairing(server: SyncTransport, headers: [String: String], bindings: Set<String>,
                    legacy: Set<String>? = nil, authority: SyncPairingAuthority) async throws -> Bool {
        try await Self.checkPairing(bindings: bindings, legacy: legacy, validate: { try authority.validate(self.vault) }) { method, path in
            try await server.request(method, path, headers: headers)
        }
    }

    static func checkPairing(bindings: Set<String>, legacy: Set<String>?,
                             validate: () throws -> Void = {},
                             request: (String, String) async throws -> SyncJSON) async throws -> Bool {
        let approvals = "/api/v2/auth/device/preapprovals"
        let sessions = "/api/v2/auth/sessions"
        func matching(_ path: String) async throws -> (ids: Set<String>, ambiguous: Bool) {
            var cursor = ""
            var visited = Set<String>()
            var ids = Set<String>()
            var ambiguous = legacy?.isEmpty == true
            repeat {
                guard visited.insert(cursor).inserted, visited.count <= 1024 else { throw SyncFailure.malformed }
                let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                let url = cursor.isEmpty ? path : path + "?cursor=" + encoded
                try validate()
                let page = try await request("GET", url)
                try validate()
                let items = try page.syncObjects("items")
                ids.formUnion(try SyncTVRemoval.matchingIDs(items, bindings: bindings))
                if path == sessions, let legacy, items.contains(where: {
                    legacy.contains($0.mergeText("device_id")) && !bindings.contains($0.mergeText("binding"))
                }) { ambiguous = true }
                let info = page["page"] as? SyncJSON ?? page
                cursor = info["next_cursor"] as? String ?? ""
                if info["has_more"] as? Bool == true && cursor.isEmpty { throw SyncFailure.malformed }
            } while !cursor.isEmpty
            return (ids, ambiguous)
        }
        // Withdraw before reading sessions, including offers redeemed while
        // withdrawal ran. Check all pages again after changing a collection.
        var confirmed = true
        for path in bindings.isEmpty ? [sessions] : [approvals, sessions] {
            var result = try await matching(path)
            if !result.ids.isEmpty {
                for id in result.ids {
                    try validate()
                    do { _ = try await request("DELETE", path + "/" + id) }
                    catch SyncFailure.server(404) {}
                    try validate()
                }
                result = try await matching(path)
                guard result.ids.isEmpty else { throw SyncFailure.changed }
            }
            if path == sessions && result.ambiguous { confirmed = false }
        }
        return confirmed
    }
}
#endif

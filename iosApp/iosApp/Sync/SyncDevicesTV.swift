#if !os(tvOS)
import Foundation

struct SyncTVRemoval: Identifiable {
    let id: String
    let name: String
    let hashes: [String]
    let bindings: [SyncJSON]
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
        let deviceIDs = record["tv_device_ids"] as? [String] ?? []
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

extension SyncStore {
    var pendingTVRemovals: [SyncTVRemoval] {
        guard let list = try? vault?.list, let removed = list["removed"] as? SyncJSON,
              let records = removed["devices"] as? [SyncJSON] else { return [] }
        let current = Set(servers.compactMap { $0["server_id"] as? String })
        return records.compactMap { try? SyncTVRemoval($0, current: current) }
            .filter { !$0.hashes.isEmpty || !$0.servers.isEmpty }
    }

    func removeTV(id: String) async throws {
        try await refresh()
        guard let tv = devices.first(where: { $0["id"] as? String == id && $0["kind"] as? String == "tv" })
        else { throw SyncFailure.changed }
        let hasOpener = try vault?.list.syncObjects("openers").contains {
            $0["type"] as? String == "app-key" && $0["device"] as? String == id
        } == true
        if tv["token_hash"] != nil || tv["wrap_key"] != nil || hasOpener ||
            !(tv["keys"] as? [SyncJSON] ?? []).isEmpty || !(tv["past_keys"] as? [SyncJSON] ?? []).isEmpty {
            try await rekey(removing: id)
        } else {
            try await edit(revoking: true) { list, state in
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
            var done = Set<String>()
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
                var complete = true
                for account in accounts where account.server == server {
                    let bindings = try removal.fingerprints(account)
                    if bindings.isEmpty { continue }
                    do {
                        try await endPairing(account, bindings: bindings)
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
            if !done.isEmpty {
                try await edit(revoking: true) { list, _ in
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

    func endPairing(_ account: SyncAccount, bindings: Set<String>) async throws {
        let (server, headers) = try await removalSession(account)
        try await endPairing(server: server, headers: headers, bindings: bindings)
    }

    func endPairing(server: SyncTransport, headers: [String: String], bindings: Set<String>) async throws {
        let approvals = "/api/v2/auth/device/preapprovals"
        let sessions = "/api/v2/auth/sessions"
        func matching(_ path: String) async throws -> Set<String> {
            var cursor = ""
            var visited = Set<String>()
            var ids = Set<String>()
            repeat {
                guard visited.insert(cursor).inserted, visited.count <= 1024 else { throw SyncFailure.malformed }
                let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                let url = cursor.isEmpty ? path : path + "?cursor=" + encoded
                let page = try await server.request("GET", url, headers: headers)
                ids.formUnion(try SyncTVRemoval.matchingIDs(page.syncObjects("items"), bindings: bindings))
                cursor = page["next_cursor"] as? String ?? ""
            } while !cursor.isEmpty
            return ids
        }
        // Withdraw first. A TV that redeemed an approval just before it
        // disappeared will be found by the subsequent full session read.
        for path in [approvals, sessions] {
            for id in try await matching(path) {
                do { try await server.request("DELETE", path + "/" + id, headers: headers) }
                catch SyncFailure.server(404) {}
            }
            guard try await matching(path).isEmpty else { throw SyncFailure.changed }
        }
    }
}
#endif

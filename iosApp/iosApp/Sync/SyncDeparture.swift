#if !os(tvOS)
import Foundation

/// Work belonging to one particular join and one local session. A subsequent
/// manual sign-in or deliberate rejoin must never be signed out by this work.
struct SyncDeparture: Codable {
    let account: SyncAccount
    let epoch: UUID
    let bindings: Set<String>
    let keys: Set<String>
    let own: String
}

extension SyncVault {
    mutating func captureDepartures(_ next: SyncJSON) throws {
        guard !keys.isEmpty, let removed = next["removed"] as? SyncJSON else { return }
        let gone = try removed.syncObjects("accounts")
        let previous = try list
        let current = try SyncAccount.all(next.syncObjects("servers"))
        for account in try SyncAccount.all(previous.syncObjects("servers")) {
            guard !current.contains(where: { $0.id == account.id }),
                  gone.contains(where: { $0["id"] as? String == account.id && ($0["at"] as? String ?? "") >= account.join })
            else { continue }
            pending[account.id] = nil
            pendingPersonKeys?[account.id] = nil
            guard let key = keys.removeValue(forKey: account.id) else { continue }
            guard let epoch = sessionEpochs?.removeValue(forKey: account.id) else { continue }
            var bindings = Set<String>()
            let own = try key.point.syncHash.prefix(16).syncEncoded
            var kids: Set = [own]
            for device in try previous.syncObjects("devices") {
                for entry in device["tv_bindings"] as? [SyncJSON] ?? [] where
                    entry["server_id"] as? String == account.server && entry["account_id"] as? String == account.account &&
                    entry["join_id"] as? String == account.join {
                    bindings.insert(try entry.syncBytes("binding", 32).syncEncoded)
                }
                for entry in device["keys"] as? [SyncJSON] ?? [] where
                    entry["server_id"] as? String == account.server && entry["account_id"] as? String == account.account {
                    kids.insert(try entry.syncString("kid"))
                }
            }
            if departures == nil { departures = [:] }
            departures?[account.id] = SyncDeparture(account: account, epoch: epoch, bindings: bindings, keys: kids, own: own)
        }
    }
}

extension SyncStore {
    func settleDepartures() async throws {
        for (scope, departure) in vault?.departures ?? [:] {
            try Task.checkCancellation()
            let account = departure.account
            let local = try AccountStore.shared.accounts().first {
                account.contains($0.origin) && $0.serverUserId == account.account && $0.epoch == departure.epoch
            }
            if let local, !accounts.contains(where: { $0.id == scope }) {
                do {
                    let (server, headers) = try await removalSession(account)
                    if !departure.bindings.isEmpty { try await endPairing(account, bindings: departure.bindings) }
                    let result = try await server.request("GET", "/api/v2/auth/keys", headers: headers)
                    let keys = try result.syncObjects("devices").filter {
                        $0["kind"] as? String == "device" && departure.keys.contains($0["kid"] as? String ?? "") &&
                            ["pending", "active"].contains($0["status"] as? String ?? "")
                    }
                    for entry in keys.sorted(by: { $0["kid"] as? String != departure.own && $1["kid"] as? String == departure.own }) {
                        let id = try entry.syncString("id")
                        guard UUID(uuidString: id) != nil else { throw SyncFailure.malformed }
                        try await server.request("DELETE", "/api/v2/auth/keys/devices/" + id, headers: headers)
                    }
                    do {
                        try await server.request("POST", "/api/v2/auth/logout", headers: headers)
                    } catch SyncFailure.server(401) {}
                } catch SyncFailure.server(401) {
                    // The session's own key may already have been revoked by
                    // the device that removed this account from the list.
                } catch {
                    continue
                }
                if let held = try AccountStore.shared.account(local.localAccountId, onServer: local.serverId),
                   held.epoch == departure.epoch {
                    let result = await AccountSessions.signOut(account: local.localAccountId, onServer: local.serverId)
                    if case .refused = result { continue }
                }
            }
            guard var state = vault else { throw SyncFailure.storage }
            state.departures?[scope] = nil
            try save(state)
        }
    }
}
#endif

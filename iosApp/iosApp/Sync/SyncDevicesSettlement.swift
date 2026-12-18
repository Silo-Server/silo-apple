#if !os(tvOS)
import Foundation

/// Work is reconstructed from the list, including on a 304. A settled
/// key that comes back after a server restore still needs another revoke.
struct SyncDeviceWork {
    let account: SyncAccount
    var keys = Set<String>()
    var grants = [String: String]()
    var hasPending = false
    var rotate = false
    var retired = Set<String>()
    var personID: String?
    // An absence observation only covers the exact reopening read with
    // the job. A missing stamp is distinct from a newly discovered job.
    private var removedReopenings = [String: [String: String]]()
    private var pastReopenings = [String: [String: String]]()
    private var grantReopenings = [String: String]()

    init(_ account: SyncAccount, list: SyncJSON) throws {
        self.account = account
        guard let removed = list["removed"] as? SyncJSON,
              let server = try list.syncObjects("servers").first(where: { $0["server_id"] as? String == account.server }),
              let entry = try server.syncObjects("accounts").first(where: { $0["account_id"] as? String == account.account })
        else { throw SyncFailure.changed }
        retired = Set(entry["retired_person_key_ids"] as? [String] ?? [])
        if account.person != nil {
            personID = try entry.syncBytes("person_public_key", 32).syncHash.prefix(16).syncEncoded
        }
        for record in try removed.syncObjects("devices") {
            let held = record["keys"] as? [SyncJSON] ?? []
            if record["kind"] as? String == "tv", held.isEmpty { continue }
            if let personID, (record["person_key_ids"] as? [String] ?? []).contains(personID) {
                rotate = true
                hasPending = true
            }
            for item in held where matches(item) {
                let kid = try item.syncString("kid")
                keys.insert(kid)
                let settled = (record["settled"] as? [String: String])?[kid] ?? ""
                let reopened = (record["reopened"] as? [String: String])?[kid] ?? ""
                removedReopenings[record.mergeText("id"), default: [:]][kid] = reopened
                if settled <= reopened { hasPending = true }
            }
        }
        for device in try list.syncObjects("devices") {
            for item in device["past_keys"] as? [SyncJSON] ?? [] where matches(item) {
                let kid = try item.syncString("kid")
                keys.insert(kid)
                pastReopenings[device.mergeText("id"), default: [:]][kid] = item.mergeText("reopened_at")
                if !Self.settled(item) { hasPending = true }
            }
        }
        for record in try removed.syncObjects("apps") {
            for item in record["revocations"] as? [SyncJSON] ?? [] where matches(item) {
                guard try item.syncString("id") == record.syncString("id") else { throw SyncFailure.identity }
                let id = try item.syncString("id")
                grants[id] = try item.syncString("issued_at")
                grantReopenings[id] = item.mergeText("reopened_at")
                if !Self.settled(item) { hasPending = true }
            }
        }
    }

    func needsSettlement(in state: SyncVault) -> Bool {
        hasPending || state.keyChecks?[account.id] == account.join ||
            state.revocationChecks?[account.id] == account.join || state.pendingPersonKeys?[account.id] != nil
    }

    func liveRevocations(in listed: SyncJSON) throws -> [SyncJSON] {
        let known = keys.union(grants.keys)
        guard !known.isEmpty else { return [] }
        return try listed.syncObjects("devices").filter {
            known.contains($0.mergeText("kid")) && $0.mergeText("status") != "revoked"
        }
    }

    func matches(_ item: SyncJSON) -> Bool {
        item["server_id"] as? String == account.server && item["account_id"] as? String == account.account
    }

    // A slow response can arrive after expiry with a snapshot taken before it.
    // Allow the grant's five minutes and the protocol's minute of clock skew.
    static func confirmsAbsence(issued: String, readStarted: Date) -> Bool {
        guard let date = formatter.date(from: issued) else { return false }
        return readStarted.timeIntervalSince(date) >= 360
    }

    static func settled(_ item: SyncJSON) -> Bool {
        (item["settled_at"] as? String ?? "") > (item["reopened_at"] as? String ?? "")
    }

    static var formatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    static func stamp(after prior: String?) throws -> String {
        let now = SyncPlatform.now
        guard let prior, prior >= now else { return now }
        let format = formatter
        guard let time = format.date(from: prior) else { throw SyncFailure.malformed }
        let stamp = format.string(from: time.addingTimeInterval(0.001))
        guard stamp > prior, stamp.count == now.count else { throw SyncFailure.changed }
        return stamp
    }

    func updateMarks(in list: inout SyncJSON, ids: Set<String>, done: Bool) throws -> Bool {
        guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
        let mark = done ? "settled" : "reopened"
        let other = done ? "reopened" : "settled"
        var changed = false
        var records = try removed.syncObjects("devices")
        for i in records.indices {
            var stamps = records[i][mark] as? [String: String] ?? [:]
            let opposite = records[i][other] as? [String: String] ?? [:]
            for key in records[i]["keys"] as? [SyncJSON] ?? [] where matches(key) {
                let kid = try key.syncString("kid")
                guard ids.contains(kid), keys.contains(kid), (stamps[kid] ?? "") <= (opposite[kid] ?? "") else { continue }
                if done, removedReopenings[records[i].mergeText("id")]?[kid] != (opposite[kid] ?? "") {
                    throw SyncFailure.changed
                }
                stamps[kid] = try Self.stamp(after: opposite[kid])
                changed = true
            }
            if !stamps.isEmpty { records[i][mark] = stamps }
        }
        removed["devices"] = records
        func update(_ rows: inout [SyncJSON], field: String, key: String) throws {
            for i in rows.indices {
                guard var items = rows[i][field] as? [SyncJSON] else { continue }
                for j in items.indices where matches(items[j]) {
                    let id = try items[j].syncString(key)
                    guard ids.contains(id), done != Self.settled(items[j]) else { continue }
                    if key == "id", grants[id] != items[j]["issued_at"] as? String { continue }
                    if done {
                        let expected = key == "id" ? grantReopenings[id] : pastReopenings[rows[i].mergeText("id")]?[id]
                        guard expected == items[j].mergeText("reopened_at") else { throw SyncFailure.changed }
                    }
                    items[j][mark + "_at"] = try Self.stamp(after: items[j][other + "_at"] as? String)
                    changed = true
                }
                rows[i][field] = items
            }
        }
        var devices = try list.syncObjects("devices")
        try update(&devices, field: "past_keys", key: "kid")
        list["devices"] = devices
        var apps = try removed.syncObjects("apps")
        try update(&apps, field: "revocations", key: "id")
        removed["apps"] = apps
        list["removed"] = removed
        return changed
    }

    func finishRotation(_ key: SyncSigningKey, in list: inout SyncJSON) throws {
        var servers = try list.syncObjects("servers")
        guard let i = servers.firstIndex(where: { $0["server_id"] as? String == account.server }),
              let removed = list["removed"] as? SyncJSON else { throw SyncFailure.changed }
        var entries = try servers[i].syncObjects("accounts")
        guard let j = entries.firstIndex(where: { $0["account_id"] as? String == account.account }),
              try entries[j].syncString("added_at") == account.join,
              try entries[j].syncBytes("person_key", 32) == account.person,
              let personID else { throw SyncFailure.changed }
        var retired = Set(entries[j]["retired_person_key_ids"] as? [String] ?? [])
        retired.insert(personID)
        let point = key.commitment
        guard !retired.contains(point.syncHash.prefix(16).syncEncoded) else { throw SyncFailure.changed }
        var changes = entries[j]["changed"] as? [String: String] ?? [:]
        let latest = try removed.syncObjects("devices").map { try $0.syncString("at") }.max() ?? ""
        let stamp = try Self.stamp(after: max(latest, changes["person_key"] ?? ""))
        changes["person_key"] = max(stamp, account.join)
        entries[j]["person_key"] = key.seed.syncEncoded
        entries[j]["person_public_key"] = point.syncEncoded
        entries[j]["retired_person_key_ids"] = retired.sorted()
        entries[j]["changed"] = changes
        servers[i]["accounts"] = entries
        list["servers"] = servers
    }
}

extension SyncStore {
    var pendingDeviceAccounts: [SyncAccount] {
        guard let state = vault, let list = try? state.list else { return [] }
        return accounts.filter { (try? SyncDeviceWork($0, list: list).needsSettlement(in: state)) == true }
    }

    var hasRetryableRemovalWork: Bool {
        guard let state = vault else { return false }
        if state.departures?.values.contains(where: { $0.manual != true || $0.access != nil || $0.confirmedAt != nil }) == true {
            return true
        }
        if pendingTVRemovals.contains(where: { !legacyReviewNeeded($0.id) || !$0.hashes.isEmpty }) { return true }
        return !pendingDeviceAccounts.isEmpty
    }

    func settleRemovedDevices() async throws {
        guard vault != nil else { throw SyncFailure.storage }
        try await settleRemovedTVs()
        for account in accounts {
            try Task.checkCancellation()
            guard let state = vault else { throw SyncFailure.storage }
            let work = try SyncDeviceWork(account, list: state.list)
            guard work.needsSettlement(in: state) else { continue }
            do { try await settle(work) }
            catch is CancellationError { throw CancellationError() }
            catch { continue } // This account stays pending. Other servers can still complete.
        }
    }

    func removalSession(_ account: SyncAccount, excluding epoch: UUID? = nil) async throws -> (SyncTransport, [String: String]) {
        let (server, headers, _) = try await checkedRemovalSession(account, excluding: epoch)
        return (server, headers)
    }

    func checkedRemovalSession(_ account: SyncAccount, excluding epoch: UUID? = nil) async throws -> (SyncTransport, [String: String], String?) {
        guard vault?.unverified?[account.id] != account.join,
              let local = try AccountStore.shared.accounts().first(where: {
                  $0.isSignedIn && $0.epoch != epoch && account.contains($0.origin) && $0.serverUserId == account.account
              }) else { throw SyncFailure.identity }
        let server = try await account.connect(key: true, preferred: local.origin, credentialOrigin: local.origin)
        let fresh = await HTTPClient.shared.freshAccessToken(serverId: local.serverId, localAccountId: local.localAccountId)
        guard let token = fresh.token, let verified = try AccountStore.shared.account(local.localAccountId, onServer: local.serverId),
              verified.epoch == local.epoch, verified.accessToken == token else { throw SyncFailure.unavailable }
        let headers = await Self.sessionHeaders(local, token: token)
        let me = try await server.request("GET", "/api/v2/account/me", headers: headers)
        guard try me.syncString("id") == account.account else { throw SyncFailure.identity }
        return (server, headers, me["role"] as? String)
    }

    private func settle(_ work: SyncDeviceWork) async throws {
        let account = work.account
        let (server, headers) = try await removalSession(account)
        let listed = try await readCheckedKeys(account, server: server, headers: headers, settling: true)
        // A person key conflict cannot prevent revocation of a known device or player.
        if work.rotate || account.person != nil || vault?.keyChecks?[account.id] == account.join ||
            vault?.pendingPersonKeys?[account.id] != nil {
            try await reconcilePersonKey(work, listed: listed, server: server, headers: headers)
            if var updated = vault, updated.keyChecks?[account.id] == account.join {
                updated.keyChecks?[account.id] = nil
                try save(updated)
            }
        }
    }

    // A later settle from another clock can hide a local reopening.
    // Retain a read obligation until this installation has seen the keys gone.
    func rememberRevocations(_ work: SyncDeviceWork, pending: Bool) throws {
        let account = work.account
        guard var state = vault, accounts.contains(where: { $0.id == account.id && $0.join == account.join })
        else { throw SyncFailure.changed }
        if pending {
            if state.revocationChecks?[account.id] == account.join { return }
            if state.revocationChecks == nil { state.revocationChecks = [:] }
            state.revocationChecks?[account.id] = account.join
        } else {
            guard state.revocationChecks?[account.id] == account.join else { return }
            state.revocationChecks?[account.id] = nil
        }
        try save(state)
    }

    func readCheckedKeys(_ account: SyncAccount?, server: SyncTransport, headers: [String: String],
                         settling: Bool = false) async throws -> SyncJSON {
        try await readCheckedKeys(account, settling: settling) { method, path in
            try await server.request(method, path, headers: headers)
        }
    }

    // Serialize from before the first GET until the conditional write and
    // retry flag commit. A concurrent enrollment must retry its own read,
    // since the current pass may still be verifying a deletion.
    func readCheckedKeys(_ account: SyncAccount?, settling: Bool = false,
                         request: (String, String) async throws -> SyncJSON) async throws -> SyncJSON {
        let path = "/api/v2/auth/keys"
        guard let account else { return try await request("GET", path) }
        guard checkingRevocations.insert(account.id).inserted else { throw SyncFailure.changed }
        defer { checkingRevocations.remove(account.id) }
        guard let state = vault, accounts.contains(where: {
            $0.id == account.id && $0.join == account.join && $0.person == account.person
        }) else { throw SyncFailure.changed }
        let work = try SyncDeviceWork(account, list: state.list)
        let started = Date()
        let listed = try await request("GET", path)
        try Task.checkCancellation()
        guard let current = vault, current.id == state.id, current.remote?.record == state.remote?.record,
              current.listBytes == state.listBytes, current.unverified?[account.id] == state.unverified?[account.id]
        else { throw SyncFailure.changed }
        if state.unverified?[account.id] == account.join {
            guard !settling else { throw SyncFailure.changed }
            return listed
        }
        if !settling, try work.liveRevocations(in: listed).isEmpty { return listed }
        let cleared = try await reconcileRevocations(work, listed: listed, readStarted: started, request: request)
        guard cleared, settling || (vault?.listBytes == state.listBytes && vault?.revocationChecks == state.revocationChecks)
        else { throw SyncFailure.changed }
        return listed
    }

    private func reconcileRevocations(_ work: SyncDeviceWork, listed: SyncJSON, readStarted: Date,
                                      request: (String, String) async throws -> SyncJSON) async throws -> Bool {
        let route = "/api/v2/auth/keys"
        let account = work.account
        let active = try work.liveRevocations(in: listed)
        if !active.isEmpty { try rememberRevocations(work, pending: true) }
        let seen = try Set(active.map { try $0.syncString("kid") })
        try await mark(work, ids: seen, done: false)
        var settled = work.keys.subtracting(seen)
        for (id, issued) in work.grants where !seen.contains(id) {
            if SyncDeviceWork.confirmsAbsence(issued: issued, readStarted: readStarted) { settled.insert(id) }
        }
        let localKid = try vault?.keys[account.id]?.point.syncHash.prefix(16).syncEncoded
        var revoked = Set<String>()
        for item in active {
            let kid = try item.syncString("kid")
            guard kid != localKid, let id = item["id"] as? String, UUID(uuidString: id) != nil,
                  active.filter({ $0["kid"] as? String == kid }).count == 1,
                  ["active", "pending"].contains(item["status"] as? String ?? "") else { continue }
            if work.grants[kid] != nil {
                guard item["kind"] as? String == "app", item["enrolled_by"] as? String == "grant" else { continue }
            } else if item["kind"] as? String != "device" { continue }
            do {
                _ = try await request("DELETE", route + "/devices/" + id)
                revoked.insert(kid)
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        var unresolved = seen
        var observed = work
        if !revoked.isEmpty {
            // Include our own reopenings, then fence the readback against
            // any further ones arriving during this GET or a write retry.
            guard let list = try vault?.list else { throw SyncFailure.changed }
            observed = try SyncDeviceWork(account, list: list)
            let after = try await request("GET", route)
            try Task.checkCancellation()
            unresolved = try Set(observed.liveRevocations(in: after).map { try $0.syncString("kid") })
            try await mark(observed, ids: unresolved, done: false)
            settled = settled.filter { work.grants[$0] == observed.grants[$0] }
            settled.subtract(unresolved)
            settled.formUnion(revoked.subtracting(unresolved))
        }
        try await mark(observed, ids: settled, done: true)
        guard unresolved.isEmpty else { return false }
        try rememberRevocations(work, pending: false)
        return true
    }

    private func mark(_ work: SyncDeviceWork, ids: Set<String>, done: Bool) async throws {
        guard !ids.isEmpty, var copy = try vault?.list, try work.updateMarks(in: &copy, ids: ids, done: done)
        else { return }
        try await edit(revoking: true) { list, _ in
            let current = try SyncAccount.all(list.syncObjects("servers"))
            guard current.contains(where: { $0.id == work.account.id && $0.join == work.account.join })
            else { throw SyncFailure.changed }
            _ = try work.updateMarks(in: &list, ids: ids, done: done)
            return [:]
        }
    }

    private func reconcilePersonKey(_ work: SyncDeviceWork, listed: SyncJSON, server: SyncTransport,
                                    headers: [String: String]) async throws {
        let account = work.account
        let held = try (listed["person_key"] as? SyncJSON)?.syncString("kid")
        guard let person = account.person, let current = work.personID else {
            guard held == nil else { throw SyncFailure.identity }
            return
        }
        guard var state = vault, let latest = accounts.first(where: { $0.id == account.id }),
              latest.person == account.person, latest.join == account.join else { throw SyncFailure.changed }
        let pending = try state.pendingPersonKeys?[account.id].map { try $0.syncObject }
        let candidate: SyncSigningKey?
        if let pending, pending["join"] as? String == account.join, pending["prior"] as? String == current {
            candidate = try .init(seed: pending.syncBytes("key", 32))
        } else { candidate = nil }
        guard held == nil || held == current || work.retired.contains(held ?? "") ||
                held == candidate?.commitment.syncHash.prefix(16).syncEncoded
        else { throw SyncFailure.identity }
        let key: SyncSigningKey
        if work.rotate {
            key = try candidate ?? SyncSigningKey()
            if candidate == nil {
                // A lost PUT reply is resolved by comparing this candidate
                // with GET /auth/keys on the next run, before another PUT.
                var pendingKeys = state.pendingPersonKeys ?? [:]
                let entry: SyncJSON = ["join": account.join, "prior": current, "key": key.seed.syncEncoded]
                pendingKeys[account.id] = try entry.syncData
                state.pendingPersonKeys = pendingKeys
                try save(state)
            }
        } else {
            key = try SyncSigningKey(seed: person)
        }
        let point = key.commitment
        let kid = point.syncHash.prefix(16).syncEncoded
        if held != kid {
            try await refresh(force: true)
            guard accounts.contains(where: { $0.id == account.id && $0.join == account.join && $0.person == account.person }),
                  vault?.unverified?[account.id] != account.join else { throw SyncFailure.changed }
            guard let verified = try await mainProfileHeaders(server: server, session: headers, pin: "")
            else { throw SyncFailure.profilePINRequired }
            let check = try await readCheckedKeys(account, server: server, headers: verified)
            guard try (check["person_key"] as? SyncJSON)?.syncString("kid") == held else { throw SyncFailure.changed }
            let result = try await server.request("PUT", "/api/v2/auth/keys/person", headers: verified,
                                                  body: ["person_key": point.syncEncoded])
            guard try result.syncString("person_key_id") == kid else { throw SyncFailure.identity }
        }
        if work.rotate {
            try await edit(revoking: true) { list, _ in
                try work.finishRotation(key, in: &list)
                return [:]
            }
        }
        if var updated = vault, updated.pendingPersonKeys?[account.id] != nil {
            updated.pendingPersonKeys?[account.id] = nil
            try save(updated)
        }
    }
}
#endif

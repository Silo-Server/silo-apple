#if !os(tvOS)
import Foundation

/// Work belonging to one particular join and one local session. A subsequent
/// manual sign-in or deliberate rejoin must never be signed out by this work.
struct SyncDeparture: Codable {
    let account: SyncAccount
    let epoch: UUID?
    var bindings: Set<String>
    var keys: Set<String>
    var grants: [String: String]?
    var scopedTVs: Set<String>?
    var legacyTVs: [String: Set<String>]?
    let own: String
    // Only stored in the encrypted local vault. The old login must be
    // detached from playback even while the server is unreachable.
    var credentialOrigin: String?
    var access: String?
    var refresh: String?
    var manual: Bool?
    var sharedDone: Bool?
    var keyDone: Bool?
    var detached: Bool?
    var removedAt: String?
    var confirmedAt: String?
    var logoutDone: Bool?
    var supersededReceipt: String?
    var reopenings: [String: String]?
    /// The public commitment and join stamps needed if a later read
    /// removes a passkey while this departure still holds the session.
    var approvalScope: SyncApprovalMembership?

    mutating func captureCredentials(_ local: Account) {
        credentialOrigin = local.origin
        access = local.accessToken
        refresh = local.refreshToken
    }

    var canObserve: Bool { epoch == nil || logoutDone == true }

    var id: String { account.id + "/" + account.join + "/" + (epoch?.uuidString ?? "observer") }

    static func queueNotices(for account: SyncAccount, at time: String, mark: inout SyncJSON,
                             tvs: [SyncPairedTV]) throws {
        var notices = mark["tv_notices"] as? [SyncJSON] ?? []
        for tv in tvs {
            let inbox = try tv.inbox.syncBytes("id", 32).syncEncoded
            let scope = [tv.id, inbox, account.server, account.account, account.join]
            let data = try JSONSerialization.data(withJSONObject: scope, options: [.withoutEscapingSlashes])
            let id = String(decoding: data, as: UTF8.self)
            if !notices.contains(where: { $0["id"] as? String == id }) {
                notices.append(["id": id, "tv_id": tv.id, "inbox_id": inbox, "server_id": account.server,
                                "account_id": account.account, "join_id": account.join, "issued_at": time])
            }
        }
        if !notices.isEmpty { mark["tv_notices"] = notices }
    }

    func sameWork(as other: Self) -> Bool {
        id == other.id && removedAt == other.removedAt && keys == other.keys &&
            bindings == other.bindings && legacyTVs == other.legacyTVs && grants == other.grants &&
            reopenings == other.reopenings
    }

    // A peer's timestamp alone cannot say which work it saw. Require a
    // matching settlement for every saved reference, including references
    // no longer present on the peer's copy. A new reopening also invalidates
    // local completion and any server pass that started before this adoption.
    mutating func peerCoverage(in list: SyncJSON) -> Bool {
        let removed = list.mergeMap("removed")
        var missingKeys = keys
        var missingBindings = bindings
        var missingLegacy = legacyTVs ?? [:]
        var missingApps = grants ?? [:]
        var reopened = reopenings ?? [:]
        var pending = false
        func matches(_ row: SyncJSON) -> Bool {
            row.mergeText("server_id") == account.server && row.mergeText("account_id") == account.account
        }
        func check(_ scope: [String], _ settled: String, _ retry: String) {
            let key = SyncMerge.canonical(scope)
            let latest = max(reopened[key] ?? "", retry)
            if settled <= latest { pending = true }
            if !latest.isEmpty { reopened[key] = latest }
        }
        for device in removed.mergeRows("devices") {
            let id = device.mergeText("id")
            func mark(_ key: String) {
                check(["removed", id, key], device.mergeMap("settled").mergeText(key),
                      device.mergeMap("reopened").mergeText(key))
            }
            for row in device.mergeRows("keys") where matches(row) && keys.contains(row.mergeText("kid")) {
                missingKeys.remove(row.mergeText("kid"))
                mark(row.mergeText("kid"))
            }
            guard device.mergeStrings("servers").contains(account.server) else { continue }
            for ref in device.mergeRows("tv_bindings") where matches(ref) && ref.mergeText("join_id") == account.join {
                let binding = ref.mergeText("binding")
                if bindings.contains(binding) {
                    missingBindings.remove(binding)
                    mark(account.server + "/binding/" + binding)
                }
            }
            if let ids = missingLegacy[id], !ids.isEmpty, ids.isSubset(of: device.mergeStrings("tv_device_ids")) {
                for value in ids { mark(account.server + "/" + value) }
                missingLegacy[id] = nil
            }
        }
        for device in list.mergeRows("devices") {
            for row in device.mergeRows("past_keys") where matches(row) && keys.contains(row.mergeText("kid")) {
                let kid = row.mergeText("kid")
                missingKeys.remove(kid)
                check(["past", device.mergeText("id"), kid], row.mergeText("settled_at"), row.mergeText("reopened_at"))
            }
        }
        for app in removed.mergeRows("apps") {
            let id = app.mergeText("id")
            for job in app.mergeRows("revocations") where matches(job) && job.mergeText("id") == id &&
                grants?[id] == job.mergeText("issued_at") {
                missingApps[id] = nil
                check(["app", id], job.mergeText("settled_at"), job.mergeText("reopened_at"))
            }
        }
        if reopened != (reopenings ?? [:]) {
            reopenings = reopened
            sharedDone = nil
            keyDone = nil
            confirmedAt = nil
        }
        return !pending && missingKeys.isEmpty && missingBindings.isEmpty && missingLegacy.isEmpty && missingApps.isEmpty
    }

    func pendingApps(in list: SyncJSON) throws -> [String: String] {
        let pending = try SyncStore.departingApps(account, in: list)
        // Older vaults predate the per-departure grant snapshot.
        guard let grants else { return pending }
        // A peer copy missing a saved grant cannot establish its absence.
        // Wait for its job to return before authorizing local logout.
        var missing = Set(grants.keys)
        for app in list.mergeMap("removed").mergeRows("apps") {
            let id = app.mergeText("id")
            guard missing.contains(id) else { continue }
            for row in app.mergeRows("revocations") where row.mergeText("id") == id &&
                row.mergeText("server_id") == account.server && row.mergeText("account_id") == account.account &&
                row.mergeText("issued_at") == grants[id] {
                let reopened = reopenings?[SyncMerge.canonical(["app", id])] ?? ""
                if row.mergeText("reopened_at") >= reopened || row.mergeText("settled_at") > reopened {
                    missing.remove(id)
                }
            }
        }
        guard missing.isEmpty else { throw SyncFailure.changed }
        return pending.filter { grants[$0.key] != nil }
    }

    var legacyIDs: Set<String>? {
        guard let legacyTVs, !legacyTVs.isEmpty else { return nil }
        if legacyTVs.values.contains(where: { $0.isEmpty }) { return [] }
        return Set(legacyTVs.values.flatMap { $0 })
    }

    // A removal requiring rotation loses kind. Older writers also
    // omitted the display label but retained the pairing history.
    private static func wasTV(_ row: SyncJSON) -> Bool {
        row.mergeText("kind") == "tv" || row.mergeText("display_kind") == "tv" ||
            !row.mergeStrings("tv_device_ids").isEmpty || !row.mergeRows("tv_bindings").isEmpty ||
            !row.mergeStrings("reader_token_hashes").isEmpty
    }

    /// A conflict can introduce a binding after the membership has gone
    /// from the local list. Revisit both live and removed device rows on
    /// every adoption, even when this departure already survived a restart.
    mutating func learn(_ devices: [SyncJSON], rejoined: Bool, removed: Bool = false) throws {
        let originalBindings = bindings
        let originalKeys = keys
        let originalLegacy = legacyTVs
        var scoped = scopedTVs ?? []
        var legacy = legacyTVs ?? [:]
        for device in devices {
            let id = device.mergeText("id")
            let refs = device.mergeRows("tv_bindings").filter {
                $0.mergeText("server_id") == account.server && $0.mergeText("account_id") == account.account &&
                    $0.mergeText("join_id") == account.join
            }
            if !refs.isEmpty {
                for ref in refs { bindings.insert(try ref.syncBytes("binding", 32).syncEncoded) }
                scoped.insert(id)
                legacy[id] = nil
            } else if !scoped.contains(id), Self.wasTV(device) {
                // Neither server history nor a binding for a different
                // membership proves there was no legacy session here.
                let ids = device.mergeStrings("tv_device_ids").filter { !$0.isEmpty }
                legacy[id, default: []].formUnion(ids)
            }
            for entry in device.mergeRows("keys") + device.mergeRows("past_keys") where
                entry.mergeText("server_id") == account.server && entry.mergeText("account_id") == account.account {
                if rejoined {
                    // The protocol projects removed keys to three IDs.
                    // Removal itself bounds when the device held its key.
                    let bound = removed ? device["at"] as? String : nil
                    guard let at = removedAt, let created = entry["added_at"] as? String ?? bound,
                          created <= at else { continue }
                }
                keys.insert(try entry.syncString("kid"))
            }
        }
        scopedTVs = scoped.isEmpty ? nil : scoped
        legacyTVs = legacy.isEmpty ? nil : legacy
        if originalBindings != bindings || originalKeys != keys || originalLegacy != legacyTVs {
            sharedDone = nil
            confirmedAt = nil
        }
    }
}

extension SyncVault {
    func permitsObserver(_ work: SyncDeparture) throws -> Bool {
        guard work.canObserve, work.access == nil, publication == nil,
              let at = work.removedAt, at != SyncMerge.earliest, pending[work.account.id] == nil,
              sessionEpochs?[work.account.id] == nil, departures?[work.id]?.sameWork(as: work) == true
        else { return false }
        let snapshot = try list
        return try !SyncAccount.all(snapshot.syncObjects("servers")).contains { $0.id == work.account.id } &&
            snapshot.mergeMap("removed").mergeRows("accounts").contains {
                $0.mergeText("id") == work.account.id && $0.departureTime == at
            }
    }

    /// Logout consumes the session even when a concurrent merge invalidates
    /// the cleanup result. Keep all newly learned work on the latest job.
    mutating func recordLogout(_ work: SyncDeparture) throws -> SyncDeparture {
        guard var current = departures?[work.id], current.epoch != nil, current.access != nil,
              current.access == work.access, current.refresh == work.refresh else { throw SyncFailure.changed }
        current.access = nil
        current.refresh = nil
        current.logoutDone = true
        if current.sameWork(as: work), work.manual != true {
            current.confirmedAt = try SyncDeviceWork.stamp(after: current.supersededReceipt)
        }
        departures?[work.id] = current
        return current
    }

    /// The TV may have been paired on another device while our removal
    /// was offline. Add its missing notice to the same pending publication.
    func completePendingNotices(_ list: inout SyncJSON) throws {
        guard publication == .removal || publication == .rekey, let departures, !departures.isEmpty else { return }
        let tvs = list.mergeRows("devices").compactMap(SyncPairedTV.init)
        guard !tvs.isEmpty else { return }
        var removed = list.mergeMap("removed")
        var records = removed.mergeRows("accounts")
        for work in departures.values {
            guard let at = work.removedAt, at != SyncMerge.earliest,
                  let index = records.firstIndex(where: {
                      $0.mergeText("id") == work.account.id && $0.departureTime == at
                  }) else { continue }
            let targets = tvs.filter { work.scopedTVs?.contains($0.id) == true }
            try SyncDeparture.queueNotices(for: work.account, at: at, mark: &records[index], tvs: targets)
        }
        removed["accounts"] = records
        list["removed"] = removed
    }

    /// Returns true when a conflict uncovered work that must be published.
    mutating func captureDepartures(_ next: inout SyncJSON) throws -> Bool {
        guard let removed = next["removed"] as? SyncJSON else { return false }
        var changed = false
        var gone = try removed.syncObjects("accounts")
        let deleted = try removed.syncObjects("servers")
        let previous = try list
        lazy var approvalScopes = SyncApprovalMembership.all(in: previous) { $0.syncAccountRole != .user }
        let current = try SyncAccount.all(next.syncObjects("servers"))
        for account in try SyncAccount.all(previous.syncObjects("servers")) {
            let member = current.first { $0.id == account.id }
            guard member?.join != account.join,
                  gone.contains(where: { $0["id"] as? String == account.id && $0.mergeText("at") >= account.join }) ||
                  deleted.contains(where: { $0["id"] as? String == account.server && $0.mergeText("at") >= account.join })
            else { continue }
            // A locally reviewed replacement installs its fresh key and
            // session before its list patch is replayed.
            if let patch = try pending[account.id]?.syncObject, patch["replace"] as? Bool == true,
               let member, member.join == patch.mergeText("at"), member.person?.syncEncoded == patch.mergeMap("fields")["person_key"] as? String {
                continue
            }
            pending[account.id] = nil
            pendingPersonKeys?[account.id] = nil
            unverified?[account.id] = nil
            restoration?[account.id] = nil
            keyChecks?[account.id] = nil
            revocationChecks?[account.id] = nil
            replacements?[account.id] = nil
            let key = keys.removeValue(forKey: account.id)
            let epoch = sessionEpochs?.removeValue(forKey: account.id)
            let own = (try? key?.kid) ?? ""
            if departures == nil { departures = [:] }
            var cleanup = account
            cleanup.person = nil
            var departure = SyncDeparture(account: cleanup, epoch: epoch, bindings: [],
                                          keys: own.isEmpty ? [] : [own], own: own)
            departure.removedAt = gone.first { $0.mergeText("id") == account.id }?.departureTime
            departure.approvalScope = approvalScopes.first {
                $0.server == account.server && $0.account == account.account && $0.join == account.join
            }
            try departure.learn(previous.mergeRows("devices") + previous.mergeMap("removed").mergeRows("devices"),
                                rejoined: false)
            if let epoch, let local = try AccountStore.shared.accounts().first(where: { $0.epoch == epoch &&
                $0.serverUserId == account.account && account.contains($0.origin) }) {
                departure.captureCredentials(local)
            }
            departures?[departure.id] = departure
        }

        for (id, var work) in departures ?? [:] {
            let member = current.first { $0.id == work.account.id }
            let rejoined = member != nil && member?.join != work.account.join
            try work.learn(next.mergeRows("devices"), rejoined: rejoined)
            try work.learn(removed.mergeRows("devices"), rejoined: rejoined, removed: true)
            if let at = work.removedAt, at != SyncMerge.earliest,
               let index = gone.firstIndex(where: { $0.mergeText("id") == work.account.id && $0.departureTime == at }) {
                // A peer may have approved a new player before learning of
                // this removal. Active grants have no join ID, so never
                // disconnect them once a replacement membership exists.
                if member == nil, try SyncStore.recordAppRevocations(work.account, in: &next, at: at) {
                    changed = true
                }
                let pending = try SyncStore.departingApps(work.account, in: next)
                var grants = work.grants ?? [:]
                for (kid, issued) in pending where member == nil || grants[kid] != nil || issued <= at {
                    grants[kid] = issued
                }
                work.grants = grants
                let covered = work.peerCoverage(in: next)
                let appsPending = grants.keys.contains { pending[$0] != nil }
                if appsPending {
                    work.sharedDone = nil
                    work.confirmedAt = nil
                }
                if let receipt = gone[index]["server_signout_at"] as? String {
                    if appsPending || (work.confirmedAt == nil && !covered) {
                        work.supersededReceipt = max(receipt, work.supersededReceipt ?? "")
                        gone[index]["server_signout_at"] = nil
                        changed = true
                    } else if work.canObserve {
                        departures?[id] = nil
                        continue
                    }
                }
            }
            if work.epoch == nil {
                work.detached = true
                work.manual = true
            }
            departures?[id] = work
        }
        if changed {
            var updated = next.mergeMap("removed")
            updated["accounts"] = gone
            next["removed"] = updated
        }
        return changed
    }
}

// A session epoch owns its rotating refresh token. Share the entire pass
// through the final save so concurrent callers cannot reuse a consumed
// credential or overwrite a successful rotation with a stale refusal.
@MainActor
enum SyncDepartureFlights {
    private struct Key: Hashable {
        let store: ObjectIdentifier
        let scope: String
    }

    private static var running = [Key: (id: UUID, task: Task<Void, Error>)]()

    static func run(store: SyncStore, scope: String,
                    operation: @escaping @MainActor () async throws -> Void) async throws {
        let key = Key(store: ObjectIdentifier(store), scope: scope)
        if let flight = running[key] { return try await flight.task.value }
        let id = UUID()
        let task = Task { @MainActor in
            defer { if running[key]?.id == id { running[key] = nil } }
            try await operation()
        }
        running[key] = (id, task)
        try await task.value
    }
}

extension SyncStore {
    static func recordRemoval(_ account: SyncAccount, in list: inout SyncJSON, at timestamp: String = SyncPlatform.now) throws {
        let time = max(timestamp, account.join)
        try recordAppRevocations(account, in: &list, at: time)
        var servers = try list.syncObjects("servers")
        guard let index = servers.firstIndex(where: { $0["server_id"] as? String == account.server }),
              var removed = list["removed"] as? SyncJSON else { throw SyncFailure.changed }
        var accounts = try servers[index].syncObjects("accounts")
        guard let j = accounts.firstIndex(where: {
            $0["account_id"] as? String == account.account && ($0["added_at"] as? String ?? SyncMerge.earliest) == account.join
        }) else { throw SyncFailure.changed }
        let old = accounts.remove(at: j)
        servers[index]["accounts"] = accounts
        list["servers"] = servers
        var records = try removed.syncObjects("accounts")
        let i = records.firstIndex { $0["id"] as? String == account.id } ?? records.count
        if i == records.count { records.append(["id": account.id]) }
        if records[i].mergeText("at") < time {
            records[i]["server_signout_at"] = nil
            records[i]["departure_at"] = nil
        }
        records[i]["at"] = max(time, records[i].mergeText("at"))
        var ids = Set(records[i]["person_key_ids"] as? [String] ?? [])
        ids.formUnion(old["retired_person_key_ids"] as? [String] ?? [])
        if let commitment = try? old.syncBytes("person_public_key", SyncCrypto.commitmentLength) {
            ids.insert(SyncCrypto.kid(commitment))
        }
        if !ids.isEmpty { records[i]["person_key_ids"] = ids.sorted() }
        try SyncDeparture.queueNotices(for: account, at: time, mark: &records[i],
                                       tvs: list.mergeRows("devices").compactMap(SyncPairedTV.init))
        removed["accounts"] = records
        list["removed"] = removed
    }

    func removeFromSync(_ account: SyncAccount) async throws {
        try await removeFromSync([account], server: nil)
    }

    func removeFromSync(_ targets: [SyncAccount], server: String?) async throws {
        try await edit(revoking: true, offline: true) { list, _ in
            let row = list.mergeRows("servers").first { $0.mergeText("server_id") == server }
            let time = max(SyncPlatform.now, row?.mergeText("added_at") ?? "", targets.map(\.join).max() ?? "")
            for account in targets { try Self.recordRemoval(account, in: &list, at: time) }
            if let server {
                var rows = try list.syncObjects("servers")
                guard let i = rows.firstIndex(where: { $0["server_id"] as? String == server }),
                      try rows[i].syncObjects("accounts").isEmpty, var removed = list["removed"] as? SyncJSON
                else { throw SyncFailure.changed }
                rows.remove(at: i)
                var accountMarks = try removed.syncObjects("accounts")
                for index in accountMarks.indices where accountMarks[index].mergeText("id").hasPrefix(server + "/")
                    && accountMarks[index].mergeText("at") < time {
                    accountMarks[index].liftServerCutoff(to: time)
                }
                removed["accounts"] = accountMarks
                var records = try removed.syncObjects("servers").filter { $0["id"] as? String != server }
                records.append(["id": server, "at": time])
                removed["servers"] = records
                list["removed"] = removed
                list["servers"] = rows
            }
            return [:]
        }
        try await settleDepartures()
        if !hasUnpublishedChanges { try await deliverTVUpdates() }
    }

    /// A PIN prompt belongs to one departure, including its original join
    /// and session. Never forward the PIN to another login for this account.
    func departureRequiringPIN(_ account: SyncAccount) -> String? {
        departurePINRequired.sorted().first { vault?.departures?[$0]?.account.id == account.id }
    }

    func retryDeparture(scope: String, pin: String) async throws {
        guard !pin.isEmpty, departurePINRequired.contains(scope),
              let original = vault?.departures?[scope] else { throw SyncFailure.changed }
        try Task.checkCancellation()
        try await SyncDepartureFlights.run(store: self, scope: scope) {
            guard var work = self.vault?.departures?[scope], work.sameWork(as: original),
                  self.departurePINRequired.contains(scope) else { throw SyncFailure.changed }
            try await self.settle(&work, scope: scope, pin: pin)
        }
        departurePINRequired.remove(scope)
    }

    var pendingSignOuts: [SyncAccount] {
        var seen = Set<String>()
        return (vault?.departures ?? [:]).values.map(\.account).filter { seen.insert($0.id).inserted }
    }

    func needsServerCleanup(_ account: SyncAccount) -> Bool {
        vault?.departures?.values.contains { $0.account.id == account.id && $0.manual == true } == true
    }

    private func remember(_ departure: SyncDeparture?, scope: String) throws {
        guard var state = vault else { throw SyncFailure.storage }
        if let departure {
            guard state.departures?[scope]?.sameWork(as: departure) == true else { throw SyncFailure.changed }
        }
        state.departures?[scope] = departure
        try save(state)
    }

    private func detach(_ work: inout SyncDeparture, scope: String) async throws {
        guard work.detached != true, let epoch = work.epoch else { return }
        let local = try AccountStore.shared.accounts().first {
            $0.epoch == epoch && $0.serverUserId == work.account.account && work.account.contains($0.origin)
        }
        if let local {
            work.captureCredentials(local)
            try remember(work, scope: scope)
            let event = try await TokenStore.shared.detachForSync(local)
            AccountDirectory.shared.reload()
            if let event, await TokenStore.shared.shouldConsumeSessionExpiryEvent(event) {
                NotificationCenter.default.post(name: .siloSessionExpired, object: event)
            }
        }
        work.detached = true
        try remember(work, scope: scope)
    }

    func detachDepartures() async throws {
        for (scope, value) in vault?.departures ?? [:] where value.detached != true {
            var work = value
            try await detach(&work, scope: scope)
        }
    }

    private func revokeKeys(_ keys: Set<String>, server: SyncTransport, headers: [String: String],
                            authority: SyncPairingAuthority? = nil) async throws {
        guard !keys.isEmpty else { return }
        try authority?.validate(vault)
        let result = try await server.request("GET", "/api/v2/auth/keys", headers: headers)
        try authority?.validate(vault)
        for entry in try result.syncObjects("devices") where entry.mergeText("kind") == "device"
            && keys.contains(entry.mergeText("kid")) && ["pending", "active"].contains(entry.mergeText("status")) {
            let id = try entry.syncString("id")
            guard UUID(uuidString: id) != nil else { throw SyncFailure.malformed }
            do { try await server.request("DELETE", "/api/v2/auth/keys/devices/" + id, headers: headers) }
            catch SyncFailure.server(404) {}
            try authority?.validate(vault)
        }
    }

    /// Preserve the credential until each independent server action finishes.
    /// A later rejoin is never an authority for this older join.
    private func settle(_ work: inout SyncDeparture, scope: String, pin: String = "") async throws {
        try await detach(&work, scope: scope)
        if work.confirmedAt != nil {
            try await confirmDeparture(work, scope: scope)
            return
        }
        // An older detached session with neither its original URL nor a pin
        // can never authenticate a route. Preserve the cleanup references for
        // manual recovery without claiming a successful server logout.
        if work.credentialOrigin == nil, work.account.pin == nil, work.access != nil || work.refresh != nil {
            guard var current = vault?.departures?[scope], current.sameWork(as: work),
                  current.credentialOrigin == nil, current.account.pin == nil,
                  current.access == work.access, current.refresh == work.refresh else { throw SyncFailure.changed }
            current.manual = true
            current.access = nil
            current.refresh = nil
            try remember(current, scope: scope)
            return
        }
        guard work.access != nil else {
            // An observing phone may have an independent login. Only use
            // it to check this old membership's precise references. Never
            // detach that login or borrow the authority of a later join.
            if try vault?.permitsObserver(work) == true,
               try AccountStore.shared.accounts().contains(where: { $0.isSignedIn && $0.epoch != work.epoch &&
                   $0.serverUserId == work.account.account && work.account.contains($0.origin) }) {
                let (server, headers) = try await removalSession(work.account, excluding: work.epoch)
                guard try vault?.permitsObserver(work) == true else { throw SyncFailure.changed }
                // Owed passkey retirements come before any key is revoked.
                guard try await retireDeparting(work.account, server: server, session: headers, pin: pin) else { return }
                guard let state = vault, try state.permitsObserver(work) else { throw SyncFailure.changed }
                let authority = try SyncPairingAuthority(state: state, account: work.account, headers: headers, departure: work)
                try authority.validate(state)
                if !work.bindings.isEmpty || work.legacyIDs != nil {
                    guard try await endPairing(server: server, headers: headers, bindings: work.bindings,
                                               legacy: work.legacyIDs, authority: authority) else { return }
                }
                try await revokeKeys(work.keys, server: server, headers: headers, authority: authority)
                let settled = try await settleDepartingApps(work) { method, path in
                    try authority.validate(self.vault)
                    let result = try await server.request(method, path, headers: headers)
                    try authority.validate(self.vault)
                    return result
                }
                guard settled, try vault?.permitsObserver(work) == true else { return }
                work.confirmedAt = try SyncDeviceWork.stamp(after: work.supersededReceipt)
                work.manual = nil
                try remember(work, scope: scope)
                try await confirmDeparture(work, scope: scope)
                return
            }
            if work.manual != true {
                work.manual = true
                try remember(work, scope: scope)
            }
            return
        }
        guard vault?.publication == nil else { return }
        // Older detached jobs lack the original login URL. Only the deployment
        // pin can authenticate a destination for those credentials.
        let server = try await work.account.connect(key: true, preferred: work.credentialOrigin,
                                                   credentialOrigin: work.credentialOrigin, requirePin: work.credentialOrigin == nil)
        guard let current = vault?.departures?[scope], current.sameWork(as: work),
              current.credentialOrigin == work.credentialOrigin,
              current.refresh == work.refresh, current.access == work.access else { throw SyncFailure.changed }
        if let token = work.access, MediaAccessTokenExpiry.isExpired(token, now: Date()), let refresh = work.refresh {
            do {
                let pair = try await server.request("POST", "/api/v2/auth/refresh", body: ["refresh_token": refresh])
                // A merge can add work during renewal. Save the rotated
                // credentials on the latest job, then retry its new scope.
                guard var latest = vault?.departures?[scope], latest.refresh == refresh,
                      latest.access == token else { throw SyncFailure.changed }
                latest.access = try pair.syncString("access_token")
                latest.refresh = try pair.syncString("refresh_token")
                try remember(latest, scope: scope)
                guard latest.sameWork(as: work), vault?.publication == nil else { throw SyncFailure.changed }
                work = latest
            } catch SyncFailure.server(401) {
                guard var latest = vault?.departures?[scope], latest.refresh == refresh,
                      latest.access == token else { throw SyncFailure.changed }
                latest.manual = true
                latest.access = nil
                latest.refresh = nil
                try remember(latest, scope: scope)
                return
            }
        }
        guard let bearer = work.access else { return }
        let headers = ["Authorization": "Bearer " + bearer]
        // Passkey approval tags owed on this membership are retired first:
        // revoking this device's key, or signing out, ends the session that
        // is the only authority for them. Until then the job waits.
        guard try await retireDeparting(work.account, server: server, session: headers, pin: pin) else { return }
        // The suspended retirement can overlap a refresh or another pending
        // withdrawal. Use the current flags and never revoke on a stale session.
        guard let current = vault?.departures?[scope], current.sameWork(as: work),
              current.access == bearer, current.refresh == work.refresh,
              vault?.passkeyRetirements?.contains(where: { $0.covers(work.account) }) != true
        else { throw SyncFailure.changed }
        work = current
        if work.sharedDone != true {
            do {
                if !work.bindings.isEmpty || work.legacyIDs != nil {
                    guard let state = vault else { throw SyncFailure.changed }
                    let authority = try SyncPairingAuthority(state: state, account: work.account, headers: headers, departure: work)
                    let confirmed = try await endPairing(server: server, headers: headers, bindings: work.bindings,
                                                          legacy: work.legacyIDs, authority: authority)
                    if !confirmed { work.manual = true }
                }
                try await revokeKeys(work.keys.subtracting([work.own]), server: server, headers: headers)
                guard try await settleDepartingApps(work, server: server, headers: headers) else { return }
                work.sharedDone = true
            } catch SyncFailure.server(let code) where code == 403 || code == 401 {
                work.manual = true
            }
            try remember(work, scope: scope)
        }
        if work.keyDone != true && !work.own.isEmpty {
            do {
                try await revokeKeys([work.own], server: server, headers: headers)
                work.keyDone = true
            } catch SyncFailure.server(let code) where code == 403 || code == 401 {
                work.manual = true
            }
            try remember(work, scope: scope)
        }
        // A refusal to revoke is independent of signing out this session.
        guard vault?.passkeyRetirements?.contains(where: { $0.covers(work.account) }) != true
        else { throw SyncFailure.changed }
        do { try await server.request("POST", "/api/v2/auth/logout", headers: headers) }
        catch SyncFailure.server(401) {
            if MediaAccessTokenExpiry.isExpired(bearer, now: Date()) { return }
        }
        catch SyncFailure.server(403) {
            work.manual = true
            try remember(work, scope: scope)
            return
        }
        guard var latest = vault else { throw SyncFailure.storage }
        work = try latest.recordLogout(work)
        try save(latest)
        if work.confirmedAt != nil { try await confirmDeparture(work, scope: scope) }
    }

    private func confirmDeparture(_ work: SyncDeparture, scope: String) async throws {
        if let at = work.removedAt, at != SyncMerge.earliest, let confirmed = work.confirmedAt,
           let list = try vault?.list,
           list.mergeMap("removed").mergeRows("accounts").contains(where: {
               $0.mergeText("id") == work.account.id && $0.departureTime == at && $0["server_signout_at"] == nil
           }) {
            // A conflict may expose further obligations. Recheck them
            // before every conditional attempt to publish completion.
            try await edit(revoking: true) { list, state in
                guard state.departures?[scope]?.sameWork(as: work) == true,
                      state.departures?[scope]?.confirmedAt == confirmed,
                      try work.pendingApps(in: list).isEmpty else { throw SyncFailure.changed }
                var removed = list.mergeMap("removed")
                var accounts = removed.mergeRows("accounts")
                guard let i = accounts.firstIndex(where: {
                    $0.mergeText("id") == work.account.id && $0.departureTime == at
                }) else { throw SyncFailure.changed }
                accounts[i]["server_signout_at"] = confirmed
                removed["accounts"] = accounts
                list["removed"] = removed
                return [:]
            }
        }
        if vault?.departures?[scope]?.sameWork(as: work) == true {
            try remember(nil, scope: scope)
        }
    }

    func settleDepartures() async throws {
        var storageFailed = false
        for scope in (vault?.departures ?? [:]).keys {
            try Task.checkCancellation()
            do {
                try await SyncDepartureFlights.run(store: self, scope: scope) {
                    guard var work = self.vault?.departures?[scope] else { return }
                    try await self.settle(&work, scope: scope)
                }
                departurePINRequired.remove(scope)
            }
            catch is CancellationError { throw CancellationError() }
            catch SyncFailure.storage { storageFailed = true }
            catch SyncFailure.profilePINRequired {
                // The departure keeps its session and waits for the person's PIN.
                departurePINRequired.insert(scope)
            }
            catch { continue } // Retry pending work without blocking independent departures.
        }
        if storageFailed { throw SyncFailure.storage }
    }
}
#endif

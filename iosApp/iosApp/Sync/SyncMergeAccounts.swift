import Foundation

extension SyncMerge {
    static func personID(_ row: Row) -> String? {
        guard let commitment = try? row.syncBytes("person_public_key", SyncCrypto.commitmentLength) else { return nil }
        return SyncCrypto.kid(commitment)
    }

    static func personIDs(_ row: Row) -> [String] {
        row.mergeStrings("retired_person_key_ids") + [personID(row)].compactMap { $0 }
    }

    static func prune(_ row: Row, after at: String, keeping: [String]) -> Row {
        guard !at.isEmpty else { return row }
        func later(_ key: String) -> Bool {
            if row["account_id"] != nil && choiceFields.contains(key) { return row.stamp("uses_profiles") > at }
            return row.stamp(key == "person_public_key" ? "person_key" : key) > at
        }
        var result = row.filter { keeping.contains($0.key) || $0.key == "added_at" || later($0.key) }
        result.putMarks("changed", row.mergeMap("changed").filter { later($0.key) })
        for field in ["retired_clear", "retired_reopened"] where row[field] is Row {
            result.putMarks(field, row.mergeMap(field).filter { ($0.value as? String ?? "") > at })
        }
        if row["settings"] is Row {
            result["settings"] = row.mergeMap("settings").filter { later("settings." + $0.key) }
        }
        return result
    }

    private static func joinRank(_ account: Row) -> String {
        account.mergeText("server_joined_at") + " " + account.mergeText("added_at")
    }

    private static func account(_ a: Row, _ b: Row) -> Row {
        if joinRank(a) != joinRank(b) {
            let (current, old) = joinRank(a) > joinRank(b) ? (a, b) : (b, a)
            var result = current
            let ids = unique(current.mergeStrings("retired_person_key_ids") + personIDs(old))
            if !ids.isEmpty { result["retired_person_key_ids"] = ids }
            return result
        }
        var result = fields(a, b)
        // A newer consent decision replaces the whole selection and matching plan.
        // On a tie an explicit refusal takes precedence.
        func rank(_ row: Row) -> String {
            let consent = row["uses_profiles"] as? Bool
            return row.stamp("uses_profiles") + " " + (consent == false ? "2" : consent == true ? "1" : "0")
        }
        let choice: Row
        if rank(a) == rank(b) {
            choice = higher(a.filter { choiceFields.contains($0.key) }, b.filter { choiceFields.contains($0.key) })
        } else {
            choice = rank(a) > rank(b) ? a : b
        }
        for key in choiceFields { result[key] = choice[key] }
        result["account_created_at"] = [a, b].compactMap { $0["account_created_at"] as? String }.min()
        for key in ["retired_clear", "retired_reopened"] {
            result.putMarks(key, marks(a.mergeMap(key), b.mergeMap(key)))
        }
        result.unionField("retired_person_key_ids", a, b)
        func keyRank(_ row: Row) -> String {
            [row.stamp("person_key"), row.mergeText("person_public_key"), row.stamp("person_public_key")].joined(separator: " ")
        }
        let pairs = [a, b].filter { $0["person_key"] != nil }
        if let winner = pairs.max(by: { before(keyRank($0), keyRank($1)) }) {
            var changed = result.mergeMap("changed")
            for field in ["person_key", "person_public_key"] {
                result[field] = winner[field]
                changed[field] = winner.mergeMap("changed")[field]
            }
            result.putMarks("changed", changed)
            for id in pairs.compactMap(personID) where id != personID(winner) {
                result["retired_person_key_ids"] = unique(result.mergeStrings("retired_person_key_ids") + [id])
            }
        }
        return result
    }

    private static func address(_ a: Row, _ b: Row) -> Row {
        let x = a.mergeText("server_joined_at"), y = b.mergeText("server_joined_at")
        if x != y { return x > y ? a : b }
        let left = a.filter { !["pinned", "source"].contains($0.key) }
        let right = b.filter { !["pinned", "source"].contains($0.key) }
        let first = a.mergeText("seen_at"), second = b.mergeText("seen_at")
        var out = first == second ? higher(left, right) : (first > second ? left : right)
        let sources = [a.mergeText("source"), b.mergeText("source")]
        out["source"] = ["reached", "reported"].first(where: sources.contains)
        if a["pinned"] as? Bool == true || b["pinned"] as? Bool == true { out["pinned"] = true }
        return out
    }

    private static func server(_ a: Row, _ b: Row) throws -> Row {
        let first = a.mergeText("added_at"), second = b.mergeText("added_at")
        var out: Row
        let pin = a["tls_pin"] as? String
        let other = b["tls_pin"] as? String
        if first == second {
            out = fields(a, b, skipping: ["accounts", "addresses"])
            if pin == nil || other == nil { out["tls_pin"] = pin ?? other }
        } else {
            let (latest, earlier) = first > second ? (a, b) : (b, a)
            let current = Set(latest.mergeRows("accounts").map { $0.mergeText("account_id") })
            // Even an empty newer join carries its own TLS identity. It cannot
            // inherit memberships from a differently pinned server.
            if pin != nil, other != nil, pin != other,
               earlier.mergeRows("accounts").contains(where: { !current.contains($0.mergeText("account_id")) }) {
                throw SyncFailure.identity
            }
            out = latest
        }
        if first == second || (pin != nil && pin == other) {
            out["addresses"] = entries(a.mergeRows("addresses") + b.mergeRows("addresses"),
                                       by: { $0.mergeText("url") }, merging: address)
        }
        out["accounts"] = entries(a.mergeRows("accounts") + b.mergeRows("accounts"),
                                  by: { $0.mergeText("account_id") }, merging: account)
        return out
    }

    static func servers(_ a: Row, _ b: Row, removed: inout Row) throws -> [Row] {
        var serverTimes = [String: String]()
        for row in removed.mergeRows("servers") { serverTimes[row.mergeText("id")] = row.mergeText("at") }
        var records = [String: Row]()
        for row in removed.mergeRows("accounts") {
            let id = row.mergeText("id")
            let serverID = String(id.prefix { $0 != "/" })
            if let at = serverTimes[serverID], at > row.mergeText("at") {
                records[id] = removal(row, ["id": id, "at": at, "departure_at": row.departureTime], "accounts")
            } else {
                records[id] = row
            }
        }

        // A record at the earliest list time carries retired keys across joins.
        // It does not remove the account.
        func cutoff(_ id: String, _ serverAt: String) -> String {
            let at = records[id]?.mergeText("at") ?? ""
            return at == earliest ? serverAt : max(serverAt, at)
        }
        func retire(_ id: String, _ account: Row, at: String) {
            let ids = unique(personIDs(account))
            guard !ids.isEmpty else { return }
            // A stale copy contributes keys only. Giving it the server removal's
            // timestamp would let a synthetic record win a tie against the
            // actual record and discard unknown fields.
            var bare: Row = ["id": id, "at": earliest, "person_key_ids": ids]
            if let previous = records[id] {
                records[id] = removal(previous, bare, "accounts")
            } else {
                bare.liftServerCutoff(to: at)
                records[id] = bare
            }
        }
        var candidates = [Row]()
        var previous = [String: Row]()
        for var row in a.mergeRows("servers") + b.mergeRows("servers") {
            let sid = row.mergeText("server_id")
            let at = serverTimes[sid] ?? ""
            let joined = row["added_at"] as? String ?? earliest
            let live = at.isEmpty || row.mergeText("added_at") > at
            var accounts = [Row]()
            for var item in row.mergeRows("accounts") {
                let id = sid + "/" + item.mergeText("account_id")
                if item["server_joined_at"] == nil { item["server_joined_at"] = joined }
                if live {
                    if let old = previous[id], joinRank(old) != joinRank(item) {
                        retire(id, joinRank(old) < joinRank(item) ? old : item, at: at)
                    }
                    previous[id] = item
                }
                let barrier = cutoff(id, at)
                if live && item.mergeText("server_joined_at") > at &&
                    (barrier.isEmpty || item.mergeText("added_at") > barrier) {
                    accounts.append(item)
                } else {
                    retire(id, item, at: at)
                }
            }
            guard live else { continue }
            row["accounts"] = accounts
            row["addresses"] = row.mergeRows("addresses").map { address -> Row in
                var entry = address
                if entry["server_joined_at"] == nil { entry["server_joined_at"] = joined }
                return entry
            }
            candidates.append(row)
        }
        let merged = try entries(candidates, by: { $0.mergeText("server_id") }, merging: server)
        let result = merged.map { row -> Row in
            let sid = row.mergeText("server_id")
            let at = serverTimes[sid] ?? ""
            let joined = row["added_at"] as? String ?? earliest
            var out = prune(row, after: at, keeping: ["server_id", "addresses", "accounts"])
            out["addresses"] = row.mergeRows("addresses").compactMap { address -> Row? in
                guard at.isEmpty || (address.mergeText("seen_at") > at && address.mergeText("server_joined_at") > at) else { return nil }
                var item = address
                if item.mergeText("server_joined_at") == joined { item["server_joined_at"] = nil }
                return item
            }
            out["accounts"] = row.mergeRows("accounts").map { account -> Row in
                let id = sid + "/" + account.mergeText("account_id")
                var item = prune(account, after: cutoff(id, at),
                                 keeping: ["account_id", "account_created_at", "server_joined_at", "retired_person_key_ids"])
                if item.mergeText("server_joined_at") == joined { item["server_joined_at"] = nil }
                var retired = records[id]?.mergeStrings("person_key_ids") ?? []
                if item["person_public_key"] == nil, let kid = personID(account) { retired.append(kid) }
                retired = unique(retired + item.mergeStrings("retired_person_key_ids"))
                if !retired.isEmpty {
                    item["retired_person_key_ids"] = retired
                    if records[id] != nil { records[id]?["person_key_ids"] = retired }
                }
                return item
            }
            return out
        }
        removed["accounts"] = Array(records.values)
        return result
    }
}

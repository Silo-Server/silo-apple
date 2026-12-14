import Foundation

extension Dictionary where Key == String, Value == Any {
    /// A server cutoff may move forward without a new membership leaving.
    var departureTime: String { self["departure_at"] as? String ?? mergeText("at") }

    mutating func liftServerCutoff(to time: String) {
        guard mergeText("at") < time else { return }
        self["departure_at"] = departureTime
        self["at"] = time
    }
}

extension SyncMerge {
    static func keyID(_ row: Row) -> String {
        ["server_id", "account_id", "kid"].map { row.mergeText($0) }.joined(separator: "/")
    }

    static func intentID(_ row: Row, _ field: String) -> String {
        let keys = field == "tv_notices" ? ["tv_id", "inbox_id", "server_id", "account_id", "join_id"]
                                        : ["id", "server_id", "account_id"]
        return canonical(keys.map { row.mergeText($0) })
    }

    static func prepare(_ list: Row) -> Row {
        var out = list
        var removed = list.mergeMap("removed")
        // A settled mark has meaning only if its own copy names the key or server.
        // Discard stray marks before another copy can supply the missing reference.
        removed["devices"] = timeDebts(list, removed.mergeRows("devices").map { record -> Row in
            var row = record
            let servers = Set(row.mergeStrings("servers"))
            var held = servers.union(row.mergeStrings("reader_token_hashes"))
            for key in row.mergeRows("keys") { held.insert(key.mergeText("kid")) }
            for ref in row.mergeRows("tv_bindings") where servers.contains(ref.mergeText("server_id")) {
                held.insert(ref.mergeText("server_id") + "/binding/" + ref.mergeText("binding"))
            }
            let ids = Set(row.mergeStrings("tv_device_ids"))
            for field in ["settled", "reopened"] {
                row.putMarks(field, row.mergeMap(field).filter { id, _ in
                    if held.contains(id) { return true }
                    return servers.contains { server in
                        id.hasPrefix(server + "/") && ids.contains(String(id.dropFirst(server.count + 1)))
                    }
                })
            }
            return row
        })
        out["removed"] = removed
        out["servers"] = list.mergeRows("servers").map { server -> Row in
            var row = server
            row["accounts"] = server.mergeRows("accounts").map { account -> Row in
                var entry = account
                let held = Set(account.mergeStrings("retired_person_key_ids"))
                for field in ["retired_clear", "retired_reopened"] {
                    entry.putMarks(field, account.mergeMap(field).filter { held.contains($0.key) })
                }
                return entry
            }
            return row
        }
        return out
    }

    static func timeDebts(_ list: Row, _ records: [Row]) -> [Row] {
        guard !records.isEmpty else { return [] }
        let accounts = list.mergeRows("servers").flatMap { $0.mergeRows("accounts") }
        return records.map { record in
            let owed = accounts.filter { $0.stamp("person_key") <= record.mergeText("at") }.compactMap(personID)
            var out = record
            if !owed.isEmpty { out["person_key_ids"] = unique(record.mergeStrings("person_key_ids") + owed) }
            return out
        }
    }

    private static let deviceSets = ["servers", "tv_device_ids", "reader_token_hashes", "person_key_ids"]
    private static let deviceLabels = ["name", "platform", "display_kind", "changed"]
    private static let deviceCombined = deviceSets + deviceLabels + ["keys", "kind", "tv_bindings", "settled", "reopened"]

    private static func deviceRecord(_ a: Row, _ b: Row, entry: Bool) -> Row {
        var out = a
        for field in deviceSets { out.unionField(field, a, b) }
        for field in ["keys", "tv_bindings"] where a[field] != nil || b[field] != nil {
            out[field] = entries(a.mergeRows(field) + b.mergeRows(field), by: {
                field == "keys" ? keyID($0) : $0.mergeText("binding")
            }, merging: higher)
        }
        for field in ["settled", "reopened"] {
            out.putMarks(field, marks(a.mergeMap(field), b.mergeMap(field)))
        }
        let heldList = !out.mergeRows("keys").isEmpty || b["token_hash"] != nil || b["wrap_key"] != nil ||
            a["token_hash"] != nil || a["wrap_key"] != nil
        if out.mergeText("kind") == "tv", heldList || (!entry && b.mergeText("kind") != "tv") {
            out["kind"] = nil
        }
        let labels = fields(a.filter { deviceLabels.contains($0.key) }, b.filter { deviceLabels.contains($0.key) })
        for field in deviceLabels { out[field] = labels[field] }
        if a.mergeText("display_kind") == "tv" || b.mergeText("display_kind") == "tv" { out["display_kind"] = "tv" }
        return out
    }

    static func removal(_ a: Row, _ b: Row, _ kind: String) -> Row {
        let x = a.mergeText("at"), y = b.mergeText("at")
        let devices = kind == "devices"
        let excluded: [String]
        switch kind {
        case "devices": excluded = deviceCombined
        case "accounts": excluded = ["person_key_ids", "tv_notices", "server_signout_at", "departure_at"]
        case "apps": excluded = ["revocations"]
        default: excluded = []
        }
        let left = canonical(a.filter { !excluded.contains($0.key) })
        let right = canonical(b.filter { !excluded.contains($0.key) })
        let first = x == y ? !before(left, right) : (devices ? x < y : x > y)
        var out = first ? a : b
        if devices {
            out = deviceRecord(out, first ? b : a, entry: false)
            if left.utf8.elementsEqual(right.utf8), a.mergeText("kind") != b.mergeText("kind") { out["kind"] = nil }
        }
        if kind == "accounts" {
            out.unionField("person_key_ids", a, b)
            let departure = max(a.departureTime, b.departureTime)
            out["departure_at"] = departure < out.mergeText("at") ? departure : nil
            out["server_signout_at"] = [a, b].filter { $0.departureTime == departure && departure != earliest }
                .compactMap { $0["server_signout_at"] as? String }.max()
        }
        if kind == "accounts" || kind == "apps" {
            let field = kind == "accounts" ? "tv_notices" : "revocations"
            if a[field] != nil || b[field] != nil {
                let times = kind == "apps" ? ["settled_at", "reopened_at"] : ["settled_at"]
                out[field] = entries(a.mergeRows(field) + b.mergeRows(field), by: { intentID($0, field) }) { i, j in
                    let omit = times + (kind == "accounts" ? ["issued_at", "delivered_position"] : ["issued_at"])
                    var row = higher(i.filter { !omit.contains($0.key) }, j.filter { !omit.contains($0.key) })
                    if kind == "accounts" {
                        row["delivered_position"] = [i, j].compactMap { $0["delivered_position"] as? Int }.min()
                    }
                    row["issued_at"] = min(i.mergeText("issued_at"), j.mergeText("issued_at"))
                    for key in times { row[key] = [i, j].compactMap { $0[key] as? String }.max() }
                    return row
                }
            }
        }
        return out
    }

    private static func removalPart(_ device: Row) -> Row {
        var part = device.filter { ["kind", "token_hash", "wrap_key", "tv_device_ids", "tv_bindings"].contains($0.key) }
        var changed = Row()
        for key in ["name", "platform", "kind"] where device[key] != nil {
            let field = key == "kind" ? "display_kind" : key
            part[field] = device[key]
            changed[field] = device.mergeMap("changed")[key]
        }
        part.putMarks("changed", changed)
        let past = device.mergeRows("past_keys")
        let keys = (device.mergeRows("keys") + past).map { row in
            row.filter { ["server_id", "account_id", "kid"].contains($0.key) }
        }
        if !keys.isEmpty { part["keys"] = entries(keys, by: keyID, merging: higher) }
        for field in ["settled", "reopened"] {
            var values = Row()
            for key in past {
                if let at = key[field + "_at"] as? String {
                    let kid = key.mergeText("kid")
                    values[kid] = max(values.mergeText(kid), at)
                }
            }
            part.putMarks(field, values)
        }
        let hashes = readerHashes(device)
        if !hashes.isEmpty { part["reader_token_hashes"] = hashes }
        return part
    }

    static func removals(_ a: Row, _ b: Row) -> Row {
        let x = a.mergeMap("removed"), y = b.mergeMap("removed")
        var out = fields(x, y, stamped: false, skipping: kinds)
        for kind in kinds {
            out[kind] = entries(x.mergeRows(kind) + y.mergeRows(kind), by: { $0.mergeText("id") }) {
                removal($0, $1, kind)
            }
        }
        var devices = out.mergeRows("devices")
        let indices = Dictionary(uniqueKeysWithValues: devices.indices.map { (devices[$0].mergeText("id"), $0) })
        for side in [a, b] {
            let servers = side.mergeRows("servers")
            let ids = servers.map { $0.mergeText("server_id") } + side.mergeMap("removed").mergeRows("servers").map { $0.mergeText("id") }
            let people = servers.flatMap { $0.mergeRows("accounts") }.flatMap(personIDs)
            for device in side.mergeRows("devices") {
                guard let index = indices[device.mergeText("id")] else { continue }
                var part = removalPart(device)
                if device.mergeText("kind") == "tv" { part["servers"] = unique(ids + device.mergeStrings("servers")) }
                if !people.isEmpty { part["person_key_ids"] = people }
                devices[index] = deviceRecord(devices[index], part, entry: true)
            }
        }
        out["devices"] = devices
        var openers = Dictionary(uniqueKeysWithValues: out.mergeRows("openers").map { ($0.mergeText("id"), $0) })
        for (id, copies) in Dictionary(grouping: a.mergeRows("openers") + b.mergeRows("openers"), by: openerID) {
            let owners = Set(copies.map { $0.mergeText("device") })
            let deviceAt = owners.compactMap { indices[$0] }.map { devices[$0].mergeText("at") }.max()
            let revoked = id.hasPrefix("app-key/") && (deviceAt != nil || owners.count > 1)
            guard revoked || openers[id] != nil else { continue }
            let at = copies.compactMap { $0["added_at"] as? String }.max() ?? deviceAt ?? ""
            if at > (openers[id]?.mergeText("at") ?? "") { openers[id] = ["id": id, "at": at] }
        }
        out["openers"] = Array(openers.values)
        return out
    }

    private static func readerHashes(_ row: Row) -> [String] {
        let hash = row.mergeMap("inbox")["reader_token_hash"] as? String
        return row.mergeStrings("past_reader_token_hashes") + [hash].compactMap { $0 }
    }

    static func device(_ a: Row, _ b: Row) -> Row {
        var out = fields(a, b, skipping: ["keys", "past_keys", "past_reader_token_hashes"])
        for key in ["servers", "tv_device_ids"] { out.unionField(key, a, b) }
        if a["tv_bindings"] != nil || b["tv_bindings"] != nil {
            out["tv_bindings"] = entries(a.mergeRows("tv_bindings") + b.mergeRows("tv_bindings"),
                                         by: { $0.mergeText("binding") }, merging: higher)
        }
        if a.mergeText("kind") == "tv" || b.mergeText("kind") == "tv" { out["kind"] = "tv" }
        if let x = a["inbox"] as? Row, let y = b["inbox"] as? Row {
            if x.mergeText("id") == y.mergeText("id") {
                var inbox = fields(x, y, stamped: false)
                for field in ["last_note", "last_entry"] {
                    let left = x[field] as? Int ?? 0, right = y[field] as? Int ?? 0
                    inbox[field] = max(left, right)
                    if field == "last_note", left != right { inbox["fingerprints"] = (left > right ? x : y)["fingerprints"] }
                }
                inbox.unionField("used_fingerprints", x, y)
                out["inbox"] = inbox
            } else {
                let left = a.stamp("inbox") + " " + x.mergeText("id")
                let right = b.stamp("inbox") + " " + y.mergeText("id")
                out["inbox"] = before(left, right) ? y : x
            }
        }
        let kept = out.mergeMap("inbox").mergeText("reader_token_hash")
        let hashes = unique(readerHashes(a) + readerHashes(b)).filter { $0 != kept }
        if !hashes.isEmpty { out["past_reader_token_hashes"] = hashes }

        let times = ["settled_at", "reopened_at"]
        let live = (a.mergeRows("keys") + b.mergeRows("keys")).map { row in row.filter { !times.contains($0.key) } }
        let past = a.mergeRows("past_keys") + b.mergeRows("past_keys")
        let dead = Set(past.map(keyID))
        let seen = entries(live + past, by: keyID) { i, j in
            let x = i.filter { !times.contains($0.key) }, y = j.filter { !times.contains($0.key) }
            let t = x.mergeText("added_at"), u = y.mergeText("added_at")
            var key = t == u ? higher(x, y) : (t < u ? x : y)
            for field in times { key[field] = [i, j].compactMap { $0[field] as? String }.max() }
            return key
        }
        let chosen = entries(seen.filter { !dead.contains(keyID($0)) }, by: {
            $0.mergeText("server_id") + "/" + $0.mergeText("account_id")
        }) { i, j in
            let rank = { (row: Row) in row.mergeText("added_at") + " " + row.mergeText("kid") }
            return before(rank(i), rank(j)) ? j : i
        }
        if a["keys"] != nil || b["keys"] != nil { out["keys"] = chosen }
        let current = Set(chosen.map(keyID))
        let retired = seen.filter { !current.contains(keyID($0)) }
        if !retired.isEmpty { out["past_keys"] = retired }
        return out
    }
}

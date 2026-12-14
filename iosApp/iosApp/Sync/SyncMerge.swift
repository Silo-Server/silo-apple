import Foundation

extension Dictionary where Key == String, Value == Any {
    func mergeText(_ key: String) -> String { self[key] as? String ?? "" }
    func mergeMap(_ key: String) -> SyncJSON { self[key] as? SyncJSON ?? [:] }
    func mergeRows(_ key: String) -> [SyncJSON] { self[key] as? [SyncJSON] ?? [] }
    func mergeStrings(_ key: String) -> [String] { self[key] as? [String] ?? [] }
    func stamp(_ key: String) -> String { mergeMap("changed").mergeText(key) }

    mutating func putMarks(_ key: String, _ marks: SyncJSON) {
        self[key] = marks.isEmpty ? nil : marks
    }

    mutating func unionField(_ field: String, _ a: SyncJSON, _ b: SyncJSON) {
        if a[field] != nil || b[field] != nil {
            self[field] = SyncMerge.unique(a.mergeStrings(field) + b.mergeStrings(field))
        }
    }
}

/// One merge for all list writers. Inputs are decrypted lists belonging to the same person.
enum SyncMerge {
    typealias Row = SyncJSON
    static let kinds = ["servers", "accounts", "profiles", "devices", "apps", "openers"]
    static let earliest = "0000-01-01T00:00:00.000Z"
    static let choiceFields = ["uses_profiles", "profile_selection", "profile_matches",
                               "profile_deletions", "profile_detach", "profile_base_version"]

    static func before(_ x: String, _ y: String) -> Bool {
        x.utf8.lexicographicallyPrecedes(y.utf8)
    }

    static func unique(_ values: [String]) -> [String] {
        Set(values).sorted(by: before)
    }

    // Foundation sorts keys with localized numeric ordering. List ties require
    // Unicode scalar order, including for keys inside an unknown object.
    static func canonical(_ value: Any?) -> String {
        guard let value else { return "" }
        if let row = value as? Row {
            let fields = row.keys.sorted(by: before).map { canonical($0) + ":" + canonical(row[$0]) }
            return "{" + fields.joined(separator: ",") + "}"
        }
        if let array = value as? [Any] {
            return "[" + array.map { canonical($0) }.joined(separator: ",") + "]"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func higher(_ a: Row, _ b: Row) -> Row {
        before(canonical(a), canonical(b)) ? b : a
    }

    static func entries(_ rows: [Row], by id: (Row) -> String,
                        merging: (Row, Row) throws -> Row) rethrows -> [Row] {
        var result = [String: Row]()
        for row in rows {
            let key = id(row)
            if let other = result[key] {
                result[key] = try merging(other, row)
            } else {
                result[key] = row
            }
        }
        return result.keys.sorted(by: before).compactMap { result[$0] }
    }

    static func marks(_ a: Row, _ b: Row) -> Row {
        a.merging(b) { max($0 as? String ?? "", $1 as? String ?? "") }
    }

    static func fields(_ a: Row, _ b: Row, stamped: Bool = true, skipping: [String] = []) -> Row {
        var result = Row()
        for key in Set(a.keys).union(b.keys) where !skipping.contains(key) {
            let x = stamped ? a.stamp(key) : ""
            let y = stamped ? b.stamp(key) : ""
            if stamped && key == "changed" {
                result.putMarks(key, marks(a.mergeMap(key), b.mergeMap(key)))
            } else if x != y {
                result[key] = x > y ? a[key] : b[key]
            } else if a[key] == nil || b[key] == nil {
                result[key] = a[key] ?? b[key]
            } else {
                result[key] = before(canonical(a[key]), canonical(b[key])) ? b[key] : a[key]
            }
        }
        return result
    }

    static func combine(local: SyncJSON, remote: SyncJSON) throws -> SyncJSON {
        guard try local.syncNumber("format") == 1, try remote.syncNumber("format") == 1 else {
            throw SyncFailure.unsupported
        }
        guard try local.syncBytes("wrap_secret", 32) == remote.syncBytes("wrap_secret", 32) else {
            throw SyncFailure.identity
        }
        let initial = try [normalize(local), normalize(remote)]
        let a = prepare(initial[0])
        let b = prepare(initial[1])
        var removed = removals(a, b)
        var out = fields(a, b, stamped: false, skipping: ["version", "profiles", "removed", "servers", "devices", "apps", "openers"])
        out["servers"] = try servers(a, b, removed: &removed)
        out["profiles"] = try profiles(a.mergeMap("profiles"), b.mergeMap("profiles"), removed)
        for kind in ["devices", "apps", "openers"] {
            let gone = Set(removed.mergeRows(kind).map { $0.mergeText("id") })
            let key = { (row: Row) in kind == "openers" ? openerID(row) : row.mergeText("id") }
            let rows = (a.mergeRows(kind) + b.mergeRows(kind)).filter { !gone.contains(key($0)) }
            out[kind] = entries(rows, by: key) { x, y in
                if kind == "devices" { return device(x, y) }
                var result = fields(x, y)
                if kind == "apps" { result.unionField("servers", x, y) }
                return result
            }
        }
        removed["devices"] = timeDebts(out, removed.mergeRows("devices"))
        out["removed"] = removed
        out["version"] = 0
        out = try normalize(out)
        out["version"] = try version(out, initial, list: true)
        return out
    }

    static func openerID(_ row: Row) -> String {
        row.mergeText("type") + "/" + row.mergeText("id")
    }

    // Settings carry original JSON text. Equivalent whitespace or property order
    // does not advance the list or profile version. Reset differs from JSON null.
    static func version(_ result: Row, _ inputs: [Row], list: Bool) throws -> Int {
        func comparable(_ row: Row) throws -> Data {
            var value = row
            value["version"] = nil
            var profiles = list ? value.mergeMap("profiles") : value
            profiles["items"] = try profiles.mergeRows("items").map { item -> Row in
                var entry = item
                if let settings = item["settings"] as? [String: String] {
                    entry["settings"] = try settings.mapValues { text -> Any in
                        if text.isEmpty { return ["reset": true] }
                        return ["value": try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)]
                    }
                }
                return entry
            }
            if list { value["profiles"] = profiles } else { value = profiles }
            return try value.syncData
        }
        let highest = try inputs.map { try $0.syncNumber("version") }.max() ?? 0
        let target = try comparable(result)
        for input in inputs where try input.syncNumber("version") == highest {
            if try comparable(input) != target {
                guard highest < 9_007_199_254_740_991 else { throw SyncFailure.tooLarge }
                return highest + 1
            }
        }
        return highest
    }
}

extension SyncMerge {
    /// Explicitly importing the person's offline accounts into their hosted list.
    /// Access grants and device identities belong to their original record.
    static func importLocal(local: SyncJSON, remote: SyncJSON) throws -> SyncJSON {
        if try local.syncBytes("wrap_secret", 32) == remote.syncBytes("wrap_secret", 32) {
            return try combine(local: local, remote: remote)
        }
        var copy = local.filter { ["version", "format", "servers", "profiles"].contains($0.key) }
        copy["wrap_secret"] = remote["wrap_secret"]
        var removed = local.mergeMap("removed").filter { ["servers", "accounts", "profiles"].contains($0.key) }
        removed["accounts"] = try removed.syncObjects("accounts").map { $0.filter { $0.key != "tv_notices" } }
        for field in ["openers", "devices", "apps"] {
            copy[field] = [Row]()
            removed[field] = [Row]()
        }
        copy["removed"] = removed
        return try combine(local: copy, remote: remote)
    }
}

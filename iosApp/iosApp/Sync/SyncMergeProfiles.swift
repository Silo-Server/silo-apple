import Foundation

extension SyncMerge {
    static func ordered(_ profiles: Row) -> [Row] {
        var byID = [String: Row]()
        for item in profiles.mergeRows("items") { byID[item.mergeText("sync_id")] = item }
        var result = [Row]()
        for id in [profiles.mergeText("main")] + profiles.mergeStrings("order") {
            if let item = byID.removeValue(forKey: id) { result.append(item) }
        }
        return result + byID.keys.sorted(by: before).compactMap { byID[$0] }
    }

    static func profiles(_ a: Row, _ b: Row, _ removed: Row) throws -> Row {
        let gone = Dictionary(uniqueKeysWithValues: removed.mergeRows("profiles").map { ($0.mergeText("id"), $0.mergeText("at")) })
        var out = fields(a, b, skipping: ["version", "items", "main"])
        let live = (a.mergeRows("items") + b.mergeRows("items")).filter { item in
            guard let time = gone[item.mergeText("sync_id")] else { return true }
            return item.mergeText("added_at") > time
        }
        let ids = Set(live.map { $0.mergeText("sync_id") })
        let candidates = [a, b].filter { ids.contains($0.mergeText("main")) }
        if let main = candidates.min(by: {
            before($0.stamp("main") + " " + $0.mergeText("main"), $1.stamp("main") + " " + $1.mergeText("main"))
        }) {
            out["main"] = main["main"]
            // The winning selection owns its stamp, including an absent one.
            // Inheriting the loser's time changes the next three-way choice.
            var changed = out.mergeMap("changed")
            changed["main"] = main.mergeMap("changed")["main"]
            out.putMarks("changed", changed)
        }
        let merged = entries(live, by: { $0.mergeText("sync_id") }) { x, y in
            let left = x.mergeText("added_at"), right = y.mergeText("added_at")
            if left != right { return left > right ? x : y }
            var row = fields(x, y, skipping: ["settings"])
            if x["settings"] != nil || y["settings"] != nil {
                let p = x.mergeMap("settings"), q = y.mergeMap("settings")
                var settings = fields(p, q, stamped: false)
                for key in Set(p.keys).intersection(q.keys) {
                    let t = x.stamp("settings." + key), u = y.stamp("settings." + key)
                    if t != u { settings[key] = t > u ? p[key] : q[key] }
                }
                row["settings"] = settings
            }
            return row
        }
        out["items"] = merged.map {
            prune($0, after: gone[$0.mergeText("sync_id")] ?? "", keeping: ["sync_id"])
        }
        out["items"] = ordered(out)
        out["version"] = try version(out, [a, b], list: false)
        return out
    }
}

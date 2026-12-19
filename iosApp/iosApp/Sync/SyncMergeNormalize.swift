import CryptoKit
import Foundation

extension SyncMerge {
    private struct Header: Decodable { let format: Int }

    /// Decode only the format until we know which fields this reader understands.
    /// A newer list may contain numbers that JSONSerialization cannot represent.
    /// JSONDecoder still checks the complete document for trailing content.
    static func decode(_ data: Data) throws -> Row {
        guard let format = try? JSONDecoder().decode(Header.self, from: data).format,
              (1...9_007_199_254_740_991).contains(format) else { throw SyncFailure.malformed }
        try checkKeys(data, depth: 32, unique: format == 1)
        guard format == 1 else { throw SyncFailure.unsupported }
        let row = try data.syncObject
        _ = try row.syncBytes("wrap_secret", 32)
        return try normalize(row)
    }

    // The input has already passed a JSON parser. Only object keys need
    // decoding again, to recognize equal names written with different escapes.
    private static func checkKeys(_ data: Data, depth: Int, unique: Bool = true) throws {
        let bytes = Array(data)
        var stack = [Set<String>]()
        var i = 0
        while i < bytes.count {
            let c = bytes[i]
            i += 1
            if c == 123 || c == 91 {
                guard stack.count < depth else { throw SyncFailure.malformed }
                stack.append([])
            } else if c == 125 || c == 93 {
                guard stack.popLast() != nil else { throw SyncFailure.malformed }
            } else if c == 34 {
                let start = i - 1
                while i < bytes.count && bytes[i] != 34 { i += bytes[i] == 92 ? 2 : 1 }
                guard i < bytes.count else { throw SyncFailure.malformed }
                i += 1
                let end = i
                while i < bytes.count && [9, 10, 13, 32].contains(bytes[i]) { i += 1 }
                if unique && i < bytes.count && bytes[i] == 58 {
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<end]))
                    guard !stack.isEmpty, stack[stack.count - 1].insert(key).inserted else { throw SyncFailure.malformed }
                }
            }
        }
    }

    private static func numbers(_ value: Any, depth: Int = 0) throws {
        if let n = value as? NSNumber {
            guard let integer = Int(exactly: n.doubleValue), (0...9_007_199_254_740_991).contains(integer) else {
                throw SyncFailure.malformed
            }
        } else if let row = value as? Row {
            guard depth < 32 else { throw SyncFailure.malformed }
            for item in row.values { try numbers(item, depth: depth + 1) }
        } else if let values = value as? [Any] {
            guard depth < 32 else { throw SyncFailure.malformed }
            for item in values { try numbers(item, depth: depth + 1) }
        }
    }

    private static func sortedRows(_ row: Row, _ field: String, id: String = "id",
                                   key: ((Row) -> String)? = nil) throws -> [Row] {
        let rows = try row.syncObjects(field)
        let identity = key ?? { $0.mergeText(id) }
        var seen = Set<String>()
        for item in rows {
            let ref = identity(item)
            guard !ref.isEmpty, seen.insert(ref).inserted else { throw SyncFailure.malformed }
        }
        return rows.sorted { before(identity($0), identity($1)) }
    }

    private static func clean(_ entry: Row, sets: [String] = [], extraMarks: [String] = []) throws -> Row {
        var row = entry
        for field in ["changed"] + extraMarks where row[field] != nil {
            guard let values = row[field] as? [String: String] else { throw SyncFailure.malformed }
            for time in values.values { try checkTime(time) }
            if values.isEmpty { row[field] = nil }
        }
        for field in sets where row[field] != nil {
            guard let values = row[field] as? [String] else { throw SyncFailure.malformed }
            row[field] = unique(values)
        }
        return row
    }

    private static func normalizedDevice(_ entry: Row, removed: Bool) throws -> Row {
        let labels = ["name", "platform", "kind"] + (removed ? ["display_kind"] : ["token_hash"])
        try checkEntry(entry, strings: labels, added: !removed)
        let sets = ["servers", "tv_device_ids"] + (removed ? ["reader_token_hashes", "person_key_ids"] : ["past_reader_token_hashes"])
        var row = try clean(entry, sets: sets, extraMarks: removed ? ["settled", "reopened"] : [])
        guard row["tv_device_id"] == nil else { throw SyncFailure.malformed }
        if !removed, row["wrap_key"] != nil {
            _ = try SyncCrypto.kemPublicKey(row.syncString("wrap_key"))
        }
        for hash in row.mergeStrings(removed ? "reader_token_hashes" : "past_reader_token_hashes") {
            _ = try Data(syncEncoded: hash, length: 32)
        }
        if row["tv_bindings"] != nil {
            let bindings = try sortedRows(row, "tv_bindings", id: "binding")
            for ref in bindings {
                _ = try ref.syncString("server_id")
                _ = try ref.syncString("account_id")
                _ = try ref.syncBytes("binding", 32)
                try checkTime(ref.mergeText("join_id"))
            }
            row["tv_bindings"] = bindings
        }
        for field in (removed ? ["keys"] : ["keys", "past_keys"]) where row[field] != nil {
            let keys = try sortedRows(row, field, key: keyID)
            var slots = Set<String>()
            for key in keys {
                let slot = try key.syncString("server_id") + "/" + key.syncString("account_id")
                _ = try key.syncString("kid")
                if !removed { try checkTime(key.mergeText("added_at")) }
                if !removed && field == "keys" && !slots.insert(slot).inserted { throw SyncFailure.malformed }
                if field == "past_keys" {
                    guard key["settled"] == nil else { throw SyncFailure.malformed }
                    for stamp in ["settled_at", "reopened_at"] where key[stamp] != nil { try checkTime(key.mergeText(stamp)) }
                }
            }
            row[field] = keys.sorted { x, y in
                for key in ["server_id", "account_id", "kid"] where x.mergeText(key) != y.mergeText(key) {
                    return before(x.mergeText(key), y.mergeText(key))
                }
                return false
            }
        }
        if !removed, row["inbox"] != nil {
            guard var inbox = row["inbox"] as? Row, inbox["fingerprints"] is [String],
                  inbox["used_fingerprints"] is [String] else { throw SyncFailure.malformed }
            _ = try inbox.syncString("id")
            _ = try inbox.syncString("key")
            _ = try inbox.syncNumber("last_note")
            _ = try inbox.syncNumber("last_entry")
            if inbox["reader_token_hash"] != nil { _ = try inbox.syncBytes("reader_token_hash", 32) }
            if inbox["used_fingerprints"] != nil { inbox["used_fingerprints"] = unique(inbox.mergeStrings("used_fingerprints")) }
            row["inbox"] = inbox
        }
        return row
    }

    static func normalize(_ list: Row) throws -> Row {
        try numbers(list)
        var out = list
        _ = try list.syncNumber("version")
        guard var removed = list["removed"] as? Row, let profileSet = list["profiles"] as? Row else { throw SyncFailure.malformed }
        for kind in kinds {
            removed[kind] = try sortedRows(removed, kind).map { record -> Row in
                try checkTime(record.mergeText("at"))
                if kind == "devices" { return try normalizedDevice(record, removed: true) }
                var row = record
                if kind == "accounts" {
                    if row["departure_at"] != nil {
                        try checkTime(row.mergeText("departure_at"))
                        guard row.departureTime < row.mergeText("at") else { throw SyncFailure.malformed }
                    }
                    if row["server_signout_at"] != nil {
                        guard row.departureTime != earliest else { throw SyncFailure.malformed }
                        try checkTime(row.mergeText("server_signout_at"))
                    }
                }
                if kind == "accounts", row["person_key_ids"] != nil {
                    guard let ids = row["person_key_ids"] as? [String] else { throw SyncFailure.malformed }
                    row["person_key_ids"] = unique(ids)
                }
                if kind == "accounts" || kind == "apps" {
                    let field = kind == "apps" ? "revocations" : "tv_notices"
                    if row[field] != nil {
                        let intents = try sortedRows(row, field, key: { intentID($0, field) })
                        for intent in intents { try checkIntent(intent, record: row, field: field) }
                        row[field] = intents
                    }
                }
                return row
            }
        }
        out["removed"] = removed
        out["devices"] = try sortedRows(list, "devices").map { try normalizedDevice($0, removed: false) }
        out["apps"] = try sortedRows(list, "apps").map { app -> Row in
            try checkEntry(app, strings: ["name", "account_id"])
            return try clean(app, sets: ["servers"])
        }
        out["openers"] = try sortedRows(list, "openers", key: openerID).map { opener -> Row in
            guard ["app-key", "passkey", "recovery"].contains(opener.mergeText("type")) else { throw SyncFailure.malformed }
            _ = try opener.syncString("id")
            try checkEntry(opener, strings: ["device"])
            _ = try opener.syncString("added_at")
            _ = try SyncCrypto.kemPublicKey(opener.syncString("public_key"))
            return try clean(opener)
        }
        out["servers"] = try sortedRows(list, "servers", id: "server_id").map { server -> Row in
            try checkEntry(server, strings: ["name", "owner_label", "sign_in"])
            var row = try clean(server)
            if server["tls_pin"] != nil { _ = try server.syncBytes("tls_pin", 32) }
            let addresses = try sortedRows(server, "addresses", id: "url")
            for addr in addresses { try checkAddress(addr) }
            row["addresses"] = addresses
            row["accounts"] = try sortedRows(server, "accounts", id: "account_id").map { account -> Row in
                try checkEntry(account, strings: ["name", "role"])
                try checkAccount(account)
                return try clean(account, sets: ["retired_person_key_ids"], extraMarks: ["retired_clear", "retired_reopened"])
            }
            return row
        }
        try checkEntry(profileSet, strings: ["main"], added: false)
        if profileSet["order"] != nil && !(profileSet["order"] is [String]) { throw SyncFailure.malformed }
        var profiles = try clean(profileSet)
        _ = try profiles.syncNumber("version")
        profiles["items"] = try sortedRows(profiles, "items", id: "sync_id").map { item -> Row in
            try checkProfile(item)
            if item["settings"] != nil {
                guard let settings = item["settings"] as? [String: String] else { throw SyncFailure.malformed }
                for text in settings.values where !text.isEmpty {
                    let data = Data(text.utf8)
                    _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
                    try checkKeys(data, depth: 64)
                }
            }
            return try clean(item)
        }
        profiles["items"] = ordered(profiles)
        out["profiles"] = profiles
        return out
    }
}

extension SyncMerge {
    /// Stamps are compared as bytes. Reject noncanonical times before an
    /// invalid date can permanently outrank a later edit or removal.
    private static func checkTime(_ value: String, digits: Int = 3) throws {
        let bytes = Array(value.utf8)
        guard bytes.count == 21 + digits, bytes.last == 90 else { throw SyncFailure.malformed }
        for (i, byte) in bytes.dropLast().enumerated() {
            switch (i, byte) {
            case (4, 45), (7, 45), (10, 84), (13, 58), (16, 58), (19, 46): continue
            default:
                guard (48...57).contains(byte), ![4, 7, 10, 13, 16, 19].contains(i) else { throw SyncFailure.malformed }
            }
        }
        func pair(_ i: Int) -> Int { Int(bytes[i] - 48) * 10 + Int(bytes[i + 1] - 48) }
        let year = pair(0) * 100 + pair(2), month = pair(5)
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [0, 31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...12).contains(month), (1...days[month]).contains(pair(8)),
              pair(11) < 24, pair(14) < 60, pair(17) < 60 else { throw SyncFailure.malformed }
    }

    private static func checkAccount(_ account: Row) throws {
        if account["account_created_at"] != nil {
            try checkTime(account.mergeText("account_created_at"), digits: 6)
        }
        if account["server_joined_at"] != nil { try checkTime(account.mergeText("server_joined_at")) }
        if account["person_key"] != nil || account["person_public_key"] != nil {
            // An ML-DSA-44 seed and its commitment. SyncAccount checks they match.
            _ = try account.syncBytes("person_key", SyncCrypto.seedLength)
            _ = try account.syncBytes("person_public_key", SyncCrypto.commitmentLength)
        }
        for field in ["profile_detach", "uses_profiles"] where account[field] != nil {
            guard ["true", "false"].contains(canonical(account[field])) else { throw SyncFailure.malformed }
        }
        guard account["retired_clear_at"] == nil, account["retired_reopened_at"] == nil else { throw SyncFailure.malformed }
        if account["profile_base_version"] != nil { _ = try account.syncNumber("profile_base_version") }
        if account["profile_selection"] != nil {
            guard let ids = account["profile_selection"] as? [String], !ids.contains(""),
                  ids.count == Set(ids).count else { throw SyncFailure.malformed }
        }
        for field in ["profile_matches", "profile_deletions"] where account[field] != nil {
            guard let matches = account[field] as? [String: String],
                  matches[""] == nil, !matches.values.contains(""),
                  Set(matches.values).count == matches.count else { throw SyncFailure.malformed }
        }
    }

    private static func checkIntent(_ intent: Row, record: Row, field: String) throws {
        for key in ["id", "server_id", "account_id"] { _ = try intent.syncString(key) }
        try checkTime(intent.mergeText("issued_at"))
        if intent["settled_at"] != nil { try checkTime(intent.mergeText("settled_at")) }
        if field == "tv_notices" {
            if intent["delivered_position"] != nil, try intent.syncNumber("delivered_position") < 1 {
                throw SyncFailure.malformed
            }
            try checkTime(intent.mergeText("join_id"))
            _ = try intent.syncString("inbox_id")
            _ = try intent.syncString("tv_id")
            guard intent.mergeText("id") == intentID(intent, field),
                  record.mergeText("id") == intent.mergeText("server_id") + "/" + intent.mergeText("account_id")
            else { throw SyncFailure.malformed }
        } else {
            if intent["reopened_at"] != nil { try checkTime(intent.mergeText("reopened_at")) }
            guard record.mergeText("id") == intent.mergeText("id") else { throw SyncFailure.malformed }
        }
    }
}

extension SyncMerge {
    private static func checkEntry(_ row: Row, strings: [String], added: Bool = true) throws {
        if added, row["added_at"] != nil { try checkTime(row.mergeText("added_at")) }
        for field in strings where row[field] != nil && !(row[field] is String) {
            throw SyncFailure.malformed
        }
    }

    private static func checkProfile(_ item: Row) throws {
        try checkEntry(item, strings: ["name", "picture", "max_content_rating"])
        if item["recovered_version"] != nil { _ = try item.syncNumber("recovered_version") }
        for field in ["is_child", "require_advisory_age", "requests_blocked", "pin_recovery_required"] where item[field] != nil {
            guard ["true", "false"].contains(canonical(item[field])) else { throw SyncFailure.malformed }
        }
        if let age = item["max_advisory_age"], !(age is NSNull) { _ = try item.syncNumber("max_advisory_age") }
        if item["pin"] != nil {
            let pin = item.mergeMap("pin")
            guard pin.count == 1 else { throw SyncFailure.malformed }
            if let code = pin["set"] as? String {
                guard code.utf8.count == 4 && code.utf8.allSatisfy({ (48...57).contains($0) }) else { throw SyncFailure.malformed }
            } else if canonical(pin["clear"]) != "true" && canonical(pin["keep"]) != "true" {
                throw SyncFailure.malformed
            }
        }
    }

    private static func checkAddress(_ row: Row) throws {
        let text = try row.syncString("url")
        guard try SyncWireAddress(text).serverAddress() == text else { throw SyncFailure.malformed }
        try checkEntry(row, strings: ["kind"], added: false)
        try checkTime(row.mergeText("seen_at"))
        if row["server_joined_at"] != nil { try checkTime(row.mergeText("server_joined_at")) }
        if row["source"] != nil && !["reached", "reported"].contains(row.mergeText("source")) { throw SyncFailure.malformed }
        if row["pinned"] != nil && canonical(row["pinned"]) != "true" { throw SyncFailure.malformed }
    }
}

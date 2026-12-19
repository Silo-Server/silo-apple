#if !os(tvOS)
import Foundation

private let profileFields = ["name", "picture", "is_child", "max_content_rating", "max_advisory_age",
                             "require_advisory_age", "requests_blocked"]

extension Dictionary where Key == String, Value == Any {
    var sharedID: String { self["sync_id"] as? String ?? "" }
    var localID: String { self["id"] as? String ?? "" }
    var profileName: String { self["name"] as? String ?? "" }
    var profileChanges: [String] {
        (self["changed_here"] as? [SyncJSON] ?? []).compactMap {
            $0["by"] as? String == "account" ? $0["field"] as? String : nil
        }
    }

    var requiresPINRecovery: Bool {
        let action = self["pin"] as? SyncJSON
        return self["pin_recovery_required"] as? Bool == true ||
            (action?["keep"] as? Bool == true && self["pin_recovery_required"] == nil)
    }

    mutating func setSharedPIN(_ action: SyncJSON) {
        markProfile("pin", action)
        self["pin_recovery_required"] = action["keep"] as? Bool == true
        var stamps = self["changed"] as? [String: String] ?? [:]
        stamps["pin_recovery_required"] = stamps["pin"]
        self["changed"] = stamps
    }

    mutating func markProfile(_ field: String, _ value: Any?) {
        self[field] = value
        var stamps = self["changed"] as? [String: String] ?? [:]
        let stamp = field.hasPrefix("profile_") ? "uses_profiles" : field
        stamps[stamp] = nextProfileStamp(after: stamps[stamp])
        self["changed"] = stamps
    }

    func nextProfileStamp(after previous: String?) -> String {
        let now = Swift.max(SyncPlatform.now, self["added_at"] as? String ?? "")
        guard let previous, previous >= now else { return now }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let prior = formatter.date(from: previous) else { return now }
        return formatter.string(from: prior.addingTimeInterval(0.001))
    }

    func profileAccount(_ target: SyncAccount) throws -> SyncJSON {
        guard let server = try syncObjects("servers").first(where: { $0["server_id"] as? String == target.server }),
              let entry = try server.syncObjects("accounts").first(where: {
                  $0["account_id"] as? String == target.account && $0["added_at"] as? String == target.join
              }) else { throw SyncFailure.changed }
        return entry
    }

    mutating func replaceProfileAccount(_ target: SyncAccount, _ entry: SyncJSON) throws {
        var servers = try syncObjects("servers")
        guard let i = servers.firstIndex(where: { $0["server_id"] as? String == target.server })
        else { throw SyncFailure.changed }
        var accounts = try servers[i].syncObjects("accounts")
        guard let j = accounts.firstIndex(where: {
            $0["account_id"] as? String == target.account && $0["added_at"] as? String == target.join
        }) else { throw SyncFailure.changed }
        accounts[j] = entry
        servers[i]["accounts"] = accounts
        self["servers"] = servers
    }
}

/// A review is bound to one list revision and one GET. A manual selection
/// follows shared IDs even if the order changes on another device.
struct SyncProfiles {
    let account: SyncAccount
    let revision: Int
    let held: SyncJSON
    let members: [SyncJSON]
    let locals: [SyncJSON]
    let base: Int
    let active: Bool
    let edits: String
    let available: Int?
    let excluded: Set<String>
    let deleted: Set<String>
    let hidden: Set<String>
    let tombstones: Set<String>
    var entry: SyncJSON
    var profiles: SyncJSON
    var items: [SyncJSON]
    var selection: Set<String>
    var followAll: Bool
    var matches: [String: String]
    var loginEpoch: UUID?
    var skippedSettings = Set<String>()
    var adoptOverrides = Set<String>()
    var bringing = Set<String>()
    var newPIN = [String: String]()
    var clearPIN = Set<String>()
    private(set) var verifiedRecovery = [String: String]()
    var approvedLocalClears = [String: String]()
    var main: String { items.first?.sharedID ?? "" }
    var pending: [String: String] { entry["profile_deletions"] as? [String: String] ?? [:] }
    var disconnect: Bool { entry["profile_detach"] as? Bool == true }
    var sensitive: Bool {
        !deleted.isEmpty || members.contains { member in
            member.profileChanges.contains { !["name", "picture"].contains($0) && !$0.hasPrefix("settings.") }
        }
    }

    // The link sheet cannot authorize a change in restrictions recovered
    // from a newer participating server. The editor reviews those changes.
    var recoveredRestrictions: Bool {
        guard active else { return false }
        let saved = profiles.mergeRows("items")
        return items.contains { item in
            guard let prior = saved.first(where: { $0.sharedID == item.sharedID }) else { return false }
            return profileFields.dropFirst(2).contains { SyncMerge.canonical(prior[$0]) != SyncMerge.canonical(item[$0]) }
        }
    }

    var needsEditDecision: Bool {
        sensitive || members.contains { !$0.profileChanges.isEmpty }
    }

    /// An unreviewed picture, rename or setting is just as much a choice as
    /// a changed PIN. A previously confirmed deletion may finish on its own.
    func canDeliver(approved token: String?) -> Bool {
        if disconnect { return true }
        if let token { return token == edits }
        if edits.isEmpty && !needsEditDecision { return true }
        return !deleted.isEmpty && deleted.isSubset(of: Set(pending.keys)) &&
            members.allSatisfy { $0.profileChanges.isEmpty }
    }

    init(account: SyncAccount, list: SyncJSON, held: SyncJSON, excluded: Set<String>, review: Bool) throws {
        self.account = account
        self.held = held
        self.excluded = excluded
        revision = try list.syncNumber("version")
        entry = try list.profileAccount(account)
        guard let set = list["profiles"] as? SyncJSON, let participating = held["participating"] as? Bool,
              let token = held["edits_token"] as? String else { throw SyncFailure.unsupported }
        profiles = set
        active = participating
        edits = token
        base = try held.syncNumber("version")
        let maximum = try held.syncNumber("max_profiles")
        members = try held.syncObjects("items")
        locals = try held.syncObjects("local_only")
        hidden = Set(held["hidden_by_owner"] as? [String] ?? [])
        deleted = Set(try held.syncObjects("deleted_here").filter { $0["by"] as? String == "account" }.map(\.sharedID))
        available = maximum == 0 ? nil : max(0, maximum - members.count - locals.count)
        let primary = locals.filter { $0["is_primary"] as? Bool == true }
        guard base < 9_007_199_254_740_991, participating == !members.isEmpty,
              primary.count == (participating ? 0 : 1),
              Set((members + locals).map(\.localID)).count == members.count + locals.count,
              (members + locals).allSatisfy({ !$0.localID.isEmpty && !$0.profileName.isEmpty && $0["has_pin"] is Bool }),
              members.allSatisfy({ !$0.sharedID.isEmpty }) else { throw SyncFailure.malformed }
        guard let removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
        tombstones = Set(try removed.syncObjects("profiles").map(\.localID))
        let original = try set.syncObjects("items")
        guard Set(original.map(\.sharedID)).isDisjoint(with: tombstones) else { throw SyncFailure.changed }
        let order = [set["main"] as? String ?? ""] + (set["order"] as? [String] ?? [])
        items = original.sorted {
            let i = order.firstIndex(of: $0.sharedID) ?? Int.max
            let j = order.firstIndex(of: $1.sharedID) ?? Int.max
            return i == j ? $0.sharedID < $1.sharedID : i < j
        }
        let saved = entry["profile_selection"] as? [String]
        followAll = saved == nil || account.consent != true
        selection = Set(followAll ? items.map(\.sharedID) : saved ?? [])
        matches = entry["profile_matches"] as? [String: String] ?? [:]
        guard original.isEmpty || (main == set["main"] as? String && selection.contains(main)) else { throw SyncFailure.changed }
        if review && !disconnect {
            let listVersion = try set.syncNumber("version")
            for member in members where !tombstones.contains(member.sharedID) {
                if let i = items.firstIndex(where: { $0.sharedID == member.sharedID }) {
                    // A review of a newly recovered account compares the versions
                    // the servers accepted, independent of local list edits.
                    let source = items[i]["recovered_version"] as? Int ?? listVersion
                    if selection.contains(member.sharedID), !hidden.contains(member.sharedID),
                       (account.consent != true || base > listVersion), base > source {
                        try recover(member, at: i)
                    }
                } else {
                    try add(member)
                }
            }
            if items.isEmpty, let local = primary.first { try add(local) }
            settleNames()
            for item in items where !members.contains(where: { $0.sharedID == item.sharedID }) {
                if item.sharedID == main { matches[main] = primary.first?.localID }
                else if matches[item.sharedID] == nil {
                    matches[item.sharedID] = locals.first {
                        $0["is_primary"] as? Bool == false && $0.profileName == item.profileName
                    }?.localID
                }
            }
        }
    }

    private func blockedFields(_ source: SyncJSON) -> Set<String> {
        let owner = held.mergeRows("overrides").filter { $0.sharedID == source.sharedID }
        let changes = source.mergeRows("changed_here").filter { $0["by"] as? String == "owner" }
        return Set((owner + changes).compactMap { $0["field"] as? String })
    }

    private static func validateSource(_ source: SyncJSON) throws {
        // An older summary cannot distinguish an uploaded picture from an
        // empty one or preserve a child's limits. Wait for a full projection.
        guard let picture = source["picture"] as? String,
              picture.isEmpty || (picture.hasPrefix("preset:") && picture.count > 7) ||
                picture.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              source["max_content_rating"] is String,
              source["max_advisory_age"] is NSNull || (try? source.syncNumber("max_advisory_age")) != nil,
              source["settings"] is SyncJSON,
              ["has_pin", "is_child", "requests_blocked", "require_advisory_age"].allSatisfy({
                  ["true", "false"].contains(SyncMerge.canonical(source[$0]))
              }) else { throw SyncFailure.unsupported }
    }

    mutating func add(_ source: SyncJSON) throws {
        try Self.validateSource(source)
        let id = source.sharedID.isEmpty ? UUID().uuidString.lowercased() : source.sharedID
        let overrides = blockedFields(source)
        guard overrides.allSatisfy({ $0.hasPrefix("settings.") }),
              !source.profileChanges.contains(where: { $0 == "pin" || profileFields.dropFirst(2).contains($0) })
        else { throw SyncFailure.changed }
        var item: SyncJSON = ["sync_id": id, "added_at": SyncPlatform.now]
        for field in profileFields { item.markProfile(field, source[field]) }
        item.setSharedPIN(source["has_pin"] as? Bool == true ? ["keep": true] : ["clear": true])
        let values = (source["settings"] as? SyncJSON ?? [:]).filter { !overrides.contains("settings." + $0.key) }
        try foldSettings(into: &item, from: values, keys: Array(values.keys), raw: source["_setting_texts"] as? [String: String])
        if !source.sharedID.isEmpty { finishRecovery(&item, preserving: [:]) }
        items.append(item)
        selection.insert(id)
        if source.sharedID.isEmpty { matches[id] = source.localID }
    }

    private static func recoveryField(_ key: String) -> Bool {
        profileFields.contains(key) || key == "pin" || key == "pin_recovery_required" || key.hasPrefix("settings.")
    }

    /// Older imports have just one source timestamp. Remember it per field
    /// before the next import advances it, so a third source still recognizes
    /// the person's edit. Never move that edit ahead of a concurrent edit.
    private func retainedEdits(_ item: SyncJSON) -> [String: String] {
        let stamps = item["changed"] as? [String: String] ?? [:]
        var retained = [String: String]()
        for (field, time) in stamps where Self.recoveryField(field) {
            if let source = stamps["recovered." + field] ?? stamps["recovered_version"], time > source {
                retained[field] = source
            }
        }
        return retained
    }

    private func finishRecovery(_ item: inout SyncJSON, preserving retained: [String: String]) {
        item.markProfile("recovered_version", base)
        var stamps = item["changed"] as? [String: String] ?? [:]
        for (field, time) in stamps where Self.recoveryField(field) {
            stamps["recovered." + field] = retained[field] ?? time
        }
        item["changed"] = stamps
    }

    private mutating func recover(_ member: SyncJSON, at index: Int) throws {
        var item = items[index]
        try Self.validateSource(member)
        let retained = retainedEdits(item)
        let heldBack = blockedFields(member).union(member.profileChanges).union(retained.keys)
        for field in profileFields where !heldBack.contains(field) {
            guard let value = member[field] else { throw SyncFailure.malformed }
            if SyncMerge.canonical(item[field]) != SyncMerge.canonical(value) {
                item.markProfile(field, value)
            }
        }
        if !heldBack.contains("pin"), !heldBack.contains("pin_recovery_required"), member["has_pin"] as? Bool == true,
           !item.requiresPINRecovery, item.mergeMap("pin")["set"] == nil {
            item.setSharedPIN(["keep": true])
        }
        let values = member["settings"] as? SyncJSON ?? [:]
        let keys = values.keys.filter { !heldBack.contains("settings." + $0) }
        try foldSettings(into: &item, from: values, keys: keys, raw: member["_setting_texts"] as? [String: String])
        finishRecovery(&item, preserving: retained)
        items[index] = item
    }

    func recoverySource(_ id: String) -> SyncJSON? {
        if let member = members.first(where: { $0.sharedID == id && $0["has_pin"] as? Bool == true }) {
            return member
        }
        // Only a local row being imported for the first time can attest its
        // PIN. A suggested match on a different server is not a source.
        guard !profiles.mergeRows("items").contains(where: { $0.sharedID == id }) else { return nil }
        return locals.first { $0.localID == matches[id] && $0["has_pin"] as? Bool == true }
    }

    mutating func recordVerifiedPIN(_ digits: String, for id: String) throws {
        guard Self.validPIN(digits), recoverySource(id) != nil else { throw SyncFailure.profilePINRequired }
        verifiedRecovery[id] = digits
        newPIN[id] = digits
    }

    private func foldSettings(into item: inout SyncJSON, from values: SyncJSON, keys: [String], raw: [String: String]?) throws {
        var settings = item["settings"] as? [String: String] ?? [:]
        var stamps = item["changed"] as? [String: String] ?? [:]
        for key in keys where !excluded.contains(key) {
            let old = settings[key]
            if let text = raw?[key] { settings[key] = text }
            else if let value = values[key] {
                let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
                settings[key] = String(decoding: data, as: UTF8.self)
            } else { settings[key] = "" }
            guard old != settings[key] else { continue }
            stamps["settings." + key] = item.nextProfileStamp(after: stamps["settings." + key])
        }
        item["settings"] = settings
        item["changed"] = stamps
    }

    mutating func fold(accept: Bool) throws {
        for id in deleted { matches[id] = nil }
        guard accept else { return }
        let overrides = held["overrides"] as? [SyncJSON] ?? []
        for member in members where selection.contains(member.sharedID) {
            guard let i = items.firstIndex(where: { $0.sharedID == member.sharedID }) else { throw SyncFailure.changed }
            var item = items[i]
            let fields = member.profileChanges.filter { field in
                !overrides.contains { $0.sharedID == member.sharedID && $0["field"] as? String == field }
            }
            for field in fields where profileFields.contains(field) {
                guard let value = member[field] else { throw SyncFailure.malformed }
                item.markProfile(field, value)
            }
            let keys = fields.filter { $0.hasPrefix("settings.") }.map { String($0.dropFirst(9)) }
            try foldSettings(into: &item, from: member["settings"] as? SyncJSON ?? [:], keys: keys, raw: member["_setting_texts"] as? [String: String])
            items[i] = item
        }
        settleNames()
    }

    /// The oldest name keeps its spelling. Reserve all existing names before
    /// choosing a suffix and include that suffix in the Unicode scalar limit.
    mutating func settleNames() {
        let groups = Dictionary(grouping: items.indices) { items[$0].profileName.lowercased() }
        var taken = Set(groups.keys)
        // Use the same comparison as submission, preserving original spellings
        // and code point order for groups competing for the same suffix.
        let names = items.map(\.profileName).sorted(by: SyncMerge.before)
        var seen = Set<String>()
        for name in names {
            let key = name.lowercased()
            guard seen.insert(key).inserted, let group = groups[key], group.count > 1 else { continue }
            let ordered = group.sorted { a, b in
                let left = (items[a]["changed"] as? [String: String])?["name"] ?? ""
                let right = (items[b]["changed"] as? [String: String])?["name"] ?? ""
                return left == right ? items[a].sharedID < items[b].sharedID : left < right
            }
            for i in ordered.dropFirst() {
                let base = items[i].profileName.replacingOccurrences(of: #" [0-9]+$"#, with: "", options: .regularExpression)
                var next = 2
                while true {
                    let suffix = " " + String(next)
                    let prefix = String(base.unicodeScalars.prefix(64 - suffix.utf8.count))
                    let candidate = prefix.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
                    if taken.insert(candidate.lowercased()).inserted {
                        items[i].markProfile("name", candidate)
                        break
                    }
                    next += 1
                }
            }
        }
    }

    func ownerValues(_ id: String) -> [SyncJSON] {
        (held["overrides"] as? [SyncJSON] ?? []).filter { row in
            guard row.sharedID == id, let field = row["field"] as? String else { return false }
            if field.hasPrefix("settings.") { return !excluded.contains(String(field.dropFirst(9))) }
            return profileFields.contains(field) && row["value"] != nil
        }
    }

    private mutating func applyOwnerValues(_ index: Int) throws {
        var item = items[index]
        for row in ownerValues(item.sharedID) {
            let field = try row.syncString("field")
            guard adoptOverrides.contains(item.sharedID + "/" + field) else { continue }
            if field.hasPrefix("settings.") {
                let key = String(field.dropFirst(9))
                var values = SyncJSON()
                values[key] = row["value"]
                let raw = (row["_value_text"] as? String).map { [key: $0] }
                try foldSettings(into: &item, from: values, keys: [key], raw: raw)
            } else { item.markProfile(field, row["value"]) }
        }
        items[index] = item
    }

    mutating func changeMatch(_ id: String, to local: String?) {
        guard matches[id] != local else { return }
        matches[id] = local
        clearPIN.remove(id)
        newPIN[id] = nil
        verifiedRecovery[id] = nil
        approvedLocalClears[id] = nil
    }

    mutating func prepareChoice() throws {
        guard !disconnect, pending.isEmpty, !bringing.contains(where: { id in
            matches.contains(where: { selection.contains($0.key) && $0.value == id })
        }) else { throw SyncFailure.changed }
        for local in locals where bringing.contains(local.localID) && local["is_primary"] as? Bool == false { try add(local) }
        for i in items.indices where selection.contains(items[i].sharedID) {
            try applyOwnerValues(i)
            let id = items[i].sharedID
            if clearPIN.contains(id) {
                guard !items[i].requiresPINRecovery || recoverySource(id) != nil ||
                    members.contains(where: { $0.sharedID == id && $0.profileChanges.contains("pin") })
                else { throw SyncFailure.profilePINRequired }
                items[i].setSharedPIN(["clear": true])
                if let row = protectedMatch(id) {
                    approvedLocalClears[id] = clearApproval(item: items[i], local: row)
                }
            } else if let digits = newPIN[id], !digits.isEmpty {
                guard Self.validPIN(digits) else { throw SyncFailure.malformed }
                guard !items[i].requiresPINRecovery || verifiedRecovery[id] == digits else { throw SyncFailure.profilePINRequired }
                items[i].setSharedPIN(["set": digits])
            }
        }
        guard items.count <= 64, selection.contains(main), Set(items.map(\.sharedID)).count == items.count,
              Set(items.map { $0.profileName.lowercased() }).count == items.count,
              items.allSatisfy({ !$0.profileName.isEmpty && $0.profileName.unicodeScalars.count <= 64 })
        else { throw SyncFailure.changed }
        entry.markProfile("uses_profiles", true)
        entry.markProfile("profile_detach", false)
        entry.markProfile("profile_selection", followAll && selection.count == items.count ? nil : items.map(\.sharedID).filter { selection.contains($0) })
        entry.markProfile("profile_matches", matches.filter { selection.contains($0.key) })
        entry.markProfile("profile_base_version", base)
        if profiles["main"] == nil { profiles.markProfile("main", main) }
        let order = items.map(\.sharedID)
        if profiles["order"] as? [String] != order { profiles.markProfile("order", order) }
        _ = try body()
    }

    static func settingDigest(_ id: String, key: String, text: String) -> String {
        Data((id + "\u{0}" + key + "\u{0}" + text).utf8).syncHash.syncEncoded
    }

    func skipped(_ rows: [SyncJSON]) throws -> Set<String> {
        var result = Set<String>()
        for row in rows {
            let key = try row.syncString("key")
            guard let item = items.first(where: { $0.sharedID == row.sharedID }),
                  let value = (item["settings"] as? [String: String])?[key] else { throw SyncFailure.malformed }
            result.insert(Self.settingDigest(row.sharedID, key: key, text: value))
        }
        return result
    }

    static func validPIN(_ value: String) -> Bool {
        value.utf8.count == 4 && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    func commit(to list: inout SyncJSON) throws {
        guard try list.syncNumber("version") == revision else { throw SyncFailure.changed }
        var set = profiles
        guard try set.syncNumber("version") < 9_007_199_254_740_991 else { throw SyncFailure.tooLarge }
        set["items"] = items
        set["version"] = max(try profiles.syncNumber("version"), base) + 1
        list["profiles"] = set
        try list.replaceProfileAccount(account, entry)
    }

    /// The previous request might have succeeded just before the connection
    /// dropped. Confirm every absence against the accepted version and our own
    /// permanent removal before settling the queued destinations.
    var alreadyDeleted: Bool {
        active && edits.isEmpty && !pending.isEmpty && base == profiles["version"] as? Int &&
        pending.keys.allSatisfy { id in
            tombstones.contains(id) && !selection.contains(id) && !hidden.contains(id) &&
            !members.contains { $0.sharedID == id }
        }
    }

    private func protectedMatch(_ id: String) -> SyncJSON? {
        let current = members.first { $0.sharedID == id } ?? locals.first { $0.localID == matches[id] }
        return current?["has_pin"] as? Bool == true ? current : nil
    }

    private func clearApproval(item: SyncJSON, local: SyncJSON) -> String {
        let scope = [account.id, account.join, item.sharedID, item.stamp("pin"), local.localID, String(base)]
        return Data(SyncMerge.canonical(scope).utf8).syncHash.syncEncoded
    }

    func requireProtectedDestinations() throws {
        guard !disconnect else { return }
        for item in items where item.requiresPINRecovery && selection.contains(item.sharedID) && !hidden.contains(item.sharedID) {
            let id = item.sharedID
            let destination = members.first { $0.sharedID == id } ?? locals.first { $0.localID == matches[id] }
            guard destination?["has_pin"] as? Bool == true else { throw SyncFailure.profilePINRequired }
        }
    }

    func body() throws -> SyncJSON {
        try requireProtectedDestinations()
        if !disconnect {
            guard members.allSatisfy({ member in
                items.contains { $0.sharedID == member.sharedID } || tombstones.contains(member.sharedID)
            }) else { throw SyncFailure.changed }
        }
        let version = max(try profiles.syncNumber("version"), base + 1)
        var set: SyncJSON = ["version": version, "base_version": base, "intent": active ? "update" : "join"]
        if disconnect {
            guard active, entry["uses_profiles"] as? Bool == false else { throw SyncFailure.changed }
            set["intent"] = "detach"
            set["selected"] = [SyncJSON]()
            return ["set": set, "edits_seen": edits]
        }
        guard entry["uses_profiles"] as? Bool == true, selection.contains(main),
              active ? members.first?.sharedID == main : entry["profile_base_version"] as? Int == base
        else { throw SyncFailure.changed }
        var deleting = [String]()
        for (id, local) in pending {
            guard tombstones.contains(id), !selection.contains(id), id != main, active else { throw SyncFailure.changed }
            if let member = members.first(where: { $0.sharedID == id }) {
                guard member.localID == local, !hidden.contains(id) else { throw SyncFailure.changed }
                deleting.append(id)
            }
        }
        if !deleting.isEmpty { set["delete_ids"] = deleting.sorted() }
        var used = Set<String>(), names = Set<String>()
        var selected = [SyncJSON](), pairs = [SyncJSON]()
        var additions = 0
        for item in items where selection.contains(item.sharedID) && !hidden.contains(item.sharedID) {
            let id = item.sharedID
            let member = members.first { $0.sharedID == id }
            let local = member?.localID ?? matches[id]
            // A recovered source can already be participating. Recheck the
            // exact member and reviewed version at delivery, including retries.
            if member == nil || entry["profile_base_version"] as? Int == base,
               item.mergeMap("pin")["clear"] as? Bool == true, let row = protectedMatch(id),
               approvedLocalClears[id] != clearApproval(item: item, local: row) {
                throw SyncFailure.profilePINRequired
            }
            if let local {
                guard used.insert(local).inserted, matches[id] == nil || matches[id] == local else { throw SyncFailure.changed }
                if member == nil {
                    guard locals.contains(where: { $0.localID == local && $0["is_primary"] as? Bool == (id == main) })
                    else { throw SyncFailure.changed }
                    if id != main { pairs.append(["sync_id": id, "local_id": local]) }
                }
            } else {
                guard id != main else { throw SyncFailure.changed }
                additions += 1
            }
            let name = item.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name == item.profileName, name.unicodeScalars.count <= 64,
                  name.rangeOfCharacter(from: .controlCharacters) == nil, names.insert(name.lowercased()).inserted
            else { throw SyncFailure.malformed }
            var wire = item.filter { profileFields.contains($0.key) || ["sync_id", "pin"].contains($0.key) }
            var settings = SyncJSON(), reset = [String]()
            for (key, text) in item["settings"] as? [String: String] ?? [:] where !excluded.contains(key) {
                if skippedSettings.contains(Self.settingDigest(id, key: key, text: text)) { continue }
                if text.isEmpty { reset.append(key) }
                else { settings[key] = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) }
            }
            wire["settings"] = settings
            if !reset.isEmpty { wire["settings_reset"] = reset.sorted() }
            selected.append(wire)
        }
        guard selected.first?.sharedID == main, selected.count <= 64, additions <= (available ?? Int.max),
              !locals.contains(where: { !used.contains($0.localID) && names.contains($0.profileName.lowercased()) })
        else { throw SyncFailure.changed }
        set["selected"] = selected
        return ["set": set, "pairs": pairs, "edits_seen": edits]
    }
}
#endif

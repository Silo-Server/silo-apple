#if !os(tvOS)
import Foundation

struct SyncProfilesDeletion: Identifiable {
    struct Destination: Identifiable, Equatable {
        let id: String
        let label: String
        let server: String
        let join: String
        let local: String?
        let offline: Bool
        let removed: Bool
        let version: Int?
        let token: String?
    }

    let id: String
    let name: String
    let picture: String
    let revision: Int
    let destinations: [Destination]
    var avatarURL: String?

    func confirmed(_ typed: String) -> Bool {
        !name.isEmpty && typed.utf8.elementsEqual(name.utf8)
    }

    @MainActor
    static func destination(for id: String, target: SyncAccount, entry: SyncJSON,
                            read: () async throws -> SyncProfiles) async throws -> Destination? {
        let cached = (entry["profile_matches"] as? [String: String])?[id]
        let draft: SyncProfiles?
        do { draft = try await read() }
        catch let error as URLError where error.code != .cancelled { draft = nil }
        // SyncAccount.connect reports exhausted routes as unavailable.
        catch SyncFailure.unavailable, SyncFailure.identity { draft = nil }
        try Task.checkCancellation()
        guard draft != nil || cached?.isEmpty == false else { throw SyncFailure.changed }
        if draft?.active == false || draft?.hidden.contains(id) == true { return nil }
        let local = draft == nil ? cached : draft?.members.first(where: { $0.sharedID == id })?.localID
        let removed = draft?.deleted.contains(id) == true
        if local == nil && !removed { return nil }
        if let local, let cached, local != cached { throw SyncFailure.changed }
        return Destination(id: target.id, label: target.displayLabel, server: target.server,
                           join: target.join, local: local, offline: draft == nil, removed: removed,
                           version: draft?.base, token: draft?.edits)
    }

    func record(in list: inout SyncJSON) throws {
        guard try list.syncNumber("version") == revision, var set = list["profiles"] as? SyncJSON,
              set["main"] as? String != id, var removed = list["removed"] as? SyncJSON,
              let profile = try set.syncObjects("items").first(where: { $0.sharedID == id }),
              profile.profileName == name else { throw SyncFailure.changed }
        let accounts = try SyncAccount.all(list.syncObjects("servers"))
        for destination in destinations {
            guard let account = accounts.first(where: { $0.id == destination.id && $0.join == destination.join }),
                  account.consent == true else { throw SyncFailure.changed }
            var entry = try list.profileAccount(account)
            guard entry["profile_detach"] as? Bool != true else { throw SyncFailure.changed }
            var pending = entry["profile_deletions"] as? [String: String] ?? [:]
            if let local = destination.local { pending[id] = local }
            entry.markProfile("uses_profiles", true)
            entry.markProfile("profile_deletions", pending)
            var matches = entry["profile_matches"] as? [String: String] ?? [:]
            matches[id] = nil
            entry.markProfile("profile_matches", matches)
            if let selected = entry["profile_selection"] as? [String] {
                guard selected.contains(id) else { throw SyncFailure.changed }
                entry.markProfile("profile_selection", selected.filter { $0 != id })
            }
            try list.replaceProfileAccount(account, entry)
        }
        let stamps = profile["changed"] as? [String: String] ?? [:]
        let time = max(SyncPlatform.now, profile["added_at"] as? String ?? "", stamps.values.max() ?? "")
        removed["profiles"] = try removed.syncObjects("profiles") + [["id": id, "at": time]]
        list["removed"] = removed
        set["items"] = try set.syncObjects("items").filter { $0.sharedID != id }
        let highest = destinations.compactMap(\.version).max() ?? 0
        set["version"] = max(try set.syncNumber("version"), highest) + 1
        list["profiles"] = set
    }
}

extension SyncStore {
    func deletionReview(_ id: String) async throws -> SyncProfilesDeletion {
        try await refresh()
        let list = try profileList()
        guard let profiles = list["profiles"] as? SyncJSON, profiles["main"] as? String != id,
              let item = try profiles.syncObjects("items").first(where: { $0.sharedID == id }) else { throw SyncFailure.changed }
        var destinations = [SyncProfilesDeletion.Destination]()
        var avatarURL: String?
        for target in accounts where target.consent == true {
            let entry = try list.profileAccount(target)
            if entry["profile_detach"] as? Bool == true || (entry["profile_selection"] as? [String])?.contains(id) == false { continue }
            let destination = try await SyncProfilesDeletion.destination(for: id, target: target, entry: entry) {
                let api = try await SyncProfilesAPI.connect(target)
                let current = try await api.read(list)
                if avatarURL == nil, let member = current.members.first(where: {
                    $0.sharedID == id && $0["picture"] as? String == item["picture"] as? String
                }), let rows = try? await api.transport.request("GET", "/api/v2/profiles", headers: api.headers),
                   let row = (rows["items"] as? [SyncJSON])?.first(where: { $0.sharedID == id && $0.localID == member.localID }) {
                    avatarURL = try? api.avatarURL(row).absoluteString
                }
                return current
            }
            if let destination { destinations.append(destination) }
        }
        return try SyncProfilesDeletion(id: id, name: item.syncString("name"), picture: item["picture"] as? String ?? "",
                                        revision: list.syncNumber("version"), destinations: destinations, avatarURL: avatarURL)
    }

    func eraseProfile(_ review: SyncProfilesDeletion, typed: String, target: SyncAccount, pin: String) async throws {
        guard review.confirmed(typed), let origin = review.destinations.first(where: { $0.id == target.id && !$0.offline })
        else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(target)
        let draft = try await api.read(profileList())
        guard draft.base == origin.version, draft.edits == origin.token,
              draft.deleted.subtracting([review.id]).isEmpty, draft.members.allSatisfy({ $0.profileChanges.isEmpty })
        else { throw SyncFailure.changed }
        let verified = try await api.verifyMain(draft, pin: pin)
        let current = try await deletionReview(review.id)
        guard review.destinations == current.destinations, review.revision == current.revision,
              review.picture == current.picture, current.confirmed(typed) else { throw SyncFailure.changed }
        try await edit { list, _ in
            try review.record(in: &list)
            return [:]
        }
        try await syncProfiles(verifiedFor: target.id, verified: verified, approved: draft.edits)
    }
}
#endif

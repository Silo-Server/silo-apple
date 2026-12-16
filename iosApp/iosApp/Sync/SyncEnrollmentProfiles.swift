#if !os(tvOS)
import Foundation

enum SyncEnrollmentProfileOutcome: Equatable {
    case synced, separate, unsupported, awaitingLibraries, reviewRequired, requiresPIN, unavailable
}

enum EnrollmentProfileDecision {
    enum ReviewReason: Equatable {
        case sensitive, deletion, pin, restrictions, capacity, nameCollision, changed
    }

    case ready(SyncProfiles)
    case review(SyncProfiles, ReviewReason)
    case unsupported
}

enum SyncEnrollmentProfiles {
    /// Review initialization seeds the main profile and suggests exact name
    /// matches. Bringing an existing local profile consumes no additional slot.
    static func prepareDefault(from draft: SyncProfiles) -> EnrollmentProfileDecision {
        var choice = draft
        guard !draft.disconnect, draft.deleted.isEmpty, draft.pending.isEmpty,
              draft.members.allSatisfy({ !draft.tombstones.contains($0.sharedID) })
        else { return .review(choice, .deletion) }
        guard !draft.sensitive, draft.clearPIN.isEmpty, draft.adoptOverrides.isEmpty
        else { return .review(choice, .sensitive) }
        do {
            if choice.items.isEmpty {
                guard let primary = choice.locals.first(where: { $0["is_primary"] as? Bool == true })
                else { return .unsupported }
                try choice.add(primary)
            }
            let matched = Set(choice.matches.values)
            var names = Set(choice.items.map { $0.profileName.lowercased() })
            for local in choice.locals where local["is_primary"] as? Bool == false && !matched.contains(local.localID) {
                guard names.insert(local.profileName.lowercased()).inserted else { return .review(choice, .nameCollision) }
                choice.bringing.insert(local.localID)
            }
            var check = choice
            try check.fold(accept: false)
            try check.prepareChoice()
            _ = try check.body()
            let originalItems = try draft.profiles.syncObjects("items")
            let limits = ["is_child", "requests_blocked", "max_content_rating", "max_advisory_age", "require_advisory_age"]
            for item in check.items where check.selection.contains(item.sharedID) && !check.hidden.contains(item.sharedID) {
                guard !item.requiresPINRecovery else { return .review(choice, .pin) }
                if let original = originalItems.first(where: { $0.sharedID == item.sharedID }) {
                    guard limits.allSatisfy({ field in
                        item[field] != nil && original[field] != nil &&
                            SyncMerge.canonical(item[field]) == SyncMerge.canonical(original[field])
                    }) else { return .review(choice, .restrictions) }
                }
                let destination = check.members.first { $0.sharedID == item.sharedID } ??
                    check.locals.first { $0.localID == check.matches[item.sharedID] }
                guard let destination else { continue }
                guard limits.allSatisfy({ field in
                    item[field] != nil && destination[field] != nil &&
                        SyncMerge.canonical(item[field]) == SyncMerge.canonical(destination[field])
                }) else { return .review(choice, .restrictions) }
            }
            return .ready(choice)
        } catch SyncFailure.unsupported { return .unsupported }
        catch SyncFailure.profilePINRequired { return .review(choice, .pin) }
        catch {
            let additions = choice.items.filter { item in
                choice.selection.contains(item.sharedID) && !choice.hidden.contains(item.sharedID) &&
                    choice.matches[item.sharedID] == nil && !choice.members.contains { $0.sharedID == item.sharedID }
            }
            if additions.count > (choice.available ?? Int.max) || choice.items.count + choice.bringing.count > 64 {
                return .review(choice, .capacity)
            }
            return .review(choice, .changed)
        }
    }
}
#endif

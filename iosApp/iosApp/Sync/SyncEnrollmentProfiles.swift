#if !os(tvOS)
import Foundation

extension SyncProfiles {
    /// Opening a review never consents to sharing. Keep a previous account's
    /// selections intact. For a new join, allow only the main profile to
    /// match automatically. A name collision requires an explicit choice.
    mutating func preparePersonalReview() {
        guard account.consent != true, !active, !disconnect, pending.isEmpty,
              let primary, !main.isEmpty else { return }
        followAll = false
        matches = [main: primary.localID]
        bringing.removeAll()
        selection = [main]
        let occupied = Set(locals.filter { $0.localID != primary.localID }.map { $0.profileName.lowercased() })
        let eligible = items.dropFirst().filter { item in
            item["is_child"] as? Bool == false && !item.requiresPINRecovery &&
            !hidden.contains(item.sharedID) && !occupied.contains(item.profileName.lowercased())
        }
        selection.formUnion(eligible.prefix(available ?? Int.max).map(\.sharedID))
    }
}
#endif

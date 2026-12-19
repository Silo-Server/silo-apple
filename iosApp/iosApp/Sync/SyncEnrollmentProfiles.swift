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
    }
}
#endif

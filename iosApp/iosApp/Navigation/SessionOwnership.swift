import SwiftUI

/// The active server and the account signed in to it, before any profile is
/// chosen. Either is nil when unknown, as for a legacy session that never
/// recorded its account.
struct SignedInAccount: Equatable {
    let serverID: String?
    let accountID: String?

    static func current() -> SignedInAccount {
        SignedInAccount(serverID: ServerRegistry.shared.activeServerId, accountID: AuthService.shared.accountID)
    }
}

/// The server, verified account and profile the app is signed in as.
/// Profile ids are unique only within an account, so all three must match.
struct SessionOwner: Equatable {
    let serverID: String
    let accountID: String
    let profileID: String

    /// Nil for a legacy session that never recorded its account, so it never
    /// restores another session's screens.
    static func current() -> SessionOwner? {
        guard let serverID = ServerRegistry.shared.activeServerId,
              let accountID = AuthService.shared.accountID,
              let profileID = AuthService.shared.profileId,
              !serverID.isEmpty, !profileID.isEmpty else { return nil }
        return SessionOwner(serverID: serverID, accountID: accountID, profileID: profileID)
    }
}

#if os(tvOS)
/// What Back on the picker Switch Profile opened goes back to.
struct ProfileSwitchReturn {
    let closed: ClosedProfile
    let returnPoint: SessionReturnPoint?
    let place: TVShellPlace?
}
#endif

/// The screens open when a session expired, kept in memory until the next
/// sign-in reaches Home.
struct SessionReturnPoint {
    let owner: SessionOwner
    let path: NavigationPath
    let pushedRoutes: [AppRouter.PushedRoute]
    #if os(iOS)
    let activeDestinationID: MainTabDestinationID
    let tabPaths: [MainTabDestinationID: NavigationPath]
    let tabPushedRoutes: [MainTabDestinationID: [AppRouter.PushedRoute]]
    let itemDetail: AppRouter.ItemDetailPresentation?
    let itemDetailPath: NavigationPath
    let itemDetailPushedRoutes: [AppRouter.PushedRoute]
    #endif

    /// Only the same profile of the same account on the same server goes
    /// back. Anyone else starts at Home, so one profile's pages never open
    /// for another.
    func restores(for owner: SessionOwner?) -> Bool {
        owner == self.owner
    }
}

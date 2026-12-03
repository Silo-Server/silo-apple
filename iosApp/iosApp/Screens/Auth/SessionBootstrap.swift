#if os(iOS)
import UIKit

/// Restores the saved session once per launch, for whichever scene connects
/// first: the phone's window or CarPlay, which can launch Silo with no
/// window at all.
///
/// Restoring applies the profile launch policy, which cancels in-flight
/// requests, clears profile caches, and may clear the active profile. It must
/// not run again under a scene that connects later, such as the phone
/// opening while CarPlay plays, so later callers wait for the first restore
/// and then read the session as it stands.
@MainActor
final class SessionBootstrap {
    static let shared = SessionBootstrap()

    private var launchRestore: Task<RestoredSessionAuthResolver.LocalResolution, Never>?

    /// `applyingAwayTimeout`: a later caller that is the phone's window
    /// opening applies the launch policy again when the profile's away
    /// timeout ran out while nothing plays, as a cold launch would. CarPlay
    /// passes false: it leaves that choice to the phone.
    func localResolution(applyingAwayTimeout: Bool = true) async -> RestoredSessionAuthResolver.LocalResolution {
        if let launchRestore {
            _ = await launchRestore.value
            if applyingAwayTimeout, Self.awayTimeoutExpired {
                return await RestoredSessionAuthResolver.resolveLocal()
            }
            return await RestoredSessionAuthResolver.currentLocal()
        }
        let restore = Task { @MainActor in
            await Self.waitForProtectedData()
            await AccountSessions.removeServersWithoutAccounts()
            return await RestoredSessionAuthResolver.resolveLocal()
        }
        launchRestore = restore
        return await restore.value
    }

    /// A profile is in use, nothing is playing, and the profile's away
    /// timeout has run out since the app was last in use.
    private static var awayTimeoutExpired: Bool {
        AuthService.shared.profileId != nil
            && !AudioPlaybackStore.shared.player.isPlaying
            && ProfileLaunchPreferences.shared.requiresSelectionAfterBackground()
    }

    /// The keychain items and files the session reads are unavailable until
    /// the phone is first unlocked after a restart. A read before then fails
    /// as if signed out, so the restore waits instead.
    private static func waitForProtectedData() async {
        // Observing starts before the check, so an unlock in between is seen.
        let unlocks = NotificationCenter.default.notifications(
            named: UIApplication.protectedDataDidBecomeAvailableNotification
        )
        guard !UIApplication.shared.isProtectedDataAvailable else { return }
        for await _ in unlocks { return }
    }
}
#endif

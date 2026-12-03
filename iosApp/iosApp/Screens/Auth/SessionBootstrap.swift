#if os(iOS)
import Security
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

    /// True while a CarPlay scene is connected (used to keep local-network
    /// route discovery alive when the phone window backgrounds).
    var isCarPlayConnected = false

    /// True only while CarPlay is connected AND showing an authenticated
    /// profile's tabs. A CarPlay scene showing a profile-selection or sign-in
    /// message must never suppress an expired away timeout on the phone.
    var isCarPlayAuthenticated = false

    private var launchRestore: Task<RestoredSessionAuthResolver.LocalResolution, Never>?

    /// `applyingAwayTimeout`: a later caller that is the phone's window
    /// opening applies the launch policy again when the profile's away
    /// timeout ran out while nothing plays, as a cold launch would. CarPlay
    /// passes false: it leaves that choice to the phone.
    func localResolution(applyingAwayTimeout: Bool = true) async -> RestoredSessionAuthResolver.LocalResolution {
        if let launchRestore {
            _ = await launchRestore.value
            guard !Task.isCancelled else { return await RestoredSessionAuthResolver.currentLocal() }
            if applyingAwayTimeout, Self.awayTimeoutExpired {
                // Close any paused, starting, or still-closing CarPlay session
                // under the outgoing profile's identity before `resolveLocal()`
                // deactivates the profile and clears profile-scoped caches,
                // matching `ContentView.applyProfileReturnPolicy()`.
                if AudioPlaybackStore.shared.hasActiveOrPendingPlayback {
                    await AudioPlaybackStore.shared.close()
                }
                guard !Task.isCancelled else { return await RestoredSessionAuthResolver.currentLocal() }
                if Self.awayTimeoutExpired {
                    return await RestoredSessionAuthResolver.resolveLocal()
                }
            }
            return await RestoredSessionAuthResolver.currentLocal()
        }
        let restore = Task { @MainActor in
            await Self.waitForAfterFirstUnlockKeychain()
            await AccountSessions.removeServersWithoutAccounts()
            return await RestoredSessionAuthResolver.resolveLocal()
        }
        launchRestore = restore
        return await restore.value
    }

    /// A profile is in use, nothing is playing, and the profile's away
    /// timeout has run out since the app was last in use.
    static var awayTimeoutExpired: Bool {
        ProfileLaunchPreferences.shared.awayTimeoutExpired(
            hasProfile: AuthService.shared.profileId != nil,
            isPlaying: AudioPlaybackStore.shared.player.isPlaying
        )
    }

    /// Keychain items use `kSecAttrAccessibleAfterFirstUnlock`, so they remain
    /// readable while the screen is locked after the first unlock since boot.
    /// Checking `UIApplication.shared.isProtectedDataAvailable` directly would
    /// block CarPlay cold launches whenever the phone is locked in a pocket;
    /// probe the keychain instead and wait for unlock only when it reports
    /// `errSecInteractionNotAllowed` (before first unlock after a reboot).
    static func waitForAfterFirstUnlockKeychain(
        isKeychainLocked: @escaping @MainActor () -> Bool = { SessionBootstrap.isAccountStoreKeychainLocked() },
        unlockNotifications: AsyncStream<Void>? = nil
    ) async {
        guard isKeychainLocked() else { return }
        if let unlockNotifications {
            for await _ in unlockNotifications {
                if !isKeychainLocked() { return }
            }
            return
        }
        // Observing starts before re-checking, so an unlock in between is seen.
        let unlocks = NotificationCenter.default.notifications(
            named: UIApplication.protectedDataDidBecomeAvailableNotification
        )
        guard isKeychainLocked() else { return }
        for await _ in unlocks {
            if !isKeychainLocked() { return }
        }
    }

    private static func isAccountStoreKeychainLocked() -> Bool {
        do {
            _ = try AccountStore.shared.loadIndex()
            return false
        } catch let error as SharedKeychain.ReadError {
            return error.status == errSecInteractionNotAllowed
        } catch {
            return false
        }
    }
}
#endif

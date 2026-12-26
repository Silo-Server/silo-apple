import Foundation
import OSLog
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

@Observable
final class ProfileLaunchPreferences {
    static let shared = ProfileLaunchPreferences()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "ProfileLaunchPreferences"
    )

    private let defaults: SharedDefaults
    private let persistenceOverride: ((ProfileLaunchState) -> Bool)?
    /// SwiftUI reads this state on the main thread while `AuthService`
    /// updates it from profile-switch tasks, so every access takes the lock.
    @ObservationIgnored private let storedState: Mutex<ProfileLaunchState>

    var state: ProfileLaunchState {
        access(keyPath: \.state)
        return storedState.withLock { $0 }
    }

    init(
        defaults: SharedDefaults = .shared,
        persistenceOverride: ((ProfileLaunchState) -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.persistenceOverride = persistenceOverride
        var state = ProfileLaunchState.load(from: defaults)
        // A clock set back to before someone left cannot tell how long that was.
        if let left = state.backgroundedAt, left > .now { state.backgroundedAt = .distantPast }
        self.storedState = Mutex(state)
        _ = persist(state)
    }

    var behavior: ProfileLaunchBehavior {
        get { state.behavior }
        set {
            update { state in
                guard state.behavior != newValue || state.rememberOfferPending != nil else { return }
                let previousState = state
                state.behavior = newValue
                // Choosing a behavior in Settings answers the TV's offer.
                state.rememberOfferPending = nil
                if newValue == .automatic {
                    state.backgroundedAt = nil
                }
                if !persist(state) {
                    state = previousState
                    _ = persist(state)
                }
            }
        }
    }

    var behaviorID: String {
        get { behavior.rawValue }
        set {
            guard let behavior = ProfileLaunchBehavior(rawValue: newValue) else { return }
            self.behavior = behavior
        }
    }

    /// Whether the next profile picked should be offered as the one this TV
    /// opens automatically.
    var isRememberOfferPending: Bool {
        state.rememberOfferPending == true
    }

    /// Answers the TV's one-time offer: `remember` opens the picked profile
    /// automatically from now on (Automatic); otherwise the TV keeps asking.
    @discardableResult
    func answerRememberOffer(remember: Bool) -> Bool {
        save { state in
            guard state.rememberOfferPending == true else { return .unchanged }
            state.rememberOfferPending = nil
            if remember {
                state.behavior = .automatic
                state.backgroundedAt = nil
            }
            return .save
        }
    }

    func rememberedProfile(forAccount localAccountID: String?) -> RememberedProfile? {
        guard let localAccountID else { return nil }
        return state.rememberedByAccountID[localAccountID]
    }

    func resolution(
        forAccount localAccountID: String,
        accountEpoch: String?,
        hasStoredProfileToken: Bool,
        knownProfileIDs: Set<String>? = nil,
        now: Date = .now
    ) -> ProfileLaunchResolution {
        state.resolution(
            forAccount: localAccountID,
            accountEpoch: accountEpoch,
            hasStoredProfileToken: hasStoredProfileToken,
            knownProfileIDs: knownProfileIDs,
            now: now
        )
    }

    func requiresSelectionAfterBackground(at now: Date = .now) -> Bool {
        state.requiresSelectionAfterBackground(at: now)
    }

    /// A profile is active, nothing is playing, and the configured away
    /// interval has already expired.
    func awayTimeoutExpired(hasProfile: Bool, isPlaying: Bool, at now: Date = .now) -> Bool {
        hasProfile && !isPlaying && requiresSelectionAfterBackground(at: now)
    }

    @discardableResult
    func remember(
        profileID: String,
        requiresPIN: Bool,
        accountEpoch: String,
        forAccount localAccountID: String
    ) -> Bool {
        save { state in
            state.rememberedByAccountID[localAccountID] = RememberedProfile(
                profileID: profileID,
                requiredPINAtSelection: requiresPIN,
                accountEpoch: accountEpoch
            )
            state.selectionRequiredAccountIDs.remove(localAccountID)
            state.backgroundedAt = nil
            return .save
        }
    }

    /// Persist the start of a real background interval. Inactive transitions
    /// such as alerts and Control Center never call this path. An already-
    /// expired interval is kept intact so a later disconnect cannot reset the
    /// lock clock forward. With `stillInUse`, playback or CarPlay keeps the
    /// profile open for as long as this process lives.
    @discardableResult
    func markBackgrounded(at date: Date = .now, stillInUse: Bool = false) -> Bool {
        guard behavior != .automatic else {
            return clearBackgroundedAt()
        }
        return save { state in
            if state.requiresSelectionAfterBackground(at: date) {
                return .unchanged
            }
            state.backgroundedAt = date
            state.isUsedWhileAway = stillInUse
            return .save
        }
    }

    /// Playback or CarPlay uses the profile while nobody is back yet, so the
    /// away interval stops running without losing its start. An expired
    /// interval stays expired, and without one there is nothing to hold.
    @discardableResult
    func holdAwayInterval(at now: Date = .now) -> Bool {
        save { state in
            guard state.backgroundedAt != nil,
                  !state.isUsedWhileAway,
                  !state.requiresSelectionAfterBackground(at: now) else { return .unchanged }
            state.isUsedWhileAway = true
            return .save
        }
    }

    /// Whether Silo has a window on screen, also under Control Center or a
    /// system prompt. A push, a background refresh or CarPlay can start it
    /// without one.
    @MainActor
    static var isAppOnScreen: Bool {
        #if canImport(UIKit)
        UIApplication.shared.connectedScenes.contains {
            $0 is UIWindowScene && [.foregroundActive, .foregroundInactive].contains($0.activationState)
        }
        #else
        true
        #endif
    }

    /// End the current away interval once someone is back before it expired.
    @discardableResult
    func clearBackgroundedAt() -> Bool {
        save { state in
            guard state.backgroundedAt != nil else { return .unchanged }
            state.backgroundedAt = nil
            return .save
        }
    }

    @discardableResult
    func markSelectionRequired(forAccount localAccountID: String) -> Bool {
        save { state in
            guard !state.selectionRequiredAccountIDs.contains(localAccountID) else { return .unchanged }
            state.selectionRequiredAccountIDs.insert(localAccountID)
            return .save
        }
    }

    func clearSelectionRequired(forAccount localAccountID: String) {
        update { state in
            guard state.selectionRequiredAccountIDs.remove(localAccountID) != nil else { return }
            _ = persist(state)
        }
    }

    /// Forgets what the accounts open with. Called when they are signed out
    /// or replaced by a new sign-in.
    @discardableResult
    func clearRememberedProfile(forAccounts localAccountIDs: [String]) -> Bool {
        save { state in
            let previousState = state
            for localAccountID in localAccountIDs {
                state.rememberedByAccountID.removeValue(forKey: localAccountID)
                state.selectionRequiredAccountIDs.remove(localAccountID)
            }
            guard state != previousState else { return .unchanged }
            return .save
        }
    }

    @discardableResult
    func clearRememberedProfile(forAccount localAccountID: String) -> Bool {
        clearRememberedProfile(forAccounts: [localAccountID])
    }

    /// Moves a registry entry's profile from before launch state existed
    /// into this device user's per-server memory, which
    /// `adoptLegacyServerMemory` then moves onto the server's account. Only
    /// `ServerRegistry`'s registry migration calls this.
    @discardableResult
    func migrateLegacyProfile(
        profileID: String?,
        requiresPIN: Bool,
        accountEpoch: String?,
        for serverID: String
    ) -> Bool {
        if let existing = state.rememberedByServerID[serverID] {
            return existing.profileID == profileID && existing.accountEpoch == accountEpoch
        }
        guard let profileID,
              !profileID.isEmpty,
              let accountEpoch,
              !accountEpoch.isEmpty else {
            return false
        }
        return save { state in
            state.rememberedByServerID[serverID] = RememberedProfile(
                profileID: profileID,
                requiredPINAtSelection: requiresPIN,
                accountEpoch: accountEpoch
            )
            state.selectionRequiredServerIDs.remove(serverID)
            state.backgroundedAt = nil
            // A device that remembered a profile before launch state was
            // saved is not fresh: it keeps opening that profile. Saved with
            // the profile, so the two cannot disagree after a failed write.
            if state.rememberOfferPending == true {
                state.behavior = .automatic
                state.rememberOfferPending = nil
            }
            return .save
        }
    }

    /// Moves this device user's per-server memory from before accounts onto
    /// the account that adopted each server's data (`owners`: server ID to
    /// `localAccountId`). Memory for a server no account adopted is dropped.
    /// A no-op once nothing per-server is left. False when the move could
    /// not be saved.
    @discardableResult
    func adoptLegacyServerMemory(owners: [String: String]) -> Bool {
        save { state in
            guard !state.rememberedByServerID.isEmpty || !state.selectionRequiredServerIDs.isEmpty else { return .unchanged }
            for (serverID, remembered) in state.rememberedByServerID {
                guard let owner = owners[serverID], state.rememberedByAccountID[owner] == nil else { continue }
                state.rememberedByAccountID[owner] = remembered
            }
            for serverID in state.selectionRequiredServerIDs {
                if let owner = owners[serverID] { state.selectionRequiredAccountIDs.insert(owner) }
            }
            state.rememberedByServerID = [:]
            state.selectionRequiredServerIDs = []
            return .save
        }
    }

    private enum WriteDecision { case save, unchanged }

    /// Apply a proposed change only after the write succeeds. A no-op
    /// succeeds without touching storage.
    private func save(_ change: (inout ProfileLaunchState) -> WriteDecision) -> Bool {
        update { state in
            var proposed = state
            guard change(&proposed) == .save else { return true }
            guard persist(proposed) else { return false }
            state = proposed
            return true
        }
    }

    /// Applies `change` to the state under the lock, so each mutation, its
    /// persistence, and any rollback happen as one step. Observers are
    /// notified after unlocking so they can read `state`.
    private func update<Result>(_ change: (inout ProfileLaunchState) -> Result) -> Result {
        let (result, changed) = storedState.withLock { state in
            let previousState = state
            let result = change(&state)
            return (result, state != previousState)
        }
        if changed {
            withMutation(keyPath: \.state) {}
        }
        return result
    }

    private func persist(_ state: ProfileLaunchState) -> Bool {
        if let persistenceOverride, !persistenceOverride(state) {
            return false
        }
        do {
            let data = try JSONEncoder().encode(state)
            defaults.set(data, forKey: SharedStorage.profileLaunchStateKey)
            return defaults.data(forKey: SharedStorage.profileLaunchStateKey) == data
        } catch {
            Self.logger.error("Profile launch state encode failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

#if os(iOS)
extension ProfileLaunchPreferences {
    /// A channel, or a title on an AirPlay TV, started or stopped, perhaps with the app in the background,
    /// where views do not hear of it. Time spent playing is not time away.
    @MainActor
    func noteChannelPlayback(isPlaying: Bool) {
        guard AuthService.shared.profileId != nil else { return }
        if isPlaying {
            holdAwayInterval()
        } else if !SessionBootstrap.shared.isCarPlayAuthenticated, !Self.isAppOnScreen {
            markBackgrounded(at: .now)
        }
    }
}
#endif

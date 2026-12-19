import Foundation
import Observation
import os

/// The "Finish setting up" Home card, and the one place that reopens the
/// compact introduction (from that card or Settings → Getting started).
///
/// The card appears when the introduction was shown but left unanswered,
/// or when a TV deferred `playback_preferences` so the phone asks once. It
/// never follows an explicit Skip, and dismissing it (`tip.finish_setup`
/// `dismissed` for the phone surface) retires it for the profile.
@MainActor
@Observable
final class OnboardingFinishSetupStore {
    static let shared = OnboardingFinishSetupStore()
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    private(set) var isOffered = false
    /// The server offers the compact introduction for the active profile, so
    /// Settings shows Getting started.
    var isAvailable = false
    /// Set to open the introduction again; the onboarding gate presents it.
    var requestsIntroduction = false
    private let api: any OnboardingV2API

    init(api: any OnboardingV2API = SiloAPI.shared) {
        self.api = api
    }

    func offer() { isOffered = true }

    func clear() {
        isOffered = false
        requestsIntroduction = false
        isAvailable = false
    }

    /// Continue on the card, or Show introduction again in Settings.
    func openIntroduction() { requestsIntroduction = true }

    /// The introduction reopened from here was answered.
    func answered() { isOffered = false }

    /// ✕ on the card: hidden now, and for this profile from then on.
    func dismiss() async {
        isOffered = false
        do {
            try await api.onboardingWriteTask(id: OnboardingTaskID.finishSetupTip, state: .dismissed,
                                              surface: OnboardingSurface.phone)
        } catch {
            Self.logger.error("Finish setting up dismissal failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Whether Home should offer the card for this state and these tasks.
    static func shouldOffer(state: OnboardingState, tasks: [OnboardingTask]) -> Bool {
        let dismissed = tasks.contains {
            $0.id == OnboardingTaskID.finishSetupTip && ($0.surface ?? OnboardingSurface.phone) == OnboardingSurface.phone
                && ($0.knownState ?? .dismissed) >= .dismissed
        }
        if dismissed || state.skippedAt != nil { return false }
        if !state.done, state.lastStep != nil { return true }
        let preferences = tasks.first { $0.id == OnboardingTaskID.playbackPreferences }
        return preferences?.knownState == .deferred
    }
}

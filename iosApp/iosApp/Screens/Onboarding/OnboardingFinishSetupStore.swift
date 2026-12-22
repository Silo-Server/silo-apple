import Foundation
import Observation
import os

/// The "Finish setting up" Home card, and the one place that reopens the
/// compact introduction (from that card or Settings → Getting started).
///
/// The card needs the `tasks` capability, as on the web. It appears when
/// the introduction was shown but left unanswered, or when a TV deferred
/// `playback_preferences` so the phone asks once. It never follows an
/// explicit Skip. Dismissing it retires the reason it was shown for: the
/// phone's `tip.finish_setup` for an unanswered introduction, the deferred
/// `playback_preferences` itself (dismissed) for a TV's deferral.
@MainActor
@Observable
final class OnboardingFinishSetupStore {
    enum Reason: Equatable {
        /// The introduction was shown and left unanswered.
        case interrupted
        /// A TV deferred How you watch (audio, subtitles).
        case deferred
    }

    static let shared = OnboardingFinishSetupStore()
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    private(set) var reason: Reason?
    var isOffered: Bool { reason != nil }
    /// The server offers the compact introduction for the active profile, so
    /// Settings shows Getting started.
    var isAvailable = false
    /// The server keeps onboarding tasks (`tasks` capability).
    var tasksAvailable = false
    /// Set to open the introduction again; the onboarding gate presents it.
    var requestsIntroduction = false
    private let api: any OnboardingV2API

    init(api: any OnboardingV2API = SiloAPI.shared) {
        self.api = api
    }

    func offer(_ reason: Reason) {
        guard tasksAvailable else { return }
        self.reason = reason
    }

    func clear() {
        reason = nil
        requestsIntroduction = false
        isAvailable = false
        tasksAvailable = false
    }

    /// Continue on the card, or Show introduction again in Settings.
    func openIntroduction() { requestsIntroduction = true }

    /// The introduction reopened from here was answered or skipped.
    func answered() { reason = nil }

    /// ✕ on the card: hidden now, and its reason retired for this profile.
    func dismiss() async {
        guard let reason else { return }
        self.reason = nil
        do {
            switch reason {
            case .interrupted:
                try await api.onboardingWriteTask(id: OnboardingTaskID.finishSetupTip, state: .dismissed,
                                                  surface: OnboardingSurface.phone)
            case .deferred:
                try await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: .dismissed,
                                                  surface: nil)
            }
        } catch {
            Self.logger.error("Finish setting up dismissal failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Why Home should offer the card for this state and these tasks, if at all.
    static func reason(state: OnboardingState, tasks: [OnboardingTask]) -> Reason? {
        if state.skippedAt != nil { return nil }
        if !state.done, state.lastStep != nil {
            let dismissed = tasks.contains {
                $0.id == OnboardingTaskID.finishSetupTip && ($0.surface ?? OnboardingSurface.phone) == OnboardingSurface.phone
                    && ($0.knownState ?? .dismissed) >= .dismissed
            }
            return dismissed ? nil : .interrupted
        }
        let preferences = tasks.first { $0.id == OnboardingTaskID.playbackPreferences }
        return preferences?.knownState == .deferred ? .deferred : nil
    }
}

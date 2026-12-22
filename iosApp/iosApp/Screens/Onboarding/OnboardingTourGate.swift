import SwiftUI
import os

#if !os(tvOS)
/// Platform-neutral state for the iOS full-screen cover and macOS sheet.
/// A completed request is committed only if the same profile is still active,
/// preventing a slow response from presenting a stale profile's tour.
///
/// The tour opens only when the server confirms the active profile's tour is
/// not done. Any error, including an update-required server, a revoked
/// session or a changed profile, leaves it closed until the next check.
@Observable
@MainActor
final class OnboardingTourGateModel {
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    var showTour = false
    var resumeStepId: String?
    /// The compact introduction (servers with `compact_flow`) instead of the tour.
    var showIntroduction = false
    /// The account and profile last checked. Profile IDs repeat across
    /// accounts, so a switch to another account's same profile checks again.
    private var checkedScope: String?
    private let api: any OnboardingTourAPI
    private let v2: any OnboardingV2API
    private let finishSetup: OnboardingFinishSetupStore
    private let activeServerId: @MainActor () -> String?
    private let activeProfileId: @MainActor () -> String?
    private let activeAccountId: @MainActor () -> String?

    init(
        api: any OnboardingTourAPI = SiloAPI.shared,
        v2: any OnboardingV2API = SiloAPI.shared,
        finishSetup: OnboardingFinishSetupStore = .shared,
        activeServerId: @escaping @MainActor () -> String? = { ServerRegistry.shared.activeServerId },
        activeProfileId: @escaping @MainActor () -> String? = { AuthService.shared.profileId },
        activeAccountId: @escaping @MainActor () -> String? = { AccountScope.current?.localAccountId }
    ) {
        self.api = api
        self.v2 = v2
        self.finishSetup = finishSetup
        self.activeServerId = activeServerId
        self.activeProfileId = activeProfileId
        self.activeAccountId = activeAccountId
    }

    func check(profileId: String?) async {
        guard let profileId else {
            checkedScope = nil
            showTour = false
            showIntroduction = false
            resumeStepId = nil
            finishSetup.clear()
            return
        }
        let accountId = activeAccountId()
        let scope = "\(accountId ?? "")|\(profileId)"
        guard checkedScope != scope else { return }

        checkedScope = scope
        showTour = false
        showIntroduction = false
        resumeStepId = nil
        finishSetup.clear()

        if let serverId = activeServerId(),
           let tourId = UnrenderableOnboardingTourSuppression.pendingTourId(
               serverId: serverId,
               localAccountId: accountId,
               profileId: profileId
           ) {
            await completeUnrenderableTour(tourId, serverId: serverId, localAccountId: accountId, profileId: profileId)
            return
        }

        if await consumeLegacyInviteTourSuppressionIfNeeded(profileId: profileId) {
            return
        }

        // A server with the compact introduction gets it instead of the tour.
        // Only a server without the capabilities document (404) gets the
        // tour; any other failure shows nothing and checks again next time,
        // so an unanswered introduction never falls back to the full tour.
        do {
            let capabilities = try await v2.onboardingCapabilities()
            guard activeProfileId() == profileId else { return }
            if capabilities.hasCompactFlow {
                finishSetup.isAvailable = true
                finishSetup.tasksAvailable = capabilities.hasTasks
                await checkCompact(profileId: profileId, tasks: capabilities.hasTasks)
                return
            }
        } catch where Self.isMissing(error) {
            // An older server: the tour below.
        } catch {
            Self.logger.error("Onboarding capabilities read failed: \(String(describing: error), privacy: .public)")
            checkedScope = nil
            return
        }

        let state: OnboardingState
        do {
            let session = try await api.onboardingRead(surface: nil)
            guard session.auth.profileId == profileId else { return }
            state = session.state
        } catch {
            Self.logger.error("Onboarding state read failed: \(String(describing: error), privacy: .public)")
            return
        }
        guard !Task.isCancelled,
              activeProfileId() == profileId,
              !state.done else { return }
        resumeStepId = state.lastStep
        showTour = true
    }

    func dismiss() {
        showTour = false
    }

    /// The introduction closed, finished or not. An unanswered first sheet
    /// offers Finish setting up now; later visits follow the stored state.
    func introductionClosed(finished: Bool) {
        showIntroduction = false
        if !finished { finishSetup.offer(.interrupted) }
    }

    private static func isMissing(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.problem(let problem): return problem.status == 404
        case APIv2Error.httpStatus(let status): return status == 404
        default: return false
        }
    }

    /// Not done and never shown: the sheet. Not done but shown before
    /// (`last_step` set): it was left unanswered, so Home offers Finish
    /// setting up instead. Done, with `playback_preferences` deferred (a TV
    /// welcome): Home asks once too. The card needs the `tasks` capability.
    private func checkCompact(profileId: String, tasks: Bool) async {
        let state: OnboardingState
        do {
            let session = try await v2.onboardingRead(surface: nil, compact: false)
            guard session.auth.profileId == profileId else { return }
            state = session.state
        } catch {
            Self.logger.error("Onboarding state read failed: \(String(describing: error), privacy: .public)")
            checkedScope = nil
            return
        }
        guard !Task.isCancelled, activeProfileId() == profileId else { return }
        if !state.done, state.lastStep == nil {
            showIntroduction = true
            return
        }
        guard tasks else { return }
        let list: [OnboardingTask]
        do {
            list = try await v2.onboardingTasks()
        } catch {
            Self.logger.error("Onboarding tasks read failed: \(String(describing: error), privacy: .public)")
            return
        }
        guard !Task.isCancelled, activeProfileId() == profileId else { return }
        if let reason = OnboardingFinishSetupStore.reason(state: state, tasks: list) { finishSetup.offer(reason) }
    }

    /// Retries the completion of a tour this client could not render. The
    /// state is read first, so a completion whose reply was lost earlier is
    /// seen as done instead of being sent again. The empty tour stays
    /// suppressed until the server confirms it is done or replaced.
    private func completeUnrenderableTour(
        _ tourId: String,
        serverId: String,
        localAccountId: String?,
        profileId: String
    ) async {
        do {
            let session = try await api.onboardingRead(surface: nil)
            guard session.auth.profileId == profileId else { return }
            if session.state.tourId == tourId, !session.state.done {
                _ = try await api.onboardingWrite(
                    OnboardingProgressRequest(tourId: tourId, lastStep: nil, completed: true, skipped: false),
                    session: session
                )
            }
            UnrenderableOnboardingTourSuppression.clear(
                serverId: serverId,
                localAccountId: localAccountId,
                profileId: profileId,
                tourId: tourId
            )
        } catch {
            Self.logger.error("Onboarding completion retry failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Finishes consuming an account-bound preference written by older builds.
    /// No current flow creates this marker; it remains only for upgrade safety.
    /// Returns true while the marker still applies, so the tour stays closed
    /// when the skip could not be confirmed.
    private func consumeLegacyInviteTourSuppressionIfNeeded(profileId: String) async -> Bool {
        guard let serverId = activeServerId(),
              let expectedUserId = LegacyInviteTourSuppression.pendingUserId(for: serverId) else {
            return false
        }

        do {
            let userId = try await api.currentAccountId()
            guard userId == expectedUserId else {
                LegacyInviteTourSuppression.clear(
                    serverId: serverId,
                    userId: expectedUserId
                )
                return false
            }

            let session = try await api.onboardingRead(surface: nil)
            guard session.auth.profileId == profileId else { return true }
            if !session.state.done {
                _ = try await api.onboardingWrite(
                    OnboardingProgressRequest(
                        tourId: session.state.tourId,
                        lastStep: nil,
                        completed: false,
                        skipped: true
                    ),
                    session: session
                )
            }
            LegacyInviteTourSuppression.clear(
                serverId: serverId,
                userId: expectedUserId
            )
            return true
        } catch {
            // Keep the marker and the tour closed. The next check reads the
            // state again before it writes.
            Self.logger.error("Onboarding legacy skip failed: \(String(describing: error), privacy: .public)")
            return true
        }
    }
}
#endif

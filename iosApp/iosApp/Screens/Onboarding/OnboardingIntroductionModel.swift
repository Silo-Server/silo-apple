import Foundation
import Observation
import os

/// The onboarding v2 calls the compact introduction, the Finish setting up
/// card, Getting started and the TV welcome make (contract C2,
/// `docs/settings-api.md` → Revision-guarded onboarding in silo-server).
protocol OnboardingV2API: Sendable {
    func onboardingCapabilities() async throws -> OnboardingCapabilities
    func onboardingRead(surface: String?, compact: Bool) async throws -> APIv2OnboardingSession
    func onboardingWrite(_ request: OnboardingProgressRequest, session: APIv2OnboardingSession) async throws -> APIv2OnboardingSession
    func onboardingTasks() async throws -> [OnboardingTask]
    @discardableResult
    func onboardingWriteTask(id: String, state: OnboardingTaskState, surface: String?) async throws -> OnboardingTask
    /// `PUT /settings/values/{key}` at profile scope, for `profileId` only.
    func writeProfileSetting(key: String, value: String, profileId: String) async throws
}

extension SiloAPI: OnboardingV2API {
    nonisolated func onboardingCapabilities() async throws -> OnboardingCapabilities {
        try await apiV2Client.onboardingCapabilities()
    }

    nonisolated func onboardingRead(surface: String?, compact: Bool) async throws -> APIv2OnboardingSession {
        try await apiV2Client.onboardingRead(surface: surface, compact: compact)
    }

    #if os(tvOS)
    // iPhone, iPad and Mac get this from the tour's `OnboardingTourAPI`.
    nonisolated func onboardingWrite(
        _ request: OnboardingProgressRequest,
        session: APIv2OnboardingSession
    ) async throws -> APIv2OnboardingSession {
        try await apiV2Client.onboardingWrite(request, session: session)
    }
    #endif

    nonisolated func onboardingTasks() async throws -> [OnboardingTask] {
        try await apiV2Client.onboardingTasks()
    }

    @discardableResult
    nonisolated func onboardingWriteTask(id: String, state: OnboardingTaskState, surface: String?) async throws -> OnboardingTask {
        try await apiV2Client.onboardingWriteTask(id: id, state: state, surface: surface)
    }

    nonisolated func writeProfileSetting(key: String, value: String, profileId: String) async throws {
        guard let settingKey = SettingKey(rawValue: key) else { throw OnboardingIntroductionError.unknownSetting }
        try await putValue(key: settingKey, scope: .profile, value: .string(value), profileId: profileId)
    }
}

enum OnboardingIntroductionError: LocalizedError, Equatable {
    /// The sheet names a setting this build doesn't know.
    case unknownSetting
    /// The flow had no `sheet` step.
    case noSheet
    /// The active profile changed while the sheet was saving.
    case profileChanged

    var errorDescription: String? {
        AppLanguage.string(.onboardingIntroSaveFailed)
    }
}

/// The compact introduction: the welcome, the quality limit and subtitle
/// mode prefilled with the profile's values, and the optional actions, on
/// one sheet. Start watching saves; Skip saves nothing.
///
/// Start watching follows the order the server documents, so a failure at
/// any step can be recovered: with nothing to save it writes progress
/// `completed` and then answers `playback_preferences` as a best effort.
/// With something to save it defers `playback_preferences`, writes progress
/// `completed`, writes the settings, and answers the task. A deferred task
/// brings the Finish setting up card back on Home if a later step fails.
///
/// Progress goes first so a stale revision saves nothing: a 412 or 409, or
/// a state found finished after a lost write, ends the sheet without
/// saving, and the state is read again rather than replayed. Every write
/// names the profile the sheet was opened for.
@MainActor
@Observable
final class OnboardingIntroductionModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed
        /// Start watching or Skip went through.
        case finished
        /// Another device finished or skipped meanwhile; nothing was saved.
        case finishedElsewhere
    }

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")
    static let qualityKey = "playback.preferred_quality"
    static let subtitleKey = "playback.subtitle_mode"

    private(set) var phase: Phase = .loading
    private(set) var qualitySpec: OnboardingSettingSpec?
    private(set) var subtitleSpec: OnboardingSettingSpec?
    var quality = "auto"
    var subtitleMode = "auto"
    private(set) var offersFavorites = false
    private(set) var welcomeMessage = ""
    private(set) var requireAck = false
    private(set) var isSaving = false
    private(set) var saveError: String?

    private let api: any OnboardingV2API
    /// Write `last_step: "introduction"` when the sheet shows, so a profile
    /// that leaves it unanswered gets the Finish setting up card instead of
    /// the sheet again. A replay from Settings or the card doesn't.
    private let marksShown: Bool
    /// The server keeps onboarding tasks (`tasks` capability).
    private let tasks: Bool
    private let activeProfileId: @MainActor () -> String?
    private var session: APIv2OnboardingSession?
    private var profileId: String?
    /// The introduction was already finished when the sheet opened: a
    /// replay, which saves choices but writes no progress.
    private var isReplay = false
    /// This sheet's own progress write went through.
    private var progressSaved = false

    init(api: any OnboardingV2API = SiloAPI.shared, marksShown: Bool, tasks: Bool,
         activeProfileId: @escaping @MainActor () -> String? = { AuthService.shared.profileId }) {
        self.api = api
        self.marksShown = marksShown
        self.tasks = tasks
        self.activeProfileId = activeProfileId
    }

    var anyDeviceOverride: Bool {
        qualitySpec?.deviceOverride == true || subtitleSpec?.deviceOverride == true
    }

    func load() async {
        phase = .loading
        do {
            var read = try await api.onboardingRead(surface: OnboardingSurface.phone, compact: true)
            guard let step = read.flow?.steps.first(where: { $0.kind == "sheet" }) else {
                throw OnboardingIntroductionError.noSheet
            }
            let specs = step.settings ?? []
            qualitySpec = specs.first { $0.key == Self.qualityKey }
            subtitleSpec = specs.first { $0.key == Self.subtitleKey }
            quality = qualitySpec.flatMap { $0.value ?? $0.default } ?? "auto"
            subtitleMode = subtitleSpec.flatMap { $0.value ?? $0.default } ?? "auto"
            offersFavorites = step.actions?.contains { $0.id == "favorites" } == true
            welcomeMessage = step.welcomeMessage ?? ""
            requireAck = step.requireAck == true
            profileId = read.auth.profileId
            isReplay = read.state.done
            if marksShown, !read.state.done, read.state.lastStep == nil {
                do {
                    read = try await api.onboardingWrite(
                        OnboardingProgressRequest(tourId: read.state.tourId, lastStep: "introduction",
                                                  completed: false, skipped: false),
                        session: read)
                } catch {
                    // The sheet still shows. The next write reads the state again
                    // and stops if it moved on.
                    Self.logger.error("Onboarding shown mark failed: \(String(describing: error), privacy: .public)")
                    session = nil
                    phase = .ready
                    return
                }
            }
            session = read
            phase = .ready
        } catch {
            Self.logger.error("Onboarding introduction load failed: \(String(describing: error), privacy: .public)")
            phase = .failed
        }
    }

    /// What Start watching would change.
    private var changes: [(key: String, value: String)] {
        var out: [(String, String)] = []
        if let spec = qualitySpec, quality != spec.value || spec.resolved == false { out.append((spec.key, quality)) }
        if let spec = subtitleSpec, subtitleMode != spec.value || spec.resolved == false {
            out.append((spec.key, subtitleMode))
        }
        return out
    }

    @discardableResult
    func startWatching() async -> Bool {
        guard !isSaving, phase == .ready else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        let toSave = changes
        do {
            if toSave.isEmpty {
                guard try await finishProgress(skipped: false) else { return true }
                try? await writeTask(.answered)
            } else {
                try await writeTask(.deferred)
                guard try await finishProgress(skipped: false) else { return true }
                for change in toSave {
                    try await writeSetting(key: change.key, value: change.value)
                }
                try await writeTask(.answered)
            }
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction save failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    /// Skip saves no choices. Skipping a replay that a TV's deferral brought
    /// back dismisses that deferral, so the card doesn't return.
    @discardableResult
    func skip() async -> Bool {
        guard !isSaving, !requireAck, phase == .ready else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            if isReplay {
                try? await writeTask(.dismissed)
            } else {
                guard try await finishProgress(skipped: true) else { return true }
            }
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction skip failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    /// Progress `completed` or `skipped`, once. Returns false, with the
    /// phase `.finishedElsewhere`, when the state moved on without this
    /// sheet: a 412 or 409, or a re-read (after a write whose reply never
    /// came) that finds the introduction finished. Nothing is saved then.
    private func finishProgress(skipped: Bool) async throws -> Bool {
        if isReplay || progressSaved { return true }
        let current: APIv2OnboardingSession
        if let held = session {
            current = held
        } else {
            current = try await api.onboardingRead(surface: nil, compact: false)
            try checkOwner(current.auth.profileId)
            if current.state.done {
                phase = .finishedElsewhere
                return false
            }
        }
        session = nil
        do {
            session = try await api.onboardingWrite(
                OnboardingProgressRequest(tourId: current.state.tourId, lastStep: nil, completed: !skipped, skipped: skipped),
                session: current)
        } catch where Self.isStale(error) {
            phase = .finishedElsewhere
            return false
        }
        progressSaved = true
        return true
    }

    private func writeTask(_ state: OnboardingTaskState) async throws {
        guard tasks else { return }
        try checkOwner(profileId)
        try await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: state, surface: nil)
    }

    private func writeSetting(key: String, value: String) async throws {
        guard let profileId else { throw OnboardingIntroductionError.profileChanged }
        try checkOwner(profileId)
        try await api.writeProfileSetting(key: key, value: value, profileId: profileId)
    }

    /// The sheet only ever writes for the profile it was opened for.
    private func checkOwner(_ owner: String?) throws {
        guard let owner, owner == profileId, activeProfileId() == owner else {
            throw OnboardingIntroductionError.profileChanged
        }
    }

    /// The server's answer to a stale revision (412) or a tour that is no
    /// longer current (409).
    static func isStale(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.problem(let problem): return problem.status == 412 || problem.status == 409
        case APIv2Error.httpStatus(let status): return status == 412 || status == 409
        case OnboardingProgressError.tourChanged: return true
        default: return false
        }
    }
}

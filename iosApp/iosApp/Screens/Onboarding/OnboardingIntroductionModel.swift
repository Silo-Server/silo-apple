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
    /// `PUT /settings/values/{key}` at profile scope.
    func writeProfileSetting(key: String, value: String) async throws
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

    nonisolated func writeProfileSetting(key: String, value: String) async throws {
        guard let settingKey = SettingKey(rawValue: key) else { throw OnboardingIntroductionError.unknownSetting }
        try await putValue(key: settingKey, scope: .profile, value: .string(value))
    }
}

enum OnboardingIntroductionError: LocalizedError, Equatable {
    /// The sheet names a setting this build doesn't know.
    case unknownSetting
    /// The flow had no `sheet` step.
    case noSheet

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
/// `completed` (a stale revision then saves nothing), writes the settings,
/// and answers the task. A deferred task brings the Finish setting up card
/// back on Home if a later step fails.
@MainActor
@Observable
final class OnboardingIntroductionModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed
        /// Start watching or Skip went through.
        case finished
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
    private var session: APIv2OnboardingSession?
    private var alreadyDone = false

    init(api: any OnboardingV2API = SiloAPI.shared, marksShown: Bool) {
        self.api = api
        self.marksShown = marksShown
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
            alreadyDone = read.state.done
            if marksShown, !read.state.done, read.state.lastStep == nil {
                do {
                    read = try await api.onboardingWrite(
                        OnboardingProgressRequest(tourId: read.state.tourId, lastStep: "introduction",
                                                  completed: false, skipped: false),
                        session: read)
                } catch {
                    // The sheet still shows; the next write reads again.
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
                try await finishProgress(skipped: false)
                try? await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: .answered, surface: nil)
            } else {
                try await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: .deferred, surface: nil)
                try await finishProgress(skipped: false)
                for change in toSave {
                    try await api.writeProfileSetting(key: change.key, value: change.value)
                }
                try await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: .answered, surface: nil)
            }
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction save failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    @discardableResult
    func skip() async -> Bool {
        guard !isSaving, !requireAck else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await finishProgress(skipped: true)
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction skip failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    /// Progress `completed` or `skipped`, once. A replay of a finished
    /// introduction writes no progress. After a failed write the next
    /// attempt reads the state again rather than reuse the spent tag.
    private func finishProgress(skipped: Bool) async throws {
        if alreadyDone { return }
        let current: APIv2OnboardingSession
        if let held = session {
            current = held
        } else {
            current = try await api.onboardingRead(surface: nil, compact: false)
            if current.state.done {
                alreadyDone = true
                return
            }
        }
        session = nil
        session = try await api.onboardingWrite(
            OnboardingProgressRequest(tourId: current.state.tourId, lastStep: nil, completed: !skipped, skipped: skipped),
            session: current)
        alreadyDone = true
    }
}

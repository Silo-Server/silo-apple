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

/// The introduction's steps, in the order the maintainer set (C2,
/// "Three-step introduction"): playback settings, then bringing watch
/// history, then picking favorites.
enum OnboardingIntroStep: String, CaseIterable, Equatable {
    case playback
    case watchHistory = "watch_history"
    case favorites

    /// The task the step answers, or dismisses on Not now.
    var taskID: String {
        switch self {
        case .playback: OnboardingTaskID.playbackPreferences
        case .watchHistory: OnboardingTaskID.watchHistory
        case .favorites: OnboardingTaskID.favorites
        }
    }

    /// The steps this app can run. A step the server offers that isn't
    /// here is left out, like one the server doesn't offer.
    static let supported: Set<Self> = [.playback, .favorites]

    /// The steps a compact flow's sheet offers, in step order: playback
    /// when it carries a setting this app knows, then each action.
    static func offered(settings: [OnboardingSettingSpec], actions: [OnboardingSheetAction],
                        supported: Set<Self> = supported) -> [Self] {
        let keys = Set(settings.map(\.key))
        let ids = Set(actions.map(\.id))
        return allCases.filter { step in
            guard supported.contains(step) else { return false }
            if step == .playback {
                return keys.contains(OnboardingIntroductionModel.qualityKey)
                    || keys.contains(OnboardingIntroductionModel.subtitleKey)
            }
            return ids.contains(step.rawValue)
        }
    }
}

/// The compact introduction: a welcome, then up to three steps (playback
/// settings, Bring your watch history, Pick favorites), each left out when
/// the server doesn't offer it. Every step has Not now, which dismisses
/// its task and moves on, and Start watching, which ends the introduction
/// keeping what was saved. Closing the sheet is Skip.
///
/// Start watching on the playback step saves its choices in the order the
/// server documents, so a failure at any point can be recovered: with
/// nothing to save it writes progress `completed` and then answers
/// `playback_preferences` as a best effort. With something to save it
/// defers `playback_preferences`, writes progress `completed`, writes the
/// settings, and answers the task. A deferred task brings the Finish
/// setting up card back on Home if a later write fails. Next saves the
/// same way without the progress write, which comes when the
/// introduction ends.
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
        /// The introduction ended: Start watching, the last step, or Skip.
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
    /// The steps to walk, in order. Empty leaves just the welcome.
    private(set) var steps: [OnboardingIntroStep] = []
    private(set) var stepIndex = 0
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
    private let supportedSteps: Set<OnboardingIntroStep>
    private let activeProfileId: @MainActor () -> String?
    private var session: APIv2OnboardingSession?
    private var profileId: String?
    /// The introduction was already finished when the sheet opened: a
    /// replay, which saves choices but writes no progress.
    private var isReplay = false
    /// This sheet's own progress write went through.
    private var progressSaved = false
    /// Taps on a step's buttons count only this long after the step shows,
    /// so one double tap can't also answer the next step.
    private let tapGuard: Duration
    private var stepShownAt: ContinuousClock.Instant

    init(api: any OnboardingV2API = SiloAPI.shared, marksShown: Bool, tasks: Bool,
         supportedSteps: Set<OnboardingIntroStep> = OnboardingIntroStep.supported,
         tapGuard: Duration = .milliseconds(500),
         activeProfileId: @escaping @MainActor () -> String? = { AuthService.shared.profileId }) {
        self.api = api
        self.marksShown = marksShown
        self.tasks = tasks
        self.supportedSteps = supportedSteps
        self.tapGuard = tapGuard
        // The first step takes taps at once: nothing came before it.
        self.stepShownAt = ContinuousClock.now - tapGuard
        self.activeProfileId = activeProfileId
    }

    /// A tap on a step's button counts: the step has shown long enough.
    private var takesTaps: Bool { ContinuousClock.now - stepShownAt >= tapGuard }

    /// The quality choices to show: up to the administrator's `max`, plus the
    /// stored choice even when it is above it.
    var qualityOptions: [OnboardingSettingOption] {
        guard let spec = qualitySpec else { return [] }
        let options = spec.options ?? []
        guard let max = spec.max else { return options }
        return options.filter { !Self.isAbove($0.value, max) || $0.value == quality }
    }

    /// The administrator's quality limit, when some option is above it.
    var qualityMax: OnboardingSettingOption? {
        guard let spec = qualitySpec, let max = spec.max,
              (spec.options ?? []).contains(where: { Self.isAbove($0.value, max) }) else { return nil }
        return spec.options?.first { $0.value == max } ?? OnboardingSettingOption(value: max, label: max)
    }

    /// Whether quality `value` is above `max`. Auto never is; Original is
    /// above any resolution.
    static func isAbove(_ value: String, _ max: String) -> Bool {
        func rank(_ v: String) -> Int? {
            let lower = v.lowercased()
            if lower == "auto" { return nil }
            if lower == "original" { return Int.max }
            if lower == "4k" { return 2160 }
            return Int(lower.trimmingCharacters(in: CharacterSet(charactersIn: "p")))
        }
        guard let v = rank(value), let m = rank(max) else { return false }
        return v > m
    }

    var anyDeviceOverride: Bool {
        qualitySpec?.deviceOverride == true || subtitleSpec?.deviceOverride == true
    }

    var currentStep: OnboardingIntroStep? {
        steps.indices.contains(stepIndex) ? steps[stepIndex] : nil
    }

    /// Not now on the last step ends the introduction, like Start watching.
    var isLastStep: Bool { stepIndex >= steps.count - 1 }

    var offersFavorites: Bool { steps.contains(.favorites) }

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
            steps = OnboardingIntroStep.offered(settings: specs, actions: step.actions ?? [],
                                                supported: supportedSteps)
            stepIndex = 0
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
            // Reopened after it was left unanswered: resume at the first step
            // still open. With none left, the introduction is complete.
            if !marksShown, !read.state.done, read.state.lastStep != nil, tasks {
                let settled = Set((try? await api.onboardingTasks())?
                    .filter { ($0.knownState ?? .deferred) >= .dismissed }
                    .map(\.id) ?? [])
                steps = steps.filter { !settled.contains($0.taskID) }
            }
            // No step left (or none offered: the server couldn't read the
            // settings and nothing else applies): the introduction is complete.
            if steps.isEmpty {
                phase = .ready
                isSaving = true
                _ = await endAfterLastStep()
                isSaving = false
                return
            }
            phase = .ready
        } catch {
            Self.logger.error("Onboarding introduction load failed: \(String(describing: error), privacy: .public)")
            phase = .failed
        }
    }

    /// What the playback step would change.
    private var changes: [(key: String, value: String)] {
        var out: [(String, String)] = []
        if let spec = qualitySpec, quality != spec.value { out.append((spec.key, quality)) }
        if let spec = subtitleSpec, subtitleMode != spec.value {
            out.append((spec.key, subtitleMode))
        }
        return out
    }

    /// Next on the playback step: saves its choices and answers its task,
    /// then shows the next step. On the last step it is Start watching.
    func next() async {
        guard !isSaving, phase == .ready, currentStep == .playback, takesTaps else { return }
        if isLastStep {
            await startWatching()
            return
        }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await savePlayback(progressFirst: false)
            guard phase == .ready else { return }
            advance()
        } catch {
            Self.logger.error("Onboarding playback save failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
        }
    }

    /// Start watching: ends the introduction now. On the playback step it
    /// saves the choices first; later steps keep what was already saved,
    /// and steps not reached get no task write.
    @discardableResult
    func startWatching() async -> Bool {
        guard !isSaving, phase == .ready, takesTaps else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            if currentStep == .playback {
                try await savePlayback(progressFirst: true)
                if phase == .finishedElsewhere { return true }
            } else {
                guard try await finishProgress(skipped: false) else { return true }
            }
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction save failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    /// Not now: the step's task becomes `dismissed`, so Getting started can
    /// still offer it, and the next step shows. On the last step the
    /// introduction ends as Start watching ends it, without saving the
    /// step. Returns true when the introduction ended.
    @discardableResult
    func notNow() async -> Bool {
        guard !isSaving, phase == .ready, let step = currentStep, takesTaps else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await writeTask(step.taskID, .dismissed)
        } catch {
            // Getting started still offers the step; moving on matters more.
            Self.logger.error("Onboarding step dismissal failed: \(String(describing: error), privacy: .public)")
        }
        guard isLastStep else {
            advance()
            return false
        }
        return await endAfterLastStep()
    }

    /// A step's own screen (Bring your watch history, Pick favorites) did
    /// its work and recorded the task. Shows the next step, or ends the
    /// introduction after the last. Returns true when it ended.
    @discardableResult
    func stepFinished() async -> Bool {
        guard !isSaving, phase == .ready, currentStep != nil else { return false }
        guard isLastStep else {
            advance()
            return false
        }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        return await endAfterLastStep()
    }

    private func endAfterLastStep() async -> Bool {
        do {
            guard try await finishProgress(skipped: false) else { return true }
            phase = .finished
            return true
        } catch {
            Self.logger.error("Onboarding introduction finish failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.onboardingIntroSaveFailed)
            return false
        }
    }

    private func advance() {
        saveError = nil
        stepIndex = min(stepIndex + 1, max(steps.count - 1, 0))
        stepShownAt = .now
    }

    /// Next's freshness check: `last_step` again under the state's tag,
    /// before any setting is written. A profile finished on another device
    /// answers 412 (or a re-read finds it done) and nothing is saved.
    private func confirmStillOpen() async throws -> Bool {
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
                OnboardingProgressRequest(tourId: current.state.tourId, lastStep: "introduction",
                                          completed: false, skipped: false),
                session: current)
        } catch where Self.isStale(error) {
            phase = .finishedElsewhere
            return false
        }
        return true
    }

    /// The playback step's writes. With `progressFirst` (Start watching)
    /// the progress write follows the deferral; otherwise (Next) it waits
    /// for the end of the introduction. A stale state sets the phase to
    /// `.finishedElsewhere` and saves nothing.
    private func savePlayback(progressFirst: Bool) async throws {
        let toSave = changes
        if toSave.isEmpty {
            if progressFirst {
                guard try await finishProgress(skipped: false) else { return }
            }
            try? await writeTask(OnboardingTaskID.playbackPreferences, .answered)
            return
        }
        try await writeTask(OnboardingTaskID.playbackPreferences, .deferred)
        if progressFirst {
            guard try await finishProgress(skipped: false) else { return }
        } else {
            guard try await confirmStillOpen() else { return }
        }
        for change in toSave {
            try await writeSetting(key: change.key, value: change.value)
        }
        try await writeTask(OnboardingTaskID.playbackPreferences, .answered)
    }

    /// Skip (closing the sheet) saves no choices. Skipping a replay that a
    /// TV's deferral brought back dismisses that deferral, so the card
    /// doesn't return.
    @discardableResult
    func skip() async -> Bool {
        guard !isSaving, !requireAck, phase == .ready else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            if isReplay {
                try? await writeTask(OnboardingTaskID.playbackPreferences, .dismissed)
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

    private func writeTask(_ id: String, _ state: OnboardingTaskState) async throws {
        guard tasks else { return }
        try checkOwner(profileId)
        try await api.onboardingWriteTask(id: id, state: state, surface: nil)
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

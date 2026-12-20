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
    /// `.null` clears a language back to its unset choice.
    func writeProfileSetting(key: String, value: SettingJSONValue, profileId: String) async throws
    /// Brings the player's cached settings up to date after the introduction
    /// saved, so the next title already plays the way the person chose.
    func refreshPlayerSettings() async
    /// The subtitle language the introduction saved (nil for None), for the
    /// screens that read it outside the player settings, such as a title's
    /// subtitle menu.
    func adoptSubtitleLanguage(_ code: String?) async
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

    nonisolated func writeProfileSetting(key: String, value: SettingJSONValue, profileId: String) async throws {
        guard let settingKey = SettingKey(rawValue: key) else { throw OnboardingIntroductionError.unknownSetting }
        try await putValue(key: settingKey, scope: .profile, value: value, profileId: profileId)
    }

    nonisolated func refreshPlayerSettings() async {
        _ = await PlayerSettings.shared.refreshFromServer()
    }

    nonisolated func adoptSubtitleLanguage(_ code: String?) async {
        await MainActor.run { ProfilePrefsStore.shared.setPreferredSubtitleLanguage(code) }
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
/// "Three-step introduction"): How you watch, then bringing watch
/// history, then picking favorites.
enum OnboardingIntroStep: String, CaseIterable, Equatable {
    /// How you watch: audio language, subtitles, and skipping intros and
    /// recaps. Never quality (21 Dec): nobody is nudged off Auto.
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
    static let supported: Set<Self> = [.playback, .watchHistory, .favorites]

    /// The steps a compact flow's sheet offers, in step order: How you
    /// watch when it carries a setting this app knows, then each action.
    static func offered(settings: [OnboardingSettingSpec], actions: [OnboardingSheetAction],
                        supported: Set<Self> = supported) -> [Self] {
        let keys = Set(settings.map(\.key))
        let ids = Set(actions.map(\.id))
        return allCases.filter { step in
            guard supported.contains(step) else { return false }
            if step == .playback {
                return !keys.isDisjoint(with: OnboardingIntroductionModel.howYouWatchKeys)
            }
            return ids.contains(step.rawValue)
        }
    }
}

/// The compact introduction: a welcome, then up to three steps (How you
/// watch, Bring your watch history, Pick favorites), each left out when
/// the server doesn't offer it. Every step has Not now, which dismisses
/// its task and moves on, and Start watching, which ends the introduction
/// keeping what was saved. Closing the sheet is Skip.
///
/// Start watching on the How you watch step saves its choices in the order the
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
    static let audioLanguageKey = "playback.audio_language"
    static let subtitleKey = "playback.subtitle_mode"
    static let subtitleLanguageKey = "playback.subtitle_language"
    static let introSkipKey = "playback.intro_skip_mode"
    static let recapSkipKey = "playback.auto_skip_recap"
    /// How you watch's settings, in the order the step shows them. The
    /// introduction never asks about quality.
    static let howYouWatchKeys: [String] = [audioLanguageKey, subtitleKey, subtitleLanguageKey,
                                            introSkipKey, recapSkipKey]

    private(set) var phase: Phase = .loading
    /// How you watch's specs the server sent, by key. A skip switch is here
    /// only when the server has that kind of marker.
    private(set) var specs: [String: OnboardingSettingSpec] = [:]
    /// The current choice per key. "" is an unset language: Original
    /// language for audio, None for subtitles.
    private(set) var values: [String: String] = [:]
    /// The values the step opened with: only a choice that differs is
    /// written, and a switch turned back off returns to its own.
    private var initialValues: [String: String] = [:]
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

    func spec(_ key: String) -> OnboardingSettingSpec? { specs[key] }

    func value(_ key: String) -> String { values[key] ?? "" }

    /// A select or language choice. Ignored for a key the step doesn't show.
    func setValue(_ value: String, for key: String) {
        guard specs[key] != nil else { return }
        values[key] = value
    }

    /// A switch is on at its second option. Any other value, such as intro
    /// skip `never`, shows as off.
    func isOn(_ key: String) -> Bool {
        guard let on = specs[key]?.options?.dropFirst().first else { return false }
        return value(key) == on.value
    }

    /// Turned on, a switch takes its second option. Turned off, it returns
    /// to the value it opened with when that was off (intro skip `never`
    /// stays `never`), else to its first option.
    func setOn(_ on: Bool, for key: String) {
        guard let options = specs[key]?.options, options.count >= 2 else { return }
        let initial = initialValues[key] ?? ""
        if on {
            values[key] = options[1].value
        } else {
            values[key] = initial != options[1].value ? initial : options[0].value
        }
    }

    /// The subtitle language shows only while subtitles can show.
    var showsSubtitleLanguage: Bool {
        specs[Self.subtitleLanguageKey] != nil && value(Self.subtitleKey) != "off"
    }

    var offersSkips: Bool {
        specs[Self.introSkipKey] != nil || specs[Self.recapSkipKey] != nil
    }

    var anyDeviceOverride: Bool {
        specs.values.contains { $0.deviceOverride == true }
    }

    /// A spec's value as the step holds it: a language's absent value (or
    /// the original-language sentinel) is "" (unset); anything else falls
    /// back to the spec's default.
    static func openingValue(_ spec: OnboardingSettingSpec) -> String {
        if spec.control == "language" {
            guard let value = spec.value, !PlaybackPrefSentinel.isOriginalLanguage(value) else { return "" }
            return value
        }
        return spec.value ?? spec.default ?? spec.options?.first?.value ?? ""
    }

    /// What a choice writes: an unset language is `null`, a switch over
    /// `false`/`true` (recap skip) a JSON boolean, anything else a string.
    static func jsonValue(_ value: String, spec: OnboardingSettingSpec) -> SettingJSONValue {
        if spec.control == "language", value.isEmpty { return .null }
        if spec.control == "toggle",
           Set((spec.options ?? []).map(\.value)) == ["false", "true"],
           value == "true" || value == "false" {
            return .bool(value == "true")
        }
        return .string(value)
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
            let sent = (step.settings ?? []).filter { Self.howYouWatchKeys.contains($0.key) }
            specs = Dictionary(sent.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            initialValues = specs.mapValues(Self.openingValue)
            values = initialValues
            steps = OnboardingIntroStep.offered(settings: sent, actions: step.actions ?? [],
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

    /// What How you watch would change, in the order the step shows it.
    private var changes: [(key: String, value: SettingJSONValue)] {
        Self.howYouWatchKeys.compactMap { key in
            guard let spec = specs[key], value(key) != initialValues[key] else { return nil }
            return (key, Self.jsonValue(value(key), spec: spec))
        }
    }

    /// Next on the How you watch step: saves its choices and answers its task,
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

    /// Start watching: ends the introduction now. On How you watch it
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

    /// How you watch's writes. With `progressFirst` (Start watching)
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
        var saved: [(key: String, value: SettingJSONValue)] = []
        do {
            for change in toSave {
                try await writeSetting(key: change.key, value: change.value)
                saved.append(change)
            }
        } catch {
            // What did save takes effect now, even though the step failed.
            await adopt(saved)
            throw error
        }
        await adopt(saved)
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

    /// Brings the app's cached settings up to date with what was saved, so
    /// the next title plays as chosen.
    private func adopt(_ saved: [(key: String, value: SettingJSONValue)]) async {
        guard !saved.isEmpty else { return }
        if let subtitleLanguage = saved.first(where: { $0.key == Self.subtitleLanguageKey }) {
            if case .string(let code) = subtitleLanguage.value {
                await api.adoptSubtitleLanguage(code)
            } else {
                await api.adoptSubtitleLanguage(nil)
            }
        }
        await api.refreshPlayerSettings()
    }

    private func writeTask(_ id: String, _ state: OnboardingTaskState) async throws {
        guard tasks else { return }
        try checkOwner(profileId)
        try await api.onboardingWriteTask(id: id, state: state, surface: nil)
    }

    private func writeSetting(key: String, value: SettingJSONValue) async throws {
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

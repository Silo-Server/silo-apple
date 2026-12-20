import Foundation
import XCTest
@testable import Silo

/// Onboarding v2 on iPhone, iPad and Mac (contract C2): the compact
/// introduction's save order, its recovery, the Finish setting up card's
/// rules, and the gate choosing the sheet over the tour.
@MainActor
final class OnboardingIntroductionTests: XCTestCase {
    private var server = OnboardingServerStub()

    override func setUp() {
        super.setUp()
        server = OnboardingServerStub()
        server.setCapabilities(#"{"available":true,"revision_guarded":true,"compact_flow":true,"tasks":true}"#)
        sheet(quality: "1080p", subtitles: "auto")
    }

    private func sheet(quality: String, subtitles: String, max: String? = nil,
                       actions: String = #"[{"id":"favorites","route":"/taste-seed"}]"#) {
        let resolved = max.map { #","max":"\#($0)""# } ?? ""
        server.setFlow(steps: """
        [{"id":"introduction","kind":"sheet",
          "settings":[
            {"target":"setting","key":"playback.preferred_quality","control":"segmented",
             "options":[{"value":"auto","label":"Auto"},{"value":"1080p","label":"1080p"},{"value":"2160p","label":"4K"}],
             "default":"auto","value":"\(quality)"\(resolved)},
            {"target":"setting","key":"playback.subtitle_mode","control":"select",
             "options":[{"value":"auto","label":"Only for foreign audio"},{"value":"always","label":"Always on"}],
             "default":"auto","value":"\(subtitles)"}],
          "actions":\(actions),
          "welcome_message":"","require_ack":false}]
        """)
    }

    private func api(failingSettings: Bool = false) async throws -> StubV2API {
        let tokens = try await OnboardingServerStub.tokenStore(testCase: self)
        let http = HTTPClient(session: server.makeSession(), tokenStore: tokens)
        return StubV2API(client: APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false }),
                         server: server, failSettings: failingSettings)
    }

    // MARK: Introduction

    func testShowingTheSheetMarksItAndReadsTheValues() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.quality, "1080p")
        XCTAssertEqual(model.subtitleMode, "auto")
        XCTAssertTrue(model.offersFavorites)
        XCTAssertEqual(model.steps, [.playback, .favorites])
        XCTAssertEqual(model.currentStep, .playback)
        XCTAssertEqual(server.events, ["progress:introduction:progress"])
    }

    // MARK: Steps

    /// Playback, then watch history, then favorites, whatever order the
    /// actions come in; a step the server or the app doesn't offer is left out.
    func testStepsFollowTheFixedOrderAndWhatIsOffered() throws {
        let quality = try JSONDecoder().decode(OnboardingSettingSpec.self, from: Data(#"""
        {"target":"setting","key":"playback.preferred_quality","control":"segmented","default":"auto"}
        """#.utf8))
        let actions = [OnboardingSheetAction(id: "favorites", route: "/taste-seed"),
                       OnboardingSheetAction(id: "watch_history", route: "/history-import"),
                       OnboardingSheetAction(id: "something_new", route: "/x")]
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [quality], actions: actions,
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.playback, .watchHistory, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [quality], actions: actions,
                                                   supported: [.playback, .favorites]),
                       [.playback, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [], actions: actions,
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.watchHistory, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [quality], actions: [],
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.playback])
    }

    /// Next saves the playback step without finishing; the introduction
    /// finishes when it ends.
    func testNextSavesPlaybackThenStartWatchingFinishes() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        await model.next()
        XCTAssertEqual(model.currentStep, .favorites)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "task:playback_preferences:deferred",
            // The freshness check before any setting is written.
            "progress:introduction:progress",
            "setting:playback.preferred_quality=2160p",
            "task:playback_preferences:answered",
        ])
        let ended = await model.startWatching()
        XCTAssertTrue(ended)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(server.events.last, "progress:none:completed")
        XCTAssertFalse(server.events.contains("task:favorites:dismissed"))
    }

    /// A failed save keeps the step on screen to try again.
    func testAFailedNextStaysOnTheStep() async throws {
        let failing = try await api(failingSettings: true)
        let model = OnboardingIntroductionModel(api: failing, marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.subtitleMode = "always"
        await model.next()
        XCTAssertEqual(model.currentStep, .playback)
        XCTAssertNotNil(model.saveError)
        XCTAssertFalse(server.events.contains { $0.hasSuffix(":completed") })
    }

    /// Not now dismisses the step and moves on; on the last step it ends
    /// the introduction as Start watching does, saving nothing.
    func testNotNowDismissesEachStepAndTheLastEnds() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        let endedFirst = await model.notNow()
        XCTAssertFalse(endedFirst)
        XCTAssertEqual(model.currentStep, .favorites)
        let endedLast = await model.notNow()
        XCTAssertTrue(endedLast)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "task:playback_preferences:dismissed",
            "task:favorites:dismissed",
            "progress:none:completed",
        ])
    }

    /// A step's own screen finishing the last step ends the introduction.
    func testFinishingTheLastStepEndsTheIntroduction() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        await model.next()
        let ended = await model.stepFinished()
        XCTAssertTrue(ended)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(server.events.last, "progress:none:completed")
    }

    /// With only the playback step, Next is Start watching.
    func testNextOnTheOnlyStepFinishes() async throws {
        sheet(quality: "1080p", subtitles: "auto", actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.steps, [.playback])
        XCTAssertTrue(model.isLastStep)
        await model.next()
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "progress:none:completed",
            "task:playback_preferences:answered",
        ])
    }

    func testStartWatchingWithNothingChangedFinishesThenAnswers() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        let saved = await model.startWatching()
        XCTAssertTrue(saved)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "progress:none:completed",
            "task:playback_preferences:answered",
        ])
    }

    /// Defer, finish, then the settings, then answer: a stale revision then saves nothing.
    func testStartWatchingWithChangesFollowsTheRecoverableOrder() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        let saved = await model.startWatching()
        XCTAssertTrue(saved)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "task:playback_preferences:deferred",
            "progress:none:completed",
            "setting:playback.preferred_quality=2160p",
            "task:playback_preferences:answered",
        ])
    }

    /// A failed settings write leaves the task deferred; a retry saves the
    /// settings without finishing again.
    func testAFailedSettingsWriteCanBeRetried() async throws {
        let failing = try await api(failingSettings: true)
        let model = OnboardingIntroductionModel(api: failing, marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.subtitleMode = "always"
        let first = await model.startWatching()
        XCTAssertFalse(first)
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(server.events.last, "progress:none:completed")

        failing.settingsFail.value = false
        let second = await model.startWatching()
        XCTAssertTrue(second)
        XCTAssertEqual(Array(server.events.suffix(2)), [
            "setting:playback.subtitle_mode=always",
            "task:playback_preferences:answered",
        ])
        XCTAssertEqual(server.events.filter { $0.hasSuffix(":completed") }.count, 1)
    }

    /// Choices above the administrator's limit are left out, except the
    /// stored one, and the limit is named.
    func testQualityAboveTheLimitIsLeftOut() async throws {
        sheet(quality: "2160p", subtitles: "auto", max: "1080p")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.qualityOptions.map(\.value), ["auto", "1080p", "2160p"], "the stored choice stays visible")
        XCTAssertEqual(model.qualityMax?.value, "1080p")
        model.quality = "1080p"
        XCTAssertEqual(model.qualityOptions.map(\.value), ["auto", "1080p"])
        XCTAssertFalse(OnboardingIntroductionModel.isAbove("auto", "720p"))
        XCTAssertTrue(OnboardingIntroductionModel.isAbove("original", "2160p"))
        XCTAssertFalse(OnboardingIntroductionModel.isAbove("720p", "1080p"))
    }

    /// The server couldn't read the settings: no playback step, no write
    /// for it, and a sheet with no steps finishes at once.
    func testASheetWithNoStepsFinishes() async throws {
        server.setFlow(steps: """
        [{"id":"introduction","kind":"sheet","actions":[],"welcome_message":"","require_ack":false}]
        """)
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.phase, .finished)
        XCTAssertTrue(server.events.contains("progress:none:completed"))
        XCTAssertFalse(server.events.contains { $0.hasPrefix("task:playback_preferences") })
    }

    func testSkipSavesNothingButTheSkip() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        let skipped = await model.skip()
        XCTAssertTrue(skipped)
        XCTAssertEqual(server.events, ["progress:introduction:progress", "progress:none:skipped"])
    }

    /// Reopened after it was finished: the choices save, progress doesn't move.
    func testAReplayWritesNoProgress() async throws {
        server.setState(lastStep: nil, done: true)
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        _ = await model.startWatching()
        XCTAssertFalse(server.events.contains { $0.hasPrefix("progress:") })
        XCTAssertTrue(server.events.contains("setting:playback.preferred_quality=2160p"))
    }

    /// Next checks the state is still open before writing a setting: a
    /// profile finished on another device saves nothing.
    func testNextSavesNothingOnceFinishedElsewhere() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        server.finishElsewhere()
        model.quality = "2160p"
        await model.next()
        XCTAssertEqual(model.phase, .finishedElsewhere)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("setting:") })
        XCTAssertFalse(server.events.contains("task:playback_preferences:answered"))
    }

    /// A second tap right after a step changes doesn't answer the next step.
    func testATapRightAfterAStepChangeIsIgnored() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                tapGuard: .seconds(30), activeProfileId: { "profile-1" })
        await model.load()
        await model.next()
        XCTAssertEqual(model.currentStep, .favorites)
        let ended = await model.notNow()
        XCTAssertFalse(ended)
        XCTAssertFalse(server.events.contains("task:favorites:dismissed"))
    }

    /// Reopened from Finish setting up: resume at the first step still open.
    func testResumingSkipsStepsAlreadySettled() async throws {
        server.setState(lastStep: "introduction", done: false)
        server.setTask("playback_preferences", state: "answered")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.steps, [.favorites])
        XCTAssertEqual(model.phase, .ready)
    }

    /// With every step settled, resuming completes the introduction and closes.
    func testResumingWithNothingLeftCompletes() async throws {
        server.setState(lastStep: "introduction", done: false)
        server.setTask("playback_preferences", state: "answered")
        server.setTask("favorites", state: "dismissed")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.phase, .finished)
        XCTAssertTrue(server.events.contains("progress:none:completed"))
    }

    // MARK: Finish setting up

    private func state(done: Bool, lastStep: String? = nil, skipped: Bool = false) -> OnboardingState {
        OnboardingState(tourId: "tour", lastStep: lastStep, completedAt: done && !skipped ? "x" : nil,
                        skippedAt: skipped ? "x" : nil, done: done)
    }

    private func task(_ id: String, _ state: String, surface: String? = nil) -> OnboardingTask {
        OnboardingTask(id: id, state: state, surface: surface, updatedAt: nil)
    }

    func testFinishSetupRules() {
        typealias Store = OnboardingFinishSetupStore
        // Shown, then left unanswered.
        XCTAssertEqual(Store.reason(state: state(done: false, lastStep: "introduction"), tasks: []), .interrupted)
        // A TV deferred the playback preferences.
        XCTAssertEqual(Store.reason(state: state(done: true), tasks: [task("playback_preferences", "deferred", surface: "tv")]),
                       .deferred)
        // Answered, or explicitly skipped: no card.
        XCTAssertNil(Store.reason(state: state(done: true), tasks: [task("playback_preferences", "answered")]))
        XCTAssertNil(Store.reason(state: state(done: true, skipped: true), tasks: [task("playback_preferences", "deferred")]))
        // The phone's dismissed tip retires only an unanswered introduction.
        XCTAssertNil(Store.reason(state: state(done: false, lastStep: "introduction"),
                                  tasks: [task("tip.finish_setup", "dismissed", surface: "phone")]))
        XCTAssertEqual(Store.reason(state: state(done: false, lastStep: "introduction"),
                                    tasks: [task("tip.finish_setup", "dismissed", surface: "web")]), .interrupted)
        XCTAssertEqual(Store.reason(state: state(done: true), tasks: [
            task("tip.finish_setup", "dismissed", surface: "phone"), task("playback_preferences", "deferred")]), .deferred)
    }

    /// Another device finished first: the stale revision ends the sheet and
    /// nothing is saved, on this try or a later one.
    func testAStaleRevisionSavesNothing() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        server.finishElsewhere()
        model.quality = "2160p"
        let closed = await model.startWatching()
        XCTAssertTrue(closed)
        XCTAssertEqual(model.phase, .finishedElsewhere)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("setting:") })
        XCTAssertFalse(server.events.contains("task:playback_preferences:answered"))
    }

    /// A write whose reply never came, then a re-read showing it finished:
    /// stop, don't replay the choices.
    func testAStateFoundDoneAfterALostWriteSavesNothing() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        server.failNextWrite()
        let first = await model.startWatching()
        XCTAssertFalse(first)
        server.finishElsewhere()
        let second = await model.startWatching()
        XCTAssertTrue(second)
        XCTAssertEqual(model.phase, .finishedElsewhere)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("setting:") })
    }

    /// Without the `tasks` capability nothing touches tasks.
    func testWithoutTasksTheSheetStillSaves() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: false,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.quality = "2160p"
        let saved = await model.startWatching()
        XCTAssertTrue(saved)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress", "progress:none:completed", "setting:playback.preferred_quality=2160p",
        ])
    }

    /// A switch to another profile mid-save writes nothing for the new one.
    func testAProfileSwitchStopsTheSave() async throws {
        var active = "profile-1"
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                activeProfileId: { active })
        await model.load()
        active = "profile-2"
        model.quality = "2160p"
        let saved = await model.startWatching()
        XCTAssertFalse(saved)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("setting:") || $0.hasPrefix("task:") })
    }

    /// Skipping a replay the TV's deferral brought back dismisses the deferral.
    func testSkippingAReplayDismissesADeferral() async throws {
        server.setState(lastStep: nil, done: true)
        server.setTask("playback_preferences", state: "deferred", surface: "tv")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        _ = await model.skip()
        XCTAssertEqual(server.events, ["task:playback_preferences:dismissed"])
    }

    // MARK: Gate

    #if !os(tvOS)
    private func gate(_ api: any OnboardingV2API, store: OnboardingFinishSetupStore) -> OnboardingTourGateModel {
        OnboardingTourGateModel(api: SiloAPI.shared, v2: api, finishSetup: store,
                                activeServerId: { nil }, activeProfileId: { "profile-1" }, activeAccountId: { nil })
    }

    func testGateShowsTheSheetForANewProfile() async throws {
        let store = OnboardingFinishSetupStore(api: try await api())
        let model = gate(try await api(), store: store)
        await model.check(profileId: "profile-1")
        XCTAssertTrue(model.showIntroduction)
        XCTAssertFalse(model.showTour)
        XCTAssertTrue(store.isAvailable)
        XCTAssertFalse(store.isOffered)
    }

    func testGateOffersFinishSetupAfterAnUnansweredSheet() async throws {
        server.setState(lastStep: "introduction", done: false)
        let store = OnboardingFinishSetupStore(api: try await api())
        let model = gate(try await api(), store: store)
        await model.check(profileId: "profile-1")
        XCTAssertFalse(model.showIntroduction)
        XCTAssertTrue(store.isOffered)
    }

    func testGateOffersFinishSetupAfterATVDeferred() async throws {
        server.setState(lastStep: nil, done: true)
        server.setTask("playback_preferences", state: "deferred", surface: "tv")
        let store = OnboardingFinishSetupStore(api: try await api())
        let model = gate(try await api(), store: store)
        await model.check(profileId: "profile-1")
        XCTAssertFalse(model.showIntroduction)
        XCTAssertTrue(store.isOffered)
    }

    func testDismissingTheCardRetiresItsReason() async throws {
        let store = OnboardingFinishSetupStore(api: try await api())
        store.tasksAvailable = true
        store.offer(.interrupted)
        await store.dismiss()
        XCTAssertFalse(store.isOffered)
        store.offer(.deferred)
        await store.dismiss()
        XCTAssertEqual(server.events, ["task:tip.finish_setup:dismissed", "task:playback_preferences:dismissed"])
    }

    func testNoCardWithoutTasks() async throws {
        server.setCapabilities(#"{"available":true,"compact_flow":true}"#)
        server.setState(lastStep: "introduction", done: false)
        let store = OnboardingFinishSetupStore(api: try await api())
        let model = gate(try await api(), store: store)
        await model.check(profileId: "profile-1")
        XCTAssertFalse(model.showIntroduction)
        XCTAssertFalse(model.showTour)
        XCTAssertFalse(store.isOffered)
    }

    /// A capabilities read that fails (not a 404) shows nothing, never the tour.
    func testAFailedCapabilitiesReadShowsNothing() async throws {
        server.setState(lastStep: "introduction", done: false)
        let store = OnboardingFinishSetupStore(api: try await api())
        let model = gate(FailingCapabilities(base: try await api()), store: store)
        await model.check(profileId: "profile-1")
        XCTAssertFalse(model.showTour)
        XCTAssertFalse(model.showIntroduction)
    }
    #endif
}

/// The real v2 client against the stub, with the settings write recorded
/// (and optionally failing) instead of sent.
private struct StubV2API: OnboardingV2API {
    final class Flag: @unchecked Sendable { var value: Bool; init(_ value: Bool) { self.value = value } }

    let client: APIv2Client
    let server: OnboardingServerStub
    let settingsFail: Flag

    init(client: APIv2Client, server: OnboardingServerStub, failSettings: Bool) {
        self.client = client
        self.server = server
        self.settingsFail = Flag(failSettings)
    }

    func onboardingCapabilities() async throws -> OnboardingCapabilities { try await client.onboardingCapabilities() }
    func onboardingRead(surface: String?, compact: Bool) async throws -> APIv2OnboardingSession {
        try await client.onboardingRead(surface: surface, compact: compact)
    }
    func onboardingWrite(_ request: OnboardingProgressRequest, session: APIv2OnboardingSession) async throws -> APIv2OnboardingSession {
        try await client.onboardingWrite(request, session: session)
    }
    func onboardingTasks() async throws -> [OnboardingTask] { try await client.onboardingTasks() }
    func onboardingWriteTask(id: String, state: OnboardingTaskState, surface: String?) async throws -> OnboardingTask {
        try await client.onboardingWriteTask(id: id, state: state, surface: surface)
    }
    func writeProfileSetting(key: String, value: String, profileId: String) async throws {
        if settingsFail.value { throw URLError(.notConnectedToInternet) }
        server.record("setting:\(key)=\(value)")
    }
}

/// Capabilities fail with a 503; everything else as the stub.
private struct FailingCapabilities: OnboardingV2API {
    let base: StubV2API
    func onboardingCapabilities() async throws -> OnboardingCapabilities { throw APIv2Error.httpStatus(503) }
    func onboardingRead(surface: String?, compact: Bool) async throws -> APIv2OnboardingSession {
        try await base.onboardingRead(surface: surface, compact: compact)
    }
    func onboardingWrite(_ request: OnboardingProgressRequest, session: APIv2OnboardingSession) async throws -> APIv2OnboardingSession {
        try await base.onboardingWrite(request, session: session)
    }
    func onboardingTasks() async throws -> [OnboardingTask] { try await base.onboardingTasks() }
    func onboardingWriteTask(id: String, state: OnboardingTaskState, surface: String?) async throws -> OnboardingTask {
        try await base.onboardingWriteTask(id: id, state: state, surface: surface)
    }
    func writeProfileSetting(key: String, value: String, profileId: String) async throws {
        try await base.writeProfileSetting(key: key, value: value, profileId: profileId)
    }
}

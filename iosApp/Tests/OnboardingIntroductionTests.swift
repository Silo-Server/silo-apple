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
        sheet()
    }

    private typealias Keys = OnboardingIntroductionModel

    /// The How you watch sheet (C2, 21 Dec). A nil language is unset (no
    /// `value`); a nil skip leaves that switch out, as a server without
    /// those markers does.
    private func sheet(audio: String? = nil, subtitles: String = "auto", subtitleLanguage: String? = "en",
                       introSkip: String? = "ask", recapSkip: String? = "false",
                       extraSettings: String = "",
                       actions: String = #"[{"id":"favorites","route":"/taste-seed"}]"#) {
        func value(_ v: String?) -> String { v.map { #","value":"\#($0)""# } ?? "" }
        var settings = [
            #"{"target":"setting","key":"playback.audio_language","control":"language","option_set":"playback_audio_languages","unset_label":"Original language"\#(value(audio))}"#,
            #"{"target":"setting","key":"playback.subtitle_mode","control":"select","options":[{"value":"auto","label":"Only for foreign audio"},{"value":"always","label":"Always on"},{"value":"off","label":"Off"}],"default":"auto","value":"\#(subtitles)"}"#,
            #"{"target":"setting","key":"playback.subtitle_language","control":"language","option_set":"playback_subtitle_languages","unset_label":"None"\#(value(subtitleLanguage))}"#,
        ]
        if let introSkip {
            settings.append(#"{"target":"setting","key":"playback.intro_skip_mode","control":"toggle","label":"Skip intros","options":[{"value":"ask","label":"Ask to skip"},{"value":"always","label":"Skip automatically"}],"default":"ask","value":"\#(introSkip)"}"#)
        }
        if let recapSkip {
            settings.append(#"{"target":"setting","key":"playback.auto_skip_recap","control":"toggle","label":"Skip recaps","options":[{"value":"false","label":"Off"},{"value":"true","label":"On"}],"default":"false","value":"\#(recapSkip)"}"#)
        }
        if !extraSettings.isEmpty { settings.insert(extraSettings, at: 0) }
        server.setFlow(steps: """
        [{"id":"introduction","kind":"sheet",
          "settings":[\(settings.joined(separator: ","))],
          "actions":\(actions),
          "welcome_message":"","require_ack":false}]
        """)
    }

    private func api(failingSettings: Bool = false, failingKey: String? = nil) async throws -> StubV2API {
        let tokens = try await OnboardingServerStub.tokenStore(testCase: self)
        let http = HTTPClient(session: server.makeSession(), tokenStore: tokens)
        return StubV2API(client: APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false }),
                         server: server, failSettings: failingSettings, failingKey: failingKey)
    }

    // MARK: Introduction

    func testShowingTheSheetMarksItAndReadsTheValues() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.value(Keys.audioLanguageKey), "", "no value is Original language")
        XCTAssertEqual(model.value(Keys.subtitleKey), "auto")
        XCTAssertEqual(model.value(Keys.subtitleLanguageKey), "en")
        XCTAssertFalse(model.isOn(Keys.introSkipKey))
        XCTAssertFalse(model.isOn(Keys.recapSkipKey))
        XCTAssertTrue(model.offersSkips)
        XCTAssertTrue(model.offersFavorites)
        XCTAssertEqual(model.steps, [.playback, .favorites])
        XCTAssertEqual(model.currentStep, .playback)
        XCTAssertEqual(server.events, ["progress:introduction:progress"])
    }

    // MARK: Steps

    /// How you watch, then watch history, then favorites, whatever order the
    /// actions come in; a step the server or the app doesn't offer is left out.
    func testStepsFollowTheFixedOrderAndWhatIsOffered() throws {
        let audio = try JSONDecoder().decode(OnboardingSettingSpec.self, from: Data(#"""
        {"target":"setting","key":"playback.audio_language","control":"language"}
        """#.utf8))
        let oldQuality = try JSONDecoder().decode(OnboardingSettingSpec.self, from: Data(#"""
        {"target":"setting","key":"playback.preferred_quality","control":"segmented","default":"auto"}
        """#.utf8))
        // Quality alone is no How you watch step: the introduction never asks it.
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [oldQuality], actions: [],
                                                   supported: Set(OnboardingIntroStep.allCases)), [])
        let actions = [OnboardingSheetAction(id: "favorites", route: "/taste-seed"),
                       OnboardingSheetAction(id: "watch_history", route: "/history-import"),
                       OnboardingSheetAction(id: "something_new", route: "/x")]
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [audio], actions: actions,
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.playback, .watchHistory, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [audio], actions: actions,
                                                   supported: [.playback, .favorites]),
                       [.playback, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [], actions: actions,
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.watchHistory, .favorites])
        XCTAssertEqual(OnboardingIntroStep.offered(settings: [audio], actions: [],
                                                   supported: Set(OnboardingIntroStep.allCases)),
                       [.playback])
    }

    /// Next saves the playback step without finishing; the introduction
    /// finishes when it ends.
    func testNextSavesPlaybackThenStartWatchingFinishes() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.setValue("ja", for: Keys.audioLanguageKey)
        await model.next()
        XCTAssertEqual(model.currentStep, .favorites)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "task:playback_preferences:deferred",
            // The freshness check before any setting is written.
            "progress:introduction:progress",
            "setting:playback.audio_language=ja",
            "refresh",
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
        model.setValue("always", for: Keys.subtitleKey)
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
        model.setValue("ja", for: Keys.audioLanguageKey)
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
        sheet(actions: "[]")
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
        model.setValue("ja", for: Keys.audioLanguageKey)
        let saved = await model.startWatching()
        XCTAssertTrue(saved)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress",
            "task:playback_preferences:deferred",
            "progress:none:completed",
            "setting:playback.audio_language=ja",
            "refresh",
            "task:playback_preferences:answered",
        ])
    }

    /// A failed settings write leaves the task deferred; a retry saves the
    /// settings without finishing again.
    func testAFailedSettingsWriteCanBeRetried() async throws {
        let failing = try await api(failingSettings: true)
        let model = OnboardingIntroductionModel(api: failing, marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.setValue("always", for: Keys.subtitleKey)
        let first = await model.startWatching()
        XCTAssertFalse(first)
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(server.events.last, "progress:none:completed")

        failing.settingsFail.value = false
        let second = await model.startWatching()
        XCTAssertTrue(second)
        XCTAssertEqual(Array(server.events.suffix(3)), [
            "setting:playback.subtitle_mode=always",
            "refresh",
            "task:playback_preferences:answered",
        ])
        XCTAssertEqual(server.events.filter { $0.hasSuffix(":completed") }.count, 1)
    }

    /// Only the choices that changed are written, each as its JSON type: an
    /// unset language is null, the recap switch a boolean, the rest strings.
    func testHowYouWatchWritesOnlyChangesInTheirOwnTypes() async throws {
        sheet(audio: "en", subtitleLanguage: nil, actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.setValue("", for: Keys.audioLanguageKey)           // Original language
        model.setValue("fr", for: Keys.subtitleLanguageKey)
        model.setOn(true, for: Keys.introSkipKey)
        model.setOn(true, for: Keys.recapSkipKey)
        model.setValue("auto", for: Keys.subtitleKey)            // unchanged
        _ = await model.startWatching()
        XCTAssertEqual(server.events.filter { $0.hasPrefix("setting:") }, [
            "setting:playback.audio_language=null",
            "setting:playback.subtitle_language=fr",
            "setting:playback.intro_skip_mode=always",
            "setting:playback.auto_skip_recap=bool:true",
        ])
        XCTAssertTrue(server.events.contains("adopt-subtitles:fr"))
    }

    /// A write that fails after another went through: what saved still
    /// takes effect, and the step stays to try again.
    func testAPartialSaveStillTakesEffect() async throws {
        let model = OnboardingIntroductionModel(api: try await api(failingKey: Keys.subtitleKey), marksShown: true, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.setValue("ja", for: Keys.audioLanguageKey)
        model.setValue("always", for: Keys.subtitleKey)
        await model.next()
        XCTAssertEqual(model.currentStep, .playback)
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(Array(server.events.suffix(2)), ["setting:playback.audio_language=ja", "refresh"])
        XCTAssertFalse(server.events.contains("task:playback_preferences:answered"))
    }

    /// Subtitle language back to None is null; a change made while subtitles
    /// are off is still written, as on the web; a switch turned off and on
    /// again writes nothing.
    func testNoneHiddenChangesAndARoundTripSwitch() async throws {
        sheet(subtitles: "off", recapSkip: "true", actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertFalse(model.showsSubtitleLanguage)
        model.setValue("", for: Keys.subtitleLanguageKey)
        model.setOn(false, for: Keys.recapSkipKey)
        model.setOn(true, for: Keys.recapSkipKey)
        _ = await model.startWatching()
        XCTAssertEqual(server.events.filter { $0.hasPrefix("setting:") }, ["setting:playback.subtitle_language=null"])
        XCTAssertTrue(server.events.contains("adopt-subtitles:none"))
    }

    /// A switch shows any value but its second option as off, and turned
    /// back off returns to the value it opened with: intro skip `never`
    /// stays `never`, and nothing is written.
    func testASwitchKeepsAnOffValueItDoesNotOffer() async throws {
        sheet(introSkip: "never", recapSkip: "true", actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertFalse(model.isOn(Keys.introSkipKey))
        XCTAssertTrue(model.isOn(Keys.recapSkipKey))
        model.setOn(true, for: Keys.introSkipKey)
        XCTAssertEqual(model.value(Keys.introSkipKey), "always")
        model.setOn(false, for: Keys.introSkipKey)
        XCTAssertEqual(model.value(Keys.introSkipKey), "never")
        model.setOn(false, for: Keys.recapSkipKey)
        XCTAssertEqual(model.value(Keys.recapSkipKey), "false")
        _ = await model.startWatching()
        XCTAssertEqual(server.events.filter { $0.hasPrefix("setting:") }, ["setting:playback.auto_skip_recap=bool:false"])
    }

    /// Without markers the server leaves the switches out; the subtitle
    /// language hides while subtitles are off; the original-language
    /// sentinel reads as unset.
    func testWhatTheStepShows() async throws {
        sheet(audio: "x-silo-original", subtitles: "off", introSkip: nil, recapSkip: nil, actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertEqual(model.value(Keys.audioLanguageKey), "")
        XCTAssertFalse(model.offersSkips)
        XCTAssertNil(model.spec(Keys.introSkipKey))
        XCTAssertFalse(model.showsSubtitleLanguage)
        model.setValue("always", for: Keys.subtitleKey)
        XCTAssertTrue(model.showsSubtitleLanguage)
        // A switch the server didn't send can't be turned on.
        model.setOn(true, for: Keys.introSkipKey)
        XCTAssertEqual(model.value(Keys.introSkipKey), "")
    }

    /// An older #6461 that still sends quality: the step never shows or
    /// writes it.
    func testQualityIsNeverShownOrWritten() async throws {
        sheet(extraSettings: #"{"target":"setting","key":"playback.preferred_quality","control":"segmented","options":[{"value":"auto","label":"Auto"},{"value":"2160p","label":"4K"}],"default":"auto","value":"2160p"}"#,
              actions: "[]")
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        XCTAssertNil(model.spec("playback.preferred_quality"))
        model.setValue("auto", for: "playback.preferred_quality")
        _ = await model.startWatching()
        XCTAssertFalse(server.events.contains { $0.contains("preferred_quality") })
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
        model.setValue("ja", for: Keys.audioLanguageKey)
        let skipped = await model.skip()
        XCTAssertTrue(skipped)
        XCTAssertEqual(server.events, ["progress:introduction:progress", "progress:none:skipped"])
    }

    /// Reopened after it was finished: the choices save, progress doesn't move.
    func testAReplayWritesNoProgress() async throws {
        server.setState(lastStep: nil, done: true)
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false, tasks: true, tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        model.setValue("ja", for: Keys.audioLanguageKey)
        _ = await model.startWatching()
        XCTAssertFalse(server.events.contains { $0.hasPrefix("progress:") })
        XCTAssertTrue(server.events.contains("setting:playback.audio_language=ja"))
    }

    /// Next checks the state is still open before writing a setting: a
    /// profile finished on another device saves nothing.
    func testNextSavesNothingOnceFinishedElsewhere() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                tapGuard: .zero, activeProfileId: { "profile-1" })
        await model.load()
        server.finishElsewhere()
        model.setValue("ja", for: Keys.audioLanguageKey)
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
        model.setValue("ja", for: Keys.audioLanguageKey)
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
        model.setValue("ja", for: Keys.audioLanguageKey)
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
        model.setValue("ja", for: Keys.audioLanguageKey)
        let saved = await model.startWatching()
        XCTAssertTrue(saved)
        XCTAssertEqual(server.events, [
            "progress:introduction:progress", "progress:none:completed", "setting:playback.audio_language=ja",
            "refresh",
        ])
    }

    /// A switch to another profile mid-save writes nothing for the new one.
    func testAProfileSwitchStopsTheSave() async throws {
        var active = "profile-1"
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true, tasks: true,
                                                activeProfileId: { active })
        await model.load()
        active = "profile-2"
        model.setValue("ja", for: Keys.audioLanguageKey)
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
    /// Only this key's write fails.
    let failingKey: String?

    init(client: APIv2Client, server: OnboardingServerStub, failSettings: Bool, failingKey: String? = nil) {
        self.client = client
        self.server = server
        self.settingsFail = Flag(failSettings)
        self.failingKey = failingKey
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
    func writeProfileSetting(key: String, value: SettingJSONValue, profileId: String) async throws {
        if settingsFail.value || key == failingKey { throw URLError(.notConnectedToInternet) }
        let shown: String
        switch value {
        case .null: shown = "null"
        case .bool(let flag): shown = "bool:\(flag)"
        case .string(let text): shown = text
        default: shown = "\(value)"
        }
        server.record("setting:\(key)=\(shown)")
    }
    func refreshPlayerSettings() async { server.record("refresh") }
    func adoptSubtitleLanguage(_ code: String?) async { server.record("adopt-subtitles:\(code ?? "none")") }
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
    func writeProfileSetting(key: String, value: SettingJSONValue, profileId: String) async throws {
        try await base.writeProfileSetting(key: key, value: value, profileId: profileId)
    }
    func refreshPlayerSettings() async {}
    func adoptSubtitleLanguage(_ code: String?) async {}
}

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

    private func sheet(quality: String, subtitles: String, qualityResolved: Bool = true) {
        let resolved = qualityResolved ? "" : #","resolved":false"#
        server.setFlow(steps: """
        [{"id":"introduction","kind":"sheet",
          "settings":[
            {"target":"setting","key":"playback.preferred_quality","control":"segmented",
             "options":[{"value":"auto","label":"Auto"},{"value":"1080p","label":"1080p"},{"value":"2160p","label":"4K"}],
             "default":"auto","value":"\(quality)"\(resolved)},
            {"target":"setting","key":"playback.subtitle_mode","control":"select",
             "options":[{"value":"auto","label":"Only for foreign audio"},{"value":"always","label":"Always on"}],
             "default":"auto","value":"\(subtitles)"}],
          "actions":[{"id":"favorites","route":"/taste-seed"}],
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
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true)
        await model.load()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.quality, "1080p")
        XCTAssertEqual(model.subtitleMode, "auto")
        XCTAssertTrue(model.offersFavorites)
        XCTAssertEqual(server.events, ["progress:introduction:progress"])
    }

    func testStartWatchingWithNothingChangedFinishesThenAnswers() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true)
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
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true)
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
        let model = OnboardingIntroductionModel(api: failing, marksShown: true)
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

    /// A value the server couldn't read is written even when it looks unchanged.
    func testAnUnresolvedValueIsWrittenAnyway() async throws {
        sheet(quality: "auto", subtitles: "auto", qualityResolved: false)
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true)
        await model.load()
        _ = await model.startWatching()
        XCTAssertTrue(server.events.contains("setting:playback.preferred_quality=auto"))
    }

    func testSkipSavesNothingButTheSkip() async throws {
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: true)
        await model.load()
        model.quality = "2160p"
        let skipped = await model.skip()
        XCTAssertTrue(skipped)
        XCTAssertEqual(server.events, ["progress:introduction:progress", "progress:none:skipped"])
    }

    /// Reopened after it was finished: the choices save, progress doesn't move.
    func testAReplayWritesNoProgress() async throws {
        server.setState(lastStep: nil, done: true)
        let model = OnboardingIntroductionModel(api: try await api(), marksShown: false)
        await model.load()
        model.quality = "2160p"
        _ = await model.startWatching()
        XCTAssertFalse(server.events.contains { $0.hasPrefix("progress:") })
        XCTAssertTrue(server.events.contains("setting:playback.preferred_quality=2160p"))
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
        // Shown, then left unanswered.
        XCTAssertTrue(OnboardingFinishSetupStore.shouldOffer(state: state(done: false, lastStep: "introduction"), tasks: []))
        // A TV deferred the playback preferences.
        XCTAssertTrue(OnboardingFinishSetupStore.shouldOffer(
            state: state(done: true), tasks: [task("playback_preferences", "deferred", surface: "tv")]))
        // Answered, or explicitly skipped: no card.
        XCTAssertFalse(OnboardingFinishSetupStore.shouldOffer(
            state: state(done: true), tasks: [task("playback_preferences", "answered")]))
        XCTAssertFalse(OnboardingFinishSetupStore.shouldOffer(
            state: state(done: true, skipped: true), tasks: [task("playback_preferences", "deferred")]))
        // Dismissed on this surface retires it; on the web it doesn't.
        XCTAssertFalse(OnboardingFinishSetupStore.shouldOffer(
            state: state(done: false, lastStep: "introduction"), tasks: [task("tip.finish_setup", "dismissed", surface: "phone")]))
        XCTAssertTrue(OnboardingFinishSetupStore.shouldOffer(
            state: state(done: false, lastStep: "introduction"), tasks: [task("tip.finish_setup", "dismissed", surface: "web")]))
    }

    // MARK: Gate

    #if !os(tvOS)
    private func gate(_ api: StubV2API, store: OnboardingFinishSetupStore) -> OnboardingTourGateModel {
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

    func testDismissingTheCardRetiresItForThePhone() async throws {
        let store = OnboardingFinishSetupStore(api: try await api())
        store.offer()
        await store.dismiss()
        XCTAssertFalse(store.isOffered)
        XCTAssertEqual(server.events, ["task:tip.finish_setup:dismissed"])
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
    func writeProfileSetting(key: String, value: String) async throws {
        if settingsFail.value { throw URLError(.notConnectedToInternet) }
        server.record("setting:\(key)=\(value)")
    }
}

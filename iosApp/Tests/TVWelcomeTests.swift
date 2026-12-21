#if os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// The Apple TV welcome (onboarding v2): shown once for a profile that
/// hasn't finished the introduction, and finished by deferring the playback
/// preferences to the phone, then completing progress.
@MainActor
final class TVWelcomeTests: XCTestCase {
    private var server = OnboardingServerStub()

    override func setUp() {
        super.setUp()
        server = OnboardingServerStub()
        server.setCapabilities(#"{"available":true,"compact_flow":true,"tasks":true}"#)
        server.setFlow(steps: #"[{"id":"introduction","kind":"sheet","welcome_message":"","favorites_hint":true}]"#)
    }

    private func model() async throws -> TVWelcomeModel {
        let tokens = try await OnboardingServerStub.tokenStore(testCase: self)
        let http = HTTPClient(session: server.makeSession(), tokenStore: tokens)
        let client = APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false })
        return TVWelcomeModel(api: TVStubAPI(client: client), store: OnboardingFinishSetupStore(api: TVStubAPI(client: client)),
                              activeProfileId: { "profile-1" })
    }

    func testANewProfileSeesTheWelcomeAndStartWatchingDefersThenFinishes() async throws {
        let welcome = try await model()
        await welcome.check(profileId: "profile-1", scope: "a|profile-1")
        XCTAssertTrue(welcome.showsWelcome)
        XCTAssertTrue(welcome.favoritesHint)
        await welcome.finish()
        XCTAssertFalse(welcome.showsWelcome)
        XCTAssertEqual(server.events, ["task:playback_preferences:deferred", "progress:none:completed"])
    }

    func testAFinishedProfileSeesNothing() async throws {
        server.setState(lastStep: nil, done: true)
        let welcome = try await model()
        await welcome.check(profileId: "profile-1", scope: "a|profile-1")
        XCTAssertFalse(welcome.showsWelcome)
    }

    func testAnOlderServerSeesNothing() async throws {
        server.setCapabilities(#"{"available":true}"#)
        let welcome = try await model()
        await welcome.check(profileId: "profile-1", scope: "a|profile-1")
        XCTAssertFalse(welcome.showsWelcome)
        XCTAssertTrue(server.events.isEmpty)
    }
}

private struct TVStubAPI: OnboardingV2API {
    let client: APIv2Client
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
    func writeProfileSetting(key: String, value: SettingJSONValue, profileId: String) async throws {}
    func refreshPlayerSettings() async {}
    func adoptSubtitleLanguage(_ code: String?) async {}
}
#endif

import os
import XCTest
@testable import Silo

/// Home opens for a picked profile before the server has answered with that
/// profile's player settings. They must still be asked for first, then Home's
/// rows, and until they are in, nobody may get another profile's values.
@MainActor
final class ProfilePickSettingsTests: XCTestCase {
    private let serverId = "pick-test-\(UUID().uuidString.lowercased())"
    /// Answers every request with a 480p quality, once released.
    private var server: LoopbackHTTPListener!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        #if os(iOS)
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        #endif
        let prior = ServerRegistry.shared.activeServerId, serverId = serverId
        // Home, open in the app that hosts the tests, sends its own requests
        // when the profile changes.
        try XCTSkipIf(prior != nil && AuthService.shared.profileId != nil, "The app on this simulator is signed in")
        let suite = "ProfilePickSettingsTests.\(UUID().uuidString)"
        addTeardownBlock { @MainActor in
            if let prior, ServerRegistry.shared.entry(with: prior) != nil { _ = await ServerRegistry.shared.switchTo(serverId: prior) }
            _ = await ServerRegistry.shared.remove(serverId: serverId)
            UserDefaults().removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(forKey: "imageSizeCapability.v2.\(serverId)")
        }
        // A server this device has used: a new one is asked for its image
        // sizes before Home's rows.
        ImageSizeCapability.Memory.userDefaults.save(serverId, ImageSizeCapabilityResponse(
            param: "image_size", sizes: [], widths: [:], originalMaxWidthPx: 0, state: "ready"))
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        server = try LoopbackHTTPListener(status: 200, body: Data("""
        {"items":[{"key":"playback.preferred_quality","value":"480p","source":"profile"}],"revision":\(SettingKey.revision)}
        """.utf8), headers: ["Content-Type": "application/json"], held: true)
        let port = try await server.start()
        addTeardownBlock { [server] in server?.stop() }
        XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(
            ServerEntry(id: serverId, url: "http://127.0.0.1:\(port)", fetchedName: "Pick", lastUsedAt: Date())))
        let switched = await ServerRegistry.shared.switchTo(serverId: serverId)
        XCTAssertTrue(switched)
        _ = try await TokenStore.shared.installAccountSession(accessToken: "access", refreshToken: "refresh", accountID: "1")
    }

    func testAPickAsksForSettingsFirstAndOpensHomeBeforeTheAnswer() async throws {
        let preferences = try launchPreferences(isTV: false)
        let (picker, router, asked) = pick("first", preferences)
        try await waitUntil("Home") { await MainActor.run { router.authState == .authenticated } }
        XCTAssertNil(picker.rememberOffer)
        try await assertSettingsAskedFirstAndUnanswered(after: asked)

        server.release()
        try await waitUntil("the answer") { await MainActor.run { PlayerSettings.shared.preferredQualityResolution == "480p" } }
    }

    #if os(tvOS)
    /// A TV that has not asked yet whether to open this profile
    /// automatically asks before Home. Once that is answered, the next pick
    /// opens Home. The answer's buttons belong to the view.
    func testAPickOnANewTVAsksBeforeHomeAndBeforeTheAnswer() async throws {
        let preferences = try launchPreferences(isTV: true)
        let (picker, router, asked) = pick("first", preferences)
        try await waitUntil("the offer") { await MainActor.run { picker.rememberOffer?.id == "first" } }
        XCTAssertEqual(router.authState, .needsProfile)
        try await assertSettingsAskedFirstAndUnanswered(after: asked)

        XCTAssertTrue(preferences.answerRememberOffer(remember: false))
        let (next, nextRouter, _) = pick("second", preferences)
        try await waitUntil("Home") { await MainActor.run { nextRouter.authState == .authenticated } }
        XCTAssertNil(next.rememberOffer)
    }
    #endif

    func testHeadStartEndsEvenWhenWorkCannotDispatch() async throws {
        let gate = SettingsWriteGate()
        await gate.block()
        var elapsed: Duration?
        let task = Task {
            let start = ContinuousClock.now
            await HTTPClient.startAhead { await gate.waitIfBlocked() }
            elapsed = ContinuousClock.now - start
        }
        try await waitUntil("blocked before dispatch") { await gate.hasBlockedEntry }
        try await waitUntil("head start timeout") { elapsed != nil }
        await gate.release()
        await task.value
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(elapsed), .milliseconds(100))
    }

    /// Play pressed before the answer waits for the read under way. If that
    /// one fails, Play asks once more and then starts with what this device
    /// last saved for the new profile.
    func testPlayWaitsForTheNewProfilesSettings() async throws {
        let transport = FakeSettingsTransport(), gate = SettingsWriteGate()
        transport.effectiveGate = gate
        let settings = PlayerSettings(
            defaults: defaults, flusher: PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10)))
        func quality(_ value: String) {
            transport.effective = [.init(key: SettingKey.playbackPreferredQuality.rawValue, value: .string(value), source: .scope(.profile))]
        }
        try await open("previous")
        quality("720p")
        await settings.refreshFromServer()

        for (saved, fails) in [("auto", false), ("1080p", true)] {
            try await open("picked")
            quality("1080p")
            transport.effectiveError = fails ? .transport(description: "timed out") : nil
            transport.reset()
            await gate.block()
            let refresh = Task { await settings.refreshFromServer() }
            try await waitUntil("the read") { await gate.hasBlockedEntry }
            XCTAssertEqual(settings.preferredQualityResolution, saved, "this profile's own, never the previous one's")

            let play = Task {
                await settings.refreshFromServerIfStale()
                return settings.preferredQualityResolution
            }
            await gate.release()
            let started = await play.value
            _ = await refresh.value
            XCTAssertEqual(started, "1080p")
            XCTAssertEqual(transport.effectiveCalls().filter { $0 == SettingKey.playerReadSettings }.count, fails ? 2 : 1)
        }
    }

    // MARK: - Helpers

    private typealias DispatchTrace = OSAllocatedUnfairLock<[String]>

    private func pick(
        _ id: String, _ preferences: ProfileLaunchPreferences
    ) -> (picker: ProfileSelectionViewModel, router: AppRouter, asked: DispatchTrace) {
        let profile = UserProfile(id: id, name: id, avatarEmoji: nil, hasPin: false, isChild: false)
        let picker = ProfileSelectionViewModel(launchPreferences: preferences)
        picker.profiles = [profile]
        let router = AppRouter()
        router.setAuthState(.needsProfile, reason: "test")
        let asked = DispatchTrace(initialState: [])
        XCTAssertTrue(picker.beginSelection(profile))
        Task {
            // Give the dispatch test more time than its outer deadline.
            // The separate timeout test uses the production limit.
            await HTTPClient.$dispatchProbe.withValue((.seconds(10), { url in
                if let url { asked.withLock { $0.append(url.absoluteString) } }
            })) {
                await picker.completeSelection(profile, router: router)
            }
        }
        return (picker, router, asked)
    }

    /// URLSession can reorder deliveries after dispatch. The server holds
    /// every response, so no answer can have opened Home.
    private func assertSettingsAskedFirstAndUnanswered(
        after asked: DispatchTrace, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let read = "/settings/values/effective?keys=\(SettingKey.playbackPreferredQuality.rawValue)"
        let content = ["/home/sections", "/recommendations/", "/user/libraries", "/settings/overlay-config", "keys=ui."]
        try await waitUntil("settings and Home dispatch", {
            asked.withLock { requests in
                requests.contains { $0.contains(read) } && requests.contains { $0.contains("/home/sections") }
            }
        }, file: file, line: line)
        let requests = asked.withLock { $0 }
        let filtered = requests.filter { url in url.contains(read) || content.contains { url.contains($0) } }
        XCTAssertEqual(filtered.first?.contains(read), true, file: file, line: line)
        XCTAssertEqual(filtered.dropFirst().first?.contains("/home/sections"), true, file: file, line: line)
        XCTAssertNotEqual(PlayerSettings.shared.preferredQualityResolution, "480p", file: file, line: line)
    }

    private func launchPreferences(isTV: Bool) throws -> ProfileLaunchPreferences {
        let shared = SharedDefaults(suite: defaults, standard: defaults)
        shared.set(try JSONEncoder().encode(ProfileLaunchState.fresh(isTV: isTV)), forKey: SharedStorage.profileLaunchStateKey)
        return ProfileLaunchPreferences(defaults: shared)
    }

    private func open(_ profile: String) async throws {
        await TokenStore.shared.setProfileId(profile)
        let scope = try XCTUnwrap(PlayerSettings.currentScopeIdentifier)
        // Nothing older to import, as on a device that has used the profile.
        defaults.set(true, forKey: "player.serverDeviceSettingsMigration.\(scope)")
    }
}

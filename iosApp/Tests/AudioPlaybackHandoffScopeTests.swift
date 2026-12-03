import Foundation
import XCTest
@testable import Silo

/// Verifies that temporary remote-playback handoff starts are pinned to their
/// `TokenStore.temporaryOwnerSnapshot` so ending or replacing the handoff
/// before auth capture supersedes the queued start instead of falling through
/// to the device's persistent account.
@MainActor
final class AudioPlaybackHandoffScopeTests: XCTestCase {
    func testTemporaryHandoffStartIsSupersededWhenHandoffEndsBeforeAuthCapture() async throws {
        let name = "AudioPlaybackHandoffScopeTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }

        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: "persistent-server")
        await tokens.setServerUrl("https://persistent.example")
        await tokens.setProfileId("persistent-profile")

        let generation = UUID()
        let tempScope = TemporaryAuthScope(
            credentialGenerationID: generation,
            serverId: "handoff-server",
            serverURL: "https://handoff.example",
            accessToken: "handoff-access",
            refreshToken: "handoff-refresh",
            profileId: "guest-profile",
            profileToken: "guest-token",
            controllerDeviceId: "controller-1",
            expiresAt: Date().addingTimeInterval(3600)
        )
        _ = await tokens.beginTemporaryScope(tempScope)

        let capturedTemp = try XCTUnwrap(tokens.temporaryOwnerSnapshot)
        XCTAssertEqual(capturedTemp.credentialGenerationID, generation)
        XCTAssertEqual(capturedTemp.profileId, "guest-profile")

        let stub = APIv2TestStub()
        stub.reply(
            path: "/api/v2/catalog/items/book-handoff",
            200,
            #"{"content_id":"book-handoff","type":"audiobook","title":"Guest Book","status":"available","genres":[],"keywords":[],"cast":[],"crew":[],"versions":[],"subtitles":[]}"#
        )
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let store = AudioPlaybackStore(player: AudioPlayerViewModel(api: api))

        // Queue play() while the temporary handoff is active, then end the
        // handoff before the queued Task executes start().
        store.play(contentId: "book-handoff")
        XCTAssertTrue(store.isShowingFullPlayer)

        let endResult = await tokens.endTemporaryScope(expectedGenerationID: generation)
        if case .ended = endResult {} else {
            XCTFail("Expected temporary scope to end cleanly, got \(endResult)")
        }
        XCTAssertNil(tokens.temporaryOwnerSnapshot)

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.hasActiveOrPendingPlayback, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.hasActiveOrPendingPlayback)
        XCTAssertFalse(store.isShowingFullPlayer)
        XCTAssertEqual(stub.requests.count, 0, "Ended temporary handoff must not issue requests under the restored persistent account")
    }
}

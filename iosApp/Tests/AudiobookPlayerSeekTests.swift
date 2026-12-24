import Foundation
import XCTest
@testable import Silo

#if DEBUG
/// Seeks, chapter jumps, retries and cancelled starts in a streamed audiobook
/// with one file per part, while another part is loading or after one failed.
@MainActor
final class AudiobookPlayerSeekTests: XCTestCase {
    private struct LoadFailed: Error {}

    private let authority = PlaybackV2SessionAuthority(
        owner: CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "seek-tests", serverURL: "https://silo.example",
                                            credentialGenerationID: UUID(), localAccountId: "local"),
            credentialOwner: .persistentServer(serverId: "seek-tests"), accessToken: "token", profileId: "p",
            profileToken: nil),
        installationID: "installation")

    private func stream(
        _ id: String,
        prepare: @escaping () -> Void = {},
        load: @escaping () async throws -> Void = {},
        stop: @escaping (String) async -> Void = { _ in }
    ) -> AudioPlayerViewModel.StreamFixture {
        .init(session: PlaybackSessionResponse(
            sessionId: id, userId: nil, profileId: "p", mediaFileId: 41, playMethod: "direct",
            position: 0, isPaused: false, streamUrl: "/api/v2/stream/\(id)", audioTrackIndex: nil,
            durationSeconds: 600, subtitleUrls: nil, playbackInfo: nil
        ), authority: authority, prepare: prepare, load: load, stop: stop, savePosition: { _ in })
    }

    /// A signed-in player whose server has one book: three parts of ten
    /// minutes, one chapter each.
    private func signedInPlayer() async throws -> (player: AudioPlayerViewModel, owner: CredentialOwnerSnapshot) {
        let name = "AudiobookPlayerSeekTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        _ = await tokens.beginTemporaryScope(TemporaryAuthScope(
            credentialGenerationID: UUID(), serverId: "seek-tests", serverURL: "https://silo.example",
            accessToken: "token", refreshToken: "refresh", profileId: "p", profileToken: "profile-token",
            controllerDeviceId: "controller", expiresAt: Date().addingTimeInterval(3600)))
        let parts = (1...3).map { part in
            """
            {"file_id":"\(40 + part)","file_name":"Part \(part).mp3","resolution":"","codec_video":"","codec_audio":"mp3",
             "hdr":false,"container":"mp3","file_size":123,"duration":600,"bitrate":12,
             "added_at":"2026-09-05T12:00:00.123Z","presentation_kind":"audiobook_part","presentation_part_index":\(part),
             "chapters":[{"index":0,"title":"Part \(part)","start_seconds":0,"end_seconds":600,"source":"embedded"}]}
            """
        }.joined(separator: ",")
        let stub = APIv2TestStub()
        stub.reply(path: "/api/v2/catalog/items/book-parts", 200, """
        {"content_id":"book-parts","type":"audiobook","title":"Book","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"subtitles":[],"versions":[\(parts)]}
        """)
        let player = AudioPlayerViewModel(api: SiloAPI(
            http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens))
        return (player, try XCTUnwrap(tokens.temporaryOwnerSnapshot))
    }

    /// A player with part 1 playing in session "part-1", at `position`.
    private func player(at position: Double) async throws -> AudioPlayerViewModel {
        let (player, owner) = try await signedInPlayer()
        player.streamFixture = stream("part-1")
        let outcome = await player.start(contentId: "book-parts", expectedOwner: owner)
        guard case .playing = outcome else {
            XCTFail("The book did not start: \(outcome)")
            throw LoadFailed()
        }
        XCTAssertEqual(player.chapters.map(\.startSeconds), [0, 600, 1200])
        // The fixture stands in for the engine, which would report playing.
        player.installPreviewSession(context: try XCTUnwrap(player.context), currentTime: position)
        return player
    }

    /// Part 1 is out of the engine as soon as part 2 starts to load, so a
    /// skip back into it has to load it again. Both dead sessions stop first,
    /// once each: an account limited to two streams has no room for a third.
    func testSkippingBackWhileTheNextPartLoadsReloadsThePart() async throws {
        let player = try await player(at: 590)
        let loading = expectation(description: "Part 2 is loading")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        var events: [String] = []
        player.streamFixture = stream("part-2", load: {
            loading.fulfill()
            for await _ in answered { break }
        })
        player.commitPlayheadForTesting(at: 600, isExplicitSeek: false)
        let partTwo = Task { try await player.loadStreamForTesting() }
        await fulfillment(of: [loading], timeout: 5)

        player.streamFixture = stream("part-1-again", load: { events.append("load") }, stop: { events.append($0) })
        player.seek(to: 590)
        let reloaded = await eventually { player.streamedSessionIDForTesting == "part-1-again" }
        XCTAssertTrue(reloaded, "The seek must not act on the source that part 2 replaced")
        answer.finish()
        _ = await partTwo.result
        XCTAssertEqual(player.streamedSessionIDForTesting, "part-1-again", "Part 2's late answer changes nothing")
        XCTAssertTrue(player.hasEngineSourceForTesting)
        XCTAssertNil(player.error)
        XCTAssertEqual(events.last, "load", "The dead sessions stop before the next one loads")
        XCTAssertEqual(events.dropLast().sorted(), ["part-1", "part-2"])
        await player.close()
    }

    func testQuickChapterPressesAddUpWhileAPartLoads() async throws {
        let player = try await player(at: 100)
        player.nextChapter()
        player.nextChapter()
        let landed = await eventually { player.currentTime >= 1200 }
        XCTAssertTrue(landed, "Two presses move two chapters, not to \(player.currentTime)")
        await player.close()
    }

    func testASeekThatLoadsAPartClearsTheErrorOfAnEarlierSeek() async throws {
        let player = try await player(at: 100)
        player.streamFixture = stream("refused", load: { throw LoadFailed() })
        player.seek(to: 700)
        let failed = await eventually { player.error != nil }
        XCTAssertTrue(failed)

        player.streamFixture = stream("part-1-again")
        player.seek(to: 90)
        let playing = await eventually { player.streamedSessionIDForTesting == "part-1-again" }
        XCTAssertTrue(playing)
        XCTAssertNil(player.error, "The book plays, so the player must not show the old failure")
        await player.close()
    }

    /// The book was begun with Start Over; its retry must not begin it again.
    func testTryAgainContinuesWhereTheBookStopped() async throws {
        let (player, owner) = try await signedInPlayer()
        let store = AudioPlaybackStore(player: player)
        player.onStarted = nil
        var starts: [Double] = []
        let working = stream("working", load: { [unowned player] in starts.append(player.currentTime) })
        player.streamFixture = working
        let started = await store.start(contentId: "book-parts", restart: true, expectedOwner: owner)
        guard case .playing = started else { return XCTFail("The book did not start: \(started)") }

        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        player.streamFixture = stream("refused", load: { throw LoadFailed() })
        player.seek(to: 1300)
        let failed = await eventually { player.error != nil }
        XCTAssertTrue(failed)

        player.streamFixture = working
        store.retryLastRequest()
        let retried = await eventually { starts.count == 2 }
        XCTAssertTrue(retried)
        XCTAssertEqual(starts, [0, 900])
        await store.close()
    }

    /// A stop sent from the cancelled task itself never leaves the device.
    func testAStartCancelledBeforeItsStreamLoadsStillStopsTheSession() async throws {
        let (player, owner) = try await signedInPlayer()
        var stops: [(id: String, cancelled: Bool)] = []
        var start: Task<AudioStartOutcome, Never>?
        player.streamFixture = stream(
            "abandoned",
            prepare: { start?.cancel() },
            load: { XCTFail("A cancelled start must not load") },
            stop: { stops.append(($0, Task.isCancelled)) })
        start = Task { await player.start(contentId: "book-parts", expectedOwner: owner) }
        let outcome = await start?.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(stops.map(\.id), ["abandoned"])
        XCTAssertEqual(stops.map(\.cancelled), [false])
        await player.close()
    }
}
#endif

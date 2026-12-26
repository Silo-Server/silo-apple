import AetherEngine
import Foundation
import XCTest
@testable import Silo

#if DEBUG
/// Seeks, chapter jumps, retries and interrupted starts in a streamed audiobook
/// with one file per part, while a part is loading or after one failed.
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
        seek: (() async -> Void)? = nil,
        stop: @escaping (String) async -> Void = { _ in },
        save: @escaping (Double) async -> Void = { _ in }
    ) -> AudioPlayerViewModel.StreamFixture {
        .init(session: PlaybackSessionResponse(
            sessionId: id, userId: nil, profileId: "p", mediaFileId: 41, playMethod: "direct",
            position: 0, isPaused: false, streamUrl: "/api/v2/stream/\(id)", audioTrackIndex: nil,
            durationSeconds: 600, subtitleUrls: nil, playbackInfo: nil
        ), authority: authority, prepare: prepare, load: load, seek: seek, stop: stop, savePosition: save)
    }

    private let bookPath = "/api/v2/catalog/items/book-parts"

    /// Three parts of ten minutes, one chapter each, heard up to `position`.
    private func bookJSON(savedAt position: Double = 0, played: Bool = false) -> String {
        let parts = (1...3).map { part in
            """
            {"file_id":"\(40 + part)","file_name":"Part \(part).mp3","resolution":"","codec_video":"","codec_audio":"mp3",
             "hdr":false,"container":"mp3","file_size":123,"duration":600,"bitrate":12,
             "added_at":"2026-09-05T12:00:00.123Z","presentation_kind":"audiobook_part","presentation_part_index":\(part),
             "chapters":[{"index":0,"title":"Part \(part)","start_seconds":0,"end_seconds":600,"source":"embedded"}]}
            """
        }.joined(separator: ",")
        return """
        {"content_id":"book-parts","type":"audiobook","title":"Book","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"subtitles":[],"user_data":{"played":\(played),"watched_count":0,"unplayed_count":1,"in_progress_count":1,"position_seconds":\(position)},"versions":[\(parts)]}
        """
    }

    /// What the server keeps of a save: past 90% the book is finished.
    private func save(_ position: Double, on server: APIv2TestStub) {
        let finished = position > 1620
        server.reply(path: bookPath, 200, bookJSON(savedAt: finished ? 0 : position, played: finished))
    }

    /// A signed-in player whose server has that book.
    private func signedInPlayer(
        savedAt position: Double = 0
    ) async throws -> (player: AudioPlayerViewModel, owner: CredentialOwnerSnapshot, server: APIv2TestStub) {
        let name = "AudiobookPlayerSeekTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        _ = await tokens.beginTemporaryScope(TemporaryAuthScope(
            credentialGenerationID: UUID(), serverId: "seek-tests", serverURL: "https://silo.example",
            accessToken: "token", refreshToken: "refresh", profileId: "p", profileToken: "profile-token",
            controllerDeviceId: "controller", expiresAt: Date().addingTimeInterval(3600)))
        let stub = APIv2TestStub()
        stub.reply(path: bookPath, 200, bookJSON(savedAt: position))
        let player = AudioPlayerViewModel(api: SiloAPI(
            http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens))
        return (player, try XCTUnwrap(tokens.temporaryOwnerSnapshot), stub)
    }

    /// A player with part 1 playing in session "part-1", at `position`.
    private func player(at position: Double) async throws -> AudioPlayerViewModel {
        let (player, owner, _) = try await signedInPlayer()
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

    /// The book was begun with Start Over; its retry must not begin it again,
    /// even when the server took the last save for the end of the book.
    func testTryAgainContinuesWhereTheBookStopped() async throws {
        let (player, owner, server) = try await signedInPlayer()
        let store = AudioPlaybackStore(player: player)
        player.onStarted = nil
        var saves: [Double] = []
        let keep = { [unowned self] (position: Double) in
            saves.append(position)
            self.save(position, on: server)
        }
        player.streamFixture = stream("working", save: keep)
        let started = await store.start(contentId: "book-parts", restart: true, expectedOwner: owner)
        guard case .playing = started else { return XCTFail("The book did not start: \(started)") }
        XCTAssertEqual(player.currentTime, 0)

        player.commitPlayheadForTesting(at: 1710, isExplicitSeek: true)
        player.streamFixture = stream("refused", load: { throw LoadFailed() }, save: keep)
        player.seek(to: 700)
        let failed = await eventually { player.error != nil }
        XCTAssertTrue(failed)

        player.streamFixture = stream("retried", save: keep)
        store.retryLastRequest()
        let retried = await eventually { player.streamedSessionIDForTesting == "retried" }
        XCTAssertTrue(retried)
        XCTAssertEqual(player.currentTime, 1710)
        await store.close()
        XCTAssertEqual(saves, [1710, 1710])
    }

    /// A book that failed or is paused in an open app stands still, while the
    /// listener goes on with it on another device.
    func testABookThatStandsStillLeavesANewerPlaceAlone() async throws {
        let (player, owner, server) = try await signedInPlayer(savedAt: 300)
        let store = AudioPlaybackStore(player: player)
        player.onStarted = nil
        var saves: [Double] = []
        let keep = { [unowned self] (position: Double) in
            saves.append(position)
            self.save(position, on: server)
        }
        player.streamFixture = stream("working", save: keep)
        _ = await store.start(contentId: "book-parts", expectedOwner: owner)
        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        await player.syncNowForTesting()
        player.streamFixture = stream("refused", load: { throw LoadFailed() }, save: keep)
        player.seek(to: 1300)
        let failed = await eventually { player.error != nil }
        XCTAssertTrue(failed)

        save(1500, on: server)
        await player.syncNowForTesting()
        player.streamFixture = stream("retried", save: keep)
        store.retryLastRequest()
        let retried = await eventually { player.streamedSessionIDForTesting == "retried" }
        XCTAssertTrue(retried)
        XCTAssertEqual(saves, [900], "Neither a periodic nor the final save repeats the old place")
        XCTAssertEqual(player.currentTime, 1500)
        await store.close()
    }

    /// The first retry fails before the book opens, and by the second one the
    /// listener has gone further on another device.
    func testTryAgainYieldsToANewerPlaceFromAnotherDevice() async throws {
        let (player, owner, server) = try await signedInPlayer(savedAt: 300)
        let store = AudioPlaybackStore(player: player)
        player.onStarted = nil
        var saves: [Double] = []
        player.streamFixture = stream("working", save: { saves.append($0) })
        _ = await store.start(contentId: "book-parts", expectedOwner: owner)
        XCTAssertEqual(player.currentTime, 300)
        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        player.streamFixture = stream("refused", load: { throw LoadFailed() }, save: { saves.append($0) })
        player.seek(to: 1300)
        let failed = await eventually { player.error != nil }
        XCTAssertTrue(failed)

        server.reply(path: bookPath, 503, "{}")
        store.retryLastRequest()
        let failedAgain = await eventually { !player.isLoading && !player.hasActiveSession && player.error != nil }
        XCTAssertTrue(failedAgain)
        XCTAssertEqual(saves, [900])
        save(1500, on: server)
        player.streamFixture = stream("retried", save: { saves.append($0) })
        store.retryLastRequest()
        let retried = await eventually { player.streamedSessionIDForTesting == "retried" }
        XCTAssertTrue(retried)
        XCTAssertEqual(player.currentTime, 1500)
        await store.close()
        XCTAssertEqual(saves, [900, 1500])
    }

    /// A seek whose source fails looks fine: the engine reports the target
    /// at once and again at the end, and then playing.
    func testASeekWhoseSourceFailsMeanwhileKeepsThePlaceAndTheError() async throws {
        let player = try await player(at: 100)
        var saves: [Double] = []
        player.streamFixture = stream("part-1", seek: { [unowned player] in
            player.reportEngineEventForTesting(.time(400))
            player.reportEngineEventForTesting(.failure(.init(kind: .audioSessionFailed, message: "gone")))
            player.reportEngineEventForTesting(.time(400))
            player.reportEngineEventForTesting(.state(.playing))
        }, save: { saves.append($0) })
        player.seek(to: 400)
        let ended = await eventually { player.error != nil && player.requestedTime < 400 }
        XCTAssertTrue(ended)
        player.reportEngineEventForTesting(.time(400))
        XCTAssertEqual(player.currentTime, 100)
        XCTAssertNotNil(player.error, "The failure is what the listener has to see")
        XCTAssertEqual(saves, [])

        player.streamFixture = stream("part-1-again")
        player.seek(to: 400)
        let reloaded = await eventually { player.streamedSessionIDForTesting == "part-1-again" }
        XCTAssertTrue(reloaded, "A failed source has to load again")
        await player.close()
    }

    /// Only the newest seek holds the playhead back.
    func testASeekThatNeverReturnsDoesNotFreezeALaterOne() async throws {
        let player = try await player(at: 100)
        let stuck = expectation(description: "The first seek is under way")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        player.streamFixture = stream("part-1", seek: {
            stuck.fulfill()
            for await _ in answered { break }
        })
        player.seek(to: 200)
        await fulfillment(of: [stuck], timeout: 5)
        player.streamFixture = stream("part-1", seek: {})
        player.seek(to: 400)
        let landed = await eventually { player.currentTime == 400 }
        XCTAssertTrue(landed)
        player.reportEngineEventForTesting(.time(410))
        XCTAssertEqual(player.currentTime, 410)
        answer.finish()
        await player.close()
    }

    /// The place is saved first, however long the stop takes.
    func testAServerThatNeverAnswersAStopDoesNotHoldTheNextBookBack() async throws {
        let player = try await player(at: 100)
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        var events: [String] = []
        player.streamFixture = stream("part-1", stop: { id in
            events.append("stop \(id)")
            for await _ in stopped { break }
        }, save: { events.append("save \($0)") })
        let closed = expectation(description: "The book has closed")
        let close = Task {
            await player.close()
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 10)
        XCTAssertEqual(events, ["save 100.0", "stop part-1"])
        stop.finish()
        await close.value
    }

    /// Going to another place and back is a new place to save, also when the
    /// book closes while the other one is still on its way.
    func testAPlaceTheListenerReturnsToIsSavedAgain() async throws {
        let player = try await player(at: 900)
        var saves: [Double] = []
        player.streamFixture = stream("part-1", save: { saves.append($0) })
        await player.syncNowForTesting()
        await player.syncNowForTesting()
        XCTAssertEqual(saves, [900])
        player.streamFixture?.uploadSucceeded = false
        player.commitPlayheadForTesting(at: 1200, isExplicitSeek: true)
        await player.syncNowForTesting()
        player.streamFixture?.uploadSucceeded = true
        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        await player.syncNowForTesting()
        XCTAssertEqual(saves, [900, 1200, 900], "The server may have kept 1200 without answering")

        let sending = expectation(description: "1200 is on its way")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        player.streamFixture = stream("part-1", save: { position in
            saves.append(position)
            guard position == 1200 else { return }
            sending.fulfill()
            for await _ in answered { break }
        })
        player.commitPlayheadForTesting(at: 1200, isExplicitSeek: true)
        let sync = Task { await player.syncNowForTesting() }
        await fulfillment(of: [sending], timeout: 5)
        player.commitPlayheadForTesting(at: 900, isExplicitSeek: true)
        let close = Task { await player.close() }
        let closing = await eventually { player.context == nil }
        XCTAssertTrue(closing)
        answer.finish()
        await close.value
        await sync.value
        XCTAssertEqual(saves, [900, 1200, 900, 1200, 900])
    }

    func testAServerThatNeverAnswersAStopDoesNotHoldTheBookBack() async throws {
        let player = try await player(at: 590)
        let loading = expectation(description: "Part 2 is loading")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        player.streamFixture = stream("part-2", load: {
            loading.fulfill()
            for await _ in answered { break }
        })
        player.commitPlayheadForTesting(at: 600, isExplicitSeek: false)
        let partTwo = Task { try await player.loadStreamForTesting() }
        await fulfillment(of: [loading], timeout: 5)

        let (stopped, stop) = AsyncStream<Void>.makeStream()
        player.streamFixture = stream("part-1-again", stop: { id in
            guard id == "part-1" else { return }
            for await _ in stopped { break }
        })
        player.seek(to: 590)
        let reloaded = await eventually(timeout: .seconds(10)) { player.streamedSessionIDForTesting == "part-1-again" }
        XCTAssertTrue(reloaded)
        stop.finish()
        answer.finish()
        _ = await partTwo.result
        await player.close()
    }

    /// Nothing has played yet, so the zero of Start Over is not a place.
    func testStoppingBeforeTheFirstPartLoadsSavesNothing() async throws {
        let (player, owner, _) = try await signedInPlayer(savedAt: 900)
        let loading = expectation(description: "Part 1 is loading")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        var saves: [Double] = []
        player.streamFixture = stream("part-1", load: {
            loading.fulfill()
            for await _ in answered { break }
        }, save: { saves.append($0) })
        let start = Task { await player.start(contentId: "book-parts", restart: true, expectedOwner: owner) }
        await fulfillment(of: [loading], timeout: 5)
        await player.close()
        answer.finish()
        _ = await start.value
        XCTAssertEqual(saves, [])
    }

    func testAChapterPickedDuringTheStartStillSavesPeriodically() async throws {
        let (player, owner, _) = try await signedInPlayer()
        let loading = expectation(description: "Part 1 is loading")
        let (answered, answer) = AsyncStream<Void>.makeStream()
        player.streamFixture = stream("part-1", load: {
            loading.fulfill()
            for await _ in answered { break }
        })
        let start = Task { await player.start(contentId: "book-parts", expectedOwner: owner) }
        defer { answer.finish() }
        await fulfillment(of: [loading], timeout: 5)
        player.streamFixture = stream("part-2")
        player.jumpToChapter(try XCTUnwrap(player.chapters.dropFirst().first))
        let playing = await eventually { player.streamedSessionIDForTesting == "part-2" }
        XCTAssertTrue(playing)
        answer.finish()
        _ = await start.value
        XCTAssertTrue(player.hasSyncLoopForTesting)
        await player.close()
    }

    /// A stop sent from the cancelled task itself never leaves the device.
    func testAStartCancelledBeforeItsStreamLoadsStillStopsTheSession() async throws {
        let (player, owner, _) = try await signedInPlayer()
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

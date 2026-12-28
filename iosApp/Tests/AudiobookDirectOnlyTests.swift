import Foundation
import XCTest
@testable import Silo

#if DEBUG
/// A Direct-only device streams no audiobook: a start is refused with
/// ``DirectOnlyUnavailable``. A book that is already streaming when the
/// device is set to Direct only stops with the same error.
@MainActor
final class AudiobookDirectOnlyTests: XCTestCase {
    private func book() throws -> AudiobookPlaybackContext {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(OfflineManifest.self, from: Data("""
        {"download_id":"direct-only-1","content_id":"book-direct-only","type":"audiobook","title":"Dune","quality":"original",
         "media_file_id":"42",
         "chapters":[
           {"index":0,"title":"Chapter 1","start_seconds":0,"end_seconds":600},
           {"index":1,"title":"Chapter 2","start_seconds":600,"end_seconds":1800}
         ]}
        """.utf8))
        let record = DownloadRecord(
            id: "direct-only-1", contentId: "book-direct-only", episodeId: nil, batchId: nil, mediaFileId: "42",
            format: "original", serverStatus: "ready", localStatus: .completed, fileSize: 1, bytesDownloaded: 1,
            mediaFilename: "media.m4a", manifestFilename: "manifest.json", posterFilename: nil,
            backdropFilename: nil, logoFilename: nil, subtitleFilenames: [:], title: "Dune",
            subtitle: "Frank Herbert", type: "audiobook", seriesId: nil, posterThumbhash: nil,
            container: "mp4", stableIdentity: nil, registeredAt: Date(), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        return try XCTUnwrap(AudiobookPlaybackContext(
            download: record, manifest: manifest, posterUrl: nil, resumePositionSeconds: 300))
    }

    /// The owner of a session on an account of the test's own, whose
    /// Connection path on this device is `path` until the test ends.
    private func owner(setTo path: DirectConnectionPath) -> PlaybackV2SessionAuthority {
        let account = AccountSelection(serverId: "server-\(UUID().uuidString)", localAccountId: "local")
        DirectConnectionPathStore().set(path, for: account)
        addTeardownBlock { DirectConnectionPathStore().set(.automatic, for: account) }
        return PlaybackV2SessionAuthority(
            owner: CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(serverId: account.serverId, serverURL: "https://silo.example",
                                                credentialGenerationID: UUID(), localAccountId: account.localAccountId),
                credentialOwner: .persistentServer(serverId: account.serverId), accessToken: "token", profileId: "p",
                profileToken: nil),
            installationID: "installation")
    }

    private func session(_ id: String) -> PlaybackSessionResponse {
        PlaybackSessionResponse(
            sessionId: id, userId: nil, profileId: "p", mediaFileId: 42, playMethod: "direct",
            position: 300, isPaused: false, streamUrl: "/api/v2/stream/\(id)", audioTrackIndex: nil,
            durationSeconds: 1800, subtitleUrls: nil, playbackInfo: nil
        )
    }

    private func selection(_ authority: PlaybackV2SessionAuthority) throws -> AccountSelection {
        let account = authority.owner.account
        return AccountSelection(serverId: account.serverId, localAccountId: try XCTUnwrap(account.localAccountId))
    }

    /// A player with the book playing. With `authority`, its current part
    /// streams in a session started under it; without, the part plays from
    /// a download and has no session.
    private func player(streamingUnder authority: PlaybackV2SessionAuthority?) throws -> AudioPlayerViewModel {
        let player = AudioPlayerViewModel()
        player.installPreviewSession(context: try book(), currentTime: 300, isPlaying: true)
        if let authority {
            player.installStreamedSessionForTesting(session("session-1"), authority: authority)
        }
        return player
    }

    /// Start Over opens a book at zero. Closed before a sound, it must not
    /// save that zero over the listener's place.
    func testClosingABookThatNeverPlayedLeavesItsPlaceAlone() async throws {
        for (played, expected) in [(false, []), (true, [300.0, 300.0])] {
            let player = AudioPlayerViewModel()
            var saves: [Double] = []
            player.streamFixture = .init(session: session("fixture"), authority: owner(setTo: .automatic),
                                         savePosition: { saves.append($0) })
            player.installPreviewSession(context: try book(), currentTime: played ? 300 : 0, isPlaying: played)
            await player.syncNowForTesting()
            await player.close()
            XCTAssertEqual(saves, expected)
        }
    }

    /// The listener seeks on and straight back, and closes the player before
    /// the place further on has been sent. Where they left the book wins.
    func testASeekBackWhileTheOtherPlaceIsStillSentIsWhatStays() async throws {
        let player = AudioPlayerViewModel()
        var saves: [Double] = []
        let upload = StubURLProtocol.Gate()
        player.streamFixture = .init(session: session("fixture"), authority: owner(setTo: .automatic), savePosition: {
            if $0 == 1200 { await upload.wait() }
            saves.append($0)
        })
        player.installPreviewSession(context: try book(), currentTime: 600, isPlaying: true)
        await player.syncNowForTesting()
        player.commitPlayheadForTesting(at: 1200, isExplicitSeek: true)
        let further = Task { await player.syncNowForTesting() }
        while await upload.waiterCount == 0 { await Task.yield() }

        player.commitPlayheadForTesting(at: 600, isExplicitSeek: true)
        let back = Task { await player.syncNowForTesting() }
        let closing = Task { await player.close() }
        for _ in 0..<20 { await Task.yield() }
        await upload.open()
        for task in [further, back, closing] { await task.value }

        XCTAssertTrue(saves.contains(1200))
        XCTAssertEqual(saves.last, 600)
    }

    /// While a book plays, Home reads its place once a minute at most. A
    /// pause tells it at once, also when the loop has just saved that place.
    func testAPauseTellsHomeAtOnce() async throws {
        let player = AudioPlayerViewModel()
        player.streamFixture = .init(session: session("fixture"), authority: owner(setTo: .automatic), savePosition: { _ in })
        player.installPreviewSession(context: try book(), currentTime: 300, isPlaying: true)
        let first = expectation(forNotification: .homeSectionsShouldRefresh, object: nil)
        await player.syncNowForTesting()
        await fulfillment(of: [first], timeout: 5)

        player.commitPlayheadForTesting(at: 330, isExplicitSeek: true)
        let quiet = expectation(forNotification: .homeSectionsShouldRefresh, object: nil)
        quiet.isInverted = true
        await player.syncNowForTesting()
        await fulfillment(of: [quiet], timeout: 0.2)

        let paused = expectation(forNotification: .homeSectionsShouldRefresh, object: nil)
        player.pause()
        await fulfillment(of: [paused], timeout: 5)
        await player.close()
    }

    private func announceDirectOnly() async {
        NotificationCenter.default.post(name: DirectConnections.directOnlyChosen, object: DirectConnections.shared)
        // The player hears on its own turn.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    func testABookThatIsStreamingStopsWhenTheDeviceIsSetToDirectOnly() async throws {
        let player = try player(streamingUnder: owner(setTo: .directOnly))
        XCTAssertTrue(player.isPlaying)

        await announceDirectOnly()

        XCTAssertEqual(player.error?.message, DirectOnlyUnavailable().localizedDescription,
                       "the sentence a start on a Direct-only device gives")
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.streamedSessionIDForTesting, "the stream's session is given up")
        XCTAssertTrue(player.hasActiveSession, "the book stays in the player")
        XCTAssertEqual(player.currentTime, 300, "at the position it stopped")
    }

    func testMiniPlayerPlayReopensTheOfferWithoutChangingTheSetting() async throws {
        let authority = owner(setTo: .directOnly)
        let player = try player(streamingUnder: authority)
        let store = AudioPlaybackStore(player: player)
        player.pause()
        player.stopStreamForDirectOnly()
        let stop = try XCTUnwrap(player.directStop)
        XCTAssertTrue(store.isShowingFullPlayer)
        XCTAssertFalse(stop.shouldPlay, "Reverting the setting must respect a paused book")
        XCTAssertEqual(stop.position, 300)
        XCTAssertFalse(player.canRecover(stop), "A different signed-in owner cannot accept this offer")

        store.dismissFullPlayer()
        player.togglePlayPause()
        XCTAssertTrue(store.isShowingFullPlayer)
        XCTAssertTrue(stop.shouldPlay, "An explicit Play requests a resume after the switch")
        XCTAssertFalse(player.hasEngineSourceForTesting)
        XCTAssertTrue(DirectConnections.shared.isDirectOnly(for: authority.owner))
        await store.close()
        XCTAssertNil(player.directStop)
        XCTAssertFalse(store.isShowingFullPlayer)
    }

    func testSwitchResumesAtTheInterruptionAndRejectsStaleOffers() async throws {
        let name = "AudiobookDirectOnlyTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults().removePersistentDomain(forName: name) }
        let isolated = SharedDefaults(suite: suite, standard: suite)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: isolated)
        let server = "audio-\(UUID().uuidString)"
        defer { _ = try? accounts.removeServer(server) }
        let tokens = TokenStore(keychain: keychain, defaults: isolated, accounts: accounts)
        await tokens.switchActiveServer(serverId: server)
        await tokens.setServerUrl("https://silo.example")
        try await tokens.installAccountSession(accessToken: "test", refreshToken: "refresh", accountID: "test")
        await tokens.setProfileId("listener")
        let captured = await tokens.captureOrdinaryRequestAuth()
        let authority = PlaybackV2SessionAuthority(owner: try XCTUnwrap(captured), installationID: "installation")
        let account = try selection(authority)

        // The connection path and the download scope read these mirrors.
        let defaults = SharedDefaults.shared
        let keys = [SharedStorage.activeServerIdKey, SharedStorage.activeAccountKey, SharedStorage.profileIdKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            DirectConnectionPathStore().set(.automatic, for: account)
            for (key, value) in zip(keys, saved) {
                if let value { defaults.setObject(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(server, forKey: SharedStorage.activeServerIdKey)
        defaults.set(try JSONEncoder().encode(account), forKey: SharedStorage.activeAccountKey)
        defaults.set("listener", forKey: SharedStorage.profileIdKey)
        let stub = APIv2TestStub()
        stub.reply(path: "/api/v2/catalog/items/book-1", 200, #"""
        {"content_id":"book-1","type":"audiobook","title":"Book","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"subtitles":[],"versions":[{"file_id":"42","file_name":"part.m4b","resolution":"",
         "codec_video":"","codec_audio":"aac","hdr":false,"container":"m4b","file_size":123,"duration":1800,
         "bitrate":12,"added_at":"2026-09-05T12:00:00.123Z","presentation_kind":"audiobook_part","presentation_part_index":1}]}
        """#)
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let player = AudioPlayerViewModel(api: api)
        let store = AudioPlaybackStore(player: player)
        player.onStarted = nil
        var loads: [Double] = []
        var saves: [Double] = []
        player.streamFixture = .init(session: session("fixture"), authority: authority, load: { [unowned player] in
            loads.append(player.currentTime)
        }, savePosition: { saves.append($0) })
        DirectConnectionPathStore().set(.directOnly, for: account)
        let initial = await store.start(contentId: "book-1", restart: true)
        guard case .failed = initial else { return XCTFail("The first stream must be refused") }
        let first = try XCTUnwrap(player.directStop)
        XCTAssertTrue(loads.isEmpty)
        XCTAssertFalse(player.hasActiveSession)
        store.isShowingFullPlayer = true
        XCTAssertTrue(store.canRetryDirectStop(first))
        defaults.set("other", forKey: SharedStorage.profileIdKey)
        XCTAssertFalse(store.canRetryDirectStop(first), "Hide the previous profile's switch")
        XCTAssertNil(store.retryDirectStop(first, switchToAutomatic: true))
        XCTAssertFalse(store.isShowingFullPlayer, "A press overtaken by a profile switch dismisses the stale offer")
        XCTAssertTrue(DirectConnections.shared.isDirectOnly(for: authority.owner))
        defaults.set("listener", forKey: SharedStorage.profileIdKey)
        XCTAssertTrue(store.canRetryDirectStop(first))
        store.isShowingFullPlayer = true
        let retry = try XCTUnwrap(store.retryDirectStop(first, switchToAutomatic: true))
        XCTAssertNil(store.retryDirectStop(first, switchToAutomatic: true), "Repeated presses start only once")
        guard case .playing = await retry.value else { return XCTFail("The switch should retry the initial start") }
        XCTAssertFalse(DirectConnections.shared.isDirectOnly(for: authority.owner))
        XCTAssertNil(player.directStop)

        XCTAssertTrue(player.hasSyncLoopForTesting)
        player.commitPlayheadForTesting(at: 812, isExplicitSeek: true)
        DirectConnectionPathStore().set(.directOnly, for: account)
        player.stopStreamForDirectOnly()
        let next = try XCTUnwrap(player.directStop)
        XCTAssertFalse(player.hasSyncLoopForTesting)
        XCTAssertNil(player.activePlaybackAuth)
        await player.syncNowForTesting()
        defaults.set("other", forKey: SharedStorage.profileIdKey)
        XCTAssertFalse(store.canRetryDirectStop(next))
        defaults.set("listener", forKey: SharedStorage.profileIdKey)
        XCTAssertTrue(store.canRetryDirectStop(next))
        XCTAssertNil(store.retryDirectStop(first, switchToAutomatic: true), "An earlier failure cannot retry the new one")
        let resume = try XCTUnwrap(store.retryDirectStop(next, switchToAutomatic: true))
        guard case .playing = await resume.value else { return XCTFail("The interrupted book should reload") }
        XCTAssertEqual(loads, [0, 812], "Do not replay Start Over after an interruption")
        XCTAssertEqual(saves, [812], "Neither a late tick nor retry can overwrite progress after a stop")
        XCTAssertTrue(player.hasSyncLoopForTesting)

        let interruption = try XCTUnwrap(AudiobookInterruption(contentId: "book-1", scope: next.scope))
        defer { if let sample = interruption.current { interruption.clear(sample) } }
        XCTAssertNil(interruption.current, "The successful reload retires its fallback")
        player.streamFixture?.uploadSucceeded = false
        player.commitPlayheadForTesting(at: 914, isExplicitSeek: true)
        DirectConnectionPathStore().set(.directOnly, for: account)
        player.stopStreamForDirectOnly()
        await player.syncNowForTesting()
        let pending = try XCTUnwrap(player.directStop)
        stub.sequence(path: "/api/v2/catalog/items/book-1", [.json(503, "{}")])
        let failed = try XCTUnwrap(store.retryDirectStop(pending, switchToAutomatic: true))
        guard case .failed = await failed.value else { return XCTFail("The details request should fail") }
        XCTAssertTrue(player.directStop === pending)
        XCTAssertTrue(store.canRetryDirectStop(pending))
        XCTAssertFalse(DirectConnections.shared.isDirectOnly(for: authority.owner))
        XCTAssertEqual(interruption.current?.position, 914)
        await store.close()
        XCTAssertEqual(saves, [812, 914], "Close must join the last final save without repeating it")

        // A fresh player has no last request or recovery card. Its read
        // still sees the old server position after the failed final write.
        let reopened = AudioPlayerViewModel(api: api)
        reopened.streamFixture = .init(session: session("fresh"), authority: authority, load: { [unowned reopened] in
            loads.append(reopened.currentTime)
        }, savePosition: { _ in })
        guard case .playing = await reopened.start(contentId: "book-1") else {
            return XCTFail("The interrupted book should reopen")
        }
        XCTAssertEqual(loads.last, 914)
        XCTAssertNil(interruption.current)
        await reopened.close()

        interruption.save(.init(position: 914, previousPositions: [0], wasPlayed: false, sampledAt: .now))
        guard case .playing = await reopened.start(contentId: "book-1", startPosition: 0) else {
            return XCTFail("An explicit chapter selection should open")
        }
        XCTAssertEqual(loads.last, 0, "Chapter one is not a Resume request")
        await reopened.close()
    }

    func testInterruptionIsScopedAndNeverReplacesChangedServerProgress() throws {
        let name = "AudiobookInterruption.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let profile = AccountScope(serverId: "server", localAccountId: "account", profileId: "listener")
        let other = AccountScope(serverId: "server", localAccountId: "account", profileId: "other")
        let store = try XCTUnwrap(AudiobookInterruption(contentId: "book", scope: profile, defaults: defaults))
        let first = AudiobookInterruption.Sample(position: 345, previousPositions: [0, 10, 300], wasPlayed: false, sampledAt: .now)
        store.save(first)
        XCTAssertNil(AudiobookInterruption(contentId: "book", scope: other, defaults: defaults)?.current)
        XCTAssertNil(AudiobookInterruption(contentId: "other", scope: profile, defaults: defaults)?.current)
        XCTAssertNil(AudiobookInterruption(contentId: "book", scope: nil, defaults: defaults))
        let saved = try XCTUnwrap(store.current)
        XCTAssertEqual(saved.resumePosition(serverPosition: 0, played: false), 345, "Short syncs may be ignored")
        XCTAssertEqual(saved.resumePosition(serverPosition: 10, played: false), 345)
        XCTAssertEqual(saved.resumePosition(serverPosition: 300, played: false), 345, "A pending write can land late")
        XCTAssertEqual(saved.resumePosition(serverPosition: 390, played: false), 390)
        XCTAssertEqual(saved.resumePosition(serverPosition: 240, played: false), 240, "Respect a later rewind")
        XCTAssertEqual(saved.resumePosition(serverPosition: 300, played: true), 300)
        store.save(.init(position: 600, previousPositions: [580], wasPlayed: false, sampledAt: .now))
        store.clear(first)
        XCTAssertEqual(store.current?.position, 600, "A late answer cannot clear a newer interruption")
    }

    func testDirectOnlyDuringADownloadedReplacementLeavesTheLocalLoadInCharge() async throws {
        let authority = owner(setTo: .automatic)
        let account = try selection(authority)
        let player = try player(streamingUnder: authority)
        var retired: [String] = []
        let retirement = expectation(description: "The local load retires the prior stream")
        player.streamFixture = .init(
            session: session("unused"), authority: authority,
            load: { XCTFail("The replacement must not stream") },
            stop: {
                retired.append($0)
                retirement.fulfill()
            },
            loadLocal: { [unowned player] in
                DirectConnectionPathStore().set(.directOnly, for: account)
                player.stopStreamForDirectOnly()
                XCTAssertTrue(player.hasEngineSourceForTesting)
            }
        )
        try await player.loadStreamForTesting()
        XCTAssertTrue(DirectConnections.shared.isDirectOnly(for: authority.owner))
        XCTAssertTrue(player.hasEngineSourceForTesting)
        XCTAssertNil(player.streamedSessionIDForTesting)
        XCTAssertNil(player.directStop)
        XCTAssertNil(player.error)
        await fulfillment(of: [retirement], timeout: 2)
        XCTAssertEqual(retired, ["session-1"])
        await player.close()
    }

    /// The choice is announced only when it becomes Direct only. One that
    /// was set back before a player heard of it holds nothing.
    func testABookOnAnAutomaticDevicePlaysOn() async throws {
        let player = try player(streamingUnder: owner(setTo: .automatic))

        await announceDirectOnly()

        XCTAssertNil(player.error)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.streamedSessionIDForTesting, "session-1")
    }

    /// A downloaded part plays from disk on a Direct-only device, and a
    /// player with no book has nothing to stop.
    func testNothingStopsWithoutABookThatIsStreaming() async throws {
        let downloaded = try player(streamingUnder: nil)
        let empty = AudioPlayerViewModel()

        await announceDirectOnly()

        XCTAssertNil(downloaded.error)
        XCTAssertTrue(downloaded.isPlaying)
        XCTAssertNil(empty.error)
        XCTAssertFalse(empty.hasActiveSession)
    }

    func testSettingChangedWhilePreparingRequestPreventsEngineAccess() async throws {
        let player = try player(streamingUnder: nil)
        let authority = owner(setTo: .automatic)
        let account = try selection(authority)
        var stopped: [String] = []
        player.streamFixture = .init(
            session: session("candidate"), authority: authority,
            prepare: { DirectConnectionPathStore().set(.directOnly, for: account) },
            load: { XCTFail("No media may reach the engine after request preparation") },
            stop: { stopped.append($0) }
        )
        do {
            try await player.loadStreamForTesting()
            XCTFail("The disallowed candidate was installed")
        } catch {
            XCTAssertTrue(error is DirectOnlyUnavailable, "The current load should report the setting change")
        }
        XCTAssertEqual(stopped, ["candidate"])
        XCTAssertNil(player.streamedSessionIDForTesting)
    }

    func testSettingStopsFirstPartDuringEngineLoadAndCloseWaitsForItsStop() async throws {
        let player = try player(streamingUnder: nil)
        let authority = owner(setTo: .automatic)
        let account = try selection(authority)
        var stopped: [String] = []
        player.streamFixture = .init(
            session: session("first"), authority: authority,
            load: { [unowned player] in
                XCTAssertTrue(player.hasEngineSourceForTesting)
                DirectConnectionPathStore().set(.directOnly, for: account)
                player.stopStreamForDirectOnly()
                XCTAssertFalse(player.hasEngineSourceForTesting)
                XCTAssertTrue(player.hasPendingClose)
            },
            stop: { stopped.append($0) }
        )
        do {
            try await player.loadStreamForTesting()
            XCTFail("The interrupted engine load must be superseded")
        } catch {
            XCTAssertTrue(error is CancellationError, "The observer took ownership of the stop")
        }
        XCTAssertEqual(player.error?.message, DirectOnlyUnavailable().localizedDescription)
        await player.close()
        XCTAssertEqual(stopped, ["first"])
        XCTAssertFalse(player.hasPendingClose)
    }

    func testCloseJoinsPendingDirectOnlyStopForAnActiveBook() async throws {
        let authority = owner(setTo: .directOnly)
        let player = try player(streamingUnder: authority)
        var stopped: [String] = []
        player.streamFixture = .init(session: session("unused"), authority: authority, stop: {
            await Task.yield()
            stopped.append($0)
        })
        player.stopStreamForDirectOnly()
        XCTAssertTrue(player.hasPendingClose)
        XCTAssertNil(player.streamedSessionIDForTesting)
        await player.close()
        XCTAssertEqual(stopped, ["session-1"])
        XCTAssertFalse(player.hasPendingClose)
    }

    func testRejectedLoadYieldsToANewerLoadDuringServerStop() async throws {
        let player = try player(streamingUnder: nil)
        let authority = owner(setTo: .automatic)
        let account = try selection(authority)
        let successor = session("seek")
        player.streamFixture = .init(
            session: session("first"), authority: authority,
            load: { DirectConnectionPathStore().set(.directOnly, for: account) },
            stop: { [unowned player] id in
                XCTAssertEqual(id, "first")
                DirectConnectionPathStore().set(.automatic, for: account)
                player.streamFixture = .init(session: successor, authority: authority)
                do {
                    try await player.loadStreamForTesting()
                } catch {
                    XCTFail("New load failed: \(error)")
                }
            }
        )
        do {
            try await player.loadStreamForTesting()
            XCTFail("The first load should have been refused")
        } catch {
            XCTAssertTrue(error is CancellationError, "A stale failure would reset the new load in start()")
        }
        XCTAssertEqual(player.streamedSessionIDForTesting, "seek")
        XCTAssertTrue(player.hasEngineSourceForTesting)
        await player.close()
    }
}
#endif

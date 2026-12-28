import Foundation
import XCTest
@testable import Silo

/// Both scope suites temporarily load an isolated account and restore the host's
/// selection, token store and downloads even when an assertion throws.
@MainActor
class DownloadScopeTestCase: XCTestCase {
    let accountA = "11111111-1111-4111-8111-111111111111"
    let accountB = "22222222-2222-4222-8222-222222222222"
    let profileOne = "profile-1"
    let profileTwo = "profile-2"

    private func makeAudiobookRecord(contentId: String, bookId: String?, revision: Int?) -> DownloadRecord {
        DownloadRecord(
            id: "dl-\(contentId)",
            contentId: contentId,
            episodeId: nil,
            batchId: nil,
            mediaFileId: "42",
            format: "original",
            revision: revision,
            serverStatus: "ready",
            localStatus: .completed,
            fileSize: 1_000,
            bytesDownloaded: 1_000,
            mediaFilename: "book.m4b",
            manifestFilename: "manifest.json",
            posterFilename: "poster.jpg",
            backdropFilename: nil,
            logoFilename: nil,
            subtitleFilenames: [:],
            title: "Test Book",
            subtitle: "Author",
            type: "audiobook",
            seriesId: nil,
            bookId: bookId,
            seriesTitle: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            posterThumbhash: nil,
            container: "m4b",
            stableIdentity: nil,
            registeredAt: Date(timeIntervalSince1970: 1_700_000_000),
            downloadedAt: Date(timeIntervalSince1970: 1_700_000_010),
            lastError: nil,
            retryCount: 0,
            taskIdentifier: nil
        )
    }

    func setSelection(serverId: String?, localAccountId: String?, profileId: String?) throws {
        let defaults = SharedDefaults.shared
        if let serverId {
            defaults.set(serverId, forKey: SharedStorage.activeServerIdKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
        }
        if let serverId, let localAccountId {
            let data = try JSONEncoder().encode(AccountSelection(serverId: serverId, localAccountId: localAccountId))
            defaults.set(data, forKey: SharedStorage.activeAccountKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.activeAccountKey)
        }
        if let profileId {
            defaults.set(profileId, forKey: SharedStorage.profileIdKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.profileIdKey)
        }
    }

    func withLoadedScope(
        contentId: String,
        bookId: String? = nil,
        includePlaybackData: Bool = true,
        revision: Int? = nil,
        serverId overrideServerId: String? = nil,
        localAccountId overrideAccountId: String? = nil,
        _ body: (_ serverId: String, _ record: DownloadRecord) async throws -> Void
    ) async throws {
        #if os(iOS)
        // Drain the host app's launch bootstrap before touching ServerRegistry.shared,
        // so `AccountSessions.removeServersWithoutAccounts()` cannot race our synthetic
        // accountless test server.
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        #endif
        let defaults = SharedDefaults.shared
        let priorServerId = defaults.string(forKey: SharedStorage.activeServerIdKey)
        let priorServerURL = defaults.string(forKey: SharedStorage.serverUrlKey)
        let priorAccountData = defaults.data(forKey: SharedStorage.activeAccountKey)
        let priorProfileId = defaults.string(forKey: SharedStorage.profileIdKey)
        let priorRegistryActive = ServerRegistry.shared.activeServerId

        let serverId = overrideServerId ?? "scope-test-\(UUID().uuidString.lowercased())"
        let scopeAccountId = overrideAccountId ?? accountA
        let record = makeAudiobookRecord(contentId: contentId, bookId: bookId, revision: revision)
        var caughtError: Error?
        do {
            let server = ServerEntry(
                id: serverId,
                url: "https://\(serverId).example",
                fetchedName: "Scope Test",
                lastUsedAt: Date()
            )
            XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(server))
            let switched = await ServerRegistry.shared.switchTo(serverId: serverId)
            XCTAssertTrue(switched)

            // On a fresh host the first activation retires pre-migration
            // downloads. Complete it before installing the current-format fixture.
            _ = await DownloadManager.shared.activateScopeIfNeeded()
            var storeFile = DownloadStoreFile.empty
            storeFile.records[record.id] = record
            if includePlaybackData {
                storeFile.localProgress[contentId] = LocalProgressEntry(
                    position: 120,
                    duration: 600,
                    completed: false,
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_020)
                )
            }
            await DownloadStore.shared.save(
                storeFile,
                serverId: serverId,
                localAccountId: scopeAccountId,
                profileId: profileOne
            )
            if includePlaybackData {
                let manifestJSON = Data("""
                {"downloadId":"\(record.id)","contentId":"\(contentId)","type":"audiobook","quality":"original","mediaFileId":"42","title":"Test Book","durationSeconds":600}
                """.utf8)
                let manifestURL = DownloadFilePaths.fileURLForWriting(
                    serverId: serverId,
                    localAccountId: scopeAccountId,
                    profileId: profileOne,
                    downloadId: record.id,
                    filename: "manifest.json"
                )
                try manifestJSON.write(to: manifestURL)
                let posterURL = DownloadFilePaths.fileURLForWriting(
                    serverId: serverId,
                    localAccountId: scopeAccountId,
                    profileId: profileOne,
                    downloadId: record.id,
                    filename: "poster.jpg"
                )
                try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: posterURL)
            }
            try setSelection(serverId: serverId, localAccountId: scopeAccountId, profileId: profileOne)
            let activated = await DownloadManager.shared.activateScopeIfNeeded()
            XCTAssertTrue(activated)
            try await body(serverId, record)
        } catch {
            caughtError = error
        }

        if let priorRegistryActive,
           ServerRegistry.shared.entry(with: priorRegistryActive) != nil {
            _ = await ServerRegistry.shared.switchTo(serverId: priorRegistryActive)
        }
        _ = await ServerRegistry.shared.remove(serverId: serverId)
        DownloadFilePaths.removeDownloadDirectory(
            serverId: serverId,
            localAccountId: scopeAccountId,
            profileId: profileOne,
            downloadId: record.id
        )
        _ = await DownloadStore.shared.removeAccount(serverId: serverId, localAccountId: scopeAccountId)
        try? FileManager.default.removeItem(
            at: DownloadFilePaths.serverPath(serverId: serverId, root: DownloadFilePaths.rootDirectory())
        )
        if let priorServerId {
            defaults.set(priorServerId, forKey: SharedStorage.activeServerIdKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
        }
        if let priorServerURL {
            defaults.set(priorServerURL, forKey: SharedStorage.serverUrlKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.serverUrlKey)
        }
        if let priorAccountData {
            defaults.set(priorAccountData, forKey: SharedStorage.activeAccountKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.activeAccountKey)
        }
        if let priorProfileId {
            defaults.set(priorProfileId, forKey: SharedStorage.profileIdKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.profileIdKey)
        }
        if priorRegistryActive == nil {
            await TokenStore.shared.switchActiveServer(serverId: priorServerId ?? "")
            await TokenStore.shared.setServerUrl(priorServerURL ?? "")
        }
        _ = await DownloadManager.shared.activateScopeIfNeeded()

        if let caughtError {
            throw caughtError
        }
    }
}

/// Verifies scoped `DownloadManager` lookups, `AudioPlayerViewModel` scope and
/// offline-fallback fencing, `SiloAPI.itemDetail(owner:)` barrier timing, and
/// `AudioPlaybackStore` superseded-start cleanup.
@MainActor
final class DownloadScopeLookupTests: DownloadScopeTestCase {
    private let contentId = "audiobook-scope-test"

    func testProgressOwnerAndScopedProgressRequireMatchingServerAccountAndProfile() async throws {
        try await withLoadedScope(contentId: contentId) { serverId, loadedRecord in
            let downloads = DownloadManager.shared
            let matching = AccountScope(serverId: serverId, localAccountId: accountA, profileId: profileOne)
            let otherAccount = AccountScope(serverId: serverId, localAccountId: accountB, profileId: profileOne)
            let otherServer = AccountScope(serverId: "other-\(serverId)", localAccountId: accountA, profileId: profileOne)
            let otherProfile = AccountScope(serverId: serverId, localAccountId: accountA, profileId: profileTwo)
            let noProfile = AccountScope(serverId: serverId, localAccountId: accountA, profileId: nil)

            XCTAssertNotNil(downloads.progressOwner(for: matching))
            XCTAssertNil(downloads.progressOwner(for: otherAccount))
            XCTAssertNil(downloads.progressOwner(for: otherServer))
            XCTAssertNil(downloads.progressOwner(for: otherProfile))
            XCTAssertNil(downloads.progressOwner(for: noProfile))

            let handoffAuth = CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(
                    serverId: serverId,
                    serverURL: "https://\(serverId).example",
                    credentialGenerationID: UUID(),
                    localAccountId: nil
                ),
                credentialOwner: .temporary,
                accessToken: "token",
                profileId: profileOne,
                profileToken: nil
            )
            let awaitingSignInAuth = CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(
                    serverId: serverId,
                    serverURL: "https://\(serverId).example",
                    credentialGenerationID: UUID(),
                    localAccountId: nil
                ),
                credentialOwner: .persistentServer(serverId: serverId),
                accessToken: nil,
                profileId: profileOne,
                profileToken: nil
            )

            // Persistent accounts awaiting sign-in retain their local download scope;
            // temporary handoff credentials never inherit local downloads.
            XCTAssertEqual(AudioPlayerViewModel.downloadScope(auth: awaitingSignInAuth), matching)
            XCTAssertNil(AudioPlayerViewModel.downloadScope(auth: handoffAuth))

            XCTAssertEqual(downloads.localProgress(forMediaItemId: contentId, in: matching)?.position, 120)
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherAccount))
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherServer))
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherProfile))

            // A scoped note must not mutate the loaded store for a mismatched or nil scope.
            downloads.noteAudiobook(contentId: contentId, bookId: "wrong-book", author: "Wrong Scope Author", in: otherAccount)
            downloads.noteAudiobook(contentId: contentId, bookId: "wrong-book", author: "Wrong Server Author", in: otherServer)
            downloads.noteAudiobook(contentId: contentId, bookId: "wrong-book", author: "Wrong Profile Author", in: otherProfile)
            downloads.noteAudiobook(contentId: contentId, bookId: "wrong-book", author: "Nil Scope Author", in: nil)
            XCTAssertEqual(downloads.record(forContentId: contentId, in: matching)?.subtitle, "Author")
            XCTAssertNil(downloads.record(forContentId: contentId, in: matching)?.bookId)

            downloads.noteAudiobook(contentId: contentId, bookId: "book-1", author: "Updated Author", in: matching)
            XCTAssertEqual(downloads.record(forContentId: contentId, in: matching)?.subtitle, "Updated Author")

            // Scoped manifest load and poster lookup succeed for the matching scope
            // and reject mismatched or nil scopes (and nonexistent poster files).
            let matchedManifest = await downloads.loadManifest(for: loadedRecord, in: matching)
            XCTAssertEqual(matchedManifest?.downloadId, loadedRecord.id)
            let mismatchedAccountManifest = await downloads.loadManifest(for: loadedRecord, in: otherAccount)
            XCTAssertNil(mismatchedAccountManifest)
            let mismatchedServerManifest = await downloads.loadManifest(for: loadedRecord, in: otherServer)
            XCTAssertNil(mismatchedServerManifest)
            let mismatchedProfileManifest = await downloads.loadManifest(for: loadedRecord, in: otherProfile)
            XCTAssertNil(mismatchedProfileManifest)
            let nilScopeManifest = await downloads.loadManifest(for: loadedRecord, in: nil)
            XCTAssertNil(nilScopeManifest)

            XCTAssertNotNil(downloads.posterImageURL(for: loadedRecord, in: matching))
            XCTAssertNil(downloads.posterImageURL(for: loadedRecord, in: otherAccount))
            XCTAssertNil(downloads.posterImageURL(for: loadedRecord, in: otherServer))
            XCTAssertNil(downloads.posterImageURL(for: loadedRecord, in: otherProfile))
            XCTAssertNil(downloads.posterImageURL(for: loadedRecord, in: nil))

            var missingPosterRecord = loadedRecord
            missingPosterRecord.posterFilename = "missing.jpg"
            XCTAssertNil(downloads.posterImageURL(for: missingPosterRecord, in: matching))
        }
    }

    func testLoadManifestAcceptsPreRevisionStampAndRejectsChangedRevisionOrFormat() async throws {
        try await withLoadedScope(contentId: contentId, revision: 1) { serverId, stampedRecord in
            let downloads = DownloadManager.shared
            let matching = AccountScope(serverId: serverId, localAccountId: accountA, profileId: profileOne)

            // A pre-revision snapshot (revision == nil) matches a store record that
            // reconcile stamped with revision 1 without replacing the local file.
            var preRevisionSnapshot = stampedRecord
            preRevisionSnapshot.revision = nil
            let legacyManifest = await downloads.loadManifest(for: preRevisionSnapshot, in: matching)
            XCTAssertEqual(legacyManifest?.downloadId, stampedRecord.id)

            // A genuine revision replacement or format change must still be rejected.
            var olderRevisionSnapshot = stampedRecord
            olderRevisionSnapshot.revision = 2
            let newerRevisionManifest = await downloads.loadManifest(for: olderRevisionSnapshot, in: matching)
            XCTAssertNil(newerRevisionManifest)

            var changedFormatSnapshot = preRevisionSnapshot
            changedFormatSnapshot.format = "720p"
            let changedFormatManifest = await downloads.loadManifest(for: changedFormatSnapshot, in: matching)
            XCTAssertNil(changedFormatManifest)
        }
    }

    func testDownloadScopeRejectsTemporaryAndMismatchedAuthEvenWithExpectedScope() {
        let serverId = "scope-expected-test"
        let matching = AccountScope(serverId: serverId, localAccountId: accountA, profileId: profileOne)
        let handoffAuth = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(
                serverId: serverId,
                serverURL: "https://\(serverId).example",
                credentialGenerationID: UUID(),
                localAccountId: nil
            ),
            credentialOwner: .temporary,
            accessToken: "token",
            profileId: profileOne,
            profileToken: nil
        )
        let otherAccountAuth = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(
                serverId: serverId,
                serverURL: "https://\(serverId).example",
                credentialGenerationID: UUID(),
                localAccountId: accountB
            ),
            credentialOwner: .persistentServer(serverId: serverId),
            accessToken: "token",
            profileId: profileOne,
            profileToken: nil
        )

        XCTAssertNil(AudioPlayerViewModel.downloadScope(expectedScope: matching, auth: handoffAuth))
        XCTAssertNil(AudioPlayerViewModel.downloadScope(expectedScope: matching, auth: otherAccountAuth))
    }

    func testItemDetailWithOwnerInvokesRecheckBarrierOnceAfterRead() async throws {
        let stub = APIv2TestStub()
        let name = "DownloadScopeLookupTests.barrier.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }

        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: "scope-barrier")
        await tokens.setServerUrl("https://catalog.example")
        await tokens.setProfileId(profileOne)

        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            var requestsAtFirstCall = -1
            func record(requestCount: Int) {
                lock.lock()
                if count == 0 { requestsAtFirstCall = requestCount }
                count += 1
                lock.unlock()
            }
        }
        let counter = Counter()
        let api = SiloAPI(http: http, tokenStore: tokens, ownerRecheckBarrier: {
            counter.record(requestCount: stub.requests.count)
        })
        stub.reply(
            path: "/api/v2/catalog/items/book-1",
            200,
            #"{"content_id":"book-1","type":"audiobook","title":"Book","status":"available","genres":[],"keywords":[],"cast":[],"crew":[],"versions":[],"subtitles":[]}"#
        )

        let capturedAuth = await api.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(capturedAuth)
        let detail = try await api.itemDetail(contentId: "book-1", owner: auth)
        XCTAssertEqual(detail.contentId, "book-1")
        XCTAssertEqual(counter.count, 1, "ownerRecheckBarrier must run once after decoding, not before dispatch")
        XCTAssertEqual(counter.requestsAtFirstCall, 1, "HTTP request must have completed before ownerRecheckBarrier fires")
    }

    func testOfflineAudiobookWithNilAuthOpensOfflineInsteadOfSuperseding() async throws {
        try await withLoadedScope(contentId: contentId) { serverId, _ in
            let name = "DownloadScopeLookupTests.nilAuth.\(UUID().uuidString)"
            let suite = try XCTUnwrap(UserDefaults(suiteName: name))
            addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }

            // Isolated TokenStore with no server URL yields captureOrdinaryRequestAuth() == nil.
            let tokens = TokenStore(
                keychain: SharedKeychain(service: name, accessGroup: nil),
                defaults: SharedDefaults(suite: suite, standard: suite)
            )
            let stub = APIv2TestStub()
            let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
            let initialAuth = await api.captureOrdinaryRequestAuth()
            XCTAssertNil(initialAuth)

            let player = AudioPlayerViewModel(api: api)
            let matching = AccountScope(serverId: serverId, localAccountId: accountA, profileId: profileOne)
            let outcome = await player.start(contentId: contentId, expectedScope: matching)
            // The fixture seeds manifest.json without book.m4b, so reaching the
            // offline path fails with mediaFileMissing rather than aborting as
            // .superseded via SiloAPI.detailReadAuth().
            guard case .failed = outcome else {
                return XCTFail("Expected offline start to reach offlineContext/loadTrack (.failed), got \(outcome)")
            }
            XCTAssertEqual(stub.requests.count, 0, "Nil-auth offline start must not issue online itemDetail requests")
        }
    }

    func testAudioPlaybackStoreDismissesFullPlayerWhenSuperseded() async throws {
        try await withLoadedScope(contentId: contentId) { serverId, _ in
            let store = AudioPlaybackStore()
            store.play(contentId: contentId)
            XCTAssertTrue(store.isShowingFullPlayer)

            // Switch active profile before the queued start task runs.
            try setSelection(serverId: serverId, localAccountId: accountA, profileId: profileTwo)

            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while store.hasActiveOrPendingPlayback, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(store.hasActiveOrPendingPlayback)
            XCTAssertFalse(store.isShowingFullPlayer, "A superseded play() must dismiss the empty full player sheet")
        }
    }

    func testOfflineFallbackRejectsTemporaryHandoffOverlayWhenExpectedOwnerIsNil() async throws {
        let name = "DownloadScopeLookupTests.ownerFence.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }

        let testServerId = "scope-test-\(UUID().uuidString.lowercased())"
        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: testServerId)
        await tokens.setServerUrl("https://\(testServerId).example")
        let signIn = try await tokens.installAccountSession(
            accessToken: "persistent-access",
            refreshToken: "persistent-refresh",
            accountID: "user-1",
            username: "reader"
        )
        await tokens.setProfileId(profileOne)
        let savedAccountId = signIn.account.localAccountId

        try await withLoadedScope(
            contentId: contentId,
            serverId: testServerId,
            localAccountId: savedAccountId
        ) { serverId, _ in
            let stub = APIv2TestStub()
            stub.fail(.cannotConnectToHost)
            let detailPath = "/api/v2/catalog/items/\(contentId)"
            stub.hold(path: detailPath)

            let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
            ConnectionMonitor.shared.noteServerResponded()
            let player = AudioPlayerViewModel(api: api)
            let matching = AccountScope(serverId: serverId, localAccountId: savedAccountId, profileId: profileOne)

            let startTask = Task {
                await player.start(contentId: contentId, expectedScope: matching)
            }
            await stub.waitUntilHeld()

            // Activating a temporary handoff leaves SharedDefaults AccountScope.current
            // unchanged while replacing TokenStore's active credential owner.
            let tempScope = TemporaryAuthScope(
                credentialGenerationID: UUID(),
                serverId: "handoff-server",
                serverURL: "https://handoff.example",
                accessToken: "guest-access",
                refreshToken: "guest-refresh",
                profileId: "guest-profile",
                profileToken: "guest-token",
                controllerDeviceId: "controller-1",
                expiresAt: Date().addingTimeInterval(3600)
            )
            _ = await tokens.beginTemporaryScope(tempScope)
            stub.release()

            let outcome = await startTask.value
            XCTAssertEqual(
                outcome,
                .superseded,
                "Activating a temporary handoff during a failing online detail load must supersede offline fallback instead of opening the persistent download"
            )
        }
    }
}

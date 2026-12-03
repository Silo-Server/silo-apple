import Foundation
import XCTest
@testable import Silo

/// Verifies that `DownloadManager` does not expose records, local progress, or
/// a `ProgressOwner` from an outgoing account/profile scope once the active or
/// requested `(serverId, localAccountId, profileId)` no longer matches the
/// loaded store.
@MainActor
final class DownloadScopeLookupTests: XCTestCase {
    private let accountA = "11111111-1111-4111-8111-111111111111"
    private let accountB = "22222222-2222-4222-8222-222222222222"
    private let profileOne = "profile-1"
    private let profileTwo = "profile-2"
    private let contentId = "audiobook-scope-test"

    private func makeAudiobookRecord() -> DownloadRecord {
        DownloadRecord(
            id: "dl-\(contentId)",
            contentId: contentId,
            episodeId: nil,
            batchId: nil,
            mediaFileId: "42",
            format: "original",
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

    private func setSelection(serverId: String?, localAccountId: String?, profileId: String?) throws {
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

    private func withLoadedScope(
        _ body: (_ serverId: String, _ record: DownloadRecord) async throws -> Void
    ) async throws {
        let defaults = SharedDefaults.shared
        let priorServerId = defaults.string(forKey: SharedStorage.activeServerIdKey)
        let priorAccountData = defaults.data(forKey: SharedStorage.activeAccountKey)
        let priorProfileId = defaults.string(forKey: SharedStorage.profileIdKey)
        let priorRegistryActive = ServerRegistry.shared.activeServerId

        let serverId = "scope-test-\(UUID().uuidString.lowercased())"
        let server = ServerEntry(
            id: serverId,
            url: "https://\(serverId).example",
            fetchedName: "Scope Test",
            lastUsedAt: Date()
        )
        XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(server))
        let switched = await ServerRegistry.shared.switchTo(serverId: serverId)
        XCTAssertTrue(switched)

        var storeFile = DownloadStoreFile.empty
        let record = makeAudiobookRecord()
        storeFile.records[record.id] = record
        storeFile.localProgress[contentId] = LocalProgressEntry(
            position: 120,
            duration: 600,
            completed: false,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_020)
        )
        await DownloadStore.shared.save(
            storeFile,
            serverId: serverId,
            localAccountId: accountA,
            profileId: profileOne
        )
        let manifestJSON = Data("""
        {"downloadId":"\(record.id)","contentId":"\(contentId)","type":"audiobook","quality":"original","mediaFileId":"42","title":"Test Book"}
        """.utf8)
        let manifestURL = DownloadFilePaths.fileURLForWriting(
            serverId: serverId,
            localAccountId: accountA,
            profileId: profileOne,
            downloadId: record.id,
            filename: "manifest.json"
        )
        try manifestJSON.write(to: manifestURL)
        let posterURL = DownloadFilePaths.fileURLForWriting(
            serverId: serverId,
            localAccountId: accountA,
            profileId: profileOne,
            downloadId: record.id,
            filename: "poster.jpg"
        )
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: posterURL)

        var caughtError: Error?
        do {
            try setSelection(serverId: serverId, localAccountId: accountA, profileId: profileOne)
            let activated = await DownloadManager.shared.activateScopeIfNeeded()
            XCTAssertTrue(activated)
            try await body(serverId, record)
        } catch {
            caughtError = error
        }

        if let priorRegistryActive {
            _ = await ServerRegistry.shared.switchTo(serverId: priorRegistryActive)
        }
        _ = await ServerRegistry.shared.remove(serverId: serverId)
        DownloadFilePaths.removeDownloadDirectory(
            serverId: serverId,
            localAccountId: accountA,
            profileId: profileOne,
            downloadId: record.id
        )
        await DownloadStore.shared.removeAccount(serverId: serverId, localAccountId: accountA)
        if let priorServerId {
            defaults.set(priorServerId, forKey: SharedStorage.activeServerIdKey)
        } else {
            defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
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
        _ = await DownloadManager.shared.activateScopeIfNeeded()

        if let caughtError {
            throw caughtError
        }
    }

    func testRecordLookupRejectsOutgoingScopeWhenActiveScopeChanges() async throws {
        try await withLoadedScope { serverId, record in
            XCTAssertEqual(DownloadManager.shared.record(forContentId: contentId)?.id, record.id)

            // Same profileId under another account while DownloadManager still holds accountA's store.
            try setSelection(serverId: serverId, localAccountId: accountB, profileId: profileOne)
            XCTAssertNil(DownloadManager.shared.record(forContentId: contentId))

            // Different profileId under the same account.
            try setSelection(serverId: serverId, localAccountId: accountA, profileId: profileTwo)
            XCTAssertNil(DownloadManager.shared.record(forContentId: contentId))

            // Different serverId with the same account and profileId.
            try setSelection(serverId: "other-\(serverId)", localAccountId: accountA, profileId: profileOne)
            XCTAssertNil(DownloadManager.shared.record(forContentId: contentId))

            // Signed-out / no active scope.
            try setSelection(serverId: nil, localAccountId: nil, profileId: nil)
            XCTAssertNil(DownloadManager.shared.record(forContentId: contentId))
        }
    }

    func testProgressOwnerAndScopedProgressRequireMatchingServerAccountAndProfile() async throws {
        try await withLoadedScope { serverId, loadedRecord in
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

            let matchingAuth = CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(
                    serverId: serverId,
                    serverURL: "https://\(serverId).example",
                    credentialGenerationID: UUID(),
                    localAccountId: accountA
                ),
                credentialOwner: .persistentServer(serverId: serverId),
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

            XCTAssertNotNil(downloads.progressOwner(for: matchingAuth))
            XCTAssertNil(downloads.progressOwner(for: otherAccountAuth))
            XCTAssertNil(downloads.progressOwner(for: handoffAuth))
            XCTAssertNil(downloads.progressOwner(for: nil as CapturedOrdinaryRequestAuth?))

            // Persistent accounts awaiting sign-in retain their local download scope;
            // temporary handoff credentials never inherit local downloads.
            XCTAssertEqual(AudioPlayerViewModel.downloadScope(auth: awaitingSignInAuth), matching)
            XCTAssertNil(AudioPlayerViewModel.downloadScope(auth: handoffAuth))

            XCTAssertEqual(downloads.localProgress(forMediaItemId: contentId, in: matching)?.position, 120)
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherAccount))
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherServer))
            XCTAssertNil(downloads.localProgress(forMediaItemId: contentId, in: otherProfile))

            // Scoped author update must not mutate the loaded store for a mismatched or nil scope.
            downloads.noteAudiobookAuthor(contentId: contentId, author: "Wrong Scope Author", in: otherAccount)
            downloads.noteAudiobookAuthor(contentId: contentId, author: "Wrong Server Author", in: otherServer)
            downloads.noteAudiobookAuthor(contentId: contentId, author: "Wrong Profile Author", in: otherProfile)
            downloads.noteAudiobookAuthor(contentId: contentId, author: "Nil Scope Author", in: nil)
            XCTAssertEqual(downloads.record(forContentId: contentId, in: matching)?.subtitle, "Author")

            downloads.noteAudiobookAuthor(contentId: contentId, author: "Updated Author", in: matching)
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
}

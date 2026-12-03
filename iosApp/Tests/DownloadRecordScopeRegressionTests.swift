import Foundation
import XCTest
@testable import Silo

/// Merge-base-compatible regression test verifying that `DownloadManager.record(forContentId:)`
/// does not expose a record from an outgoing account/profile scope once the active
/// `(serverId, localAccountId, profileId)` selection changes.
@MainActor
final class DownloadRecordScopeRegressionTests: XCTestCase {
    private let accountA = "11111111-1111-4111-8111-111111111111"
    private let accountB = "22222222-2222-4222-8222-222222222222"
    private let profileOne = "profile-1"
    private let profileTwo = "profile-2"
    private let contentId = "audiobook-record-scope-regression"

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

        let serverId = "scope-reg-\(UUID().uuidString.lowercased())"
        let record = makeAudiobookRecord()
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

            var storeFile = DownloadStoreFile.empty
            storeFile.records[record.id] = record
            await DownloadStore.shared.save(
                storeFile,
                serverId: serverId,
                localAccountId: accountA,
                profileId: profileOne
            )
            try setSelection(serverId: serverId, localAccountId: accountA, profileId: profileOne)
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
            localAccountId: accountA,
            profileId: profileOne,
            downloadId: record.id
        )
        await DownloadStore.shared.removeAccount(serverId: serverId, localAccountId: accountA)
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
}

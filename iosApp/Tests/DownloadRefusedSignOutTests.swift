#if !os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// Signing out deletes the account's downloads before it is decided. When it
/// is then refused, the app says so and the account stays signed in.
@MainActor
final class DownloadRefusedSignOutTests: DownloadScopeTestCase {
    private var downloads: DownloadManager { .shared }

    func testTheAccountCanDownloadAgainAfterARefusedSignOut() async throws {
        try await withSignedInAccount { serverId, accountId, record in
            let removed = await AccountSessions.removeServer(serverId, onlyIf: { false })
            XCTAssertFalse(removed)
            XCTAssertNil(downloads.record(id: record.id), "its downloads went before the refusal")

            let kept = await keepsADownload(record, serverId, accountId)
            XCTAssertTrue(kept)
        }
    }

    /// Two sign-outs of one account can overlap. One that is refused decides
    /// nothing while the other may still go through.
    func testARefusalWaitsForAnotherSignOutOfTheAccount() async throws {
        try await withSignedInAccount { serverId, accountId, record in
            await downloads.deleteAllDownloads(forAccount: accountId, serverId: serverId)
            await downloads.deleteAllDownloads(forAccount: accountId, serverId: serverId)

            downloads.accountStaysSaved(accountId, serverId: serverId)
            let keptEarly = await keepsADownload(record, serverId, accountId)
            XCTAssertFalse(keptEarly)

            downloads.accountStaysSaved(accountId, serverId: serverId)
            let kept = await keepsADownload(record, serverId, accountId)
            XCTAssertTrue(kept)
        }
    }

    /// The keychain refused to forget the account, so signing in again brings
    /// the same one back.
    func testAnAccountTheKeychainKeptCanDownloadAgain() async throws {
        for (outcome, keeps) in [(AuthService.SignOutOutcome.localOnly, true), (.completed, false)] {
            try await withSignedInAccount { serverId, accountId, record in
                let fence = AccountLocalData.beginRemoval(serverId: serverId, localAccountId: accountId)
                await downloads.deleteAllDownloads(forAccount: accountId, serverId: serverId)
                AccountSessions.finishRemoval(fence, outcome)
                let kept = await keepsADownload(record, serverId, accountId)
                XCTAssertEqual(kept, keeps)
            }
        }
    }

    /// Whether the account's downloads load, and one saved now is there later.
    private func keepsADownload(_ record: DownloadRecord, _ serverId: String, _ accountId: String) async -> Bool {
        let loaded = await downloads.activateScopeIfNeeded()
        var file = DownloadStoreFile.empty
        file.records[record.id] = record
        let store = DownloadStore.shared
        await store.save(file, serverId: serverId, localAccountId: accountId, profileId: profileOne)
        let saved = await store.load(serverId: serverId, localAccountId: accountId, profileId: profileOne)
        return loaded && saved.records[record.id] != nil
    }

    private func withSignedInAccount(
        _ body: (_ serverId: String, _ accountId: String, _ record: DownloadRecord) async throws -> Void
    ) async throws {
        let serverId = "scope-refused-\(UUID().uuidString.lowercased())"
        let accountId = try AccountStore.shared.saveSignIn(
            serverId: serverId, origin: "https://\(serverId).example", serverUserId: "1", username: "Alex",
            accessToken: "access", refreshToken: nil, replacingOtherAccounts: false
        ).account.localAccountId
        defer { _ = try? AccountStore.shared.removeServer(serverId) }
        try await withLoadedScope(
            contentId: "movie-1", includePlaybackData: false, serverId: serverId, localAccountId: accountId
        ) { _, record in
            try await body(serverId, accountId, record)
        }
    }
}
#endif

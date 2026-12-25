import Foundation
import XCTest
@testable import Silo

/// Signing out deletes the account's downloads before it is decided. When it
/// is then refused, the app says so and the account stays signed in.
@MainActor
final class DownloadRefusedSignOutTests: DownloadScopeTestCase {
    func testTheAccountCanDownloadAgainAfterARefusedSignOut() async throws {
        let serverId = "scope-refused-\(UUID().uuidString.lowercased())"
        let account = try AccountStore.shared.saveSignIn(
            serverId: serverId, origin: "https://\(serverId).example", serverUserId: "1", username: "Alex",
            accessToken: "access", refreshToken: nil, replacingOtherAccounts: false
        ).account
        defer { _ = try? AccountStore.shared.removeServer(serverId) }

        try await withLoadedScope(
            contentId: "movie-1", includePlaybackData: false, serverId: serverId, localAccountId: account.localAccountId
        ) { _, record in
            let downloads = DownloadManager.shared
            let removed = await AccountSessions.removeServer(serverId, onlyIf: { false })
            XCTAssertFalse(removed)
            XCTAssertNil(downloads.record(id: record.id), "its downloads went before the refusal")

            let loaded = await downloads.activateScopeIfNeeded()
            XCTAssertTrue(loaded)
        }
    }
}

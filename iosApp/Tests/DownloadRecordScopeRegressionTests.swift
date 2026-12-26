import Foundation
import XCTest
@testable import Silo

@MainActor
final class DownloadRecordScopeRegressionTests: DownloadScopeTestCase {
    private let contentId = "audiobook-record-scope-regression"

    func testRecordLookupRejectsOutgoingScopeWhenActiveScopeChanges() async throws {
        try await withLoadedScope(
            contentId: contentId,
            includePlaybackData: false,
            serverId: "scope-reg-\(UUID().uuidString.lowercased())"
        ) { serverId, record in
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

    /// A Play link can name a book, while its download is one edition. With
    /// the server away the link plays that edition.
    func testAPlayLinkToABookFindsItsDownloadOffline() async throws {
        try await withLoadedScope(contentId: contentId, bookId: "book-1", includePlaybackData: false) { serverId, _ in
            for link in ["book-1", contentId] {
                let download = DownloadManager.shared.record(forPlayLink: link)
                XCTAssertEqual(PlayLinkTarget(detail: .failure(URLError(.notConnectedToInternet)), download: download),
                               .audiobook(editionId: contentId))
            }
            XCTAssertNil(DownloadManager.shared.record(forPlayLink: "another-book"))

            try setSelection(serverId: serverId, localAccountId: accountB, profileId: profileOne)
            XCTAssertNil(DownloadManager.shared.record(forPlayLink: "book-1"), "another account's download")
        }
    }
}

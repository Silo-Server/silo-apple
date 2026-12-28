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

    /// A download from before the server had books names none. Once the
    /// player has read the edition's detail, a link to the book plays it.
    func testADownloadFromBeforeBooksLearnsItsBookFromItsDetail() async throws {
        let name = "DownloadRecordScopeRegressionTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        let serverId = "scope-reg-\(UUID().uuidString.lowercased())"
        await tokens.switchActiveServer(serverId: serverId)
        await tokens.setServerUrl("https://\(serverId).example")
        let account = try await tokens.installAccountSession(
            accessToken: "access", refreshToken: "refresh", accountID: "user-1", username: "reader"
        ).account.localAccountId
        await tokens.setProfileId(profileOne)
        let stub = APIv2TestStub()
        stub.reply(path: "/api/v2/catalog/items/\(contentId)", 200, #"""
        {"content_id":"\#(contentId)","work_id":"book-1","type":"audiobook","title":"Emma","genres":[],"status":"",
         "cast":[],"crew":[],"subtitles":[],"versions":[{"file_id":"42","added_at":"2026-01-01T00:00:00Z","bitrate":0,
         "codec_audio":"aac","codec_video":"","container":"m4b","duration":600,"file_size":1,"hdr":false,"resolution":""}]}
        """#)

        try await withLoadedScope(
            contentId: contentId, includePlaybackData: false, serverId: serverId, localAccountId: account
        ) { serverId, _ in
            XCTAssertNil(DownloadManager.shared.record(forPlayLink: "book-1"))
            ConnectionMonitor.shared.noteServerResponded()
            let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
            let player = AudioPlayerViewModel(api: SiloAPI(http: http, tokenStore: tokens))
            await player.start(
                contentId: contentId,
                expectedScope: AccountScope(serverId: serverId, localAccountId: account, profileId: profileOne)
            )
            await player.close()

            let download = DownloadManager.shared.record(forPlayLink: "book-1")
            XCTAssertEqual(PlayLinkTarget(detail: .failure(URLError(.notConnectedToInternet)), download: download),
                           .audiobook(editionId: contentId))
        }
    }
}

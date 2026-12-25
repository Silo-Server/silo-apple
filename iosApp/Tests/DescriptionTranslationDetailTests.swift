import XCTest
@testable import Silo

@MainActor
final class DescriptionTranslationDetailTests: XCTestCase {
    /// The translation poll re-reads only the catalog item. Publishing it must
    /// keep what the page already learned from `/watch`: without it the
    /// subtitle selector stops saying which track Auto plays.
    func testATranslatedDescriptionKeepsThePlaybackFields() async throws {
        let contentId = "translated-\(UUID().uuidString)"
        let stub = APIv2TestStub()
        let api = try await makeAPI(stub: stub)
        stub.reply(path: "/api/v2/catalog/items/\(contentId)", 200, """
        {"content_id":"\(contentId)","type":"movie","title":"Movie","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"versions":[],"subtitles":[]}
        """)
        stub.reply(path: "/api/v2/watch/\(contentId)", 200, """
        {"content_id":"\(contentId)","type":"movie","title":"Movie","versions":[],"subtitles":[],
         "effective_subtitle_language":"de"}
        """)
        ResponseCache.shared.set(
            try await api.watchDetail(contentId: contentId), for: CacheKey.itemWatchDetail(contentId, libraryId: nil)
        )
        defer { ResponseCache.shared.removeItemMetadata(contentId: contentId) }

        let model = ItemDetailViewModel()
        model.publishRefetchedDetail(try await api.itemDetail(contentId: contentId), contentId: contentId)

        XCTAssertEqual(model.detail?.hasWatchDetailSubtitlePolicy, true)
        XCTAssertEqual(model.detail?.effectiveSubtitleLanguage, "de")

        // A favorite or watched change drops the cached answer between polls.
        ResponseCache.shared.removeItemMetadata(contentId: contentId)
        model.publishRefetchedDetail(try await api.itemDetail(contentId: contentId), contentId: contentId)
        XCTAssertEqual(model.detail?.hasWatchDetailSubtitlePolicy, true, "kept without the cached /watch answer")
    }

    /// A scan can add a file while the description is translated. The `/watch`
    /// answer from before it must not take the file off the page again.
    func testAFileAddedDuringTheTranslationStaysListed() async throws {
        let contentId = "translated-\(UUID().uuidString)"
        let stub = APIv2TestStub()
        let api = try await makeAPI(stub: stub)
        func file(_ id: Int, duration: String) -> String {
            """
            {"file_id":"\(id)","resolution":"1080p","codec_video":"h264","codec_audio":"aac","hdr":false,"container":"mkv",
             "file_size":1,"\(duration)":90,"bitrate":1,"added_at":"2026-09-05T12:00:00.123Z"}
            """
        }
        stub.reply(path: "/api/v2/catalog/items/\(contentId)", 200, """
        {"content_id":"\(contentId)","type":"movie","title":"Movie","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"versions":[\(file(71, duration: "duration")),\(file(81, duration: "duration"))],"subtitles":[]}
        """)
        stub.reply(path: "/api/v2/watch/\(contentId)", 200, """
        {"content_id":"\(contentId)","type":"movie","title":"Movie","versions":[\(file(71, duration: "duration_seconds"))],"subtitles":[]}
        """)
        ResponseCache.shared.set(
            try await api.watchDetail(contentId: contentId), for: CacheKey.itemWatchDetail(contentId, libraryId: nil)
        )
        defer { ResponseCache.shared.removeItemMetadata(contentId: contentId) }

        let model = ItemDetailViewModel()
        model.publishRefetchedDetail(try await api.itemDetail(contentId: contentId), contentId: contentId)

        XCTAssertEqual(model.detail?.versions?.map(\.fileId), [71, 81])
    }

    private func makeAPI(stub: APIv2TestStub) async throws -> SiloAPI {
        let name = "DescriptionTranslationDetailTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: "translation-test")
        await tokens.setServerUrl("https://catalog.example")
        await tokens.setProfileId("profile-one")
        return SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
    }
}

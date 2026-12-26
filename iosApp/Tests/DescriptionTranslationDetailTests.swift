import XCTest
@testable import Silo

/// The translation poll re-reads only the catalog item. The page keeps what it
/// learned from `/watch`, but the catalog's files and tracks are the newer ones.
@MainActor
final class DescriptionTranslationDetailTests: XCTestCase {
    private let contentId = "translated-movie"
    private let german = #"{"codec":"srt","default":false,"external":true,"forced":false,"hearing_impaired":false,"language":"de"}"#

    override func tearDown() async throws {
        ResponseCache.shared.removeItemMetadata(contentId: contentId)
        try await super.tearDown()
    }

    /// Otherwise the subtitle selector stops saying which track Auto plays.
    func testATranslatedDescriptionKeepsTheSubtitlePreview() throws {
        let model = try shownMovie()
        // A favorite or watched change drops the cached answers between polls.
        ResponseCache.shared.removeItemMetadata(contentId: contentId)

        model.publishRefetchedDetail(try catalogItem(versions: file(71)), contentId: contentId)

        XCTAssertEqual(model.detail?.hasWatchDetailSubtitlePolicy, true)
    }

    /// What Auto plays depends on the subtitle settings and the audio
    /// language. Once `/watch` and the catalog disagree on one, whichever is
    /// newer, the page must stop naming a track.
    func testAChangedSettingEndsThePreview() throws {
        let changed = [
            try catalogItem(versions: file(71), subtitleMode: "off"),
            try catalogItem(versions: file(71, audioLanguage: "ja")),
        ]
        for item in changed {
            let model = try shownMovie()
            let shown = try XCTUnwrap(model.detail)
            model.publishRefetchedDetail(item, contentId: contentId)
            XCTAssertEqual(model.detail?.hasWatchDetailSubtitlePolicy, false)

            var answer = item
            answer.hasWatchDetailSubtitlePolicy = true
            XCTAssertEqual(shown.keepingSubtitlePreview(of: answer).hasWatchDetailSubtitlePolicy, false)
        }
    }

    /// A scan can add a file or a subtitle while the description is translated.
    /// The `/watch` answer from before it must not take them away.
    func testFilesAndTracksAddedDuringTheTranslationStay() throws {
        let model = try shownMovie()

        model.publishRefetchedDetail(try catalogItem(versions: file(71, subtitles: german)), contentId: contentId)
        XCTAssertEqual(model.detail?.versions?.first?.subtitleTracks?.map(\.language), ["de"])

        model.publishRefetchedDetail(try catalogItem(versions: "\(file(71)),\(file(81))"), contentId: contentId)
        XCTAssertEqual(model.detail?.versions?.map(\.fileId), [71, 81])
    }

    /// The next visit has the same older answer in its cache. It serves an
    /// unchanged file at once, but not one that gained a track.
    func testTheNextVisitUsesTheOlderAnswerOnlyForUnchangedTracks() async throws {
        for (subtitles, isUsed) in [("", true), (german, false)] {
            _ = try shownMovie()
            let item = try catalogItem(versions: file(71, subtitles: subtitles))
            let model = ItemDetailViewModel()
            await model.loadDetail(contentId: contentId, fetchDetail: { _ in item })
            // Stops the reads it started for the rest of the page.
            model.cancelDetailLoading()

            XCTAssertEqual(model.detail?.hasWatchDetailSubtitlePolicy == true, isUsed)
            XCTAssertEqual(model.detail?.versions?.first?.subtitleTracks?.count, isUsed ? 0 : 1)
        }
    }

    /// The page of a movie with one file, after `/watch` has answered.
    private func shownMovie() throws -> ItemDetailViewModel {
        let watch = try WatchDetail(v2: decode("""
        {"content_id":"\(contentId)","type":"movie","title":"Movie","subtitles":[],
         "versions":[\(file(71, duration: "duration_seconds"))],
         "effective_subtitle_language":"de","effective_subtitle_mode":"always"}
        """))
        ResponseCache.shared.set(watch, for: CacheKey.itemWatchDetail(contentId, libraryId: nil))
        ResponseCache.shared.set(
            try catalogItem(versions: file(71)).applyingPlaybackMetadata(watch),
            for: CacheKey.itemDetail(contentId, libraryId: nil)
        )
        let model = ItemDetailViewModel()
        model.hydrateFromCache(contentId: contentId)
        return model
    }

    private func catalogItem(versions: String, subtitleMode: String = "always") throws -> ItemDetail {
        try ItemDetail(catalog: decode("""
        {"content_id":"\(contentId)","type":"movie","title":"Movie","status":"available","genres":[],
         "cast":[],"crew":[],"versions":[\(versions)],"subtitles":[],
         "effective_subtitle_language":"de","effective_subtitle_mode":"\(subtitleMode)"}
        """))
    }

    private func file(
        _ id: Int, duration: String = "duration", subtitles: String = "", audioLanguage: String = "en"
    ) -> String {
        """
        {"file_id":"\(id)","resolution":"1080p","codec_video":"h264","codec_audio":"aac","hdr":false,"container":"mkv",
         "effective_audio_language":"\(audioLanguage)",
         "file_size":1,"\(duration)":90,"bitrate":1,"added_at":"2026-09-05T12:00:00.123Z","subtitle_tracks":[\(subtitles)]}
        """
    }

    private func decode<Value: Decodable>(_ json: String) throws -> Value {
        try HTTPClient.makeJSONDecoder().decode(Value.self, from: Data(json.utf8))
    }
}

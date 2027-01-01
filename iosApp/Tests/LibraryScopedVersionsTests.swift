import XCTest
@testable import Silo

/// A catalog read made with a library can list only that library's versions,
/// while `/watch` always answers every version. The detail page keeps the
/// catalog's list once `/watch` fills in the playback fields.
final class LibraryScopedVersionsTests: XCTestCase {
    func testWatchEnrichmentKeepsTheCatalogsVersions() throws {
        let detail = try movie(versions: [version(2, name: "catalog.mkv")])
        let enriched = detail.applyingPlaybackMetadata(try watch(versions: [
            version(1, name: "other-library.mkv"),
            version(2, name: "watch.mkv"),
            version(3, name: "other-library-2.mkv"),
        ]))

        XCTAssertEqual(enriched.versions?.map(\.fileId), [2])
        XCTAssertEqual(enriched.versions?.first?.fileName, "watch.mkv", "the file's fields come from /watch")
    }

    func testWatchVersionsFillAnEmptyCatalogList() throws {
        let enriched = try movie(versions: []).applyingPlaybackMetadata(try watch(versions: [
            version(1, name: "a.mkv"),
            version(2, name: "b.mkv"),
        ]))

        XCTAssertEqual(enriched.versions?.map(\.fileId), [1, 2])
    }

    /// The page lists one library's Directors Cut; the title was last played
    /// on a Theatrical file only another library holds. That position
    /// belongs to the other cut, so Play starts the Directors Cut at 0.
    func testPositionOnACutThePageDoesNotListDoesNotCarry() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let listed = try decoder.decode([FileVersion].self, from: Data(
            #"[{ "file_id": 28, "resolution": "2160p", "edition_key": "directors_cut", "edition_raw": "Directors Cut" }]"#.utf8))
        let onOtherLibrarysTheatrical = try decoder.decode(LeafItemUserData.self, from: Data(
            #"{ "played": false, "position_seconds": 900, "duration_seconds": 7000, "last_file_id": 56, "last_edition_key": "theatrical" }"#.utf8))

        let start = DetailVersionSelection.pageStart(
            versions: listed, pinnedFileId: nil, editionId: nil,
            shownWith: onOtherLibrarysTheatrical, startsWith: onOtherLibrarysTheatrical,
            resumePosition: 900, preferredQualityId: "auto",
            startFromBeginning: false, audioTrackIndex: nil, subtitleTrackIndex: nil
        )

        XCTAssertEqual(start.fileId, 28)
        XCTAssertEqual(start.resumePosition, 0)
    }

    func testWatchEnrichmentPreservesCatalogOnlyMetadata() throws {
        var detail = try movie(versions: [])
        detail.airTime = "22:00"
        detail.airTimezone = "Europe/Paris"
        detail.folderPaths = ["/synthetic"]
        detail.lockedFields = [0, 14, 91]
        let enriched = detail.applyingPlaybackMetadata(try watch(versions: []))
        XCTAssertEqual(enriched.airTime, detail.airTime)
        XCTAssertEqual(enriched.airTimezone, detail.airTimezone)
        XCTAssertEqual(enriched.folderPaths, detail.folderPaths)
        XCTAssertEqual(enriched.lockedFields, detail.lockedFields)
        XCTAssertEqual(enriched.effectiveSubtitleFallbackLanguage, "en")
    }

    private func version(_ fileId: Int, name: String) throws -> FileVersion {
        try JSONDecoder().decode(FileVersion.self, from: Data(#"{"fileId":\#(fileId),"fileName":"\#(name)"}"#.utf8))
    }

    private func movie(versions: [FileVersion]) throws -> ItemDetail {
        let encoded = String(decoding: try JSONEncoder().encode(versions), as: UTF8.self)
        return try JSONDecoder().decode(ItemDetail.self, from: Data(
            #"{"contentId":"movie:scoped","type":"movie","title":"Scoped","versions":\#(encoded)}"#.utf8))
    }

    private func watch(versions: [FileVersion]) throws -> WatchDetail {
        var watch = try WatchDetail(v2: HTTPClient.makeJSONDecoder().decode(APIv2CatalogRead.WatchDetail.self, from: Data(
            #"{"content_id":"movie:scoped","type":"movie","title":"Scoped","subtitles":[],"versions":[],"effective_subtitle_fallback_language":"en"}"#.utf8)))
        watch.versions = versions
        return watch
    }
}

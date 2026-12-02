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
            #"{"content_id":"movie:scoped","type":"movie","title":"Scoped","subtitles":[],"versions":[]}"#.utf8)))
        watch.versions = versions
        return watch
    }
}

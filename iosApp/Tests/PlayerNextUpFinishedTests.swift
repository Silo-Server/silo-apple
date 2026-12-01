import XCTest
@testable import Silo

/// With nothing after the item that ended, the Up Next screen says what the
/// viewer finished instead of offering another title as up next.
@MainActor
final class PlayerNextUpFinishedTests: XCTestCase {
    func testFinaleNamesTheSeriesAndOnDeckStaysInItsRow() throws {
        let model = try endedModel(type: "episode", title: "Finale", seriesTitle: "Andor")
        defer { model.cleanup() }
        model.nextUpOnDeckItems = [try onDeckItem("half-watched-movie")]

        XCTAssertNil(model.nextUpEpisode)
        XCTAssertEqual(model.nextUpCarouselItems.map(\.contentId), ["half-watched-movie"])
        XCTAssertEqual(model.nextUpFinishedTitle, "Andor")
        XCTAssertTrue(model.nextUpFinishedItemIsEpisode)
    }

    func testMovieNamesItself() throws {
        let model = try endedModel(type: "movie", title: "Godzilla Minus One", seriesTitle: nil)
        defer { model.cleanup() }

        XCTAssertEqual(model.nextUpFinishedTitle, "Godzilla Minus One")
        XCTAssertFalse(model.nextUpFinishedItemIsEpisode)
    }

    func testFailedLookupDoesNotClaimTheSeriesFinished() throws {
        let model = try endedModel(type: "episode", title: "Episode", seriesTitle: "Andor")
        defer { model.cleanup() }
        model.nextUpLookupError = "offline"

        XCTAssertNil(model.nextUpFinishedTitle)
    }

    // MARK: - Fixtures

    private func endedModel(type: String, title: String, seriesTitle: String?) throws -> PlayerViewModel {
        let isEpisode = type == "episode"
        let detail = WatchDetail(
            contentId: "playing", type: type, title: title, year: nil, overview: nil,
            versions: [try fileVersion()], subtitles: nil,
            intro: nil, credits: nil, userData: nil,
            seriesId: isEpisode ? "series" : nil, seriesTitle: seriesTitle,
            seasonNumber: isEpisode ? 2 : nil, episodeNumber: isEpisode ? 12 : nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
        )
        let model = PlayerViewModel()
        model.bindMarkerReconciliationForTesting(sessionId: "session", detail: detail, version: try fileVersion())
        model.metadata = PlayerMetadata(
            seriesTitle: seriesTitle, episodeTag: nil, primaryTitle: title, year: nil, overview: nil, badges: []
        )
        model.showNextUpScreen = true
        model.nextUpScreenVideoEnded = true
        return model
    }

    private func onDeckItem(_ contentId: String) throws -> PlayerOnDeckItem {
        PlayerOnDeckItem(item: try JSONDecoder().decode(SectionItem.self, from: Data(
            #"{"contentId":"\#(contentId)","type":"movie","title":"Elsewhere"}"#.utf8
        )))
    }

    private func fileVersion() throws -> FileVersion {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FileVersion.self, from: Data(#"{"file_id":1}"#.utf8))
    }
}

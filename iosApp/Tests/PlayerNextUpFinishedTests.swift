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

    func testThePromptBeforeTheEndCreditsDoesNotClaimTheSeriesFinished() throws {
        let model = try endedModel(type: "episode", title: "Finale", seriesTitle: "Andor")
        defer { model.cleanup() }
        // The prompt window opened while the episode still plays.
        model.nextUpScreenVideoEnded = false
        // Another file's markers replace the bound file's.
        model.adoptReplannedVersion(try fileVersion(fileId: 2, credits: TimeRange(start: 2_200, end: 2_590)))
        model.duration = 2_600

        model.currentTime = 2_190
        XCTAssertNil(model.nextUpFinishedTitle)
        model.currentTime = 2_210
        XCTAssertEqual(model.nextUpFinishedTitle, "Andor")
    }

    /// A stream that drops short of the end lands on the same screen, where
    /// Keep Watching resumes the unfinished item.
    func testAStreamThatEndsEarlyDoesNotClaimTheSeriesFinished() throws {
        XCTAssertEqual(try titleAfterEndOfFile(at: 3_599), "Andor")
        XCTAssertNil(try titleAfterEndOfFile(at: 1_200))
    }

    func testOffClosesAtNaturalEndEvenWithNextUpOpenedByHand() async throws {
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()
        harness.settings.setNextUpEnabled(false)
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        player.duration = 1_200
        player.currentTime = 1_195
        player.isLoadingNextUpEpisode = true
        player.showNextUpNow()
        XCTAssertTrue(player.showNextUpScreen)
        XCTAssertFalse(player.needsReplacementForPresentation)

        player.currentTime = player.duration
        player.handleEndOfFile()
        XCTAssertTrue(player.needsReplacementForPresentation)
    }

    /// A local trailer returns to the page it was started from.
    func testAnExtraClosesAtItsEndInsteadOfOfferingOnDeck() throws {
        // Next Up off closes any item, so the extra has to close with it on.
        let harness = try PlayerSettingsHarness()
        XCTAssertTrue(harness.settings.showsNextUp)
        let model = try endedModel(type: "extra", title: "Trailer", seriesTitle: nil, settings: harness.settings)
        defer { model.cleanup() }
        model.showNextUpScreen = false
        model.nextUpScreenVideoEnded = false
        model.duration = 120
        model.currentTime = 119.8

        model.handleEndOfFile()

        XCTAssertFalse(model.showNextUpScreen)
        XCTAssertTrue(model.needsReplacementForPresentation)
    }

    // MARK: - Fixtures

    private func titleAfterEndOfFile(at position: Double) throws -> String? {
        let model = try endedModel(type: "episode", title: "Finale", seriesTitle: "Andor")
        defer { model.cleanup() }
        model.showNextUpScreen = false
        model.nextUpScreenVideoEnded = false
        model.duration = 3_600
        model.currentTime = position

        model.handleEndOfFile()
        XCTAssertTrue(model.nextUpScreenVideoEnded)
        // The test process has no server; settle the next-episode lookup as
        // finding nothing.
        model.isLoadingNextUpEpisode = false
        model.nextUpLookupError = nil
        model.nextUpStartError = nil
        return model.nextUpFinishedTitle
    }

    private func endedModel(
        type: String, title: String, seriesTitle: String?, settings: PlayerSettings = .shared
    ) throws -> PlayerViewModel {
        let isEpisode = SiloMediaType.isEpisode(type)
        let detail = WatchDetail(
            contentId: "playing", type: type, title: title, year: nil, overview: nil,
            versions: [try fileVersion()], subtitles: nil,
            intro: nil, credits: nil, userData: nil,
            seriesId: isEpisode ? "series" : nil, seriesTitle: seriesTitle,
            seasonNumber: isEpisode ? 2 : nil, episodeNumber: isEpisode ? 12 : nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
        )
        let model = PlayerViewModel(settings: settings)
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

    private func fileVersion(fileId: Int = 1, credits: TimeRange? = nil) throws -> FileVersion {
        var json: [String: Any] = ["file_id": fileId]
        if let credits { json["credits"] = ["start": credits.start, "end": credits.end] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FileVersion.self, from: JSONSerialization.data(withJSONObject: json))
    }
}

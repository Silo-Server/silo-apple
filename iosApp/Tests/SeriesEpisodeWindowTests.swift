import XCTest
@testable import Silo

final class SeriesEpisodeWindowTests: XCTestCase {
    func testContinuousOrderAndSpecialsFirst() throws {
        let seasons = try [0, 3, 1, 2].map(season)
        let window = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 2, pages: [
            0: [try episode(0, 1)], 1: [try episode(1, 2), try episode(1, 1)],
            2: [try episode(2, 1)], 3: [try episode(3, 1)],
        ])
        XCTAssertEqual(window.episodes.map(\.contentId), ["s0e1", "s1e1", "s1e2", "s2e1", "s3e1"])
        XCTAssertNil(window.previousSeason)
        XCTAssertNil(window.nextSeason)
    }

    func testMissingSeasonDoesNotJoinNonadjacentRuns() throws {
        let seasons = try (1...4).map(season)
        let window = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 3, pages: [
            1: [try episode(1, 1)], 3: [try episode(3, 1)],
        ])
        XCTAssertEqual(window.episodes.map(\.contentId), ["s3e1"])
        XCTAssertEqual(window.previousSeason, 2)
        XCTAssertEqual(window.nextSeason, 4)
    }

    func testLoadedEmptySeasonsAreTraversed() throws {
        let window = SeriesEpisodeWindow.snapshot(seasons: try (1...4).map(season), selected: 1, pages: [
            1: [try episode(1, 1)], 2: [], 3: [try episode(3, 1)],
        ])
        XCTAssertEqual(window.episodes.map(\.contentId), ["s1e1", "s3e1"])
        XCTAssertEqual(window.nextSeason, 4)
    }

    func testUnloadedJumpDoesNotShowThePreviousSeasonsEpisodes() throws {
        let window = SeriesEpisodeWindow.snapshot(seasons: try (1...3).map(season), selected: 3, pages: [
            1: [try episode(1, 1)],
        ])
        XCTAssertTrue(window.episodes.isEmpty)
    }

    func testDuplicateSeasonsAndEpisodeIdentitiesDoNotCreateDuplicateCards() throws {
        let shared = try episode(1, 1)
        let window = SeriesEpisodeWindow.snapshot(seasons: try [1, 1, 2].map(season), selected: 1, pages: [
            1: [shared, shared], 2: [shared, try episode(2, 1)],
        ])
        XCTAssertEqual(window.episodes.map(\.contentId), ["s1e1", "s2e1"])
    }

    func testLargeSeriesRetainsFivePagesAndPreservesTheFocusedEpisodeAcrossEviction() throws {
        let seasons = try (1...30).map(season)
        let pages = try Dictionary(uniqueKeysWithValues: (1...30).map { number in
            (number, try (1...100).map { try episode(number, $0) })
        })
        let before = SeriesEpisodeWindow.retainedPages(seasons: seasons, selected: 15, pages: pages)
        XCTAssertEqual(Set(before.keys), Set(13...17))
        let after = SeriesEpisodeWindow.retainedPages(seasons: seasons, selected: 16, pages: pages)
        XCTAssertEqual(Set(after.keys), Set(14...18))
        let oldWindow = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 15, pages: before)
        let newWindow = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 16, pages: after)
        XCTAssertEqual(oldWindow.episodes.count, 500)
        XCTAssertEqual(newWindow.episodes.count, 500)
        XCTAssertEqual(oldWindow.episodes.firstIndex(where: { $0.contentId == "s16e1" }), 300)
        XCTAssertEqual(newWindow.episodes.firstIndex(where: { $0.contentId == "s16e1" }), 200)
        XCTAssertEqual(newWindow.previousSeason, 13)
        XCTAssertEqual(newWindow.nextSeason, 19)
    }

    func testSingleEpisodeSeasonsKeepEnoughEpisodesToFillTheRail() throws {
        let seasons = try (1...20).map(season)
        let pages = try Dictionary(uniqueKeysWithValues: (1...20).map { ($0, [try episode($0, 1)]) })
        let retained = SeriesEpisodeWindow.retainedPages(seasons: seasons, selected: 10, pages: pages)
        let window = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 10, pages: retained)
        let focused = try XCTUnwrap(window.episodes.firstIndex(where: { $0.contentId == "s10e1" }))
        XCTAssertGreaterThanOrEqual(focused, SeriesEpisodeWindow.minimumEpisodesPerSide)
        XCTAssertGreaterThanOrEqual(
            window.episodes.count - focused - 1, SeriesEpisodeWindow.minimumEpisodesPerSide
        )
    }

    func testRepeatedEpisodesDoNotCountTowardTheRailMargin() throws {
        let seasons = try (1...20).map(season)
        var pages = try Dictionary(uniqueKeysWithValues: (1...20).map { ($0, [try episode($0, 1)]) })
        // Each later season repeats the previous season's card, so only one
        // of its two rows adds a card to the snapshot.
        for number in 11...20 {
            pages[number] = [try episode(number - 1, 1), try episode(number, 1)]
        }
        let retained = SeriesEpisodeWindow.retainedPages(seasons: seasons, selected: 10, pages: pages)
        let window = SeriesEpisodeWindow.snapshot(seasons: seasons, selected: 10, pages: retained)
        let focused = try XCTUnwrap(window.episodes.firstIndex(where: { $0.contentId == "s10e1" }))
        XCTAssertGreaterThanOrEqual(
            window.episodes.count - focused - 1, SeriesEpisodeWindow.minimumEpisodesPerSide
        )
    }

    func testEmptyPagesSurviveEvictionWithoutDisplacingRealEpisodes() throws {
        let seasons = try (1...9).map(season)
        var pages = try Dictionary(uniqueKeysWithValues: (1...9).map { number in
            (number, try (1...10).map { try episode(number, $0) })
        })
        pages[2] = []
        pages[3] = []
        let retained = SeriesEpisodeWindow.retainedPages(seasons: seasons, selected: 7, pages: pages)
        XCTAssertEqual(retained.values.filter { !$0.isEmpty }.count, 5)
        XCTAssertEqual(retained[2], [])
        XCTAssertEqual(retained[3], [])
    }

    @MainActor
    func testEpisodeEntryUsesRequestedSeasonInsteadOfFirstUnplayedSeason() throws {
        let model = ItemDetailViewModel()
        let seasons = try (1...38).map(season)
        model.initialResumeSeasonNumber = 38
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 38)
        model.initialResumeSeasonNumber = nil
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)
    }

    @MainActor
    func testMissingRequestedSeasonFallsBackToAvailableSeasons() throws {
        let model = ItemDetailViewModel()
        model.initialResumeSeasonNumber = 38
        XCTAssertEqual(model.preferredInitialSeason(seasons: try [2, 3].map(season))?.seasonNumber, 2)
    }

    func testResumeEpisodePrefersInProgressThenFirstUnwatched() throws {
        let watched = try episode(1, 1, userData: #"{"played":true}"#)
        let skipped = try episode(1, 2)
        let inProgress = try episode(1, 3, userData: #"{"played":false,"isInProgress":true}"#)
        XCTAssertEqual([watched, skipped, inProgress].preferredResumeEpisode()?.contentId, "s1e3")
        XCTAssertEqual([watched, skipped].preferredResumeEpisode()?.contentId, "s1e2")
        XCTAssertEqual([watched].preferredResumeEpisode()?.contentId, "s1e1")
    }

    func testResumeEpisodeHonorsPlayContentIdForCompletedSeriesRewatchAndFallsBack() throws {
        let e1 = try episode(1, 1, userData: #"{"played":true}"#)
        let e2 = try episode(1, 2, userData: #"{"played":true}"#)
        let e3 = try episode(1, 3, userData: #"{"played":true}"#)
        let allWatched = [e1, e2, e3]

        // Rewatch active: server points Play at S01E02 even though all episodes are watched.
        XCTAssertEqual(allWatched.preferredResumeEpisode(preferring: "s1e2")?.contentId, "s1e2")
        // Rewatch off / older server: nil falls back to S01E01.
        XCTAssertEqual(allWatched.preferredResumeEpisode(preferring: nil)?.contentId, "s1e1")
        // Play target outside the loaded season falls back to seasonPlayContentId or S01E01.
        XCTAssertEqual(
            allWatched.preferredResumeEpisode(preferring: "s2e1", seasonPlayContentId: "s1e3")?.contentId,
            "s1e3"
        )
        XCTAssertEqual(allWatched.preferredResumeEpisode(preferring: "s2e1")?.contentId, "s1e1")
    }

    @MainActor
    func testPreferredInitialSeasonHonorsServerPlaySeasonNumberAndPlayContentId() throws {
        let s1 = try season(1, userData: #"{"played":true,"watchedCount":3,"unplayedCount":0}"#)
        let s2 = try season(2, userData: #"{"played":true,"watchedCount":3,"unplayedCount":0}"#, playContentId: "s2e2")
        let seasons = [s1, s2]

        let model = ItemDetailViewModel()
        model.detail = try seriesDetail(playContentId: "s2e2", playSeasonNumber: 2)
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 2)

        // Explicit entry context still overrides playSeasonNumber.
        model.initialResumeSeasonNumber = 1
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)

        // Without playSeasonNumber, matching season.playContentId selects Season 2.
        model.initialResumeSeasonNumber = nil
        model.detail = try seriesDetail(playContentId: "s2e2", playSeasonNumber: nil)
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 2)

        // Out-of-range playSeasonNumber falls back to normal preferredResumeSeason (Season 1).
        model.detail = try seriesDetail(playContentId: "missing", playSeasonNumber: 99)
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)
    }

    @MainActor
    func testOnlyRewatchChangeReconsidersAnAutomaticSeason() async throws {
        SessionConfiguration.shared.rewatchChanged(false)
        let model = ItemDetailViewModel()
        model.detail = try seriesDetail(playContentId: "s1e1", playSeasonNumber: 1)
        let cache = ResponseCache.shared
        cache.clearMemory(withPrefix: "item:")
        XCTAssertFalse(model.needsPlayTargetRefresh)
        let key = CacheKey.itemSeasons("series-1", libraryId: 7)
        cache.set("old", for: key)
        let token = cache.writeToken
        let writeStarted = model.playTargetRevision
        SessionConfiguration.shared.rewatchChanged(true)
        cache.set("stale", for: key, fetchedAt: token)
        XCTAssertNil(cache.get(key) as String?)
        XCTAssertTrue(model.needsPlayTargetRefresh)
        let revision = model.playTargetRevision
        SessionConfiguration.shared.rewatchChanged(true, since: writeStarted)
        XCTAssertEqual(model.playTargetRevision, revision)
        XCTAssertTrue(model.shouldReconsiderSeason(targetChanged: true, hasExplicitSelection: false))
        XCTAssertFalse(model.shouldReconsiderSeason(targetChanged: true, hasExplicitSelection: true))
        await model.selectSeason(try season(2))
        XCTAssertFalse(model.shouldReconsiderSeason(targetChanged: true, hasExplicitSelection: false))
    }

    @MainActor
    func testWarmSeriesLoadKeepsRequestedSeasonAfterConsumingEntryIntent() async throws {
        let detail = try seriesDetail(playContentId: "s1e1", playSeasonNumber: 1)
        let hierarchy = try SeasonsResponse(seasons: [season(1), season(2)])
        let requested = try episode(2, 1)
        let model = ItemDetailViewModel()
        model.detail = detail
        model.initialResumeSeasonNumber = 2
        defer { ResponseCache.shared.removeItemMetadata(contentId: detail.contentId) }

        await model.loadDetail(
            contentId: detail.contentId,
            fetchDetail: { _ in detail },
            fetchSeasons: { _ in hierarchy },
            fetchEpisodes: { _, number in
                XCTAssertEqual(number, 2)
                return EpisodesResponse(episodes: number == 2 ? [requested] : [])
            }
        )

        XCTAssertNil(model.initialResumeSeasonNumber)
        XCTAssertEqual(model.openingSeasonNumber, 2)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
        XCTAssertEqual(model.episodes.first?.contentId, requested.contentId)
    }

    func testCatalogItemDetailDecodesPlayContentIdAndPlaySeasonNumber() throws {
        let json = """
        {
          "content_id": "series-1",
          "type": "series",
          "status": "ready",
          "title": "Format Lab Series",
          "play_content_id": "ep-s01e02",
          "play_season_number": 1,
          "cast": [],
          "crew": [],
          "genres": [],
          "subtitles": [],
          "versions": []
        }
        """
        let wire = try HTTPClient.makeJSONDecoder().decode(
            APIv2CatalogRead.CatalogItemDetail.self,
            from: Data(json.utf8)
        )
        let detail = try ItemDetail(catalog: wire)
        XCTAssertEqual(detail.playContentId, "ep-s01e02")
        XCTAssertEqual(detail.playSeasonNumber, 1)

        let watchWire = try HTTPClient.makeJSONDecoder().decode(APIv2CatalogRead.WatchDetail.self, from: Data(
            #"{"content_id":"series-1","type":"series","title":"Format Lab Series","versions":[],"subtitles":[]}"#.utf8
        ))
        let watch = try WatchDetail(v2: watchWire)
        let enriched = detail.applyingPlaybackMetadata(watch)
        XCTAssertEqual(enriched.playContentId, "ep-s01e02")
        XCTAssertEqual(enriched.playSeasonNumber, 1)
    }

    func testParentSeriesRouteRetainsExactEpisodeAcrossCopies() throws {
        let item = try JSONDecoder().decode(SectionItem.self, from: Data(
            #"{"contentId":"episode-38-1","type":"episode","title":"Episode","seriesId":"series","seriesTitle":"Series","seasonNumber":38,"episodeNumber":1}"#.utf8
        ))
        let route = Route.itemDetail(destinationContentId: "series", sectionItem: item)
        let routeCopy = route
        guard case .itemDetail(let id, _, _, let context) = routeCopy else {
            return XCTFail("Expected item detail")
        }
        XCTAssertEqual(id, "series")
        XCTAssertEqual(context?.seriesContentId, "series")
        XCTAssertEqual(context?.seasonNumber, 38)
        XCTAssertEqual(context?.episodeContentId, "episode-38-1")
        XCTAssertEqual(route, routeCopy)
    }

    func testUnrelatedDestinationDoesNotReceiveEpisodeIntent() throws {
        let item = try JSONDecoder().decode(SectionItem.self, from: Data(
            #"{"contentId":"episode","type":"episode","title":"Episode","seriesId":"series","seasonNumber":4,"episodeNumber":1}"#.utf8
        ))
        guard case .itemDetail(let id, _, _, let context) = Route.itemDetail(
            destinationContentId: "other", sectionItem: item
        ) else { return XCTFail("Expected item detail") }
        XCTAssertEqual(id, "other")
        XCTAssertNil(context)
    }

    private func season(_ number: Int) throws -> Season {
        try season(number, userData: nil, playContentId: nil)
    }

    private func season(_ number: Int, userData: String?, playContentId: String? = nil) throws -> Season {
        let userDataField = userData.map { ",\"userData\":\($0)" } ?? ""
        let playField = playContentId.map { ",\"playContentId\":\"\($0)\"" } ?? ""
        return try JSONDecoder().decode(Season.self, from: Data(
            "{\"contentId\":\"season-\(number)\",\"seasonNumber\":\(number)\(userDataField)\(playField)}".utf8
        ))
    }

    private func seriesDetail(playContentId: String?, playSeasonNumber: Int?) throws -> ItemDetail {
        let playIdField = playContentId.map { ",\"play_content_id\":\"\($0)\"" } ?? ""
        let playSeasonField = playSeasonNumber.map { ",\"play_season_number\":\($0)" } ?? ""
        let json = """
        {
          "content_id": "series-1",
          "type": "series",
          "status": "ready",
          "title": "Format Lab Series"\(playIdField)\(playSeasonField),
          "cast": [],
          "crew": [],
          "genres": [],
          "subtitles": [],
          "versions": []
        }
        """
        let wire = try HTTPClient.makeJSONDecoder().decode(
            APIv2CatalogRead.CatalogItemDetail.self,
            from: Data(json.utf8)
        )
        return try ItemDetail(catalog: wire)
    }

    private func episode(_ season: Int, _ number: Int, userData: String? = nil) throws -> EpisodeListItem {
        let userDataField = userData.map { ",\"userData\":\($0)" } ?? ""
        return try JSONDecoder().decode(EpisodeListItem.self, from: Data(
            "{\"contentId\":\"s\(season)e\(number)\",\"seasonNumber\":\(season),\"episodeNumber\":\(number)\(userDataField)}".utf8
        ))
    }
}

import XCTest
@testable import Silo

@MainActor
final class SeriesPlaybackReturnTests: XCTestCase {
    private let seriesId = "series-playback-return"

    func testPartialWatchReturnsToTheSameEpisode() throws {
        let episodes = try (1...3).map { try episode(1, $0) }
        XCTAssertEqual(playback("s1e2", completed: false).episodeToSelect(in: episodes), "s1e2")
    }

    func testFinishedEpisodeAdvancesToTheNextOne() throws {
        let episodes = try (1...3).map { try episode(1, $0) }
        XCTAssertEqual(playback("s1e2", completed: true).episodeToSelect(in: episodes), "s1e3")
    }

    func testFoldedEpisodeReturnsToTheRowThatPlaysIt() throws {
        // E2 plays the E1–E2 file, so the season list has no row of its own for it.
        var anchor = try episode(1, 1)
        anchor.episodeNumberEnd = 2
        anchor.spannedEpisodes = [SpannedEpisode(contentId: "s1e2", episodeNumber: 2, title: nil, overview: nil)]
        let episodes = try [anchor, episode(1, 3)]
        XCTAssertEqual(playback("s1e2", completed: false).episodeToSelect(in: episodes), "s1e1")
        XCTAssertEqual(playback("s1e2", completed: true).episodeToSelect(in: episodes), "s1e3")
    }

    func testFinishedLastLoadedEpisodeNeedsAnotherPage() throws {
        let episodes = try (1...3).map { try episode(1, $0) }
        XCTAssertNil(playback("s1e3", completed: true).episodeToSelect(in: episodes))
    }

    func testEpisodeOutsideTheListKeepsTheSelection() throws {
        let episodes = try (1...3).map { try episode(1, $0) }
        XCTAssertNil(playback("s2e1", season: 2, completed: false).episodeToSelect(in: episodes))
    }

    func testFinishedRegularEpisodeDoesNotContinueIntoSpecials() throws {
        // Guards lists where a special follows a regular episode, such as a
        // caller that orders seasons differently from the Apple TV window.
        let episodes = try [episode(2, 1), episode(2, 2), episode(0, 1)]
        XCTAssertNil(playback("s2e2", season: 2, completed: true).episodeToSelect(in: episodes))
    }

    func testFinishedLastSpecialContinuesIntoTheFirstEpisode() throws {
        // Specials sort before season 1 in the Apple TV window.
        let episodes = try [episode(0, 1), episode(0, 2), episode(1, 1), episode(1, 2)]
        XCTAssertEqual(playback("s0e2", season: 0, completed: true).episodeToSelect(in: episodes), "s1e1")
    }

    func testFinishedLastSpecialLoadsSeasonOne() async throws {
        let model = try seriesModel(showing: 0, seasons: [0, 1, 2])
        defer { clearCache() }

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s0e2", season: 0, completed: true),
            fetchEpisodes: { _, season in try self.page(season, count: 2) }
        )

        XCTAssertEqual(selected, "s1e1")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 1)
    }

    func testFinishedFinaleOfTheLastSeasonStaysOnTheFinale() async throws {
        let model = try seriesModel(showing: 2, seasons: [0, 1, 2])
        model.episodesBySeason[0] = try page(0, count: 1).episodes
        defer { clearCache() }

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s2e2", season: 2, completed: true),
            fetchEpisodes: { _, season in try self.page(season, count: 2) }
        )

        XCTAssertEqual(selected, "s2e2")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
    }

    /// E3 plays the series' last file, E2–E3, so the list's last row is E2.
    func testFinishedFoldedFinaleOfTheLastSeasonStaysOnItsRow() async throws {
        let model = try seriesModel(showing: 2, seasons: [1, 2])
        var finale = try episode(2, 2)
        finale.episodeNumberEnd = 3
        finale.spannedEpisodes = [SpannedEpisode(contentId: "s2e3", episodeNumber: 3, title: nil, overview: nil)]
        let shown = try [episode(2, 1), finale]
        model.episodesBySeason[2] = shown
        model.episodes = shown
        defer { clearCache() }

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s2e3", season: 2, completed: true),
            fetchEpisodes: { _, season in try self.page(season, count: 2) }
        )

        XCTAssertEqual(selected, "s2e2")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
    }

    func testCompetingEpisodeLoadCannotDiscardTheNextSeason() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }
        let seriesId = self.seriesId

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s1e2", completed: true),
            fetchEpisodes: { _, season in
                // A post-playback refresh starts its own episode load mid-fetch.
                await model.loadEpisodes(
                    seriesId: seriesId, seasonNumber: 1, refreshFavoriteStates: false,
                    fetchEpisodes: { _, number in try self.page(number, count: 2) }
                )
                return try self.page(season, count: 2)
            }
        )

        XCTAssertEqual(selected, "s2e1")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
    }

    /// The description translator re-reads the season page while a watched
    /// refresh reloads it; the refresh carries newer personal state and wins.
    func testTranslationReadYieldsToAnEpisodeLoadThatStartedDuringIt() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }
        let readGeneration = model.episodeReadGeneration
        await model.loadEpisodes(
            seriesId: seriesId, seasonNumber: 1, refreshFavoriteStates: false,
            fetchEpisodes: { _, number in try self.page(number, count: 3) }
        )
        XCTAssertFalse(model.publishTranslatedEpisodes(
            try page(1, count: 2), seriesId: seriesId, seasonNumber: 1, readGeneration: readGeneration
        ))
        XCTAssertEqual(model.episodes.count, 3)

        // A read that began after the load publishes, and leaves the
        // generation alone for loads still in flight.
        let laterRead = model.episodeReadGeneration
        XCTAssertTrue(model.publishTranslatedEpisodes(
            try page(1, count: 4), seriesId: seriesId, seasonNumber: 1, readGeneration: laterRead
        ))
        XCTAssertEqual(model.episodes.count, 4)
        XCTAssertEqual(model.episodeReadGeneration, laterRead)
    }

    /// An episode load that began before a translated read was published
    /// carries the older page; it must not overwrite the translated rows.
    func testEpisodeLoadOlderThanAPublishedTranslationKeepsIt() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }
        let seriesId = self.seriesId
        await model.loadEpisodes(
            seriesId: seriesId, seasonNumber: 1, refreshFavoriteStates: false,
            fetchEpisodes: { _, number in
                // The translator's read begins after this load and lands first.
                let translated = try self.page(number, count: 4)
                let readGeneration = await model.episodeReadGeneration
                let published = await model.publishTranslatedEpisodes(
                    translated, seriesId: seriesId, seasonNumber: number, readGeneration: readGeneration
                )
                XCTAssertTrue(published)
                return try self.page(number, count: 3)
            }
        )
        XCTAssertEqual(model.episodes.count, 4)
        XCTAssertEqual(model.episodesBySeason[1]?.count, 4)
        XCTAssertFalse(model.isLoadingEpisodes)
    }

    func testSeasonChosenDuringTheFetchWins() async throws {
        let model = try seriesModel(showing: 1, seasons: [1, 2, 3])
        defer { clearCache() }
        let chosen = try XCTUnwrap(model.seasons.first { $0.seasonNumber == 3 })
        model.episodesBySeason[3] = try page(3, count: 2).episodes

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s1e2", completed: true),
            fetchEpisodes: { _, season in
                // The user picks Season 3 while the return loads Season 2.
                await model.selectSeason(chosen)
                return try self.page(season, count: 2)
            }
        )

        XCTAssertNil(selected)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
    }

    func testFinishedSeasonFinaleContinuesWithTheNextSeason() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s1e2", completed: true),
            fetchEpisodes: { _, season in try self.page(season, count: 2) }
        )

        XCTAssertEqual(selected, "s2e1")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
    }

    func testAutoplayIntoAnotherSeasonSelectsThatSeason() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }

        let selected = await model.prepareSeriesPlaybackReturn(
            playback("s2e2", season: 2, completed: false),
            fetchEpisodes: { _, season in try self.page(season, count: 2) }
        )

        XCTAssertEqual(selected, "s2e2")
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 2)
    }

    func testPlaybackFromAnotherSeriesIsIgnored() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }
        let other = SeriesPlaybackReturn(
            episodeContentId: "s1e1", seriesContentId: "another-series", seasonNumber: 1, completed: false
        )

        let selected = await model.prepareSeriesPlaybackReturn(other)

        XCTAssertNil(selected)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 1)
    }

    func testInboxHandsTheReturnOnlyToItsSeriesOnce() {
        SeriesPlaybackReturnInbox.publish(
            playback("s1e1", completed: false), generation: SeriesPlaybackReturnInbox.generation
        )
        XCTAssertNil(SeriesPlaybackReturnInbox.take(seriesContentId: "another-series"))
        XCTAssertEqual(SeriesPlaybackReturnInbox.take(seriesContentId: seriesId)?.episodeContentId, "s1e1")
        XCTAssertNil(SeriesPlaybackReturnInbox.take(seriesContentId: seriesId))
    }

    func testStartingPlaybackDiscardsAnEarlierReturn() {
        // A player no page was waiting for, such as one started from Home.
        SeriesPlaybackReturnInbox.publish(
            playback("s1e1", completed: false), generation: SeriesPlaybackReturnInbox.generation
        )
        SeriesPlaybackReturnInbox.discardPending()
        XCTAssertNil(SeriesPlaybackReturnInbox.take(seriesContentId: seriesId))
    }

    func testAnOlderPlayerCannotAnswerForNewPlayback() {
        // The E1 player is still in Picture in Picture when the page starts E2.
        let olderPlayer = SeriesPlaybackReturnInbox.generation
        SeriesPlaybackReturnInbox.discardPending()
        let newPlayer = SeriesPlaybackReturnInbox.generation

        // Presenting E2 tears the E1 session down, which publishes late.
        SeriesPlaybackReturnInbox.publish(playback("s1e1", completed: true), generation: olderPlayer)
        XCTAssertNil(SeriesPlaybackReturnInbox.take(seriesContentId: seriesId))

        SeriesPlaybackReturnInbox.publish(playback("s1e2", completed: false), generation: newPlayer)
        XCTAssertEqual(SeriesPlaybackReturnInbox.take(seriesContentId: seriesId)?.episodeContentId, "s1e2")
    }

    /// The server marks an episode watched once playback reaches its end
    /// credits, even below 90%. Leaving there moves the page on; credits
    /// placed outside the file's tail window don't count.
    func testLeavingDuringTheEndCreditsFinishesTheEpisode() throws {
        // A 2600 s episode: its tail window starts at 2150 s, and 2250 s is 86.5%.
        let cases: [(credits: TimeRange?, stoppedAt: Double, completed: Bool)] = [
            (TimeRange(start: 2_200, end: 2_590), 2_250, true),
            (TimeRange(start: 2_200, end: 2_590), 2_190, false),
            (TimeRange(start: 2_000, end: 2_590), 2_250, false),
            (nil, 2_250, false),
        ]
        for (credits, stoppedAt, completed) in cases {
            SeriesPlaybackReturnInbox.discardPending()
            let model = PlayerViewModel()
            model.bindMarkerReconciliationForTesting(
                sessionId: "session-1", detail: try watchDetail(), version: try fileVersion(fileId: 1, credits: nil)
            )
            model.adoptReplannedVersion(try fileVersion(fileId: 2, credits: credits))
            model.duration = 2_600
            model.currentTime = stoppedAt
            model.cleanup()

            let returned = SeriesPlaybackReturnInbox.take(seriesContentId: seriesId)
            XCTAssertEqual(returned?.episodeContentId, "s1e1")
            XCTAssertEqual(returned?.completed, completed, "credits \(String(describing: credits)), stopped at \(stoppedAt)")
        }
    }

    // MARK: - Watched changes

    #if os(tvOS)
    /// Every page may be out of date after a card marks the series watched.
    /// The row keeps its cards until their replacements arrive, and each
    /// season is read again, even if an answer from before the change arrives
    /// in between.
    func testAWatchedChangeKeepsTheRowAndReadsEachSeasonAgain() async throws {
        let model = try seriesModel(showing: 1)
        model.episodesBySeason[2] = try page(2, count: 2).episodes
        defer { clearCache() }

        let seriesId = self.seriesId
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, fetchEpisodes: { _, season in
            await model.invalidateEpisodePages(seriesId: seriesId, keeping: nil)
            return try self.page(season, count: 1)
        })
        XCTAssertEqual(model.seriesEpisodeWindow.episodes.map(\.contentId), ["s1e1", "s1e2", "s2e1", "s2e2"])

        for season in [2, 1] {
            let read = expectation(description: "season \(season) read again")
            await model.selectSeason(model.seasons[season - 1], fetchEpisodes: { _, number in
                XCTAssertEqual(number, season)
                read.fulfill()
                return try self.page(number, count: 3)
            })
            XCTAssertEqual(model.episodes.count, 2, "the old cards stay meanwhile")
            await fulfillment(of: [read], timeout: 5)
            for _ in 0..<250 where model.episodes.count == 2 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(model.episodes.count, 3)
        }
    }

    /// A season whose first answer left the server before the change shows it
    /// rather than an empty row, but Retry must still read the season again.
    func testRetryReplacesAnAnswerFromBeforeAWatchedChange() async throws {
        let model = try seriesModel(showing: 1)
        model.episodesBySeason = [:]
        model.episodes = []
        defer { clearCache() }

        let seriesId = self.seriesId
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, fetchEpisodes: { _, season in
            await model.invalidateEpisodePages(seriesId: seriesId, keeping: nil)
            return try self.page(season, count: 2)
        })
        XCTAssertEqual(model.episodes.count, 2)
        await model.loadSeasons(seriesId: seriesId, autoSelectInitial: false, fetchSeasons: { _ in
            throw URLError(.timedOut)
        })

        let seasons = SeasonsResponse(seasons: model.seasons)
        await model.retrySeriesHierarchy(
            fetchSeasons: { _ in seasons },
            fetchEpisodes: { _, season in try self.page(season, count: 3) }
        )
        XCTAssertEqual(model.episodes.count, 3)
    }
    #endif

    /// The dispatcher skips a second tap while the first is unanswered. That
    /// tap must not keep a refused first one from being undone.
    func testASecondWatchedTapDoesNotKeepARefusedFirstOne() async throws {
        let model = try seriesModel(showing: 1)
        defer { clearCache() }
        let sent = expectation(description: "first change sent")
        let (answers, server) = AsyncStream.makeStream(of: PersonalStateOutcome.self)
        let first = Task {
            await model.toggleWatched { _, _ in
                sent.fulfill()
                return await answers.first { _ in true } ?? .applied
            }
        }
        await fulfillment(of: [sent], timeout: 5)

        await model.toggleWatched { _, _ in .skipped }
        server.yield(.failed(nil))
        server.finish()
        await first.value

        XCTAssertFalse(model.isWatched)
    }

    // MARK: - Fixtures

    /// A Series page showing `season`. Regular seasons have two episodes each.
    private func seriesModel(showing season: Int, seasons: [Int] = [1, 2]) throws -> ItemDetailViewModel {
        let detail = try JSONDecoder().decode(ItemDetail.self, from: Data(
            "{\"contentId\":\"\(seriesId)\",\"type\":\"series\",\"title\":\"Synthetic series\"}".utf8
        ))
        ResponseCache.shared.set(detail, for: CacheKey.itemDetail(seriesId))
        let model = ItemDetailViewModel()
        model.hydrateFromCache(contentId: seriesId)
        model.seasons = try seasons.map { number in
            try JSONDecoder().decode(Season.self, from: Data(
                "{\"contentId\":\"season-\(number)\",\"seasonNumber\":\(number),\"episodeCount\":2}".utf8
            ))
        }
        let shown = try page(season, count: 2).episodes
        model.episodesBySeason[season] = shown
        model.episodes = shown
        model.selectedSeason = model.seasons.first { $0.seasonNumber == season }
        return model
    }

    private func playback(_ contentId: String, season: Int = 1, completed: Bool) -> SeriesPlaybackReturn {
        SeriesPlaybackReturn(
            episodeContentId: contentId, seriesContentId: seriesId, seasonNumber: season, completed: completed
        )
    }

    nonisolated private func page(_ season: Int, count: Int) throws -> EpisodesResponse {
        EpisodesResponse(episodes: try (1...count).map { try episode(season, $0) })
    }

    nonisolated private func episode(_ season: Int, _ number: Int) throws -> EpisodeListItem {
        try JSONDecoder().decode(EpisodeListItem.self, from: Data(
            "{\"contentId\":\"s\(season)e\(number)\",\"seasonNumber\":\(season),\"episodeNumber\":\(number)}".utf8
        ))
    }

    private func fileVersion(fileId: Int, credits: TimeRange?) throws -> FileVersion {
        var json: [String: Any] = ["file_id": fileId]
        if let credits { json["credits"] = ["start": credits.start, "end": credits.end] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FileVersion.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func watchDetail() throws -> WatchDetail {
        WatchDetail(
            contentId: "s1e1", type: "episode", title: "Episode", year: nil, overview: nil,
            versions: [try fileVersion(fileId: 1, credits: nil)], subtitles: nil,
            intro: nil, credits: nil, userData: nil,
            seriesId: seriesId, seriesTitle: nil, seasonNumber: 1, episodeNumber: 1,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
        )
    }

    private func clearCache() {
        ResponseCache.shared.removeAll(withPrefix: CacheKey.itemDetail(seriesId))
    }
}

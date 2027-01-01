import Foundation
import XCTest
@testable import Silo

/// Count requests from the detail model through the real profile-scoped
/// client. Only the season data and the URL session's replies are synthetic.
@MainActor
final class EpisodeMembershipTests: XCTestCase {
    private let capabilities = "/api/v2/catalog/search/capabilities"
    private let batch = "/api/v2/catalog/items/batch"
    private var supported: String {
        APIv2FixtureTestSupport.text(named: "get_catalog_search_capabilities_ok", bundleClass: Self.self,
                                     setting: ["items_batch": true])
    }
    private var missing: String { APIv2FixtureTestSupport.text(named: "not_found", bundleClass: Self.self) }
    private let seriesId = UUID().uuidString
    private let stub = APIv2TestStub()
    private var tokens: TokenStore!
    private var model: ItemDetailViewModel!

    override func setUp() async throws {
        try await super.setUp()
        let name = "episode-memberships-\(seriesId)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let store = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                               defaults: SharedDefaults(suite: suite, standard: suite))
        tokens = store
        await store.switchActiveServer(serverId: name)
        await store.setServerUrl("https://episodes.example")
        await store.setProfileId("first")
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: store), tokenStore: store)
        model = ItemDetailViewModel(libraryId: 42, personalStateAPI: api)
        model.detail = try JSONDecoder().decode(ItemDetail.self, from: Data(
            #"{"contentId":"\#(seriesId)","type":"series","title":"Test series"}"#.utf8))
        let seasons = try HTTPClient.makeJSONDecoder().decode([Season].self, from: Data(
            #"[{"content_id":"s1","season_number":1},{"content_id":"s2","season_number":2}]"#.utf8))
        await model.loadSeasons(seriesId: seriesId, autoSelectInitial: false, fetchSeasons: { _ in
            SeasonsResponse(seasons: seasons)
        })
        model.selectedSeason = seasons[0]
        stub.reply(path: capabilities, 200, supported)
        addTeardownBlock { @MainActor [model, seriesId] in
            model?.cancelDetailLoading()
            ResponseCache.shared.remove(CacheKey.itemSeasons(seriesId, libraryId: 42))
            ResponseCache.shared.remove(CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: 1, libraryId: 42))
            ResponseCache.shared.remove(CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: 2, libraryId: 42))
            UserDefaults().removePersistentDomain(forName: name)
        }
    }

    private func episodes(_ numbers: [Int], season: Int = 1) throws -> [EpisodeListItem] {
        let rows = numbers.map {
            #"{"content_id":"s\#(season)e\#($0)","season_number":\#(season),"episode_number":\#($0)}"#
        }
        return try HTTPClient.makeJSONDecoder().decode([EpisodeListItem].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    }

    private func read(_ count: Int = 1) async throws {
        let rows = try episodes(Array(1...count))
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, fetchEpisodes: { _, _ in
            EpisodesResponse(episodes: rows)
        })
        #if os(tvOS)
        await model.refreshSeriesEpisodePersonalLists(contentId: "s1e1")
        #endif
    }

    private func batchIDs() throws -> [[String]] {
        try stub.requests.filter { $0.path == batch }.map { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertTrue(request.query.isEmpty)
            let body = try JSONDecoder().decode([String: [String]].self, from: XCTUnwrap(request.body))
            XCTAssertEqual(Array(body.keys), ["ids"])
            return try XCTUnwrap(body["ids"])
        }
    }

    #if os(tvOS)
    func testSeriesOnlyReadsTheFocusedEpisodeInTheSelectedSeason() async throws {
        let rows = try episodes(Array(1...24))
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, fetchEpisodes: { _, _ in
            EpisodesResponse(episodes: rows)
        })
        model.episodesBySeason[2] = try episodes([1], season: 2)
        await model.refreshSeriesEpisodePersonalLists(contentId: "s2e1")
        XCTAssertTrue(stub.requests.isEmpty)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e7","user_state":{"is_favorite":true,"in_watchlist":false}}]}"#)
        await model.refreshSeriesEpisodePersonalLists(contentId: "s1e7")
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e7": true])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e7": false])
        model.activateLoadedSeriesEpisode("s2e1")
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s2e1","user_state":{"in_watchlist":true}}]}"#)
        await model.refreshSeriesEpisodePersonalLists(contentId: "s2e1")
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e7": false, "s2e1": true])
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e7": true])
        XCTAssertEqual(try batchIDs(), [["s1e7"], ["s2e1"]])
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch, batch])
    }

    /// An episode link paints its cached season before the season list
    /// arrives. The focused card does not change then, so nothing reads again.
    func testFocusedReadSurvivesTheSeasonListArrivingAfterACachedEpisodeLink() async throws {
        let seasons = model.seasons
        let page = EpisodesResponse(episodes: try episodes([1, 2]))
        model.seasons = []
        model.selectedSeason = nil
        ResponseCache.shared.set(page, for: CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: 1, libraryId: 42))
        model.prepareInitialSeriesSeason(1, seriesId: seriesId)
        XCTAssertNil(model.selectedSeason)
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true,"in_watchlist":true}}]}"#)
        let read = Task { await model.refreshSeriesEpisodePersonalLists(contentId: "s1e1") }
        await stub.waitUntilHeld()
        await model.loadContinueWatchingStructure(
            contentId: seriesId, seasonNumber: 1,
            fetchSeasons: { _ in SeasonsResponse(seasons: seasons) }, fetchEpisodes: { _, _ in page }
        )
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 1)
        stub.release()
        await read.value
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e1": true])
    }
    #else
    func testOneReadForBothFlagsPerSeasonIncludingAPrefetchedSeason() async throws {
        let cards = (1...24).reversed().map {
            #"{"content_id":"s1e\#($0)","user_state":{"is_favorite":\#($0 % 2 == 0),"in_watchlist":\#($0 % 3 == 0)}}"#
        }
        stub.reply(path: batch, 200, #"{"items":[\#(cards.joined(separator: ","))],"missing_ids":[]}"#)
        try await read(24)
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch])
        XCTAssertTrue(stub.requests.allSatisfy { $0.header("X-Profile-Id") == "first" })
        let ids = (1...24).map { "s1e\($0)" }
        XCTAssertEqual(try batchIDs(), [ids])
        for number in 1...24 {
            XCTAssertEqual(model.episodeFavoriteStates["s1e\(number)"], number % 2 == 0)
            XCTAssertEqual(model.episodeWatchlistStates["s1e\(number)"], number % 3 == 0)
        }

        model.episodesBySeason[2] = try episodes(Array(1...24), season: 2)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s2e1","user_state":{"is_favorite":true}}]}"#)
        await model.selectSeason(model.seasons[1])
        XCTAssertEqual(model.episodes.first?.contentId, "s2e1")
        try await waitUntil("prefetched season memberships") { self.model.episodeFavoriteStates["s2e1"] == true }
        XCTAssertEqual(model.episodeFavoriteStates.filter { $0.key.hasPrefix("s2") }, ["s2e1": true])
        XCTAssertNil(model.episodeWatchlistStates["s2e1"])
        XCTAssertEqual(try batchIDs(), [ids, (1...24).map { "s2e\($0)" }])
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch, batch])

        // Back on the first season its menus must not offer to add what is
        // already there, even when its flags cannot load again.
        stub.reply(path: batch, 503, "{}")
        await model.selectSeason(model.seasons[0])
        try await waitUntil("the first season's failed read") { self.stub.requests.count == 4 }
        XCTAssertEqual(model.episodes.first?.contentId, "s1e1")
        XCTAssertEqual(model.episodeFavoriteStates["s1e2"], true)
        XCTAssertEqual(model.episodeWatchlistStates["s1e3"], true)
    }

    func testUniqueChunksKeepPartialAndMissingAnswersSeparate() async throws {
        model.episodeFavoriteStates = ["s1e1": true, "s1e2": true, "s1e3": true]
        model.episodeWatchlistStates = ["s1e3": true]
        let rows = try episodes(Array(1...101) + [1])
        stub.sequence(path: batch, [
            .json(200, """
            {"items":[{"content_id":"s1e3","user_state":{"is_favorite":false}},
                      {"content_id":"s1e2"},{"content_id":"s1e101","user_state":{"is_favorite":true}},
                      {"content_id":"other","user_state":{"is_favorite":true}}],"missing_ids":["s1e1"]}
            """),
            .json(200, #"{"items":[{"content_id":"s1e101","user_state":{"in_watchlist":true}}]}"#),
        ])
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, fetchEpisodes: { _, _ in
            EpisodesResponse(episodes: rows)
        })
        XCTAssertEqual(try batchIDs(), [(1...100).map { "s1e\($0)" }, ["s1e101"]])
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch, batch])
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true, "s1e2": true, "s1e3": false])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e3": true, "s1e101": true])
    }

    func testLateSeasonCannotPublishOrSendTheNextChunkAfterSwitchingAwayAndBack() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true}}]}"#)
        let first = Task { try await read(101) }
        await stub.waitUntilHeld()
        model.episodesBySeason[2] = try episodes([1], season: 2)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":false}}]}"#)
        await model.selectSeason(model.seasons[1])
        await model.selectSeason(model.seasons[0])
        try await waitUntil("new season refresh") { self.model.episodeFavoriteStates["s1e1"] == false }
        stub.release()
        try await first.value
        XCTAssertEqual(model.episodeFavoriteStates["s1e1"], false)
        XCTAssertEqual(try batchIDs().filter { $0 == ["s1e101"] }.count, 1)
    }
    #endif

    func testFailedSeasonSwitchRefreshesRestoredEpisodesAndRejectsTheOldRead() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":false,"in_watchlist":true}}]}"#)
        let original = Task { try await read(2) }
        await stub.waitUntilHeld()
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true,"in_watchlist":false}}]}"#)
        await model.selectSeason(model.seasons[1], fetchEpisodes: { _, season in
            XCTAssertEqual(season, 2)
            throw URLError(.timedOut)
        })
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 1)
        XCTAssertEqual(model.episodes.map(\.contentId), ["s1e1", "s1e2"])
        XCTAssertTrue(model.episodesLoadFailed)
        XCTAssertFalse(model.isLoadingEpisodes)

        #if os(tvOS)
        // A season switch clears the active card. Only refocusing it reads flags.
        let ids = ["s1e1"]
        XCTAssertEqual(try batchIDs(), [ids])
        await model.refreshSeriesEpisodePersonalLists(contentId: "s1e1")
        #else
        let ids = ["s1e1", "s1e2"]
        try await waitUntil("restored season memberships") { self.model.episodeFavoriteStates["s1e1"] == true }
        #endif
        stub.release()
        try await original.value
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e1": false])
        XCTAssertEqual(try batchIDs(), [ids, ids])
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch, batch])
    }

    func testSameSeasonMetadataRefreshKeepsAnInFlightMembershipRead() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true}}]}"#)
        let original = Task { try await read() }
        await stub.waitUntilHeld()
        let rows = model.episodes
        await model.loadEpisodes(seriesId: seriesId, seasonNumber: 1, refreshFavoriteStates: false,
                                 fetchEpisodes: { _, _ in EpisodesResponse(episodes: rows) })
        stub.release()
        try await original.value
        XCTAssertEqual(model.episodeFavoriteStates["s1e1"], true)
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch])
    }

    func testProfileChangeDuringDiscoveryStopsTheReadBeforeDispatch() async throws {
        let access = UUID().uuidString
        let proof = UUID().uuidString
        let saved = await tokens.saveTokens(accessToken: access, refreshToken: UUID().uuidString)
        XCTAssertTrue(saved)
        addTeardownBlock { [tokens] in _ = await tokens?.clearTokens() }
        stub.hold(path: capabilities)
        let first = Task { try await read() }
        await stub.waitUntilHeld()
        await tokens.setProfileId("second")
        let verified = await tokens.setProfileToken(proof)
        XCTAssertTrue(verified)
        stub.release()
        try await first.value
        XCTAssertEqual(stub.requestedPaths, [capabilities])
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"in_watchlist":true}}]}"#)
        try await read()
        XCTAssertEqual(stub.requests.map { $0.header("X-Profile-Id") }, ["first", "second", "second"])
        XCTAssertEqual(stub.requests.last?.header("Authorization"), "Bearer \(access)")
        XCTAssertEqual(stub.requests.last?.header("X-Profile-Token"), proof)
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e1": true])
    }

    func testProfileChangeAndReselectionDiscardAnInFlightRead() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true}}]}"#)
        let read = Task { try await self.read(101) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("second")
        await tokens.setProfileId("first")
        stub.release()
        try await read.value
        XCTAssertTrue(model.episodeFavoriteStates.isEmpty)
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch])
    }

    func testSuccessfulChangesWinOverAnOlderResponse() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":false,"in_watchlist":false}}]}"#)
        let read = Task { try await self.read() }
        await stub.waitUntilHeld()
        stub.reply(204, "")
        let favorite = await model.setEpisodeFavorite(contentId: "s1e1", isFavorite: true)
        let watchlist = await model.setEpisodeWatchlist(contentId: "s1e1", inWatchlist: true)
        stub.release()
        try await read.value
        XCTAssertEqual([favorite, watchlist], [.applied, .applied])
        XCTAssertEqual(model.episodeFavoriteStates["s1e1"], true)
        XCTAssertEqual(model.episodeWatchlistStates["s1e1"], true)
        XCTAssertEqual(stub.methods, ["GET", "POST", "PUT", "PUT"])
    }

    func testCancellationStopsFurtherReadsAndPublication() async throws {
        stub.hold(path: batch)
        stub.reply(path: batch, 200, #"{"items":[{"content_id":"s1e1","user_state":{"is_favorite":true}}]}"#)
        let read = Task { try await self.read(101) }
        await stub.waitUntilHeld()
        read.cancel()
        stub.release()
        try await read.value
        XCTAssertTrue(model.episodeFavoriteStates.isEmpty)
        XCTAssertEqual(stub.requestedPaths, [capabilities, batch])
    }

    #if os(tvOS)
    /// The focused card's menu can open, so its flags load without the batch.
    func testFocusedEpisodeReadsItsOwnFlagsWhenDiscoveryOrTheBatchFails() async throws {
        stub.reply(path: "/api/v2/favorites/s1e1", 200, #"{"item_id":"s1e1","added_at":"2026-01-01"}"#)
        stub.reply(path: "/api/v2/watchlist/s1e1", 404, missing)
        stub.reply(path: capabilities, 503, "{}")
        try await read(24)
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e1": false])
        XCTAssertEqual(stub.requests.count, 3)
        model.episodeFavoriteStates = [:]
        stub.reply(path: capabilities, 200, supported)
        stub.reply(path: batch, 503, "{}")
        try await read(24)
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertEqual(stub.requests.count, 7)
    }
    #else
    func testFailedDiscoveryAndBatchDoNotStartIndividualReads() async throws {
        model.episodeFavoriteStates = ["s1e1": true]
        stub.reply(path: capabilities, 503, "{}")
        try await read(24)
        XCTAssertEqual(stub.requestedPaths, [capabilities])
        stub.reply(path: capabilities, 200, supported)
        stub.reply(path: batch, 503, "{}")
        try await read(24)
        XCTAssertEqual(stub.requestedPaths, [capabilities, capabilities, batch])
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertTrue(model.episodeWatchlistStates.isEmpty)
    }
    #endif

    func testOlderServerReadsIndividuallyAndKeepsUnknownFlags() async throws {
        stub.reply(path: capabilities, 200, #"{"revision":"1","state":"available","allowed":true}"#)
        stub.reply(404, missing)
        stub.reply(path: "/api/v2/favorites/s1e1", 200, #"{"item_id":"s1e1","added_at":"2026-01-01"}"#)
        stub.reply(path: "/api/v2/watchlist/s1e1", 503, "{}")
        model.episodeWatchlistStates = ["s1e1": true]
        try await read(24)
        XCTAssertEqual(model.episodeFavoriteStates["s1e1"], true)
        XCTAssertEqual(model.episodeWatchlistStates["s1e1"], true)
        #if os(tvOS)
        XCTAssertEqual(stub.requests.count, 3)
        await model.refreshSeriesEpisodePersonalLists(contentId: "s1e2")
        XCTAssertEqual(stub.requests.count, 5, "The next card asks for its two flags, not for support again")
        #else
        XCTAssertEqual(stub.requests.count, 49)
        XCTAssertEqual(model.episodeFavoriteStates["s1e24"], false)
        XCTAssertEqual(model.episodeWatchlistStates["s1e24"], false)
        #endif
        XCTAssertTrue(stub.requests.allSatisfy { $0.method == "GET" && $0.header("X-Profile-Id") == "first" })
    }

    func testServerWithoutPagedSearchReadsIndividually() async throws {
        stub.reply(path: capabilities, 501, #"{"type":"https://siloserver.org/docs/api/v2/problems/capability_unsupported","title":"Not supported","status":501,"detail":"Unsupported index"}"#)
        stub.reply(404, missing)
        stub.reply(path: "/api/v2/favorites/s1e1", 200, #"{"item_id":"s1e1","added_at":"2026-01-01"}"#)
        try await read()
        XCTAssertEqual(model.episodeFavoriteStates, ["s1e1": true])
        XCTAssertEqual(model.episodeWatchlistStates, ["s1e1": false])
    }

    func testMissingBatchRouteFallsBackAndChecksSupportAgain() async throws {
        stub.reply(404, missing)
        stub.reply(path: batch, 405, #"{"type":"https://siloserver.org/docs/api/v2/problems/method_not_allowed","title":"Method not allowed","status":405,"detail":"Unsupported method"}"#)
        try await read()
        XCTAssertEqual(model.episodeFavoriteStates["s1e1"], false)
        XCTAssertEqual(model.episodeWatchlistStates["s1e1"], false)
        stub.reply(path: capabilities, 404, missing)
        try await read()
        XCTAssertEqual(stub.requestedPaths.filter { $0 == capabilities }.count, 2)
        XCTAssertEqual(stub.requestedPaths.filter { $0 == batch }.count, 1)
        XCTAssertEqual(stub.requests.count, 7)
    }
}

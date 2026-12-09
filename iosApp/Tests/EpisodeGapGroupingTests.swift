import Foundation
import XCTest
@testable import Silo

/// Upcoming and missing episode cards: which fileless episodes show as which
/// card, the art they borrow, how long missing runs fold, and when a missing
/// card offers its season. The first three mirror the web client's
/// `upcomingEpisodes.test.ts`.
@MainActor
final class EpisodeGapGroupingTests: XCTestCase {

    private static func episode(
        _ id: String,
        number: Int = 1,
        airDate: String? = nil,
        still: String? = nil,
        isEpisodeStill: Bool? = nil
    ) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id, seasonNumber: 1, episodeNumber: number, title: nil, overview: nil,
            airDate: airDate, runtime: nil, imdbId: nil, tmdbId: nil, tvdbId: nil,
            stillIsEpisodeStill: isEpisodeStill, stillUrl: still, stillThumbhash: nil,
            userData: nil, files: nil
        )
    }

    // MARK: Upcoming or missing

    func testFilesEpisodesAiringTodayOrLaterAsUpcomingAndEarlierOnesAsMissing() {
        let calendar = Calendar(identifier: .gregorian)
        // Late in the day still counts as that day.
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 23, minute: 30))!
        let split = EpisodeGapRules.split(
            [
                Self.episode("aired", airDate: "2026-11-29"),
                Self.episode("yesterday", airDate: "2026-12-07"),
                Self.episode("today", airDate: "2026-12-08"),
                Self.episode("later", airDate: "2027-01-03"),
                Self.episode("undated", airDate: nil),
            ],
            listed: [],
            today: today,
            calendar: calendar
        )
        XCTAssertEqual(split.upcoming.map(\.0.contentId), ["today", "later"])
        XCTAssertEqual(split.missing.map(\.0.contentId), ["aired", "yesterday"])
    }

    /// Air dates are Gregorian on the wire. A device set to another calendar
    /// (Buddhist, Japanese) still files them by the day they air.
    func testReadsAirDatesAsGregorianOnADeviceWithAnotherCalendar() {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(identifier: "Asia/Bangkok")!
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = buddhist.timeZone
        let today = gregorian.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9))!
        let split = EpisodeGapRules.split(
            [Self.episode("aired", airDate: "2026-12-01"), Self.episode("later", airDate: "2026-12-10")],
            listed: [],
            today: today,
            calendar: buddhist
        )
        XCTAssertEqual(split.upcoming.map(\.0.contentId), ["later"])
        XCTAssertEqual(split.missing.map(\.0.contentId), ["aired"])
    }

    func testLeavesOutAnEpisodeTheSeasonAlreadyListsWithAFile() {
        let split = EpisodeGapRules.split(
            [Self.episode("early", airDate: "2099-12-20"), Self.episode("found", airDate: "2001-11-01")],
            listed: ["early", "found"]
        )
        XCTAssertTrue(split.upcoming.isEmpty)
        XCTAssertTrue(split.missing.isEmpty)
    }

    // MARK: Art

    func testUsesTheEpisodesOwnStillFirst() {
        let art = EpisodeGapRules.art(
            for: Self.episode("e", still: "/still.webp", isEpisodeStill: true),
            seasonPoster: EpisodeGapImage(url: "/season.webp"),
            seriesPoster: EpisodeGapImage(url: "/series.webp")
        )
        XCTAssertEqual(art, .image(url: "/still.webp", thumbhash: nil))
    }

    func testSkipsSeriesArtStandingInForAStillAndFallsBackToTheSeasonPoster() {
        let art = EpisodeGapRules.art(
            for: Self.episode("e", still: "/backdrop.webp", isEpisodeStill: false),
            seasonPoster: EpisodeGapImage(url: "/season.webp", thumbhash: "s"),
            seriesPoster: EpisodeGapImage(url: "/series.webp")
        )
        XCTAssertEqual(art, .image(url: "/season.webp", thumbhash: "s"))
    }

    func testFallsBackToTheShowPosterThenToABlankCard() {
        let episode = Self.episode("e")
        XCTAssertEqual(
            EpisodeGapRules.art(
                for: episode, seasonPoster: EpisodeGapImage(url: ""), seriesPoster: EpisodeGapImage(url: "/series.webp", thumbhash: "p")
            ),
            .image(url: "/series.webp", thumbhash: "p")
        )
        XCTAssertEqual(
            EpisodeGapRules.art(for: episode, seasonPoster: EpisodeGapImage(), seriesPoster: EpisodeGapImage()),
            .blank
        )
    }

    /// With "hide images of unwatched episodes" on, a gap card never shows
    /// the episode's own still (a missing or upcoming episode is unwatched).
    func testHidingUnwatchedEpisodeImagesSkipsTheStill() {
        XCTAssertEqual(
            EpisodeGapRules.art(
                for: Self.episode("e", still: "/still.webp", isEpisodeStill: true),
                seasonPoster: EpisodeGapImage(url: "/season.webp"),
                seriesPoster: EpisodeGapImage(url: "/series.webp"),
                hidesStills: true
            ),
            .image(url: "/season.webp", thumbhash: nil)
        )
    }

    // MARK: Stacks

    private func shape(_ missing: [Int], shown: [Int]) -> [String] {
        EpisodeGapRules.groupMissingRuns(missing, shownNumbers: shown, number: { $0 }).map { group in
            switch group {
            case .single(let n): return "single \(n)"
            case .stack(let run): return "stack \(run[0])-\(run[run.count - 1])"
            }
        }
    }

    func testStacksMoreThanThreeInARowAndKeepsShorterRunsSingle() {
        XCTAssertEqual(
            shape([2, 3, 4, 10, 11, 13, 14, 15, 16, 17], shown: [1, 5, 9, 12]),
            ["single 2", "single 3", "single 4", "single 10", "single 11", "stack 13-17"]
        )
    }

    func testOnlyAShownEpisodeBreaksARunNotANumberingGap() {
        XCTAssertEqual(shape([101, 102, 150, 199, 200], shown: [100, 201]), ["stack 101-200"])
    }

    // MARK: Apple TV header button

    /// The header's main button for a focused gap: an air date for an
    /// upcoming episode, the request states for a missing one, and no button
    /// when a missing season can be neither requested nor shown as requested.
    func testTheHeaderOffersARequestOnlyWhenTheSeasonCanBeRequested() {
        XCTAssertEqual(EpisodeGapHeroButton(kind: .upcoming, requestState: .none), .airs)
        XCTAssertEqual(EpisodeGapHeroButton(kind: .missing, requestState: .requestable), .request)
        XCTAssertEqual(EpisodeGapHeroButton(kind: .missing, requestState: .pending), .requesting)
        XCTAssertEqual(EpisodeGapHeroButton(kind: .missing, requestState: .requested), .requested)
        XCTAssertNil(EpisodeGapHeroButton(kind: .missing, requestState: .none))
        XCTAssertEqual(
            [EpisodeGapHeroButton.airs, .request, .requesting, .requested].map(\.isEnabled),
            [false, true, false, false]
        )
    }

    // MARK: Requests

    /// A store for season 1 of title 42 whose E2 is missing and requestable,
    /// loaded and merged with E1 and E3.
    private func loadedStore(
        createRequest: @escaping (CreateRequestInput) async throws -> MediaRequest = { _ in throw CancellationError() }
    ) async throws -> (EpisodeGapsStore, EpisodeGap) {
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(
                requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true
            )
        })
        let detail = try HTTPClient.makeJSONDecoder().decode(RequestMediaDetail.self, from: Data("""
        {"media_type": "series", "tmdb_id": 42, "title": "Tracker", "availability": "available",
         "request": {"requestable": true},
         "seasons": [{"season_number": 1, "episode_count": 3, "availability": "partial", "requested": false}]}
        """.utf8))
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                isAvailable: { true },
                unavailableEpisodes: { _ in [Self.episode("e2", number: 2, airDate: "2001-01-01")] },
                requestDetail: { _ in detail },
                createRequest: createRequest
            ),
            requests: requests
        )
        await store.load(EpisodeGapsSeason(
            contentId: "season-1", poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(), seriesTmdbId: 42
        ))
        let merge = store.merged([Self.episode("e1", number: 1), Self.episode("e3", number: 3)])
        XCTAssertEqual(merge.items.map(\.contentId), ["e1", "e2", "e3"])
        guard case .gap(let gap) = merge.entries["e2"] else {
            XCTFail("E2 is not a gap card")
            throw CancellationError()
        }
        return (store, gap)
    }

    /// A Series page opened before the requests probe answers (the app's
    /// first screen after launch) still offers the missing season.
    func testAMissingCardOffersItsSeasonWhenThePageOpensBeforeTheRequestsProbeAnswers() async throws {
        let (store, gap) = try await loadedStore()
        XCTAssertEqual(gap.kind, .missing)
        XCTAssertEqual(store.requestState(for: gap), .requestable)
    }

    /// Pressing Request twice while the first is still sending sends one
    /// request.
    func testRequestingTwiceQuicklySendsOneRequest() async throws {
        var sent = 0
        let (store, gap) = try await loadedStore(createRequest: { _ in
            sent += 1
            await Task.yield()
            throw CancellationError()
        })
        async let first: Void = store.request(gap)
        async let second: Void = store.request(gap)
        _ = await (first, second)
        XCTAssertEqual(sent, 1)
    }

    // MARK: Failures

    private func season() -> EpisodeGapsSeason {
        EpisodeGapsSeason(contentId: "season-1", poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(), seriesTmdbId: nil)
    }

    private var realEpisodes: [EpisodeListItem] {
        [Self.episode("e1", number: 1), Self.episode("e3", number: 3)]
    }

    /// Without the capability the list is never asked for and the season
    /// shows only its real episodes.
    func testWithoutTheCapabilityTheListIsNotCalledAndNothingIsAdded() async {
        var listCalls = 0
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            isAvailable: { false },
            unavailableEpisodes: { _ in listCalls += 1; return [Self.episode("e2", number: 2, airDate: "2001-01-01")] },
            requestDetail: { _ in throw CancellationError() },
            createRequest: { _ in throw CancellationError() }
        ))
        await store.load(season())
        XCTAssertEqual(listCalls, 0)
        XCTAssertEqual(store.merged(realEpisodes).items.map(\.contentId), ["e1", "e3"])
    }

    /// A probe cut short (the season changed while it ran) or lost to the
    /// network is asked again on the next season; only a definite answer
    /// is kept.
    func testACapabilityProbeThatDidNotAnswerIsAskedAgain() async {
        var probes = 0
        var listCalls = 0
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            isAvailable: {
                probes += 1
                if probes == 1 { throw CancellationError() }
                return true
            },
            unavailableEpisodes: { _ in listCalls += 1; return [] },
            requestDetail: { _ in throw CancellationError() },
            createRequest: { _ in throw CancellationError() }
        ))
        await store.load(season())
        XCTAssertEqual(listCalls, 0)
        await store.load(season())
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(listCalls, 1)
    }

    /// Only a server without the route (404) or one that answers "not
    /// available" counts as a definite no.
    func testOnlyAMissingRouteCountsAsNotOffered() {
        XCTAssertTrue(EpisodeGapsService.isNotOffered(APIv2Error.httpStatus(404)))
        XCTAssertTrue(EpisodeGapsService.isNotOffered(APIv2Error.serverUpdateRequired))
        XCTAssertFalse(EpisodeGapsService.isNotOffered(APIv2Error.httpStatus(503)))
        XCTAssertFalse(EpisodeGapsService.isNotOffered(URLError(.notConnectedToInternet)))
        XCTAssertFalse(EpisodeGapsService.isNotOffered(CancellationError()))
    }

    /// A failing list leaves the season's real episodes as they are.
    func testAFailingListLeavesTheRealEpisodesAlone() async {
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            isAvailable: { true },
            unavailableEpisodes: { _ in throw HTTPError.http(statusCode: 500, body: nil) },
            requestDetail: { _ in throw CancellationError() },
            createRequest: { _ in throw CancellationError() }
        ))
        await store.load(season())
        XCTAssertEqual(store.merged(realEpisodes).items.map(\.contentId), ["e1", "e3"])
    }

    /// A refused request says why, and the card can be requested again.
    func testAFailedRequestSaysWhyAndCanBeRetried() async throws {
        let (store, gap) = try await loadedStore(createRequest: { _ in
            throw HTTPError.http(statusCode: 403, body: nil)
        })
        await store.request(gap)
        XCTAssertEqual(
            store.requestError,
            "You don't have permission to do this. Ask your server admin if you need access."
        )
        XCTAssertEqual(store.requestState(for: gap), .requestable)
    }
}

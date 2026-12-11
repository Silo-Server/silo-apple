import Foundation
import XCTest
@testable import Silo

/// Missing and upcoming seasons in the season picker: where they sit among
/// the library's seasons, how runs of missing seasons fold, and what
/// selecting one shows. The picker cases mirror the web client's
/// `upcomingSeasons.test.ts`.
@MainActor
final class SeasonGapTests: XCTestCase {

    private static func have(_ number: Int) -> Season {
        // swiftlint:disable:next force_try
        try! JSONDecoder().decode(Season.self, from: Data(
            #"{"contentId":"have-\#(number)","seasonNumber":\#(number),"episodeCount":8}"#.utf8
        ))
    }

    private static func missing(_ number: Int, aired: Int = 10) -> UnavailableSeason {
        UnavailableSeason(
            contentId: "missing-\(number)", seasonNumber: number, state: .missing,
            firstAirDate: "2001-01-01", airedEpisodeCount: aired
        )
    }

    private static func upcoming(_ number: Int) -> UnavailableSeason {
        UnavailableSeason(contentId: "upcoming-\(number)", seasonNumber: number, state: .upcoming, firstAirDate: "2099-01-07")
    }

    private static func describe(_ entries: [SeasonPickerEntry]) -> [String] {
        entries.map { entry in
            switch entry {
            case .season(let season): season.contentId
            case .unavailable(let season): season.contentId
            case .run(let run): "run:" + run.seasons.map { String($0.seasonNumber) }.joined(separator: ",")
            case .fold(let run, let atEnd): (atEnd ? "fold-end:" : "fold:") + String(run.first)
            }
        }
    }

    // MARK: Picker entries

    /// Bob's Burgers: season 1 in the library, 2–16 missing. The Pitt: 2
    /// missing, 3 upcoming; a lone missing season stays single.
    func testCollapsesConsecutiveMissingSeasonsIntoOneRunAndKeepsALoneOneSingle() {
        let bobs = EpisodeGapRules.seasonPickerEntries(seasons: [Self.have(1)], unavailable: (2...16).map { Self.missing($0) })
        XCTAssertEqual(Self.describe(bobs), ["have-1", "run:2,3,4,5,6,7,8,9,10,11,12,13,14,15,16"])

        let pitt = EpisodeGapRules.seasonPickerEntries(seasons: [Self.have(1)], unavailable: [Self.missing(2), Self.upcoming(3)])
        XCTAssertEqual(Self.describe(pitt), ["have-1", "missing-2", "upcoming-3"])
    }

    func testBreaksARunAtALibraryOrUpcomingSeasonNeverAtANumberingGap() {
        let entries = EpisodeGapRules.seasonPickerEntries(
            seasons: [Self.have(1), Self.have(5)],
            unavailable: [2, 3, 6].map { Self.missing($0) } + [Self.upcoming(7)] + [8, 10, 11].map { Self.missing($0) }
        )
        XCTAssertEqual(
            Self.describe(entries),
            ["have-1", "run:2,3", "have-5", "missing-6", "upcoming-7", "run:8,10,11"]
        )
    }

    func testNeverCollapsesUpcomingSeasonsAndOrdersEverythingBySeasonNumber() {
        let entries = EpisodeGapRules.seasonPickerEntries(
            seasons: [Self.have(0), Self.have(2)],
            unavailable: [Self.upcoming(4), Self.upcoming(3), Self.missing(1)]
        )
        XCTAssertEqual(Self.describe(entries), ["have-0", "missing-1", "have-2", "upcoming-3", "upcoming-4"])
    }

    func testDropsAnUnavailableSeasonTheLibraryNowHas() {
        let entries = EpisodeGapRules.seasonPickerEntries(
            seasons: [Self.have(1), Self.have(2)],
            unavailable: [Self.missing(2), Self.missing(3)]
        )
        XCTAssertEqual(Self.describe(entries), ["have-1", "have-2", "missing-3"])
    }

    // MARK: Loading

    /// The Pitt as the server lists it: season 2 missing, season 3 upcoming.
    private static let pittUnavailable = [missing(2, aired: 15), upcoming(3)]

    /// A store whose server offers `support` and answers the seasons list
    /// with `list`; `calls` records each list call's series, library and date.
    private func seasonsStore(
        support: UnavailableEpisodesSupport = .all,
        list: @escaping () throws -> [UnavailableSeason] = { pittUnavailable },
        episodes: [String: [EpisodeListItem]] = [:],
        requestState: [String: String] = [:],
        calls: ListCalls = ListCalls()
    ) -> EpisodeGapsStore {
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(
                requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true
            )
        })
        return EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { support },
                unavailableEpisodes: { id, _ in episodes[id] ?? [] },
                requestState: { id, _ in
                    guard let body = requestState[id] else { throw APIv2Error.httpStatus(404) }
                    let answer = try HTTPClient.makeJSONDecoder().decode(EpisodeGapSeasonRequest.self, from: Data(body.utf8))
                    return EpisodeGapSeasonRead(answer: answer, owner: Self.owner)
                },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { series, library, today in
                    calls.calls.append("\(series) \(library.map(String.init) ?? "-") \(today)")
                    return try list()
                }
            ),
            requests: requests
        )
    }

    private final class ListCalls {
        var calls: [String] = []
    }

    private nonisolated static let owner = CapturedOrdinaryRequestAuth(
        account: RefreshAccountIdentity(serverId: "server", serverURL: "https://silo.example", credentialGenerationID: UUID()),
        credentialOwner: .persistentServer(serverId: "server"),
        accessToken: "access",
        profileId: "profile",
        profileToken: nil
    )

    /// 10 December 2026, noon, in the test's calendar.
    private static var today: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 12))!
    }

    /// The list is read in the page's library as of the device's local date,
    /// and its seasons join the picker.
    func testTheSeasonsListJoinsThePickerAndIsReadForTheLocalDate() async {
        let calls = ListCalls()
        let store = seasonsStore(calls: calls)
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 7, today: Self.today)
        XCTAssertEqual(calls.calls, ["series-pitt 7 2026-12-10"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
    }

    /// A server without the seasons list, or a list that fails, leaves the
    /// picker with the library's seasons only.
    func testWithoutTheSeasonsCapabilityOrWhenTheListFailsThePickerShowsOnlyLibrarySeasons() async {
        let calls = ListCalls()
        let older = seasonsStore(support: .episodesOnly, calls: calls)
        await older.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        XCTAssertEqual(calls.calls, [])
        XCTAssertEqual(Self.describe(older.seasonPicker([Self.have(1)])), ["have-1"])

        let none = seasonsStore(support: .unavailable, calls: calls)
        await none.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        XCTAssertEqual(calls.calls, [])

        let failing = seasonsStore(list: { throw HTTPError.http(statusCode: 500, body: nil) })
        await failing.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        XCTAssertEqual(Self.describe(failing.seasonPicker([Self.have(1)])), ["have-1"])
    }

    // MARK: Unfolding

    /// Selecting a run unfolds it in place: a Fold entry in its slot (the
    /// same id, so focus stays), its seasons, and a Fold entry after the
    /// last. Either Fold entry folds it back. Picking a season, even one
    /// inside the run, leaves it unfolded.
    func testARunUnfoldsBetweenTwoFoldEntriesAndFoldsFromEitherEnd() async throws {
        let store = seasonsStore(list: { (2...4).map { Self.missing($0) } + [Self.upcoming(5)] })
        await store.loadUnavailableSeasons(seriesId: "series-bobs", libraryId: nil, today: Self.today)
        let folded = store.seasonPicker([Self.have(1)])
        XCTAssertEqual(Self.describe(folded), ["have-1", "run:2,3,4", "upcoming-5"])
        guard case .run(let run) = folded[1] else { return XCTFail("no run") }

        store.toggleSeasonRun(run.id)
        let unfolded = store.seasonPicker([Self.have(1)])
        XCTAssertEqual(
            Self.describe(unfolded),
            ["have-1", "fold:2", "missing-2", "missing-3", "missing-4", "fold-end:2", "upcoming-5"]
        )
        guard unfolded.count == 7 else { return }
        XCTAssertEqual(unfolded[1].id, run.id)
        XCTAssertEqual(unfolded[5].id, run.endId)

        store.resetUnfoldedRuns()
        XCTAssertEqual(store.seasonPicker([Self.have(1)]).count, 7, "picking a season folded the run")

        store.toggleSeasonRun(run.id)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3,4", "upcoming-5"])
        store.toggleSeasonRun(run.id)
        store.toggleSeasonRun(run.endId)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3,4", "upcoming-5"])
    }

    // MARK: Selecting a missing or upcoming season

    private static func episode(_ id: String, season: Int, number: Int, airDate: String) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id, seasonNumber: season, episodeNumber: number, title: nil, overview: nil,
            airDate: airDate, runtime: nil, imdbId: nil, tmdbId: nil, tvdbId: nil,
            stillUrl: nil, stillThumbhash: nil, userData: nil, files: nil
        )
    }

    private func load(_ store: EpisodeGapsStore, _ season: UnavailableSeason) async {
        let season = Season(unavailable: season)
        XCTAssertEqual(season.episodeCount, 0)
        await store.load(EpisodeGapsSeason(
            contentId: season.contentId, poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(), seriesTmdbId: 42
        ))
    }

    /// The Pitt: season 2 aired 15 episodes, none in the library; season 3
    /// airs from January. Selecting season 2 shows one folded stack with
    /// the season's Request chip; season 3 shows its upcoming cards. Neither
    /// shows while another season is selected.
    func testSelectingAMissingOrUpcomingSeasonShowsItsEpisodesAsGapCards() async throws {
        let aired = (1...15).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let airing = (1...2).map { Self.episode("s3e\($0)", season: 3, number: $0, airDate: "2027-01-07") }
        let store = seasonsStore(
            episodes: ["missing-2": aired, "upcoming-3": airing],
            requestState: ["missing-2": #"{"state":"requestable","season_number":2,"request":{"media_type":"series","tmdb_id":42,"title":"The Pitt","seasons":[2]}}"#]
        )
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        await load(store, Self.missing(2, aired: 15))
        await load(store, Self.upcoming(3))

        let missing = store.merged([], today: Self.today, selectedSeasonId: "missing-2")
        XCTAssertEqual(missing.items.map(\.contentId), [EpisodeGapStack.idPrefix + "s2e1"])
        guard case .stack(let stack) = missing.entries[EpisodeGapStack.idPrefix + "s2e1"] else {
            return XCTFail("season 2 is not one folded stack")
        }
        XCTAssertEqual(stack.gaps.count, 15)
        XCTAssertEqual(store.requestState(for: stack.first), .requestable)

        let upcoming = store.merged([], today: Self.today, selectedSeasonId: "upcoming-3")
        XCTAssertEqual(upcoming.items.map(\.contentId), ["s3e1", "s3e2"])
        XCTAssertEqual(upcoming.entries["s3e1"]?.leadingGap.kind, .upcoming)

        XCTAssertEqual(store.merged([], today: Self.today).items, [])
    }

    /// A missing season with three aired episodes or fewer shows them as
    /// single cards, followed by its upcoming ones.
    func testAShortMissingSeasonShowsSingleCardsThenItsUpcomingOnes() async {
        let episodes = [
            Self.episode("s2e1", season: 2, number: 1, airDate: "2026-11-01"),
            Self.episode("s2e2", season: 2, number: 2, airDate: "2026-11-08"),
            Self.episode("s2e3", season: 2, number: 3, airDate: "2027-01-01"),
        ]
        let store = seasonsStore(list: { [Self.missing(2, aired: 2)] }, episodes: ["missing-2": episodes])
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        await load(store, Self.missing(2, aired: 2))
        let merge = store.merged([], today: Self.today, selectedSeasonId: "missing-2")
        XCTAssertEqual(merge.items.map(\.contentId), ["s2e1", "s2e2", "s2e3"])
        XCTAssertEqual(merge.items.compactMap { merge.entries[$0.contentId]?.leadingGap.kind }, [.missing, .missing, .upcoming])
    }

    // MARK: Counts

    /// Picking a missing season selects it with an empty episode list, but
    /// the page's seasons, and so "1 Season" in the hero, stay the
    /// library's.
    func testPickingAMissingSeasonLeavesTheSeasonCountToTheLibrary() async {
        let model = ItemDetailViewModel()
        let library = SeasonsResponse(seasons: [Self.have(1)])
        await model.loadSeasons(
            seriesId: "series-pitt",
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, _ in EpisodesResponse(episodes: []) }
        )
        await model.selectSeason(Season(unavailable: Self.missing(2)), fetchEpisodes: { _, _ in EpisodesResponse(episodes: []) })
        XCTAssertEqual(model.selectedSeason?.contentId, "missing-2")
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertEqual(model.seasons.map(\.contentId), ["have-1"])
        XCTAssertEqual(model.seasons.librarySeasonCount, 1)
    }
}

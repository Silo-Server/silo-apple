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

    /// Until the library's seasons are read, no entry could be told apart
    /// from a library season, so none is listed.
    func testListsNoUnavailableSeasonUntilTheLibrarySeasonsAreRead() {
        XCTAssertEqual(EpisodeGapRules.seasonPickerEntries(seasons: [], unavailable: [Self.missing(2)]), [])
    }

    /// A season listed twice keeps its first entry; specials and a season in
    /// a state this app does not know are left out.
    func testKeepsTheFirstOfDuplicateSeasonsAndLeavesOutSpecialsAndUnknownStates() {
        let unknown = UnavailableSeason(contentId: "odd-5", seasonNumber: 5, state: .unknown)
        let specials = UnavailableSeason(contentId: "missing-0", seasonNumber: 0, state: .missing)
        let duplicate = UnavailableSeason(contentId: "upcoming-2", seasonNumber: 2, state: .upcoming)
        let entries = EpisodeGapRules.seasonPickerEntries(
            seasons: [Self.have(1)],
            unavailable: [specials, Self.missing(2), duplicate, Self.missing(3), unknown, Self.missing(6)]
        )
        // Only `missing` seasons fold: the unknown season 5 is left out, so
        // 6 still follows the run of 2–3 without breaking it.
        XCTAssertEqual(Self.describe(entries), ["have-1", "run:2,3,6"])
    }

    /// The seasons list as the server sends it: snake-case keys, no poster
    /// on a season without one, and a state this app does not know, which
    /// the picker leaves out.
    func testDecodesTheServersSeasonsList() throws {
        let body = #"""
        {"items":[
          {"content_id":"season-2","season_number":2,"title":"Season 2","state":"missing",
           "first_air_date":"2025-01-09","last_air_date":"2025-04-10","aired_episode_count":15,"upcoming_episode_count":0},
          {"content_id":"season-3","season_number":3,"title":"Season 3","poster_url":"https://img.example/s3.jpg",
           "poster_thumbhash":"abc","state":"upcoming","first_air_date":"2027-01-07","last_air_date":"2027-01-14",
           "aired_episode_count":0,"upcoming_episode_count":2},
          {"content_id":"season-4","season_number":4,"state":"archived","aired_episode_count":3}
        ],"page":{"has_more":false}}
        """#
        let seasons = try HTTPClient.makeJSONDecoder()
            .decode(APIv2CatalogReadCollection<UnavailableSeason>.self, from: Data(body.utf8))
            .completeItems()
        XCTAssertEqual(seasons.map(\.contentId), ["season-2", "season-3", "season-4"])
        XCTAssertEqual(seasons.map(\.state), [.missing, .upcoming, .unknown])
        XCTAssertNil(seasons[0].posterUrl)
        XCTAssertEqual(seasons[0].airedEpisodeCount, 15)
        XCTAssertEqual(seasons[0].firstAirDate, "2025-01-09")
        XCTAssertEqual(seasons[1].posterUrl, "https://img.example/s3.jpg")
        XCTAssertEqual(seasons[1].posterThumbhash, "abc")
        XCTAssertEqual(seasons[1].firstAirDate, "2027-01-07")
        XCTAssertEqual(
            Self.describe(EpisodeGapRules.seasonPickerEntries(seasons: [Self.have(1)], unavailable: seasons)),
            ["have-1", "season-2", "season-3"]
        )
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

    /// 10 December 2026, noon, in the device's time zone. Gregorian, as
    /// the wire date is, whatever calendar the device uses.
    private static var today: Date { day(10) }

    private static func day(_ day: Int) -> Date {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .current
        return gregorian.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 12))!
    }

    /// The list is read in the page's library as of the device's local date,
    /// and its seasons join the picker.
    func testTheSeasonsListJoinsThePickerAndIsReadForTheLocalDate() async {
        let calls = ListCalls()
        let store = seasonsStore(calls: calls)
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 7, today: Self.today)
        XCTAssertEqual(calls.calls, ["series-pitt 7 2026-12-10"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 8, today: Self.today)
        XCTAssertEqual(calls.calls, ["series-pitt 7 2026-12-10", "series-pitt 8 2026-12-10"])
    }

    /// A new local day reads the list again for that day: an upcoming
    /// season can be missing by then. A failed read keeps the entries, and
    /// the same day asks nothing again.
    func testANewLocalDayReadsTheSeasonsListAgain() async {
        let calls = ListCalls()
        var list = Self.pittUnavailable
        var fails = false
        let store = seasonsStore(list: {
            if fails { throw URLError(.timedOut) }
            return list
        }, calls: calls)
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 7, today: Self.today)
        await store.refreshDay(at: Self.today)
        XCTAssertEqual(calls.calls, ["series-pitt 7 2026-12-10"])

        list = [Self.missing(2, aired: 15), Self.missing(3, aired: 1)]
        await store.refreshDay(at: Self.day(11))
        // The refresh runs on its own; the same day's load joins it.
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 7, today: Self.day(11))
        XCTAssertEqual(calls.calls, ["series-pitt 7 2026-12-10", "series-pitt 7 2026-12-11"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3"])

        fails = true
        await store.refreshDay(at: Self.day(12))
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: 7, today: Self.day(12))
        XCTAssertEqual(calls.calls.count, 3)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3"])
        XCTAssertTrue(store.unavailableSeasonsSettled)
    }

    /// A new day that arrives while the day before's read is under way reads
    /// the list for the new day; the older answer does not land.
    func testANewDayDuringTheDayBeforesReadReadsTheNewDay() async {
        let calls = ListCalls()
        let gate = SeasonReadGate()
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: { .all },
            unavailableEpisodes: { _, _ in [] },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true },
            unavailableSeasons: { _, _, today in
                calls.calls.append(today)
                guard today == "2026-12-10" else { return [Self.missing(2, aired: 15), Self.missing(3, aired: 1)] }
                await gate.wait()
                return Self.pittUnavailable
            }
        ))
        await store.refreshDay(at: Self.today)
        let first = Task { await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today) }
        let held = ContinuousClock.now + .seconds(5)
        while await gate.waiterCount == 0, ContinuousClock.now < held { await Task.yield() }
        guard await gate.waiterCount == 1 else {
            await gate.open()
            return XCTFail("The day before's read never reached the server")
        }

        var newDayRead = false
        let newDay = Task {
            await store.refreshDay(at: Self.day(11))
            await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.day(11))
            newDayRead = true
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !newDayRead, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(newDayRead, "The new day waited for the day before's read")
        XCTAssertEqual(calls.calls, ["2026-12-10", "2026-12-11"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3"])
        await gate.open()
        await newDay.value
        await first.value
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3"])
    }

    /// A new day's picker read runs on its own: the day change, and the
    /// foreground recovery after it, do not wait for the list.
    func testANewDaysPickerReadDoesNotHoldTheDayChange() async {
        let calls = ListCalls()
        let gate = SeasonReadGate()
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: { .all },
            unavailableEpisodes: { _, _ in [] },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true },
            unavailableSeasons: { _, _, today in
                calls.calls.append(today)
                guard today == "2026-12-11" else { return Self.pittUnavailable }
                await gate.wait()
                return [Self.missing(2, aired: 15), Self.missing(3, aired: 1)]
            }
        ))
        await store.refreshDay(at: Self.today)
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)

        var dayChanged = false
        let dayChange = Task {
            await store.refreshDay(at: Self.day(11))
            dayChanged = true
        }
        // The new day's read starts on its own; wait until it is held.
        let deadline = ContinuousClock.now + .seconds(5)
        while await gate.waiterCount == 0 || !dayChanged, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(dayChanged, "The day change waited for the picker's list")
        XCTAssertEqual(calls.calls, ["2026-12-10", "2026-12-11"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
        await gate.open()
        await dayChange.value
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.day(11))
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3"])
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

    /// The list is read once per page: a second visit of the page's task,
    /// back from another page, asks nothing, even after a failed read,
    /// which leaves the picker with the library's seasons. Until the read
    /// answers, the list is not settled.
    func testTheSeasonsListIsReadOncePerPageEvenAfterAFailure() async {
        let calls = ListCalls()
        let store = seasonsStore(calls: calls)
        XCTAssertFalse(store.unavailableSeasonsSettled)
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertTrue(store.unavailableSeasonsSettled)

        let failedCalls = ListCalls()
        let failing = seasonsStore(list: { throw HTTPError.http(statusCode: 500, body: nil) }, calls: failedCalls)
        await failing.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        await failing.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        XCTAssertEqual(failedCalls.calls.count, 1)
        XCTAssertTrue(failing.unavailableSeasonsSettled)
        XCTAssertEqual(Self.describe(failing.seasonPicker([Self.have(1)])), ["have-1"])
    }

    /// The page's season list and gap reads share one capability probe:
    /// callers that start together wait for the same answer, even when the
    /// one that started it leaves first. Only an answer is kept, so a failed
    /// probe is asked again by the next read.
    func testThePageSharesOneCapabilityProbeAndAsksAgainAfterAFailure() async {
        let probes = ListCalls()
        let gate = SeasonReadGate()
        let aired = [Self.episode("s2e1", season: 2, number: 1, airDate: "2026-01-08")]
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: {
                    probes.calls.append("probe")
                    await gate.wait()
                    if probes.calls.count == 1 { return .all }
                    throw HTTPError.http(statusCode: 500, body: nil)
                },
                unavailableEpisodes: { _, _ in aired },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in Self.pittUnavailable }
            ),
            requests: requests
        )
        let seasonsList = Task { await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today) }
        let gapRead = Task { await self.load(store, Self.missing(2, aired: 1)) }
        guard await eventually({ !probes.calls.isEmpty }) else { return XCTFail("neither read probed the server") }
        for _ in 0..<20 { await Task.yield() }
        seasonsList.cancel()
        await gate.open()
        await seasonsList.value
        await gapRead.value
        XCTAssertEqual(probes.calls.count, 1, "both reads asked the server on their own")
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)

        // The list read outlived the caller that left: the next visit
        // finds it settled from the kept answer.
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        XCTAssertEqual(probes.calls.count, 1)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])

        // A failed probe keeps nothing; the next read asks again.
        let failingProbes = ListCalls()
        let failing = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: {
                    failingProbes.calls.append("probe")
                    if failingProbes.calls.count == 1 { throw URLError(.timedOut) }
                    return .all
                },
                unavailableEpisodes: { _, _ in aired },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in Self.pittUnavailable }
            ),
            requests: requests
        )
        await load(failing, Self.missing(2, aired: 1))
        XCTAssertEqual(failing.gapRead("missing-2"), .failed)
        await failing.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        await load(failing, Self.missing(2, aired: 1))
        XCTAssertEqual(failingProbes.calls.count, 2)
        XCTAssertEqual(failing.gapRead("missing-2"), .loaded)
        XCTAssertEqual(Self.describe(failing.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
    }

    func testPickerRejectsAReplyAndARetryForAnOldProfile() async {
        let first = HTTPRequestIdentity(serverId: "server", serverURL: "https://silo.example", profileId: "a", clientFamily: "ios")
        let second = HTTPRequestIdentity(serverId: "server", serverURL: "https://silo.example", profileId: "b", clientFamily: "ios")
        for interrupted in [false, true] {
            var owner = first
            let calls = ListCalls()
            let store = EpisodeGapsStore(service: EpisodeGapsService(
                support: {
                    if interrupted && owner == first { throw URLError(.timedOut) }
                    return .all
                },
                unavailableEpisodes: { _, _ in [] },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { series, _, _ in
                    calls.calls.append(series)
                    owner = second
                    return Self.pittUnavailable
                }
            ), requestIdentity: { owner })
            await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil)
            owner = second
            await load(store, Self.missing(2))
            XCTAssertEqual(calls.calls, interrupted ? [] : ["series"])
            XCTAssertTrue(store.unavailableSeasons.isEmpty)
        }
    }

    func testReactivatingAfterAnOfflineProbeRestoresBothEpisodesAndThePicker() async {
        let calls = ListCalls()
        var online = false
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: {
                guard online else { throw URLError(.timedOut) }
                return .all
            },
            unavailableEpisodes: { _, _ in [] },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true },
            unavailableSeasons: { series, library, today in
                calls.calls.append("\(series) \(library.map(String.init) ?? "-") \(today)")
                return Self.pittUnavailable
            }
        ))
        async let picker: Void = store.loadUnavailableSeasons(seriesId: "series", libraryId: 7, today: Self.today)
        async let episodes: Void = load(store, Self.missing(2), libraryId: 7)
        _ = await (picker, episodes)
        XCTAssertTrue(calls.calls.isEmpty)
        XCTAssertEqual(store.gapRead("missing-2"), .failed)

        online = true
        await load(store, Self.missing(3), libraryId: 8)
        XCTAssertTrue(calls.calls.isEmpty, "A different library must not restart the old picker")
        await store.retryRequestState(for: "missing-2")
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)
        // The retried picker read runs on its own; the page's next load joins it.
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: 7, today: Self.today)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
        XCTAssertEqual(calls.calls, ["series 7 2026-12-10"])
    }

    /// The page owns its seasons list read: a view that leaves while the
    /// read waits on the capability probe and comes back for the same
    /// series joins that read, which still settles the list once.
    func testAViewThatLeavesAndComesBackJoinsThePagesSeasonsListRead() async {
        let probes = ListCalls()
        let calls = ListCalls()
        let gate = SeasonReadGate()
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: {
                    probes.calls.append("probe")
                    await gate.wait()
                    return .all
                },
                unavailableEpisodes: { _, _ in [] },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { series, _, _ in
                    calls.calls.append(series)
                    return Self.pittUnavailable
                }
            ),
            requests: requests
        )
        let first = Task { await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today) }
        guard await eventually({ !probes.calls.isEmpty }) else { return XCTFail("the first read never probed the server") }
        first.cancel()
        let second = Task { await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today) }
        for _ in 0..<20 { await Task.yield() }
        await gate.open()
        await first.value
        await second.value
        XCTAssertTrue(store.unavailableSeasonsSettled)
        XCTAssertEqual(calls.calls, ["series"])
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "missing-2", "upcoming-3"])
    }

    /// A store read again for another series starts its seasons list over:
    /// the previous series' seasons, settled read and unfolded runs do not
    /// carry over, even while the new list is being read.
    func testAnotherSeriesStartsTheSeasonsListOver() async {
        let calls = ListCalls()
        let gate = SeasonReadGate()
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { _, _ in [] },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { series, _, _ in
                    calls.calls.append(series)
                    if series == "series-b" { await gate.wait() }
                    return (2...4).map { Self.missing($0) }
                }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series-a", libraryId: nil, today: Self.today)
        guard case .run(let run) = store.seasonPicker([Self.have(1)])[1] else { return XCTFail("no run") }
        store.toggleSeasonRun(run.id)
        XCTAssertEqual(store.seasonPicker([Self.have(1)]).count, 6)

        let other = Task { await store.loadUnavailableSeasons(seriesId: "series-b", libraryId: nil, today: Self.today) }
        guard await eventually({ calls.calls.contains("series-b") }) else { return XCTFail("the other series' list was never read") }
        XCTAssertEqual(store.unavailableSeasons, [])
        XCTAssertFalse(store.unavailableSeasonsSettled)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1"])

        await gate.open()
        await other.value
        XCTAssertTrue(store.unavailableSeasonsSettled)
        XCTAssertEqual(Self.describe(store.seasonPicker([Self.have(1)])), ["have-1", "run:2,3,4"])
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

    /// A season inside a folded run shows as its run's entry, selected;
    /// unfolded, as its own pill again (as on Android TV and Roku).
    func testASelectedSeasonInAFoldedRunSelectsTheRunsEntry() async throws {
        let store = seasonsStore(list: { (2...4).map { Self.missing($0) } + [Self.upcoming(5)] })
        await store.loadUnavailableSeasons(seriesId: "series-bobs", libraryId: nil, today: Self.today)
        let folded = store.seasonPicker([Self.have(1)])
        guard case .run(let run) = folded[1] else { return XCTFail("no run") }

        XCTAssertEqual(EpisodeGapRules.selectedEntryId(in: folded, seasonId: "missing-3"), run.id)
        XCTAssertEqual(EpisodeGapRules.selectedEntryId(in: folded, seasonId: "have-1"), "have-1")
        XCTAssertEqual(EpisodeGapRules.selectedEntryId(in: folded, seasonId: "upcoming-5"), "upcoming-5")
        XCTAssertNil(EpisodeGapRules.selectedEntryId(in: folded, seasonId: "gone-9"))
        XCTAssertNil(EpisodeGapRules.selectedEntryId(in: folded, seasonId: nil))

        store.toggleSeasonRun(run.id)
        let unfolded = store.seasonPicker([Self.have(1)])
        XCTAssertEqual(EpisodeGapRules.selectedEntryId(in: unfolded, seasonId: "missing-3"), "missing-3")
    }

    func testLateSeasonEntriesRestoreSelectionButFoldingLeavesThePickerAlone() async throws {
        let library = [Self.have(1), Self.have(4), Self.have(7)]
        let store = seasonsStore(list: { [2, 3, 5, 6].map { Self.missing($0) } })
        func selection() -> SeasonPickerScrollSelection {
            SeasonPickerScrollSelection(seasonId: library.last?.id, entries: store.seasonPicker(library))
        }
        let initial = selection()
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        let loaded = selection()
        XCTAssertNotEqual(initial, loaded)
        guard case .run(let run) = store.seasonPicker(library)[1] else { return XCTFail("missing run") }
        store.toggleSeasonRun(run.id)
        XCTAssertEqual(selection(), loaded)
        store.toggleSeasonRun(run.endId)
        XCTAssertEqual(selection(), loaded)
    }

    #if !os(tvOS)
    func testSwitchingSeasonsDuringAFoldStartsTheNewRailAtItsFirstCard() {
        let stack = "gap-run:s2e1"
        let end = "gap-run-end:" + stack
        let upcoming = (1...12).map { "s3e\($0)" }
        XCTAssertEqual(PhoneEpisodeRailLayout.replacement(
            in: upcoming, visible: stack, current: nil, foldingTo: stack
        ), .replace("s3e1"))
        // An empty loading state has no next card, but it still ends
        // the fold even if the same season returns before the delay ends.
        XCTAssertEqual(PhoneEpisodeRailLayout.replacement(
            in: [], visible: stack, current: nil, foldingTo: stack
        ), .replace(nil))
        // In the same season the end card disappears but the stack
        // remains, so the fold itself still owns the return scroll.
        XCTAssertEqual(PhoneEpisodeRailLayout.replacement(
            in: [stack, "s2e9"], visible: end, current: "s2e9", foldingTo: stack
        ), .keep)
    }
    #endif

    // MARK: Selecting a missing or upcoming season

    private static func episode(_ id: String, season: Int, number: Int, airDate: String) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id, seasonNumber: season, episodeNumber: number, title: nil, overview: nil,
            airDate: airDate, runtime: nil, imdbId: nil, tmdbId: nil, tvdbId: nil,
            stillUrl: nil, stillThumbhash: nil, userData: nil, files: nil
        )
    }

    private func load(_ store: EpisodeGapsStore, _ season: UnavailableSeason, libraryId: Int? = nil) async {
        let season = Season(unavailable: season)
        XCTAssertEqual(season.episodeCount, 0)
        await store.load(EpisodeGapsSeason(
            contentId: season.contentId, poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(), seriesTmdbId: 42,
            libraryId: libraryId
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

    func testRevisitingACachedFilelessSeasonScrollsToItsFirstCard() async {
        let episodes = (1...12).map { Self.episode("s3e\($0)", season: 3, number: $0, airDate: "2099-01-07") }
        let store = seasonsStore(episodes: ["upcoming-3": episodes])
        await store.loadUnavailableSeasons(seriesId: "series-pitt", libraryId: nil, today: Self.today)
        await load(store, Self.upcoming(3))
        let model = ItemDetailViewModel()
        model.seasons = [Self.have(1)]
        let selection = SeriesSeasonSelection()
        let loaded = expectation(description: "selected the cached season")
        var anchor = "s1e9"
        selection.select(Season(unavailable: Self.upcoming(3)), filelessGaps: store, load: { season in
            await model.selectSeason(season)
            loaded.fulfill()
            return model.episodes.first?.contentId
        }) { anchor = $0 }
        await fulfillment(of: [loaded], timeout: 2)

        XCTAssertEqual(anchor, "s3e1")
        XCTAssertEqual(selection.latestSeasonId, "upcoming-3")
        XCTAssertTrue(model.episodes.isEmpty)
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
        await model.selectSeason(Season(unavailable: Self.missing(2)))
        XCTAssertEqual(model.selectedSeason?.contentId, "missing-2")
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertEqual(model.seasons.map(\.contentId), ["have-1"])
        XCTAssertEqual(model.seasons.librarySeasonCount, 1)
    }

    /// Back from a trailer or extra, the page reloads on the season it
    /// showed when the library has it; a missing or upcoming season has no
    /// episodes to read, so the reload starts on the page's default season.
    func testAReloadAfterPlaybackResumesOnlyALibrarySeason() async {
        let model = ItemDetailViewModel()
        let library = SeasonsResponse(seasons: [Self.have(1)])
        await model.loadSeasons(
            seriesId: "series-pitt-reload",
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, _ in EpisodesResponse(episodes: []) }
        )
        XCTAssertEqual(model.reloadSeasonNumber, 1)
        await model.selectSeason(Season(unavailable: Self.missing(2)))
        XCTAssertNil(model.reloadSeasonNumber)
    }

    /// A missing or upcoming season has no files, so it owns no theme: the
    /// page plays the series' theme and looks nothing up for the season.
    func testAFilelessSeasonPlaysTheSeriesTheme() async {
        let model = ItemDetailViewModel()
        let library = SeasonsResponse(seasons: [Self.have(1)])
        await model.loadSeasons(
            seriesId: "series-pitt-theme",
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, _ in EpisodesResponse(episodes: []) }
        )
        XCTAssertEqual(model.themeSeasonContentId, "have-1")
        await model.selectSeason(Season(unavailable: Self.missing(2)))
        XCTAssertNil(model.themeSeasonContentId)
    }

    #if !os(tvOS)
    /// A page opened through Continue Watching records the season it opened
    /// on, so a stranded selection returns there, not to the default one.
    func testAPageOpenedThroughContinueWatchingRecordsItsOpeningSeason() async {
        let seriesId = "series-seasons-continue-watching"
        clearCache(seriesId, seasons: [1, 3])
        defer { clearCache(seriesId, seasons: [1, 3]) }
        let model = ItemDetailViewModel()
        let library = SeasonsResponse(seasons: [Self.have(1), Self.have(3)])
        let loaded = await model.loadContinueWatchingStructure(
            contentId: seriesId, seasonNumber: 3,
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, season in Self.page(season, [1, 2]) }
        )
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(model.openingSeasonNumber, 3)
    }
    #endif

    // MARK: A fileless season's gap read

    /// A missing season's rail loads until its gap read answers, even before
    /// the read starts. A failed read caches nothing and says so; Retry
    /// (the same load) reads again and shows its cards.
    func testAFilelessSeasonLoadsUntilItsGapsAnswerAndAFailedReadCanBeRetried() async {
        let reads = ListCalls()
        let aired = (1...2).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { id, _ in
                    reads.calls.append(id)
                    if reads.calls.count == 1 { throw HTTPError.http(statusCode: 500, body: nil) }
                    return aired
                },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in [Self.missing(2, aired: 2)] }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        XCTAssertEqual(store.gapRead("missing-2"), .loading)

        await load(store, Self.missing(2, aired: 2))
        XCTAssertEqual(store.gapRead("missing-2"), .failed)
        XCTAssertEqual(store.merged([], today: Self.today, selectedSeasonId: "missing-2").items, [])

        // Retry, or selecting the season again, reads it again.
        await load(store, Self.missing(2, aired: 2))
        XCTAssertEqual(reads.calls.count, 2)
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)
        XCTAssertEqual(store.merged([], today: Self.today, selectedSeasonId: "missing-2").items.map(\.contentId), ["s2e1", "s2e2"])
    }

    /// A Retry and a revisit of the season before its read answers share
    /// that read: the server is asked once, and a caller leaving does not
    /// cancel it, so the season shows the one answer.
    func testOverlappingLoadsOfAFilelessSeasonShareOneRead() async {
        let reads = ListCalls()
        let gate = SeasonReadGate()
        let aired = (1...2).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { id, _ in
                    reads.calls.append(id)
                    await gate.wait()
                    return aired
                },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in [Self.missing(2, aired: 2)] }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        let retry = Task { await load(store, Self.missing(2, aired: 2)) }
        guard await eventually({ !reads.calls.isEmpty }) else { return XCTFail("the retry never read the season") }
        let revisit = Task { await load(store, Self.missing(2, aired: 2)) }
        for _ in 0..<20 { await Task.yield() }
        // The viewer leaves the season again before the read answers.
        revisit.cancel()
        await gate.open()
        await retry.value
        await revisit.value
        XCTAssertEqual(reads.calls, ["missing-2"])
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)
        XCTAssertEqual(store.merged([], today: Self.today, selectedSeasonId: "missing-2").items.map(\.contentId), ["s2e1", "s2e2"])
    }

    /// A caller that leaves before the gap read answers still lets the read
    /// cache its answer, but reads no request state for the season it left.
    func testACallerThatLeavesBeforeTheGapReadAnswersReadsNoRequestState() async {
        let stateReads = ListCalls()
        let gate = SeasonReadGate()
        let aired = (1...2).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { _, _ in
                    await gate.wait()
                    return aired
                },
                requestState: { id, _ in
                    stateReads.calls.append(id)
                    throw CancellationError()
                },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in [Self.missing(2, aired: 2)] }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        let left = Task { await load(store, Self.missing(2, aired: 2)) }
        guard await eventually({ await gate.waiterCount > 0 }) else { return XCTFail("the gap read never started") }
        left.cancel()
        await gate.open()
        await left.value
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)
        XCTAssertEqual(stateReads.calls, [])

        // Coming back to the season reads its request state.
        await load(store, Self.missing(2, aired: 2))
        XCTAssertEqual(stateReads.calls, ["missing-2"])
    }

    /// After an offline capability probe, a season whose gaps load reads its
    /// request state, and its load finishes, without waiting for the
    /// picker's retried list.
    func testAPickerRetryDoesNotHoldTheSeasonsRequestState() async {
        let stateReads = ListCalls()
        let listGate = SeasonReadGate()
        var online = false
        var listStarted = false
        let aired = (1...2).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: {
                    guard online else { throw URLError(.timedOut) }
                    return .all
                },
                unavailableEpisodes: { _, _ in aired },
                requestState: { id, _ in
                    stateReads.calls.append(id)
                    throw CancellationError()
                },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in
                    listStarted = true
                    await listGate.wait()
                    return [Self.missing(2, aired: 2)]
                }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        XCTAssertTrue(store.unavailableSeasons.isEmpty)

        online = true
        var loaded = false
        let loading = Task {
            await load(store, Self.missing(2, aired: 2))
            loaded = true
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !listStarted || !loaded, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(loaded, "The season's load waited for the picker's list")
        XCTAssertEqual(stateReads.calls, ["missing-2"])
        XCTAssertTrue(store.unavailableSeasons.isEmpty, "The picker's list is still held")
        await listGate.open()
        await loading.value
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        XCTAssertEqual(store.unavailableSeasons.map(\.contentId), ["missing-2"])
    }

    /// A caller that leaves while the Requests status is still being asked
    /// keeps the gap read's answer but starts no request-state read once
    /// the status answers.
    func testACallerThatLeavesDuringTheRequestsProbeReadsNoRequestState() async {
        let stateReads = ListCalls()
        let gate = SeasonReadGate()
        let aired = (1...2).map { Self.episode("s2e\($0)", season: 2, number: $0, airDate: "2026-01-08") }
        let requests = RequestsFeatureStore(probe: {
            await gate.wait()
            return RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { _, _ in aired },
                requestState: { id, _ in
                    stateReads.calls.append(id)
                    throw CancellationError()
                },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in [Self.missing(2, aired: 2)] }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        let left = Task { await load(store, Self.missing(2, aired: 2)) }
        guard await eventually({ await gate.waiterCount > 0 }) else { return XCTFail("the request capability was never read") }
        left.cancel()
        await gate.open()
        await left.value
        XCTAssertEqual(store.gapRead("missing-2"), .loaded)
        XCTAssertEqual(stateReads.calls, [])
    }

    /// A load that joins a pending gap read with newer artwork keeps it:
    /// the read is shared, the artwork is the latest caller's.
    func testALoadThatJoinsAPendingGapReadKeepsItsNewerArtwork() async {
        let reads = ListCalls()
        let gate = SeasonReadGate()
        let aired = [Self.episode("s2e1", season: 2, number: 1, airDate: "2026-01-08")]
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: true, missingSeasonsRequestable: false)
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .all },
                unavailableEpisodes: { id, _ in
                    reads.calls.append(id)
                    await gate.wait()
                    return aired
                },
                requestState: { _, _ in throw CancellationError() },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true },
                unavailableSeasons: { _, _, _ in [Self.missing(2, aired: 1)] }
            ),
            requests: requests
        )
        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        func season(_ poster: String) -> EpisodeGapsSeason {
            EpisodeGapsSeason(
                contentId: "missing-2", poster: EpisodeGapImage(url: poster), seriesPoster: EpisodeGapImage(),
                seriesTmdbId: 42
            )
        }
        let first = Task { await store.load(season("/a.webp")) }
        guard await eventually({ await gate.waiterCount > 0 }) else { return XCTFail("the first gap read never started") }
        // On the main actor the second load runs without a break from this
        // mark to joining the read, so once the mark shows it has joined.
        let started = ListCalls()
        let second = Task {
            started.calls.append("second")
            await store.load(season("/b.webp"))
        }
        guard await eventually({ !started.calls.isEmpty }) else {
            await gate.open()
            return XCTFail("the second load never started")
        }
        await gate.open()
        await first.value
        await second.value
        XCTAssertEqual(reads.calls, ["missing-2"])
        guard case .gap(let gap) = store.merged([], today: Self.today, selectedSeasonId: "missing-2").entries["s2e1"] else {
            return XCTFail("missing gap card")
        }
        XCTAssertEqual(gap.art, .image(url: "/b.webp", thumbhash: nil))
    }

    // MARK: Selection

    /// Play and the season's actions follow the library's seasons alone: a
    /// selected season the library has none of offers none, whether or not
    /// the unavailable list has answered. Before the library's seasons are
    /// read, no selection counts as one.
    func testASelectionOutsideTheLibrarySeasonsOffersNothingToPlay() {
        let library = [Self.have(1), Self.have(3)]
        XCTAssertTrue(EpisodeGapRules.selectsUnavailableSeason(library: library, selected: Season(unavailable: Self.missing(2))))
        XCTAssertFalse(EpisodeGapRules.selectsUnavailableSeason(library: library, selected: Self.have(3)))
        XCTAssertFalse(EpisodeGapRules.selectsUnavailableSeason(library: [], selected: Season(unavailable: Self.missing(2))))
        XCTAssertFalse(EpisodeGapRules.selectsUnavailableSeason(library: library, selected: nil))
    }

    /// A selection neither list holds (a season that left the library, or a
    /// fileless season the settled list no longer has) returns to the season
    /// the page opened on, or the library's default season. Nothing moves
    /// while the list is still being read, or for a season it lists, even
    /// one inside a folded run.
    func testAStrandedSelectionReturnsToTheSeasonThePageOpenedOn() async {
        let library = [Self.have(1), Self.have(3)]
        let store = seasonsStore(list: { [Self.missing(2), Self.missing(4), Self.missing(5)] })
        let gone = Season(unavailable: Self.missing(7))
        XCTAssertNil(store.strandedSelectionFallback(library: library, selected: gone, opening: 3))

        await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
        XCTAssertEqual(store.strandedSelectionFallback(library: library, selected: gone, opening: 3)?.contentId, "have-3")
        XCTAssertEqual(store.strandedSelectionFallback(library: library, selected: gone, opening: nil)?.contentId, "have-1")
        XCTAssertEqual(store.strandedSelectionFallback(library: library, selected: gone, opening: 9)?.contentId, "have-1")
        XCTAssertNil(store.strandedSelectionFallback(library: library, selected: Season(unavailable: Self.missing(2)), opening: 3))
        XCTAssertNil(store.strandedSelectionFallback(library: library, selected: Season(unavailable: Self.missing(5)), opening: 3))
        XCTAssertNil(store.strandedSelectionFallback(library: library, selected: Self.have(1), opening: 3))
        XCTAssertNil(store.strandedSelectionFallback(library: [], selected: gone, opening: 3))
    }

    /// Another series on the same page model forgets the season the first
    /// one opened on, so its stranded selection never falls back there.
    func testAnotherSeriesForgetsTheSeasonTheLastOneOpenedOn() async throws {
        let first = "series-seasons-opening-a", second = "series-seasons-opening-b"
        clearCache(first, seasons: [1])
        defer {
            clearCache(first, seasons: [1])
            ResponseCache.shared.remove(CacheKey.itemDetail(first))
        }
        let fetched = try JSONDecoder().decode(ItemDetail.self, from: Data(
            #"{"contentId":"\#(first)","type":"series","title":"First"}"#.utf8
        ))
        let library = SeasonsResponse(seasons: [Self.have(1)])
        let model = ItemDetailViewModel()
        await model.loadDetail(
            contentId: first,
            fetchDetail: { _ in fetched },
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, season in Self.page(season, [1]) }
        )
        XCTAssertEqual(model.openingSeasonNumber, 1)

        await model.loadDetail(
            contentId: second,
            fetchDetail: { _ in throw URLError(.timedOut) },
            fetchSeasons: { _ in throw URLError(.timedOut) },
            fetchEpisodes: { _, _ in throw URLError(.timedOut) }
        )
        XCTAssertNil(model.openingSeasonNumber)
    }

    /// A reload that keeps the page's season (trailers arriving, a metadata
    /// edit) leaves a picked missing season selected and reads nothing for it.
    func testAReloadThatKeepsTheSeasonKeepsAMissingSeason() async throws {
        let seriesId = "series-seasons-keep-fileless"
        clearCache(seriesId, seasons: [1, 2])
        defer {
            clearCache(seriesId, seasons: [1, 2])
            ResponseCache.shared.remove(CacheKey.itemDetail(seriesId))
        }
        let fetched = try JSONDecoder().decode(ItemDetail.self, from: Data(
            #"{"contentId":"\#(seriesId)","type":"series","title":"Kept"}"#.utf8
        ))
        let library = SeasonsResponse(seasons: [Self.have(1)])
        let model = ItemDetailViewModel()
        await model.loadDetail(
            contentId: seriesId,
            fetchDetail: { _ in fetched },
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, season in Self.page(season, [1]) }
        )
        await model.selectSeason(Season(unavailable: Self.missing(2)))

        let reads = SeasonReadCount()
        await model.loadDetail(
            contentId: seriesId,
            preserveSeasonSelection: true,
            coalescesMetadataRequests: false,
            fetchDetail: { _ in fetched },
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, season in
                await reads.increment()
                return Self.page(season, [1])
            }
        )

        let readCount = await reads.count
        XCTAssertEqual(readCount, 0)
        XCTAssertEqual(model.selectedSeason?.contentId, "missing-2")
        XCTAssertTrue(model.episodes.isEmpty)
    }

    private nonisolated static func page(_ season: Int, _ numbers: [Int]) -> EpisodesResponse {
        EpisodesResponse(episodes: numbers.map {
            EpisodeListItem(
                contentId: "s\(season)e\($0)", seasonNumber: season, episodeNumber: $0, title: nil, overview: nil,
                airDate: nil, runtime: nil, imdbId: nil, tmdbId: nil, tvdbId: nil,
                stillUrl: nil, stillThumbhash: nil, userData: nil, files: nil
            )
        })
    }

    private func clearCache(_ seriesId: String, seasons: [Int]) {
        ResponseCache.shared.remove(CacheKey.itemSeasons(seriesId))
        for number in seasons {
            ResponseCache.shared.remove(CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: number))
        }
    }

    /// Selecting a season the library has none of reads no episodes. A read
    /// of the season picked before it, failing afterwards, can't roll the
    /// selection back or show an error.
    func testSelectingAMissingSeasonReadsNoEpisodesAndAnOlderReadCannotUndoIt() async {
        let seriesId = "series-seasons-select-fileless"
        clearCache(seriesId, seasons: [1, 2, 3])
        defer { clearCache(seriesId, seasons: [1, 2, 3]) }
        let model = ItemDetailViewModel()
        let library = SeasonsResponse(seasons: [Self.have(1), Self.have(3)])
        await model.loadSeasons(
            seriesId: seriesId,
            fetchSeasons: { _ in library },
            fetchEpisodes: { _, season in Self.page(season, [1, 2]) }
        )
        let gate = SeasonReadGate()
        let started = expectation(description: "season 3 requested")
        let older = Task {
            await model.selectSeason(Self.have(3), fetchEpisodes: { _, _ in
                started.fulfill()
                await gate.wait()
                throw URLError(.timedOut)
            })
        }
        await fulfillment(of: [started], timeout: 2)

        let reads = SeasonReadCount()
        await model.selectSeason(Season(unavailable: Self.missing(2)), fetchEpisodes: { _, season in
            await reads.increment()
            return Self.page(season, [1])
        })
        await gate.open()
        await older.value

        let readCount = await reads.count
        XCTAssertEqual(readCount, 0)
        XCTAssertEqual(model.selectedSeason?.contentId, "missing-2")
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertFalse(model.isLoadingEpisodes)
        XCTAssertNil(model.seriesLoadErrorMessage)
    }

    /// A season that leaves the library while the page is open (its files
    /// removed) drops its episodes, so none of them stays on screen or
    /// comes back from the page memory. The page remembers the season it
    /// opened on.
    func testASeasonThatLeavesTheLibraryDropsItsEpisodes() async {
        let seriesId = "series-seasons-leaves-library"
        clearCache(seriesId, seasons: [1, 2])
        defer { clearCache(seriesId, seasons: [1, 2]) }
        let model = ItemDetailViewModel()
        let both = SeasonsResponse(seasons: [Self.have(1), Self.have(2)])
        let one = SeasonsResponse(seasons: [Self.have(1)])
        await model.loadSeasons(
            seriesId: seriesId,
            fetchSeasons: { _ in both },
            fetchEpisodes: { _, season in Self.page(season, [1, 2]) }
        )
        XCTAssertEqual(model.openingSeasonNumber, 1)
        await model.selectSeason(Self.have(2), fetchEpisodes: { _, season in Self.page(season, [1, 2]) })
        XCTAssertEqual(model.episodes.map(\.contentId), ["s2e1", "s2e2"])
        XCTAssertEqual(model.openingSeasonNumber, 1)

        await model.loadSeasons(
            seriesId: seriesId, autoSelectInitial: false,
            fetchSeasons: { _ in one }
        )
        XCTAssertEqual(model.selectedSeason?.contentId, "have-2")
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertNil(model.episodesBySeason[2])
    }

    /// A selected season the library had none of that gains a file while
    /// the page is open shows its episodes.
    func testASelectedFilelessSeasonThatJoinsTheLibraryShowsItsEpisodes() async {
        let seriesId = "series-seasons-joins-library"
        clearCache(seriesId, seasons: [1, 2])
        defer { clearCache(seriesId, seasons: [1, 2]) }
        let model = ItemDetailViewModel()
        let one = SeasonsResponse(seasons: [Self.have(1)])
        let both = SeasonsResponse(seasons: [Self.have(1), Self.have(2)])
        await model.loadSeasons(seriesId: seriesId, fetchSeasons: { _ in one }, fetchEpisodes: { _, season in Self.page(season, [1]) })
        await model.selectSeason(Season(unavailable: Self.missing(2)))
        XCTAssertTrue(model.episodes.isEmpty)

        await model.loadSeasons(
            seriesId: seriesId, autoSelectInitial: false,
            fetchSeasons: { _ in both }, fetchEpisodes: { _, season in Self.page(season, [1, 2]) }
        )
        XCTAssertEqual(model.selectedSeason?.contentId, "have-2")
        XCTAssertEqual(model.episodes.map(\.contentId), ["s2e1", "s2e2"])
    }

    /// A missing season picked while a refresh of the library's seasons is
    /// under way, which then finds the season's new file, shows its episodes.
    func testAFilelessSeasonPickedDuringARefreshThatGivesItAFileShowsItsEpisodes() async {
        let seriesId = "series-seasons-joins-mid-refresh"
        clearCache(seriesId, seasons: [1, 2])
        defer { clearCache(seriesId, seasons: [1, 2]) }
        let model = ItemDetailViewModel()
        let one = SeasonsResponse(seasons: [Self.have(1)])
        let both = SeasonsResponse(seasons: [Self.have(1), Self.have(2)])
        await model.loadSeasons(seriesId: seriesId, fetchSeasons: { _ in one }, fetchEpisodes: { _, season in Self.page(season, [1]) })

        let gate = SeasonReadGate()
        let started = expectation(description: "seasons requested")
        let refresh = Task {
            await model.loadSeasons(
                seriesId: seriesId, autoSelectInitial: false,
                fetchSeasons: { _ in
                    started.fulfill()
                    await gate.wait()
                    return both
                },
                fetchEpisodes: { _, season in Self.page(season, [1, 2]) }
            )
        }
        await fulfillment(of: [started], timeout: 2)
        await model.selectSeason(Season(unavailable: Self.missing(2)))
        await gate.open()
        await refresh.value

        XCTAssertEqual(model.selectedSeason?.contentId, "have-2")
        XCTAssertEqual(model.episodes.map(\.contentId), ["s2e1", "s2e2"])
    }

    /// A series whose last library season goes away keeps no selection: not
    /// the season that left, and not a missing season picked while the
    /// refresh was under way. Neither would show in a picker or offer play.
    func testLosingTheLastLibrarySeasonClearsTheSelection() async {
        let seriesId = "series-seasons-loses-last"
        clearCache(seriesId, seasons: [1, 2])
        defer { clearCache(seriesId, seasons: [1, 2]) }
        let one = SeasonsResponse(seasons: [Self.have(1)])
        let none = SeasonsResponse(seasons: [])

        let left = ItemDetailViewModel()
        await left.loadSeasons(seriesId: seriesId, fetchSeasons: { _ in one }, fetchEpisodes: { _, season in Self.page(season, [1]) })
        XCTAssertEqual(left.selectedSeason?.contentId, "have-1")
        await left.loadSeasons(seriesId: seriesId, fetchSeasons: { _ in none }, fetchEpisodes: { _, season in Self.page(season, [1]) })
        XCTAssertNil(left.selectedSeason)
        XCTAssertTrue(left.episodes.isEmpty)

        let picked = ItemDetailViewModel()
        await picked.loadSeasons(seriesId: seriesId, fetchSeasons: { _ in one }, fetchEpisodes: { _, season in Self.page(season, [1]) })
        let gate = SeasonReadGate()
        let started = expectation(description: "seasons requested")
        let refresh = Task {
            await picked.loadSeasons(
                seriesId: seriesId,
                fetchSeasons: { _ in
                    started.fulfill()
                    await gate.wait()
                    return none
                },
                fetchEpisodes: { _, season in Self.page(season, [1]) }
            )
        }
        await fulfillment(of: [started], timeout: 2)
        await picked.selectSeason(Season(unavailable: Self.missing(2)))
        await gate.open()
        await refresh.value
        XCTAssertNil(picked.selectedSeason)
        XCTAssertTrue(picked.episodes.isEmpty)
    }

    // MARK: Apple TV rail markers

    private static func rail(_ cards: [(season: Int, number: Int)]) -> [EpisodeListItem] {
        cards.map { Self.episode("s\($0.season)e\($0.number)", season: $0.season, number: $0.number, airDate: "2001-01-01") }
    }

    /// The Simpsons: seasons 1 and 38 in the library, 2–37 missing. Where
    /// the rail crosses from season 1 into season 38 it shows one marker
    /// for the run, which selects the run's pill; a run unfolded in the
    /// season row still gets one marker. Days of our Lives: seasons
    /// missing before the first library season and after the last get
    /// none, a lone missing season between two library seasons gets its
    /// own, and only adjacent library seasons in the rail count.
    func testTheRailMarksMissingSeasonsBetweenTwoLibrarySeasonsOnce() async throws {
        let simpsons = seasonsStore(list: { (2...37).map { Self.missing($0) } })
        await simpsons.loadUnavailableSeasons(seriesId: "series-simpsons", libraryId: nil, today: Self.today)
        let library = [Self.have(1), Self.have(38)]
        let rail = EpisodeGapMerge.plain(Self.rail([(1, 1), (1, 14), (38, 1), (38, 2)]))
        let marked = simpsons.markingSkippedSeasons(rail, library: library)
        let runPill = try XCTUnwrap(simpsons.seasonPicker(library).first { if case .run = $0 { true } else { false } })
        let markerId = SeasonGapMarker.idPrefix + runPill.id
        XCTAssertEqual(marked.items.map(\.contentId), ["s1e1", "s1e14", markerId, "s38e1", "s38e2"])
        XCTAssertEqual(marked.seasonMarkers.count, 1)
        XCTAssertEqual(marked.seasonMarkers[markerId]?.pillId, runPill.id)

        simpsons.toggleSeasonRun(runPill.id)
        XCTAssertEqual(simpsons.markingSkippedSeasons(rail, library: library).items, marked.items)

        let days = seasonsStore(list: { [1, 2, 6, 7, 8, 12, 14].map { Self.missing($0) } })
        await days.loadUnavailableSeasons(seriesId: "series-days", libraryId: nil, today: Self.today)
        let daysLibrary = [Self.have(3), Self.have(5), Self.have(9), Self.have(13)]
        let daysRail = EpisodeGapMerge.plain(Self.rail([(3, 1), (5, 1), (9, 1), (13, 1)]))
        XCTAssertEqual(
            days.markingSkippedSeasons(daysRail, library: daysLibrary).items.map(\.contentId),
            ["s3e1", "s5e1", SeasonGapMarker.idPrefix + "season-run:missing-6", "s9e1",
             SeasonGapMarker.idPrefix + "missing-12", "s13e1"]
        )
        // Season 9 is not in this rail: 5 and 13 are not neighbours here.
        let partial = EpisodeGapMerge.plain(Self.rail([(13, 1)]))
        XCTAssertEqual(days.markingSkippedSeasons(partial, library: daysLibrary).items.map(\.contentId), ["s13e1"])
    }

    /// Without the seasons list (no capability, or its read failed) the
    /// rail is left as it is.
    func testTheRailHasNoMarkerWithoutTheSeasonsList() async {
        let store = seasonsStore(support: .episodesOnly)
        await store.loadUnavailableSeasons(seriesId: "series-simpsons", libraryId: nil, today: Self.today)
        let rail = EpisodeGapMerge.plain(Self.rail([(1, 1), (38, 1)]))
        let marked = store.markingSkippedSeasons(rail, library: [Self.have(1), Self.have(38)])
        XCTAssertEqual(marked.items.map(\.contentId), ["s1e1", "s38e1"])
        XCTAssertTrue(marked.seasonMarkers.isEmpty)
    }

    /// A marker says what its season pill says, to the eye and the screen
    /// reader: "Seasons 2–37" for a run, the season's name for one season.
    func testARailMarkerSaysWhatItsPillSays() {
        let english = Locale(identifier: "en_US")
        let run = SeasonGapMarker(entry: .run(UnavailableSeasonRun(seasons: (2...37).map { Self.missing($0) })))
        XCTAssertEqual(run.title(locale: english), "Seasons 2\u{2013}37")
        XCTAssertTrue(run.accessibilityLabel(locale: english).hasPrefix("Seasons 2 to 37 missing"))
        let single = SeasonGapMarker(entry: .unavailable(Self.missing(12, aired: 20)))
        XCTAssertEqual(single.title(locale: english), "Season 12")
        XCTAssertEqual(single.accessibilityLabel(locale: english), Self.missing(12, aired: 20).accessibilityLabel(locale: english))
        XCTAssertEqual(single.pillId, "missing-12")
    }

    /// Select on a marker moves focus up to its pill, as Android TV does:
    /// a run unfolds and focus lands on its leading Fold pill (which keeps
    /// the run pill's id); a run already unfolded stays open; a single
    /// missing season is selected and its own pill takes focus.
    func testSelectingARailMarkerOpensItsPillAndHandsItFocus() async throws {
        let simpsons = seasonsStore(list: { (2...37).map { Self.missing($0) } })
        await simpsons.loadUnavailableSeasons(seriesId: "series-simpsons", libraryId: nil, today: Self.today)
        let library = [Self.have(1), Self.have(38)]
        let run = try XCTUnwrap(simpsons.markingSkippedSeasons(
            EpisodeGapMerge.plain(Self.rail([(1, 1), (38, 1)])), library: library
        ).seasonMarkers.values.first)

        let opened = simpsons.openSeasonMarker(run)
        XCTAssertEqual(opened, SeasonGapMarker.Opening(focusId: run.pillId, selectsSeason: false))
        XCTAssertEqual(Self.describe(simpsons.seasonPicker(library)).first { $0.hasPrefix("fold:") }, "fold:2")
        XCTAssertEqual(simpsons.seasonPicker(library).first { $0.id == run.pillId }, .fold(UnavailableSeasonRun(seasons: (2...37).map { Self.missing($0) }), atEnd: false))

        XCTAssertEqual(simpsons.openSeasonMarker(run), opened)
        XCTAssertTrue(Self.describe(simpsons.seasonPicker(library)).contains("fold:2"), "an unfolded run stays open")

        let single = SeasonGapMarker(entry: .unavailable(Self.missing(12, aired: 20)))
        XCTAssertEqual(simpsons.openSeasonMarker(single), SeasonGapMarker.Opening(focusId: "missing-12", selectsSeason: true))
    }

    /// A marker shows its first skipped season's poster greyed out, as a
    /// missing card shows its art; when that is missing or fails to load,
    /// the series poster, and without either the plain card. Blank URLs
    /// drop out and a series poster with the season poster's URL is not
    /// tried twice.
    func testARailMarkerShowsItsFirstSkippedSeasonsPoster() async throws {
        let seriesPoster = EpisodeGapImage(url: "https://img/series.jpg", thumbhash: "s")
        func marker(_ seasons: [UnavailableSeason], seriesPoster: EpisodeGapImage) async throws -> SeasonGapMarker {
            let store = seasonsStore(list: { seasons })
            await store.loadUnavailableSeasons(seriesId: "series", libraryId: nil, today: Self.today)
            return try XCTUnwrap(store.markingSkippedSeasons(
                EpisodeGapMerge.plain(Self.rail([(1, 1), (38, 1)])), library: [Self.have(1), Self.have(38)],
                seriesPoster: seriesPoster
            ).seasonMarkers.values.first)
        }
        func posters(_ urls: [String?]) -> [UnavailableSeason] {
            urls.enumerated().map { index, url in
                UnavailableSeason(
                    contentId: "missing-\(index + 2)", seasonNumber: index + 2, posterUrl: url,
                    posterThumbhash: url.map { _ in "t\(index + 2)" }, state: .missing,
                    firstAirDate: "2001-01-01", airedEpisodeCount: 10
                )
            }
        }

        let season2 = EpisodeGapArt.image(url: "https://img/s2.jpg", thumbhash: "t2")
        let series = EpisodeGapArt.image(url: "https://img/series.jpg", thumbhash: "s")
        let run = try await marker(posters(["https://img/s2.jpg", "https://img/s3.jpg"]), seriesPoster: seriesPoster)
        XCTAssertEqual(run.artCandidates, [season2, series])
        let single = try await marker(posters(["https://img/s2.jpg"]), seriesPoster: seriesPoster)
        XCTAssertEqual(single.artCandidates, [season2, series])
        let noSeasonPoster = try await marker(posters([nil, "https://img/s3.jpg"]), seriesPoster: seriesPoster)
        XCTAssertEqual(noSeasonPoster.artCandidates, [series])
        let blankSeasonPoster = try await marker(posters([""]), seriesPoster: seriesPoster)
        XCTAssertEqual(blankSeasonPoster.artCandidates, [series])
        let samePoster = try await marker(
            posters(["https://img/s2.jpg"]), seriesPoster: EpisodeGapImage(url: "https://img/s2.jpg", thumbhash: "s")
        )
        XCTAssertEqual(samePoster.artCandidates, [season2])
        let none = try await marker(posters([nil]), seriesPoster: EpisodeGapImage(url: ""))
        XCTAssertEqual(none.artCandidates, [])
    }

    // MARK: Pills and labels

    /// An upcoming season's pill shows its premiere date; no other entry does.
    func testAnUpcomingSeasonsPillShowsItsPremiereDate() {
        let locale = Locale(identifier: "en_US")
        XCTAssertTrue(Self.upcoming(3).pillDate(locale: locale)?.contains("2099") == true)
        XCTAssertNil(Self.missing(2).pillDate(locale: locale))
        XCTAssertNil(UnavailableSeason(contentId: "u", seasonNumber: 4, state: .upcoming).pillDate(locale: locale))
    }

    /// Season numbers are identifiers: a run of year-numbered seasons keeps
    /// its digits ungrouped in its title and both screen reader labels.
    func testARunOfYearNumberedSeasonsKeepsItsNumbersUngrouped() {
        let run = UnavailableSeasonRun(seasons: (2021...2023).map { Self.missing($0) })
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(run.title(locale: english), "Seasons 2021\u{2013}2023")
        XCTAssertTrue(run.accessibilityLabel(locale: english).hasPrefix("Seasons 2021 to 2023 missing"))
        XCTAssertEqual(run.foldAccessibilityLabel(locale: english), "Fold seasons 2021 to 2023")
    }

    /// A missing or upcoming season is named by its number, as the
    /// library's seasons are, whatever title the catalog gives it.
    func testAnUnavailableSeasonIsNamedByItsNumber() {
        let named = UnavailableSeason(contentId: "m", seasonNumber: 2, title: "Series 2", state: .missing, airedEpisodeCount: 3)
        let english = Locale(identifier: "en")
        XCTAssertEqual(named.name(locale: english), "Season 2")
        XCTAssertEqual(named.name(locale: english), Season(unavailable: named).displayName(locale: english))
    }

    /// Screen reader labels isolate the season's name and date in a
    /// right-to-left language, so a name of the other direction keeps the
    /// label's punctuation in place; left-to-right labels keep their bytes.
    func testScreenReaderLabelsIsolateNamesInRightToLeftLanguages() {
        let named = UnavailableSeason(contentId: "m", seasonNumber: 2, state: .missing, airedEpisodeCount: 3)
        let soon = UnavailableSeason(contentId: "u", seasonNumber: 3, state: .upcoming, firstAirDate: "2099-01-07")
        let arabic = Locale(identifier: "ar")
        XCTAssertTrue(named.accessibilityLabel(locale: arabic).contains("\u{2068}\(named.name(locale: arabic))\u{2069}"))
        XCTAssertTrue(soon.accessibilityLabel(locale: arabic).contains("\u{2068}\(soon.name(locale: arabic))\u{2069}"))
        let english = Locale(identifier: "en")
        XCTAssertFalse(named.accessibilityLabel(locale: english).contains("\u{2068}"))
        XCTAssertTrue(named.accessibilityLabel(locale: english).contains("Season 2"))
    }
}

private actor SeasonReadGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Reads held at the gate, so a test acts once one is waiting.
    var waiterCount: Int { waiters.count }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private actor SeasonReadCount {
    private(set) var count = 0
    func increment() { count += 1 }
}

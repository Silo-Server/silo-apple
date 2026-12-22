import Combine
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
        season: Int = 1,
        number: Int = 1,
        airDate: String? = nil,
        still: String? = nil,
        isEpisodeStill: Bool? = nil
    ) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id, seasonNumber: season, episodeNumber: number, title: nil, overview: nil,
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
                // Dates that do not exist are left out like undated ones.
                Self.episode("impossible", airDate: "2026-02-30"),
                Self.episode("garbled", airDate: "2026-12-1x"),
                Self.episode("trailing", airDate: "2026-12-12x"),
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

    /// The server side of season requests: each season's request-state
    /// answer, and what the store read and posted.
    @MainActor
    private final class RequestServer {
        /// Season content id → request-state body; a missing id answers 404.
        var answers: [String: String]
        var readsFail = false
        /// How long each read takes, in yields: reads that take a while overlap.
        var readYields = 0
        /// Seasons whose reads fail while the others answer.
        var failingSeasons: Set<String> = []
        /// The next read of a season here answers what the server said
        /// when it started, once its gate opens.
        var heldReads: [String: Gate] = [:]
        private(set) var reads: [String] = []
        /// Reads started and not yet answered, and the most at once.
        private(set) var inFlight = 0
        private(set) var mostInFlight = 0
        private(set) var posts: [CreateRequestInput] = []
        /// Who each POST went out for.
        private(set) var postOwners: [CapturedOrdinaryRequestAuth] = []
        /// The profile reads answer for.
        var owner = EpisodeGapGroupingTests.owner("profile-a")
        /// The profile acting now.
        var currentOwner = EpisodeGapGroupingTests.owner("profile-a")
        var checkingOwner: (() async -> Void)?
        /// What a title read answers, or its failure.
        var readTitle: () async throws -> RequestState = { throw CancellationError() }
        /// What a POST does once recorded.
        var create: (CreateRequestInput) async throws -> MediaRequest = { _ in throw CancellationError() }

        init(answers: [String: String]) {
            self.answers = answers
        }

        func read(_ seasonId: String) async throws -> EpisodeGapSeasonRead {
            reads.append(seasonId)
            inFlight += 1
            mostInFlight = max(mostInFlight, inFlight)
            defer { inFlight -= 1 }
            for _ in 0..<readYields { await Task.yield() }
            let owner = owner
            if readsFail || failingSeasons.contains(seasonId) { throw URLError(.timedOut) }
            let body = answers[seasonId]
            if let gate = heldReads.removeValue(forKey: seasonId) { await gate.wait() }
            guard let body else { throw APIv2Error.httpStatus(404) }
            let answer = try HTTPClient.makeJSONDecoder().decode(EpisodeGapSeasonRequest.self, from: Data(body.utf8))
            return EpisodeGapSeasonRead(answer: answer, owner: owner)
        }

        /// Waits until `count` reads of `seasonId` have started.
        func untilRead(_ seasonId: String, count: Int = 1) async {
            await waitFor("\(count) reads of \(seasonId)") {
                reads.filter { $0 == seasonId }.count >= count
            }
        }

        func waitFor(_ event: String, releasing gate: Gate? = nil, until ready: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while !ready() {
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    gate?.open()
                    XCTFail("Did not observe \(event). Reads: \(reads)")
                    return
                }
                await Task.yield()
            }
        }

        /// If an operation joins the held read, release it on timeout before awaiting either task.
        func finishWhileHeld(_ gate: Gate, operation: @escaping @MainActor () async -> Void) async {
            var finished = false
            let task = Task {
                await operation()
                finished = true
            }
            await waitFor("operation to finish while the read is held", releasing: gate) { finished }
            await task.value
        }

        /// Each follow (true, PUT) or unfollow (false, DELETE) and its title.
        private(set) var follows: [(tmdbId: Int, on: Bool, seasonId: String)] = []
        /// Who each follow or unfollow went out for.
        private(set) var followOwners: [CapturedOrdinaryRequestAuth] = []
        /// What a follow or unfollow does once recorded.
        var followAction: (_ on: Bool) async throws -> Void = { _ in }
        /// What a follow (PUT) answers; an unfollow (DELETE) answers nothing.
        var followAnswer = RequestState(
            status: .pending, state: nil, requestable: false, reason: "already_requested", requestId: "request-1",
            following: true, requestedByViewer: false
        )
        /// The title's request state as the request screens last saw it.
        var titleState: RequestState? = RequestState(
            status: .pending, state: nil, requestable: false, reason: "already_requested", requestId: "request-1",
            following: true, requestedByViewer: false
        )

        func setFollowing(
            _ tmdbId: Int, _ on: Bool, _ seasonId: String, for owner: CapturedOrdinaryRequestAuth
        ) async throws -> RequestState? {
            follows.append((tmdbId, on, seasonId))
            followOwners.append(owner)
            try await followAction(on)
            return on ? followAnswer : nil
        }

        func post(_ input: CreateRequestInput, for owner: CapturedOrdinaryRequestAuth) async throws -> MediaRequest {
            posts.append(input)
            postOwners.append(owner)
            return try await create(input)
        }
    }

    /// Holds a read until released.
    @MainActor
    private final class Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    nonisolated static func owner(_ profileId: String) -> CapturedOrdinaryRequestAuth {
        CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(
                serverId: "server", serverURL: "https://silo.example", credentialGenerationID: ownerGeneration
            ),
            credentialOwner: .persistentServer(serverId: "server"),
            accessToken: "access",
            profileId: profileId,
            profileToken: nil
        )
    }

    private nonisolated static let ownerGeneration = UUID()

    private static func requestable(_ number: Int) -> String {
        #"{"state":"requestable","season_number":\#(number),"request":{"media_type":"series","tmdb_id":42,"tvdb_id":7,"title":"Tracker","year":2024,"seasons":[\#(number)]}}"#
    }

    private static func requested(_ number: Int) -> String {
        #"{"state":"requested","season_number":\#(number)}"#
    }

    private static func record(status: String = "pending", tmdbId: Int = 42) throws -> MediaRequest {
        try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(#"""
        {"id":"request-1","media_type":"series","tmdb_id":\#(tmdbId),"title":"Tracker","status":"\#(status)","outcome":"active",
         "targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}
        """#.utf8))
    }

    /// Two seasons of title 42, each with its E2 missing between E1 and E3.
    private static let missingEpisodes: [String: [EpisodeListItem]] = [
        "season-1": [episode("s1e2", season: 1, number: 2, airDate: "2001-01-01")],
        "season-2": [episode("s2e2", season: 2, number: 2, airDate: "2002-01-01")],
    ]

    private static let twoSeasonEpisodes: [EpisodeListItem] = [
        episode("s1e1", season: 1, number: 1), episode("s1e3", season: 1, number: 3),
        episode("s2e1", season: 2, number: 1), episode("s2e3", season: 2, number: 3),
    ]

    private func requestsStore(
        _ server: RequestServer,
        missing: [String: [EpisodeListItem]] = missingEpisodes,
        features: RequestsFeatureStore? = nil,
        requestIdentity: @escaping @MainActor () -> HTTPRequestIdentity? = { nil }
    ) -> EpisodeGapsStore {
        let requests = features ?? RequestsFeatureStore(probe: {
            RequestsFeatureStatus(
                requestsEnabled: true, state: "available", allowed: true, followSupported: true, missingSeasonsRequestable: true
            )
        })
        return EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .episodesOnly },
                unavailableEpisodes: { id, _ in missing[id] ?? [] },
                requestState: { id, _ in try await server.read(id) },
                createRequest: { try await server.post($0, for: $1) },
                isCurrentOwner: {
                    await server.checkingOwner?()
                    return $0.sameCredentialIdentity(as: server.currentOwner)
                },
                setFollowing: { try await server.setFollowing($0, $1, $2, for: $3) },
                titleState: { _ in server.titleState },
                readTitleState: { _ in try await server.readTitle() }
            ),
            requests: requests, requestIdentity: requestIdentity
        )
    }

    private func load(_ store: EpisodeGapsStore, _ seasonIds: String...) async {
        for id in seasonIds {
            await store.load(EpisodeGapsSeason(
                contentId: id, poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(), seriesTmdbId: 42
            ))
        }
    }

    /// The gap card `id` once merged with the real episodes.
    private func gap(_ id: String, in store: EpisodeGapsStore) throws -> EpisodeGap {
        guard case .gap(let gap) = store.merged(Self.twoSeasonEpisodes).entries[id] else {
            XCTFail("\(id) is not a gap card")
            throw CancellationError()
        }
        return gap
    }

    /// A Series page opened before the requests probe answers (the app's
    /// first screen after launch) still offers the missing season.
    func testAMissingCardOffersItsSeasonWhenThePageOpensBeforeTheRequestsProbeAnswers() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        XCTAssertEqual(gap.kind, .missing)
        XCTAssertEqual(store.requestState(for: gap), .requestable)
        XCTAssertEqual(server.reads, ["season-1"])
    }

    func testMidnightMakesTheFirstMissingEpisodeRequestableWithoutReopening() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server, missing: [
            "season-1": [Self.episode("s1e2", number: 2, airDate: "2026-03-08")]
        ])
        let airing = try XCTUnwrap(EpisodeGapRules.airDate("2026-03-08"))
        let nextDay = try XCTUnwrap(EpisodeGapRules.airDate("2026-03-09"))
        await store.refreshDay(at: airing)
        await load(store, "season-1")
        XCTAssertEqual(try gap("s1e2", in: store).kind, .upcoming)
        XCTAssertTrue(server.reads.isEmpty)

        await store.refreshDay(at: nextDay)
        let missing = try gap("s1e2", in: store)
        XCTAssertEqual(missing.kind, .missing)
        XCTAssertEqual(store.requestState(for: missing), .requestable)
        XCTAssertEqual(server.reads, ["season-1"])
    }

    func testRequestsEnabledAfterTheForegroundRetryReachEveryLoadedSeasonOnce() async throws {
        var enabled = false
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: enabled ? "available" : "disabled",
                                  allowed: true, missingSeasonsRequestable: enabled)
        })
        await features.refresh()
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requested(2)])
        let store = requestsStore(server, features: features)
        await load(store, "season-1", "season-2")
        await store.retryRequestState(for: "season-1")
        XCTAssertTrue(server.reads.isEmpty)

        enabled = true
        await features.refresh()
        async let retry: Void = store.retryRequestState(for: "season-1")
        await store.retryDeferredRequests()
        await retry
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .requestable)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .requested)
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-2"])
    }

    func testDeferredTitleRefreshIncludesAnsweredSeasonsOnlyUntilTheyAreReadAgain() async throws {
        var enabled = true
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: enabled ? "available" : "disabled",
                                  allowed: true, followSupported: true, missingSeasonsRequestable: enabled)
        })
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let store = requestsStore(server, features: features)
        await load(store, "season-1", "season-2")
        enabled = false
        await features.refresh()
        await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer))
        XCTAssertEqual(server.reads.count, 2)

        server.answers["season-2"] = Self.withdrawn(2)
        enabled = true
        await features.refresh()
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .none)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(server.reads.count, 3)
        server.failingSeasons = ["season-2"]
        await store.retryDeferredRequests()
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-1", "season-2", "season-2"])
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .none)
        server.failingSeasons = []
        server.answers["season-2"] = Self.requestedBy(viewer: false, 2)
        await store.retryDeferredRequests(including: "season-1")
        await store.retryDeferredRequests(including: "season-1")
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-1", "season-2", "season-2", "season-2"])
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifyMe)
    }

    func testDeferredSeasonRecoveryReadsFourAtATimeWithoutRepeatingTheQueue() async {
        await checkQueuedSeasonTap(disableRequests: false)
    }

    func testQueuedSeasonTapWaitsForRequestAccessToReturn() async {
        await checkQueuedSeasonTap(disableRequests: true)
    }

    private func checkQueuedSeasonTap(disableRequests: Bool) async {
        var enabled = false
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: enabled ? "available" : "disabled",
                                  allowed: true, missingSeasonsRequestable: enabled)
        })
        await features.refresh()
        let ids = (1...7).map { "season-\($0)" }
        let server = RequestServer(answers: [:])
        var missing: [String: [EpisodeListItem]] = [:]
        for (index, id) in ids.enumerated() {
            missing[id] = [Self.episode("s\(index + 1)e2", season: index + 1, number: 2, airDate: "2001-01-01")]
            server.answers[id] = Self.requestable(index + 1)
        }
        let store = requestsStore(server, missing: missing, features: features)
        for id in ids { await load(store, id) }
        enabled = true
        await features.refresh()
        let hold = Gate()
        for id in ids.prefix(4) { server.heldReads[id] = hold }
        let recovery = Task { await store.retryDeferredRequests() }
        await server.waitFor("four simultaneous season reads", releasing: hold) { server.inFlight >= 4 }
        var secondFinished = false
        let second = Task {
            await store.retryDeferredRequests()
            secondFinished = true
        }
        await server.waitFor("second recovery to finish", releasing: hold) { secondFinished }
        let tap = Task { await store.retryRequestState(for: "season-5") }
        await server.waitFor("tap to queue behind recovery", releasing: hold) { store.hasQueuedSeasonReads }
        if disableRequests {
            enabled = false
            await features.refresh()
        }
        recovery.cancel()
        hold.open()
        await second.value
        await recovery.value
        await tap.value
        XCTAssertEqual(server.reads.sorted(), Array(ids.prefix(disableRequests ? 4 : 5)))
        if disableRequests {
            enabled = true
            await features.refresh()
        }
        await store.retryDeferredRequests()
        XCTAssertEqual(server.mostInFlight, 4)
        XCTAssertEqual(server.reads.sorted(), ids)
    }

    func testAProbeThatOutlivesItsProfileCannotQueueDeferredRequests() async {
        var profile = "a"
        var started = false
        let finish = Gate()
        let features = RequestsFeatureStore(probe: {
            started = true
            await finish.wait()
            return RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true,
                                         missingSeasonsRequestable: true)
        })
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server, features: features, requestIdentity: {
            HTTPRequestIdentity(serverId: "server", serverURL: "https://silo.example", profileId: profile, clientFamily: "ios")
        })
        let loading = Task { await load(store, "season-1") }
        await server.waitFor("capability probe", releasing: finish) { started }
        profile = "b"
        features.reset()
        finish.open()
        await loading.value

        profile = "a"
        await features.refresh()
        await store.retryDeferredRequests()
        XCTAssertTrue(server.reads.isEmpty)
    }

    func testDeferredSeasonRequestsStayWithTheOriginalProfile() async throws {
        var enabled = false
        var profile = "a"
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: enabled ? "available" : "disabled",
                                  allowed: true, missingSeasonsRequestable: enabled)
        })
        await features.refresh()
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server, features: features, requestIdentity: {
            HTTPRequestIdentity(serverId: "server", serverURL: "https://silo.example", profileId: profile, clientFamily: "ios")
        })
        await load(store, "season-1")
        profile = "b"
        enabled = true
        await features.refresh()
        await store.retryDeferredRequests()
        XCTAssertTrue(server.reads.isEmpty)
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .none)
    }

    /// Request posts exactly the body the server offered, then reads the
    /// season again and shows what the server says now.
    func testARequestPostsTheOfferedBodyAndReadsTheSeasonAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in
            server.answers["season-1"] = Self.requested(1)
            return try Self.record()
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.request(gap)

        let offered = try HTTPClient.makeJSONDecoder().decode(
            EpisodeGapSeasonRequest.self, from: Data(Self.requestable(1).utf8)
        ).request
        XCTAssertNotNil(offered)
        XCTAssertEqual(server.posts, [offered!])
        XCTAssertEqual(server.reads, ["season-1", "season-1"])
        XCTAssertEqual(store.requestState(for: gap), .requested)
        XCTAssertNil(store.requestError)
    }

    /// A read that fails, a season the viewer cannot open (404), an answer
    /// without a body and an unknown state all offer nothing.
    func testAnUnreadableOrUnknownRequestStateOffersNothing() async throws {
        for answers in [
            [:],
            ["season-1": #"{"state":"requestable","season_number":1}"#],
            ["season-1": #"{"state":"later","season_number":1}"#],
        ] {
            let store = requestsStore(RequestServer(answers: answers))
            await load(store, "season-1")
            XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .none, "\(answers)")
        }
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.readsFail = true
        let store = requestsStore(server)
        await load(store, "season-1")
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .none)
    }

    /// A season with only upcoming episodes has no card that could request
    /// it, so its request state is never read.
    func testASeasonWithoutAMissingCardIsNotRead() async {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server, missing: [
            "season-1": [Self.episode("s1e2", season: 1, number: 2, airDate: "2999-01-01")],
        ])
        await load(store, "season-1")
        XCTAssertEqual(server.reads, [])
    }

    /// A season whose last missing episode got a file since is no longer
    /// read: the list now holds that episode, so the season has no missing
    /// card left.
    func testASeasonWhoseMissingEpisodeGotAFileIsNotReadAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-2"])
        var episodes = Self.twoSeasonEpisodes
        episodes[0].episodeNumberEnd = 2
        episodes[0].spannedEpisodes = [SpannedEpisode(contentId: "s1e2", episodeNumber: 2, title: nil, overview: nil)]
        store.listEpisodes(episodes)
        XCTAssertNil(store.merged(episodes).entries["s1e2"])
        await store.reloadRequestStates()
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-2", "season-2"])
    }

    /// A season the viewer left keeps the episodes it listed: after its
    /// last missing episode got a file, it is not read again on a later
    /// refresh while another season is on screen.
    func testASeasonTheViewerLeftKeepsItsListedEpisodes() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        store.listEpisodes([
            Self.episode("s1e1", season: 1, number: 1), Self.episode("s1e2", season: 1, number: 2),
            Self.episode("s1e3", season: 1, number: 3),
        ])
        store.listEpisodes([Self.episode("s2e1", season: 2, number: 1), Self.episode("s2e3", season: 2, number: 3)])
        await store.reloadRequestStates()
        XCTAssertEqual(server.reads.filter { $0 == "season-1" }.count, 1)
        XCTAssertEqual(server.reads.filter { $0 == "season-2" }.count, 2)
    }

    /// While one season's request is sending, every Request chip of the
    /// title waits: the server allows one active request per title.
    func testWhileARequestSendsEveryChipOfTheTitleWaits() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        var duringSend: [EpisodeGapRequestState] = []
        server.create = { _ in
            duringSend = [store.requestState(for: first), store.requestState(for: second)]
            server.answers["season-1"] = Self.requested(1)
            server.answers["season-2"] = #"{"state":"none","season_number":2}"#
            return try Self.record()
        }
        await store.request(first)
        XCTAssertEqual(duringSend, [.pending, .pending])
        XCTAssertEqual(store.requestState(for: first), .requested)
        XCTAssertEqual(store.requestState(for: second), .none)
    }

    /// Pressing Request twice while the first is still sending sends one
    /// request.
    func testRequestingTwiceQuicklySendsOneRequest() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let sending = Gate()
        server.create = { _ in
            if server.posts.count == 1 { await sending.wait() }
            throw CancellationError()
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        async let first: Void = store.request(gap)
        await server.waitFor("first request", releasing: sending) { !server.posts.isEmpty }
        await store.request(gap)
        sending.open()
        await first
        XCTAssertEqual(server.posts.count, 1)
    }

    /// A request whose answer was lost stays held while the read that would
    /// settle it fails too, so it is never sent twice. A later read that
    /// answers releases it.
    func testAnUnconfirmedRequestStaysHeldUntilAReadAnswers() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in
            server.readsFail = true
            throw CancellationError()
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.request(gap)
        XCTAssertEqual(store.requestState(for: gap), .pending)
        XCTAssertEqual(store.requestError, RequestErrorCopy.unconfirmedSubmitMessage)

        server.readsFail = false
        server.answers["season-1"] = Self.requested(1)
        await store.reloadRequestStates()
        XCTAssertEqual(store.requestState(for: gap), .requested)
        XCTAssertNil(store.requestError)
    }

    func testConflictWarningClearsWhenThatSeasonIsConfirmedRequested() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requested(2)])
        server.create = { _ in
            server.failingSeasons = ["season-1"]
            throw APIv2Error.httpStatus(409)
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let card = try gap("s1e2", in: store)
        await store.request(card)
        XCTAssertNotNil(store.requestError)
        server.failingSeasons = []
        server.answers["season-1"] = Self.requested(1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .requested)
        XCTAssertNil(store.requestError)
    }

    /// After the profile changed under a request, a read answers for the
    /// new profile and says nothing about it: the hold stays and nothing is
    /// read.
    func testARequestCutOffByAProfileChangeStaysHeldWithoutAnotherRead() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in throw APIv2RequestsError.outcomeUnknownOwnerChanged }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.request(gap)
        await store.reloadRequestStates()
        XCTAssertEqual(server.reads, ["season-1"])
        XCTAssertEqual(store.requestState(for: gap), .pending)
    }

    /// A request made or cancelled elsewhere (My Requests, the request
    /// page) is picked up by reading the loaded seasons again.
    func testARequestChangedElsewhereIsReadAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requested(1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        XCTAssertEqual(store.requestState(for: gap), .requested)
        server.answers["season-1"] = Self.requestable(1)
        await store.reloadRequestStates()
        XCTAssertEqual(store.requestState(for: gap), .requestable)
    }

    /// A request changed elsewhere whose re-read fails leaves the season
    /// with neither its old Requested, Notify me or Request, and not
    /// Requesting… either: nobody on this page is requesting. Coming back
    /// to the season reads it again.
    func testASeasonWhoseReadFailedAfterARequestChangedElsewhereIsReadAgainOnReturn() async throws {
        for answer in [Self.requested(1), Self.requestedBy(viewer: false, 1), Self.requestable(1)] {
            let server = RequestServer(answers: ["season-1": answer])
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            XCTAssertNotEqual(store.requestState(for: gap), .none, answer)

            server.readsFail = true
            await store.reloadRequestStates()
            XCTAssertEqual(store.requestState(for: gap), .none, answer)

            server.readsFail = false
            server.answers["season-1"] = Self.requestable(1)
            await store.retryRequestState(for: "season-1")
            XCTAssertEqual(server.reads.count, 3, answer)
            XCTAssertEqual(store.requestState(for: gap), .requestable, answer)
        }
    }

    /// After a request, the requested card's season is read first, then the
    /// other loaded seasons, at most four at a time.
    func testAfterARequestTheCurrentSeasonIsReadFirstAndTheRestFourAtATime() async throws {
        let ids = (1...7).map { "season-\($0)" }
        var missing: [String: [EpisodeListItem]] = [:]
        var answers: [String: String] = [:]
        for (index, id) in ids.enumerated() {
            missing[id] = [Self.episode("s\(index + 1)e2", season: index + 1, number: 2, airDate: "2001-01-01")]
            answers[id] = Self.requestable(index + 1)
        }
        let server = RequestServer(answers: answers)
        server.create = { _ in try Self.record() }
        let store = requestsStore(server, missing: missing)
        for id in ids { await load(store, id) }
        let opened = server.reads.count
        server.readYields = 20
        await store.request(try gap("s2e2", in: store))
        XCTAssertEqual(server.reads.count, opened + ids.count)
        XCTAssertEqual(server.reads[opened], "season-2")
        XCTAssertLessThanOrEqual(server.mostInFlight, 4)
    }

    func testDirectionalFocusEndsFoldRestorationBeforeTheStackSettles() {
        XCTAssertTrue(EpisodeGapFoldFocus.viewerMoved(hasHeading: true, fromRail: true, toRail: true))
        XCTAssertTrue(EpisodeGapFoldFocus.viewerMoved(hasHeading: true, fromRail: true, toRail: false))
        XCTAssertFalse(EpisodeGapFoldFocus.viewerMoved(hasHeading: false, fromRail: true, toRail: true))
        XCTAssertFalse(EpisodeGapFoldFocus.viewerMoved(hasHeading: true, fromRail: false, toRail: false))
    }

    /// After a fold from a run's end card, Apple TV moves focus back to the
    /// run's stack for a moment. A focus write the engine drops (back to
    /// nothing or a neighbour, before focus held on the stack from one check
    /// to the next) or its move off the removed end card keeps it trying;
    /// the viewer moving on from a card still in the rail, or from the stack
    /// once focus held there, ends it.
    func testTheFoldFocusRetryEndsOnlyWhenTheViewerMovesOn() {
        let rail: Set<String> = ["e1", "stack", "e9"]
        func ends(_ old: String?, _ new: String?, checks: Int = 0) -> Bool {
            EpisodeGapFoldFocus.ends(
                from: old, to: new, target: "stack", checksOnTarget: checks, isInRail: rail.contains
            )
        }
        XCTAssertFalse(ends("end", "stack"), "focus reached the stack")
        XCTAssertFalse(ends(nil, "stack"), "focus reached the stack")
        XCTAssertFalse(ends("stack", nil), "a dropped write reverts to nothing")
        XCTAssertFalse(ends("stack", "e9"), "a dropped write reverts to a neighbour")
        // One check is not a hold: the engine drops some writes after
        // reporting them.
        XCTAssertFalse(ends("stack", nil, checks: 1), "a reported write dropped to nothing")
        XCTAssertFalse(ends("stack", "e9", checks: 1), "a reported write dropped to a neighbour")
        XCTAssertFalse(ends("end", "e9"), "the engine moves off the removed end card")
        XCTAssertFalse(ends("end", nil), "the engine clears focus off the removed end card")
        XCTAssertTrue(ends("e9", "e1"), "the viewer moved to another card")
        XCTAssertTrue(ends("e9", nil), "the viewer left the rail")
        XCTAssertTrue(ends("stack", "e9", checks: 2), "the viewer moved on from the stack")
        XCTAssertTrue(ends("stack", nil, checks: 2), "the viewer left the rail from the stack")
        XCTAssertFalse(ends("e9", "stack", checks: 2), "focus came back to the stack")
        XCTAssertFalse(EpisodeGapFoldFocus.isHeld(checksOnTarget: 1))
        XCTAssertTrue(EpisodeGapFoldFocus.isHeld(checksOnTarget: 2))
    }

    /// A series whose TMDB id carries a slug ("4242-synthetic") is matched
    /// by its leading digits, as the server stores it on requests.
    func testASluggedTmdbIdIsReadByItsLeadingDigits() {
        XCTAssertEqual(EpisodeGapsSeason.tmdbId("4242-synthetic"), 4242)
        XCTAssertEqual(EpisodeGapsSeason.tmdbId(" 4242 "), 4242)
        XCTAssertEqual(EpisodeGapsSeason.tmdbId("4242"), 4242)
        XCTAssertNil(EpisodeGapsSeason.tmdbId("12ab"))
        XCTAssertNil(EpisodeGapsSeason.tmdbId("synthetic"))
        XCTAssertNil(EpisodeGapsSeason.tmdbId(nil))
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
            support: { .unavailable },
            unavailableEpisodes: { _, _ in listCalls += 1; return [Self.episode("e2", number: 2, airDate: "2001-01-01")] },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true }
        ))
        await store.load(season())
        XCTAssertEqual(listCalls, 0)
        XCTAssertEqual(store.merged(realEpisodes).items.map(\.contentId), ["e1", "e3"])
    }

    /// A probe cut short (the season changed while it ran) or lost to the
    /// network is asked again when the same season becomes active.
    func testACapabilityProbeThatDidNotAnswerIsAskedAgain() async {
        var probes = 0
        var listCalls = 0
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: {
                probes += 1
                if probes == 1 { throw CancellationError() }
                return .episodesOnly
            },
            unavailableEpisodes: { _, _ in
                listCalls += 1
                if listCalls == 1 { throw URLError(.timedOut) }
                return []
            },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true }
        ))
        await store.load(season())
        XCTAssertEqual(listCalls, 0)
        await store.retryRequestState(for: season().contentId)
        await store.retryRequestState(for: season().contentId)
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(listCalls, 2)
    }

    /// The season list is read once, but its cards follow the artwork the
    /// page passes now: a season poster that arrives with a later season
    /// read replaces the series fallback without reading the list again.
    func testALaterSeasonPosterReplacesTheFallbackWithoutReadingTheListAgain() async {
        var listCalls = 0
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: { .episodesOnly },
            unavailableEpisodes: { _, _ in listCalls += 1; return [Self.episode("e2", number: 2, airDate: "2001-01-01")] },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true }
        ))
        func art() -> EpisodeGapArt? {
            guard case .gap(let gap) = store.merged(realEpisodes).entries["e2"] else { return nil }
            return gap.art
        }
        let series = EpisodeGapImage(url: "/series.webp")
        await store.load(EpisodeGapsSeason(
            contentId: "season-1", poster: EpisodeGapImage(), seriesPoster: series, seriesTmdbId: nil
        ))
        XCTAssertEqual(art(), .image(url: "/series.webp", thumbhash: nil))
        await store.load(EpisodeGapsSeason(
            contentId: "season-1", poster: EpisodeGapImage(url: "/season.webp", thumbhash: "s"), seriesPoster: series,
            seriesTmdbId: nil
        ))
        XCTAssertEqual(art(), .image(url: "/season.webp", thumbhash: "s"))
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
            support: { .episodesOnly },
            unavailableEpisodes: { _, _ in throw HTTPError.http(statusCode: 500, body: nil) },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true }
        ))
        await store.load(season())
        XCTAssertEqual(store.merged(realEpisodes).items.map(\.contentId), ["e1", "e3"])
    }

    func testFailedRequestWaitsForSiblingReadBeforeOfferingAnotherCreate() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        server.create = { _ in throw HTTPError.http(statusCode: 503, body: nil) }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let held = Gate()
        server.heldReads["season-2"] = held
        let send = Task { await store.request(first) }
        await server.waitFor("sibling read", releasing: held) { server.reads.filter { $0 == "season-2" }.count == 2 }
        XCTAssertEqual(store.requestState(for: first), .pending)
        held.open()
        await send.value
        XCTAssertEqual(store.requestState(for: first), .requestable)
    }

    /// A request that failed on the server's side (5xx) or met a request
    /// made meanwhile (409) says why, and the read that follows decides
    /// whether the card can be requested again.
    func testAFailedRequestSaysWhyAndTheReadDecides() async throws {
        for status in [503, 409, 401, 403, 408, 429] {
            let server = RequestServer(answers: ["season-1": Self.requestable(1)])
            server.create = { _ in throw HTTPError.http(statusCode: status, body: nil) }
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            await store.request(gap)
            XCTAssertNotNil(store.requestError, "\(status)")
            XCTAssertEqual(store.requestState(for: gap), .requestable, "\(status)")
        }
    }

    func testReturningAfterAForbiddenRequestRechecksTheSuppressedOffer() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let card = try gap("s1e2", in: store)
        server.create = { _ in
            server.answers["season-1"] = Self.withdrawn(1)
            server.answers["season-2"] = Self.withdrawn(2)
            throw APIv2Error.httpStatus(403)
        }
        await store.request(card)
        XCTAssertEqual(store.requestState(for: card), .none)
        server.answers["season-1"] = Self.requestable(1)
        server.answers["season-2"] = Self.requestable(2)
        await store.resume(including: "season-1")
        XCTAssertEqual(store.requestState(for: card), .requestable)
        await store.retryRequestState(for: "season-2")
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .requestable)
    }

    /// The request state reads no TMDB data, so it can offer a season TMDB
    /// does not list, which the server then refuses (4xx). The page stops
    /// offering that season, though the read still says requestable.
    func testASeasonTheServerRefusedIsNotOfferedAgain() async throws {
        for status in [400, 422] {
            let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
            server.create = { _ in throw HTTPError.http(statusCode: status, body: nil) }
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let refused = try gap("s1e2", in: store)
            await store.request(refused)
            XCTAssertNotNil(store.requestError, "\(status)")
            XCTAssertEqual(store.requestState(for: refused), .none, "\(status)")
            XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .requestable, "\(status)")
            await store.reloadRequestStates()
            XCTAssertEqual(store.requestState(for: refused), .none, "\(status)")
        }
    }

    // MARK: Request-state freshness

    /// A season read that started before a request answers what the server
    /// said then. It lands after the request's own reads and must not bring
    /// back an offer: the post-request answer stands, whether the request
    /// succeeded or its answer was lost.
    func testAReadStartedBeforeARequestIsNotApplied() async throws {
        for outcome in ["created", "lost"] {
            let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let slowRead = Gate()
            server.heldReads["season-2"] = slowRead
            let opening = Task { await load(store, "season-2") }
            await server.untilRead("season-2")
            server.create = { _ in
                server.answers["season-1"] = Self.requested(1)
                server.answers["season-2"] = #"{"state":"none","season_number":2}"#
                if outcome == "lost" { throw CancellationError() }
                return try Self.record()
            }
            let first = try gap("s1e2", in: store)
            await server.finishWhileHeld(slowRead) { await store.request(first) }
            let second = try gap("s2e2", in: store)
            XCTAssertEqual(store.requestState(for: second), .none, outcome)

            slowRead.open()
            await opening.value
            XCTAssertEqual(store.requestState(for: first), .requested, outcome)
            XCTAssertEqual(store.requestState(for: second), .none, outcome)
            XCTAssertEqual(server.posts.count, 1, outcome)
        }
    }

    /// After a request, a season whose own read failed keeps no offer from
    /// before it, even once another season's answer releases the title.
    func testASeasonWhoseReadFailedAfterARequestOffersNothingUntilItAnswers() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1), "season-2": Self.requestable(2)])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        server.create = { _ in
            server.failingSeasons = ["season-1"]
            return try Self.record()
        }
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        await store.request(first)
        XCTAssertEqual(store.requestState(for: second), .requestable)
        XCTAssertEqual(store.requestState(for: first), .none)
        XCTAssertEqual(server.posts.count, 1)

        server.failingSeasons = []
        server.answers["season-1"] = Self.requested(1)
        await store.reloadRequestStates()
        XCTAssertEqual(store.requestState(for: first), .requested)
    }

    /// A request the server failed (5xx) holds the title until the read
    /// that follows answers; there is no moment between the failure and
    /// that read when the card offers Request again.
    func testAFailedRequestHoldsTheTitleUntilItsReadAnswers() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let reread = Gate()
        server.create = { _ in
            server.heldReads["season-1"] = reread
            throw HTTPError.http(statusCode: 503, body: nil)
        }
        let gap = try gap("s1e2", in: store)
        let requesting = Task { await store.request(gap) }
        await server.untilRead("season-1", count: 2)
        XCTAssertEqual(store.requestState(for: gap), .pending)
        reread.open()
        await requesting.value
        XCTAssertEqual(store.requestState(for: gap), .requestable)
        XCTAssertNotNil(store.requestError)
    }

    /// A season whose read failed after a request is read again when the
    /// viewer comes back to it (its card takes focus, its tab is tapped, the
    /// page or app reappears). Asking twice while that read runs shares it,
    /// and a season that answered is not read again.
    func testASeasonWhoseReadFailedIsReadAgainWhenTheViewerComesBack() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        server.create = { _ in
            server.readsFail = true
            return try Self.record()
        }
        let gap = try gap("s1e2", in: store)
        await store.request(gap)
        XCTAssertEqual(store.requestState(for: gap), .pending)

        server.readsFail = false
        server.answers["season-1"] = Self.requested(1)
        let retry = Gate()
        server.heldReads["season-1"] = retry
        let first = Task { await store.retryRequestState(for: "season-1") }
        let second = Task { await store.retryRequestState(for: "season-1") }
        await server.untilRead("season-1", count: 3)
        for _ in 0..<5 { await Task.yield() }
        retry.open()
        await first.value
        await second.value
        XCTAssertEqual(server.reads.count, 3)
        XCTAssertEqual(store.requestState(for: gap), .requested)

        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(server.reads.count, 3)
    }

    // MARK: Owner

    /// The request goes out for the profile whose read offered it, not for
    /// whoever acts when it is sent.
    func testARequestGoesOutForTheProfileWhoseReadOfferedIt() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in try Self.record() }
        let store = requestsStore(server)
        await load(store, "season-1")
        server.owner = Self.owner("profile-b")
        await store.request(try gap("s1e2", in: store))
        XCTAssertEqual(server.postOwners.map(\.profileId), ["profile-a"])
    }

    /// A request that went through after the profile changed is not applied
    /// to this page: it stays held, and nothing is read for the new profile.
    func testARequestAnsweredAfterTheProfileChangedIsNotApplied() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in
            server.currentOwner = Self.owner("profile-b")
            server.answers["season-1"] = Self.requested(1)
            return try Self.record()
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.request(gap)
        XCTAssertEqual(server.reads, ["season-1"])
        XCTAssertEqual(store.requestState(for: gap), .pending)
    }

    func testAFailedCreateNeverReconcilesUnderANewProfile() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in
            server.currentOwner = Self.owner("profile-b")
            server.owner = server.currentOwner
            throw APIv2Error.httpStatus(409)
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.request(gap)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(server.reads, ["season-1"])
        XCTAssertEqual(store.requestState(for: gap), .pending)
    }

    // MARK: Unfolding

    /// On Apple TV's continuous rail, focus moving into the next season
    /// loads it; a run the viewer unfolded in the season before stays
    /// unfolded. Picking a season (or the phone's season change) folds it.
    func testAnUnfoldedRunStaysOpenWhenAnotherSeasonLoads() async throws {
        let server = RequestServer(answers: [:])
        let store = requestsStore(server, missing: [
            "season-1": (2...5).map { Self.episode("s1e\($0)", season: 1, number: $0, airDate: "2001-01-01") },
            "season-2": [Self.episode("s2e2", season: 2, number: 2, airDate: "2002-01-01")],
        ])
        let episodes = [
            Self.episode("s1e1", season: 1, number: 1), Self.episode("s1e6", season: 1, number: 6),
            Self.episode("s2e1", season: 2, number: 1), Self.episode("s2e3", season: 2, number: 3),
        ]
        await load(store, "season-1")
        let stackId = try XCTUnwrap(store.merged(episodes).entries.first { _, entry in
            if case .stack = entry { return true }
            return false
        }?.key)
        store.toggleRun(stackId, from: stackId)
        await load(store, "season-2")
        guard case .fold = store.merged(episodes).entries[stackId] else {
            return XCTFail("the run folded when season 2 loaded")
        }
        store.resetUnfoldedRuns()
        guard case .stack = store.merged(episodes).entries[stackId] else {
            return XCTFail("the run stayed open after a reset")
        }

        // A double tap on the end Fold card folds once and stays folded.
        store.toggleRun(stackId, from: stackId)
        store.foldRun(stackId)
        store.foldRun(stackId)
        guard case .stack = store.merged(episodes).entries[stackId] else {
            return XCTFail("folding twice opened the run again")
        }
    }

    /// The page's own request comes back through the requests event bus.
    /// Its seasons were just read again, so the echo is ignored; a later
    /// change to the same request (approved elsewhere) is not.
    func testTheEchoOfThisPagesOwnRequestIsNotReadAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in try Self.record() }
        let store = requestsStore(server)
        await load(store, "season-1")
        await store.request(try gap("s1e2", in: store))
        XCTAssertFalse(store.concerns(try Self.record()))
        XCTAssertTrue(store.concerns(try Self.record(status: "approved")))
        XCTAssertTrue(store.concernsRemoval(try Self.record()))
    }

    /// With several requests per title, a season's own record does not speak
    /// for the title. The answer reaches the cards without reading this
    /// page's seasons again.
    func testARequestedSeasonLeavesTheTitleStateToATitleRead() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        addTeardownBlock { @MainActor in bus.reset() }
        for (selections, answers) in [(true, true), (true, false), (false, true)] {
            bus.reset()
            let server = RequestServer(answers: ["season-1": Self.requestable(1)])
            var titleReads = 0
            server.create = { _ in
                server.answers["season-1"] = Self.requested(1)
                return try Self.record()
            }
            server.readTitle = {
                titleReads += 1
                guard answers else { throw URLError(.timedOut) }
                var state = server.followAnswer
                state.following = false
                return state
            }
            let features = RequestsFeatureStore(probe: {
                RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true,
                                      requestSelectionsSupported: selections, missingSeasonsRequestable: true)
            })
            let store = requestsStore(server, features: features)
            await load(store, "season-1")
            var withheld = 0
            let listener = bus.titleStateWithheld.sink { _ in withheld += 1 }
            defer { listener.cancel() }
            await store.request(try gap("s1e2", in: store))
            for _ in 0..<50 { await Task.yield() }
            XCTAssertEqual(bus.lastUpdate?.coversTitle, !selections)
            XCTAssertEqual(titleReads, selections ? 1 : 0)
            XCTAssertEqual(bus.lastTitleState?.request?.requestId, selections && answers ? "request-1" : nil)
            XCTAssertEqual(withheld, selections && !answers ? 1 : 0)
            XCTAssertEqual(server.reads, ["season-1", "season-1"], "once to open, once after the request")
            XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .requested)
        }
    }

    /// The reply is lost and the title is read before the create lands: the
    /// season shows it first, so the cards need one more title read.
    func testALostSeasonRequestOnlyTheSeasonConfirmsReadsTheTitleOnceMore() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        addTeardownBlock { @MainActor in bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestable(1)])
        server.create = { _ in
            server.answers["season-1"] = Self.requested(1)
            throw URLError(.networkConnectionLost)
        }
        var titleReads = 0
        server.readTitle = {
            titleReads += 1
            guard titleReads > 1 else {
                return RequestState(status: nil, state: nil, requestable: true, reason: nil, requestId: nil)
            }
            return server.followAnswer
        }
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true,
                                  requestSelectionsSupported: true, missingSeasonsRequestable: true)
        })
        let store = requestsStore(server, features: features)
        await load(store, "season-1")
        await store.request(try gap("s1e2", in: store))
        XCTAssertEqual(titleReads, 2)
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "request-1")
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .requested)
    }

    /// A Series page opened from a library reads the season's gaps and
    /// request state in that library, like its episodes.
    func testTheSeasonIsReadInThePagesLibrary() async {
        var libraries: [String: Int?] = [:]
        let requests = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(
                requestsEnabled: true, state: "available", allowed: true, missingSeasonsRequestable: true
            )
        })
        let store = EpisodeGapsStore(
            service: EpisodeGapsService(
                support: { .episodesOnly },
                unavailableEpisodes: { _, library in
                    libraries["list"] = library
                    return [Self.episode("s1e2", number: 2, airDate: "2001-01-01")]
                },
                requestState: { _, library in
                    libraries["state"] = library
                    throw CancellationError()
                },
                createRequest: { _, _ in throw CancellationError() },
                isCurrentOwner: { _ in true }
            ),
            requests: requests
        )
        await store.load(EpisodeGapsSeason(
            contentId: "season-1", poster: EpisodeGapImage(), seriesPoster: EpisodeGapImage(),
            seriesTmdbId: 42, libraryId: 7
        ))
        XCTAssertEqual(libraries, ["list": 7, "state": 7])
    }

    // MARK: Notify me

    private static func requestedBy(viewer: Bool, following: Bool = false, _ number: Int) -> String {
        #"{"state":"requested","season_number":\#(number),"requested_by_viewer":\#(viewer),"following":\#(following),"tmdb_id":42}"#
    }

    /// A season someone else requested offers Notify me, or Notifying once
    /// the viewer follows it; the viewer's own request, and an older server
    /// that does not say who requested, read Requested.
    func testARequestedSeasonOffersNotifyMeOnlyOnSomeoneElsesRequest() async throws {
        let cases: [(String, EpisodeGapRequestState)] = [
            (Self.requestedBy(viewer: false, 1), .notifyMe),
            (Self.requestedBy(viewer: false, following: true, 1), .notifying),
            (Self.requestedBy(viewer: true, 1), .requested),
            (Self.requested(1), .requested),
            (#"{"state":"requested","season_number":1,"requested_by_viewer":false,"following":false}"#, .requested),
        ]
        for (answer, expected) in cases {
            let store = requestsStore(RequestServer(answers: ["season-1": answer]))
            await load(store, "season-1")
            XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), expected, answer)
        }
    }

    func testMissingCardRequiresAnExplicitFollowCapability() async throws {
        for supported in [false, nil] as [Bool?] {
            let features = RequestsFeatureStore(probe: {
                RequestsFeatureStatus(
                    requestsEnabled: true, state: "available", allowed: true,
                    followSupported: supported, missingSeasonsRequestable: true
                )
            })
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1),
                "season-2": Self.requestedBy(viewer: false, following: true, 2),
            ])
            let store = requestsStore(server, features: features)
            await load(store, "season-1", "season-2")
            for id in ["s1e2", "s2e2"] {
                let card = try gap(id, in: store)
                XCTAssertEqual(store.requestState(for: card), .requested)
                await store.toggleFollow(card)
            }
            XCTAssertTrue(server.follows.isEmpty)
        }
    }

    func testLoadingAnotherSeasonRechecksAConflictingNotificationBeforeTheNextTap() async throws {
        for following in [true, false] {
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, following: !following, 1),
                "season-2": Self.requestedBy(viewer: false, following: following, 2),
            ])
            let store = requestsStore(server)
            await load(store, "season-1")
            let first = try gap("s1e2", in: store)
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: following, 1)
            await load(store, "season-2")
            XCTAssertEqual(store.requestState(for: first), .none)
            await store.toggleFollow(first)
            XCTAssertTrue(server.follows.isEmpty)
            await store.retryDeferredRequests(including: "season-1")
            XCTAssertEqual(server.reads, ["season-1", "season-2", "season-1"])
            XCTAssertEqual(store.requestState(for: first), following ? .notifying : .notifyMe)
            await store.toggleFollow(first)
            XCTAssertEqual(server.follows.map(\.on), [!following])
        }
    }

    func testOverlappingSeasonReadsCannotSettleConflictingNotificationsByArrivalOrder() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1),
            "season-2": Self.requestedBy(viewer: false, following: true, 2),
        ])
        let store = requestsStore(server)
        let gate = Gate()
        server.heldReads["season-1"] = gate
        let earlier = Task { await self.load(store, "season-1") }
        await server.waitFor("first season read", releasing: gate) { server.inFlight == 1 }
        await server.finishWhileHeld(gate) { await self.load(store, "season-2") }
        gate.open()
        await earlier.value
        let first = try gap("s1e2", in: store)
        XCTAssertEqual(store.requestState(for: first), .none)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .none)
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: first), .notifying)
    }

    /// Notify me follows the title (PUT) and Notifying stops following it
    /// (DELETE). A follow covers the title's request, so every loaded
    /// season is read again and shows what the server says now.
    func testTogglingFollowSendsPutThenDeleteAndReadsEveryLoadedSeasonAgain() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)

        await store.toggleFollow(first)
        XCTAssertEqual(server.follows.map(\.tmdbId), [42])
        XCTAssertEqual(server.follows.map(\.on), [true])
        XCTAssertEqual(server.reads.sorted(), ["season-1", "season-1", "season-2", "season-2"])
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .notifying)

        await store.toggleFollow(second)
        XCTAssertEqual(server.follows.map(\.on), [true, false])
        XCTAssertEqual(server.follows.map(\.seasonId), ["season-1", "season-2"])
        XCTAssertEqual(server.reads.count, 6)
        XCTAssertEqual(store.requestState(for: first), .notifyMe)
        XCTAssertEqual(store.requestState(for: second), .notifyMe)
        XCTAssertNil(store.requestError)
    }

    /// While a follow is sending the chip waits, still reading as it did,
    /// and a second tap sends nothing.
    func testTappingNotifyMeTwiceQuicklySendsOneFollowAndWaitsMeanwhile() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        var duringCall: EpisodeGapRequestState?
        let sending = Gate()
        server.followAction = { _ in
            duringCall = store.requestState(for: gap)
            if server.follows.count == 1 { await sending.wait() }
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        }
        async let first: Void = store.toggleFollow(gap)
        await server.waitFor("first follow", releasing: sending) { !server.follows.isEmpty }
        await store.toggleFollow(gap)
        sending.open()
        await first
        XCTAssertEqual(server.follows.count, 1)
        XCTAssertEqual(duringCall, .notifyPending(following: false))
        XCTAssertEqual(store.requestState(for: gap), .notifying)
    }

    /// A follow or unfollow that fails keeps the chip as it was and says
    /// why, as a failed request does; nothing is read again.
    func testAFailedFollowKeepsThePreviousStateAndSaysWhy() async throws {
        for (answer, before) in [
            (Self.requestedBy(viewer: false, 1), EpisodeGapRequestState.notifyMe),
            (Self.requestedBy(viewer: false, following: true, 1), .notifying),
        ] {
            let server = RequestServer(answers: ["season-1": answer])
            server.followAction = { _ in throw HTTPError.http(statusCode: 503, body: nil) }
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            await store.toggleFollow(gap)
            XCTAssertEqual(server.follows.count, 1)
            XCTAssertNotNil(store.requestError)
            XCTAssertEqual(store.requestState(for: gap), before)
            XCTAssertEqual(server.reads, ["season-1"])
        }
    }

    func testFailedFollowRechecksAChangeHiddenByAnotherTitle() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        // A receipt without a known matching request still needs a season read.
        server.titleState = nil
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        server.followAction = { _ in
            bus.publishTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            bus.publishTitleState(.unfollowed(mediaType: .movie, tmdbId: 42))
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.notConnectedToInternet))
        }
        await store.toggleFollow(gap)
        XCTAssertEqual(store.requestState(for: gap), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryDeferredRequests(including: "season-1")
        XCTAssertEqual(store.requestState(for: gap), .notifying)
        XCTAssertEqual(server.follows.count, 1)
    }

    /// A follow the server took shows as taken on every season of the
    /// title even when the reads after it fail.
    func testAFollowTheServerTookShowsWhenTheReadsAfterItFail() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { _ in server.readsFail = true }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifying)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifying)
        XCTAssertNil(store.requestError)
    }

    /// A follow goes out for the profile whose read offered Notify me, not
    /// for whoever acts when it is sent.
    func testAFollowGoesOutForTheProfileWhoseReadOfferedIt() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        server.owner = Self.owner("profile-b")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(server.followOwners.map(\.profileId), ["profile-a"])
    }

    /// A follow whose profile was switched away while it sent tells the
    /// request screens nothing, and no season is read for the new profile.
    func testAFollowAnsweredAfterTheProfileChangedIsNotPublishedOrReadAgain() async throws {
        let bus = RequestsEventBus.shared
        for fails in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            server.followAction = { on in
                server.currentOwner = Self.owner("profile-b")
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
                if fails { throw HTTPError.network(underlying: URLError(.timedOut)) }
            }
            let store = requestsStore(server)
            await load(store, "season-1")
            await store.toggleFollow(try gap("s1e2", in: store))
            XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifyMe)
            XCTAssertNil(bus.lastTitleState, "fails: \(fails)")
            XCTAssertEqual(server.reads, ["season-1"], "fails: \(fails)")
        }
    }

    func testDelayedFollowEventCannotSuppressALaterUnfollow() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, following: true, 1),
        ])
        let store = requestsStore(server)
        let earlier = RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer)
        bus.publishTitleState(earlier)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        let response = Gate()
        server.followAction = { _ in await response.wait() }
        let sending = Task { await store.toggleFollow(gap) }
        await server.waitFor("unfollow request", releasing: response) { !server.follows.isEmpty }
        await store.applyTitleState(earlier)
        server.readsFail = true
        response.open()
        await sending.value
        XCTAssertEqual(bus.lastTitleState?.following, false)
        XCTAssertEqual(store.requestState(for: gap), .notifyMe)
    }

    func testOverlappingFollowReplyNeedsAFreshSeasonAnswerAfterUnfollow() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, following: true, 1),
        ])
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        let started = ContinuousClock.now
        server.followAction = { _ in
            let overlap = RequestTitleStateUpdate(
                mediaType: .series, tmdbId: 42, request: server.followAnswer, startedAt: started
            )
            bus.publishTitleState(overlap)
            await store.applyTitleState(overlap)
            server.readsFail = true
        }
        await store.toggleFollow(gap)
        XCTAssertEqual(store.requestState(for: gap), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: false, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: gap), .notifyMe)
    }

    func testSupersededFollowRefreshesOtherPagesWhenItCommitsLast() async throws {
        let bus = RequestsEventBus.shared
        for delivered in [true, false] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            var refreshes: [RequestDetailCache.Key] = []
            let listener = bus.titleRefresh.sink { refreshes.append($0) }
            defer { listener.cancel() }
            server.followAction = { _ in
                let reversal = RequestTitleStateUpdate.unfollowed(mediaType: .series, tmdbId: 42)
                bus.publishTitleState(reversal)
                if delivered { await store.applyTitleState(reversal) }
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            }
            await store.toggleFollow(gap)
            XCTAssertEqual(store.requestState(for: gap), .notifying)
            XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
            XCTAssertEqual(bus.lastTitleState?.following, false)
        }
    }

    func testANewerToggleSurvivesADelayedFollowOrUnfollowResponse() async throws {
        let bus = RequestsEventBus.shared
        let cache = RequestDetailCache.shared
        for initiallyFollowing in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, following: initiallyFollowing, 1),
            ])
            var original = server.followAnswer
            original.following = initiallyFollowing
            cache.seed(RequestMediaResult(
                mediaType: .series, tmdbId: 42, title: "Series", year: nil, overview: nil,
                posterPath: nil, backdropPath: nil, releaseDate: nil, voteAverage: nil,
                availability: .missing, libraryContentId: nil, request: original
            ))
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            let response = Gate()
            server.followAction = { _ in await response.wait() }
            let sending = Task { await store.toggleFollow(gap) }
            await server.waitFor("follow request", releasing: response) { !server.follows.isEmpty }
            // Another screen reverses the action before the response arrives.
            // The rail only observes the unrelated publication that follows.
            bus.publishTitleState(initiallyFollowing
                ? .init(mediaType: .series, tmdbId: 42, request: original)
                : .unfollowed(mediaType: .series, tmdbId: 42))
            let unrelated = RequestTitleStateUpdate(mediaType: .movie, tmdbId: 42, request: server.followAnswer)
            bus.publishTitleState(unrelated)
            server.readsFail = true
            response.open()
            await sending.value
            XCTAssertEqual(bus.lastTitleState, unrelated)
            // Neither receipt proves which write committed last.
            XCTAssertTrue(cache.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
            XCTAssertNil(cache.requestState(mediaType: .series, tmdbId: 42)?.following)
            XCTAssertEqual(store.requestState(for: gap), .none)
        }
    }

    func testASeasonConfirmationCannotBorrowAReplacementRequestID() async throws {
        let bus = RequestsEventBus.shared
        let successor = RequestState(
            status: .pending, state: nil, requestable: false, reason: "already_requested", requestId: "new",
            following: false, requestedByViewer: false
        )
        enum CacheChange: CaseIterable { case beforeTap, duringRecovery, initiallyEmpty }
        for change in CacheChange.allCases {
            var refreshes: [RequestDetailCache.Key] = []
            let listener = bus.titleRefresh.sink { refreshes.append($0) }
            defer { listener.cancel() }
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            if change == .initiallyEmpty { server.titleState = nil }
            let store = requestsStore(server)
            await load(store, "season-1")
            if change == .beforeTap { server.titleState = successor }
            server.followAction = { _ in
                server.readsFail = true
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            let gap = try gap("s1e2", in: store)
            await store.toggleFollow(gap)
            server.readsFail = false
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            let response = Gate()
            server.heldReads["season-1"] = response
            let retry = Task { await store.retryRequestState(for: "season-1") }
            await server.waitFor("confirmation read", releasing: response) { server.inFlight == 1 }
            server.titleState = successor
            RequestDetailCache.shared.seed(RequestMediaResult(
                mediaType: .series, tmdbId: 42, title: "Series", year: nil, overview: nil,
                posterPath: nil, backdropPath: nil, releaseDate: nil, voteAverage: nil,
                availability: .missing, libraryContentId: nil, request: successor
            ))
            response.open()
            await retry.value
            XCTAssertNil(bus.lastTitleState)
            XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
            let frame = try XCTUnwrap(RequestDetailCache.shared.firstFrameDetail(.init(mediaType: .series, tmdbId: 42)))
            XCTAssertEqual(frame.title, "Series")
            XCTAssertNil(frame.request.following)
            XCTAssertNil(frame.request.requestedByViewer)
        }
    }

    func testSeasonConfirmationRequiresATitleReadEvenWithAnUnchangedCachedID() async throws {
        let bus = RequestsEventBus.shared
        for (delayed, evicted) in [(false, false), (true, false), (false, true), (true, true)] {
            bus.reset()
            defer { bus.reset() }
            var refreshes: [RequestDetailCache.Key] = []
            let listener = bus.titleRefresh.sink { refreshes.append($0) }
            defer { listener.cancel() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let card = try gap("s1e2", in: store)
            // A replacement on the server need not change the cached ID.
            let original = server.titleState
            server.followAction = { _ in
                if evicted { server.titleState = nil }
                server.readsFail = delayed
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            if delayed { await store.toggleFollow(card) }
            server.readsFail = false
            let response = Gate()
            server.heldReads["season-1"] = response
            let confirmation = Task {
                if delayed { await store.retryRequestState(for: "season-1") }
                else { await store.toggleFollow(card) }
            }
            await server.waitFor("confirmation read", releasing: response) { server.inFlight == 1 }
            server.titleState = original
            response.open()
            await confirmation.value
            XCTAssertNil(bus.lastTitleState)
            XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
        }
    }

    func testAnUnfollowWaitsForThePreviousConfirmationToPublish() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        var original = server.followAnswer
        original.following = false
        cache.seed(RequestMediaResult(
            mediaType: .series, tmdbId: 42, title: "Series", year: nil, overview: nil,
            posterPath: nil, backdropPath: nil, releaseDate: nil, voteAverage: nil,
            availability: .missing, libraryContentId: nil, request: original
        ))
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        await store.toggleFollow(gap)

        let lookup = Gate()
        var lookingUp = false
        server.checkingOwner = {
            lookingUp = true
            await lookup.wait()
        }
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        let retry = Task { await store.retryRequestState(for: "season-1") }
        await server.waitFor("confirmation lookup", releasing: lookup) { lookingUp }
        XCTAssertEqual(store.requestState(for: gap), .notifyPending(following: true))
        server.followAction = { _ in throw HTTPError.http(statusCode: 503, body: nil) }
        var finished = false
        let second = Task {
            await store.toggleFollow(gap)
            finished = true
        }
        await server.waitFor("second toggle to finish", releasing: lookup) { finished }
        XCTAssertEqual(server.follows.map(\.on), [true])
        lookup.open()
        await second.value
        await retry.value

        // Once the confirmation lands, a rejected unfollow must leave
        // the rail confirmed while Requests verifies its own record.
        XCTAssertEqual(store.requestState(for: gap), .notifying)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.follows.map(\.on), [true, false])
        XCTAssertNotNil(store.requestError)
        XCTAssertEqual(store.requestState(for: gap), .notifying)
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
        XCTAssertNil(cache.requestState(mediaType: .series, tmdbId: 42)?.following)

        server.followAction = { _ in }
        server.answers["season-1"] = Self.requestedBy(viewer: false, 1)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.follows.map(\.on), [true, false, false])
        XCTAssertEqual(store.requestState(for: gap), .notifyMe)
        XCTAssertEqual(bus.lastTitleState?.following, false)
        XCTAssertNil(cache.requestState(mediaType: .series, tmdbId: 42)?.following)
    }

    func testAnUnfollowSupersedesAnOlderSeasonReadConfirmingALostFollow() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        let response = Gate()
        server.heldReads["season-1"] = response
        let retry = Task { await store.retryRequestState(for: "season-1") }
        await server.waitFor("confirmation read", releasing: response) { server.inFlight == 1 }
        // Only the held read saw the old signup.
        server.answers["season-1"] = Self.requestedBy(viewer: false, 1)
        bus.publishTitleState(.unfollowed(mediaType: .series, tmdbId: 42))
        let unrelated = RequestTitleStateUpdate(mediaType: .movie, tmdbId: 42, request: server.followAnswer)
        bus.publishTitleState(unrelated)
        response.open()
        await retry.value
        XCTAssertEqual(bus.lastTitleState, unrelated)
        XCTAssertEqual(store.requestState(for: gap), .notifyMe)
    }

    func testANewerFollowDuringAnUnfollowOwnerCheckIsNotOverwritten() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        let store = requestsStore(server)
        server.checkingOwner = {
            server.checkingOwner = nil
            server.readsFail = true
            let newer = RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer)
            bus.publishTitleState(newer)
            await store.applyTitleState(newer)
        }
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(bus.lastTitleState?.following, true)
        XCTAssertEqual(store.requestState(for: gap), .none)
        server.readsFail = false
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: gap), .notifying)
    }

    func testAnUnrelatedPublicationDoesNotHideANewerFollowDuringAnUnfollowOwnerCheck() async throws {
        let bus = RequestsEventBus.shared
        for newerFollow in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
            let store = requestsStore(server)
            let cache = RequestDetailCache.shared
            cache.seed(RequestMediaResult(
                mediaType: .series, tmdbId: 42, title: "Series", year: nil, overview: nil,
                posterPath: nil, backdropPath: nil, releaseDate: nil, voteAverage: nil,
                availability: .missing, libraryContentId: nil, request: server.followAnswer
            ))
            server.checkingOwner = {
                server.checkingOwner = nil
                server.readsFail = true
                // SwiftUI can coalesce these before the page sees the first update.
                if newerFollow {
                    bus.publishTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
                }
                bus.publishTitleState(.init(mediaType: .movie, tmdbId: 42, request: server.followAnswer))
            }
            await load(store, "season-1")
            await store.toggleFollow(try gap("s1e2", in: store))
            XCTAssertEqual(cache.needsRefresh(.init(mediaType: .series, tmdbId: 42)), newerFollow)
            XCTAssertEqual(cache.requestState(mediaType: .series, tmdbId: 42)?.following, newerFollow ? nil : false)
            let state = store.requestState(for: try gap("s1e2", in: store))
            XCTAssertEqual(state, newerFollow ? .none : .notifyMe)
        }
    }

    /// A profile switch while validating an unfollow tells
    /// them nothing, and no season is read for the new profile.
    func testAnUnfollowWhoseProfileChangedDuringTheOwnerCheckIsNotPublished() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        server.checkingOwner = { server.currentOwner = Self.owner("profile-b") }
        let store = requestsStore(server)
        await load(store, "season-1")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(server.follows.map(\.on), [false])
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifying)
        XCTAssertNil(bus.lastTitleState)
        XCTAssertEqual(server.reads, ["season-1"])
    }

    /// The request screens (My Requests, the request page) hear a follow
    /// or unfollow made from a missing card, even without a cached request.
    func testAFollowToggleTellsTheRequestScreens() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)

        await store.toggleFollow(gap)
        XCTAssertEqual(bus.lastTitleState?.mediaType, .series)
        XCTAssertEqual(bus.lastTitleState?.tmdbId, 42)
        XCTAssertEqual(bus.lastTitleState?.request, server.followAnswer)

        // A successful DELETE covers the title regardless of request ID.
        server.titleState = nil
        await store.toggleFollow(gap)
        XCTAssertEqual(bus.lastTitleState?.following, false)
        XCTAssertNil(bus.lastTitleState?.request)

        // The cached detail still says pending, but search already saw
        // the download start. Unfollowing only changes notifications.
        var cards = [RequestMediaResult(
            mediaType: .series, tmdbId: 42, title: "Series", year: nil, overview: nil,
            posterPath: nil, backdropPath: nil, releaseDate: nil, voteAverage: nil,
            availability: .missing, libraryContentId: nil,
            request: RequestState(
                status: .downloading, state: nil, requestable: false, reason: "already_requested",
                requestId: "request-2", following: true, requestedByViewer: false
            )
        )]
        cards.applyTitleState(try XCTUnwrap(bus.lastTitleState))
        XCTAssertEqual(cards[0].request.status, .downloading)
        XCTAssertEqual(cards[0].request.following, false)

        // A title-wide unfollow still reaches observers without a cache entry.
        bus.reset()
        server.titleState = nil
        await store.toggleFollow(gap)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.follows.map(\.on), [true, false, true, false])
        XCTAssertEqual(bus.lastTitleState?.following, false)
    }

    func testDelayedFollowRequiresASeasonReadBeforeChangingAnotherRail() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        let delayed = RequestTitleStateUpdate(
            mediaType: .series, tmdbId: 42, request: server.followAnswer, followingOnly: true
        )
        server.readsFail = true
        await store.applyTitleState(delayed)
        XCTAssertEqual(store.requestState(for: card), .none)
        await store.toggleFollow(card)
        XCTAssertTrue(server.follows.isEmpty)

        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .notifying)
    }

    /// A follow toggled on another screen shows on the page's cards at
    /// once, and the seasons are read again. Other titles, and the page's
    /// own toggle heard back, read nothing.
    func testAFollowToggledElsewhereShowsOnTheCards() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        let following = server.followAnswer

        // The reads fail: the update stands until a read says otherwise.
        server.readsFail = true
        await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: following))
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .notifying)
        XCTAssertEqual(server.reads.count, 4)

        server.readsFail = false
        await store.applyTitleState(RequestTitleStateUpdate(mediaType: .movie, tmdbId: 42, request: following))
        await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 7, request: following))
        XCTAssertEqual(server.reads.count, 4)

        await store.toggleFollow(first)
        let reads = server.reads.count
        await store.applyTitleState(try XCTUnwrap(bus.lastTitleState))
        XCTAssertEqual(server.reads.count, reads)
    }

    /// Only the page's own toggle heard back is skipped: a follow here, then
    /// an unfollow and a follow again on the request page, shows each one.
    func testAFollowRepeatedElsewhereAfterThePagesOwnShowsOnTheCards() async throws {
        let bus = RequestsEventBus.shared
        for hearsEcho in [true, false] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)

            await store.toggleFollow(gap)
            let followed = try XCTUnwrap(bus.lastTitleState)
            if hearsEcho { await store.applyTitleState(followed) }
            server.readsFail = true
            var off = try XCTUnwrap(followed.request)
            off.following = false
            await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: off))
            XCTAssertEqual(store.requestState(for: gap), .notifyMe, "echo heard: \(hearsEcho)")
            await store.applyTitleState(
                RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: followed.request)
            )
            XCTAssertEqual(store.requestState(for: gap), .notifying, "echo heard: \(hearsEcho)")
        }
    }

    /// A follow whose answer was lost may have landed: the seasons are read
    /// again, and a follow the server took shows without an error.
    func testAFollowWhoseAnswerWasLostIsSettledByReadingAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        // No failure shows while the read that may confirm it is under way.
        let reading = Gate()
        server.heldReads["season-1"] = reading
        async let toggle: Void = store.toggleFollow(gap)
        await server.untilRead("season-1", count: 2)
        XCTAssertNil(store.requestError)
        reading.open()
        await toggle
        XCTAssertEqual(server.reads, ["season-1", "season-1"])
        XCTAssertEqual(store.requestState(for: gap), .notifying)
        XCTAssertNil(store.requestError)
    }

    func testFullFollowReceiptClearsOnlyItsOwnTimeout() async throws {
        for (anotherRequest, cached) in [(false, true), (true, true), (false, false)] {
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
            ])
            if !cached { server.titleState = nil }
            server.followAction = { _ in
                server.readsFail = true
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let first = try gap("s1e2", in: store)
            await store.toggleFollow(first)
            XCTAssertNotNil(store.requestError)
            if anotherRequest {
                server.create = { _ in throw HTTPError.http(statusCode: 503, body: nil) }
                await store.request(try gap("s2e2", in: store))
            }
            let previousError = try XCTUnwrap(store.requestError)
            server.readsFail = false
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            XCTAssertEqual(store.requestState(for: first), .notifying)
            XCTAssertEqual(store.requestError, anotherRequest ? previousError : nil)
        }
    }

    func testFullReceiptRestoresOnlyMatchingFollowActions() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let current = try gap("s1e2", in: store)
        let stale = try gap("s2e2", in: store)
        server.failingSeasons = ["season-2"]
        await store.reloadRequestStates()
        server.readsFail = true
        await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer, followingOnly: true))
        XCTAssertEqual(store.requestState(for: current), .none)
        await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
        XCTAssertEqual(store.requestState(for: current), .notifying)
        XCTAssertEqual(store.requestState(for: stale), .none)
    }

    func testTappedSeasonCannotRejectAToggleAlreadySeenByASibling() async throws {
        let bus = RequestsEventBus.shared
        for wanted in [true, false] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, following: !wanted, 1),
                "season-2": Self.requestedBy(viewer: false, following: !wanted, 2),
            ])
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let first = try gap("s1e2", in: store)
            let second = try gap("s2e2", in: store)
            server.followAction = { _ in
                server.answers["season-2"] = Self.requestedBy(viewer: false, following: wanted, 2)
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            await store.toggleFollow(first)
            XCTAssertEqual(store.requestState(for: first), .none)
            XCTAssertEqual(store.requestState(for: second), .none)
            XCTAssertNil(bus.lastTitleState)

            let reads = server.reads.count
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: wanted, 1)
            await store.retryDeferredRequests(including: "season-1")
            XCTAssertGreaterThan(server.reads.count, reads)
            XCTAssertEqual(store.requestState(for: first), wanted ? .notifying : .notifyMe)
            XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
            XCTAssertEqual(server.follows.count, 1)
        }
    }

    func testConflictingSiblingAnswersCannotSettleALostFollowBySeasonOrder() async throws {
        let bus = RequestsEventBus.shared
        for secondFollows in [true, false] {
            bus.reset()
            defer { bus.reset() }
            var missing = Self.missingEpisodes
            missing["season-3"] = [Self.episode("s3e2", season: 3, number: 2, airDate: "2003-01-01")]
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1),
                "season-2": Self.requestedBy(viewer: false, 2),
                "season-3": Self.requestedBy(viewer: false, 3),
            ])
            let store = requestsStore(server, missing: missing)
            await load(store, "season-1", "season-2", "season-3")
            let first = try gap("s1e2", in: store)
            server.followAction = { _ in
                server.answers["season-2"] = Self.requestedBy(viewer: false, following: secondFollows, 2)
                server.answers["season-3"] = Self.requestedBy(viewer: false, following: !secondFollows, 3)
                server.failingSeasons = ["season-1"]
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            await store.toggleFollow(first)
            XCTAssertNil(bus.lastTitleState)
            XCTAssertEqual(store.requestState(for: first), .none)
            XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .none)
            server.failingSeasons = []
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            await store.retryRequestState(for: "season-1")
            XCTAssertEqual(store.requestState(for: first), .notifying)
            XCTAssertNil(store.requestError)
            XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
            XCTAssertEqual(server.follows.count, 1)
        }
    }

    func testRecoveredFollowDoesNotReplaceAConflictingSiblingAnswer() async throws {
        let bus = RequestsEventBus.shared
        for delayed in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
            ])
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let first = try gap("s1e2", in: store)
            let second = try gap("s2e2", in: store)
            server.followAction = { _ in
                server.readsFail = delayed
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            if delayed { await store.toggleFollow(first) }
            server.readsFail = false
            let gate = Gate()
            server.heldReads["season-1"] = gate
            let confirmation = Task {
                if delayed { await store.retryRequestState(for: "season-1") }
                else { await store.toggleFollow(first) }
            }
            await server.waitFor("first season held", releasing: gate) {
                server.heldReads["season-1"] == nil
            }
            server.titleState = RequestState(
                status: .pending, state: nil, requestable: false, reason: "already_requested",
                requestId: "replacement", following: false, requestedByViewer: false
            )
            if delayed {
                await server.finishWhileHeld(gate) { await store.retryRequestState(for: "season-2") }
            }
            gate.open()
            await confirmation.value
            XCTAssertEqual(store.requestState(for: second), .none)
            await store.retryRequestState(for: "season-2")
            XCTAssertEqual(store.requestState(for: second), .notifyMe)
            XCTAssertEqual(server.follows.count, 1)
        }
    }

    func testDisagreeingSiblingCannotConsumePendingFollow() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        await store.toggleFollow(first)
        server.readsFail = false
        await store.retryRequestState(for: "season-2")
        XCTAssertNotNil(store.requestError)
        XCTAssertNil(bus.lastTitleState)
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertNil(store.requestError)
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
        XCTAssertEqual(server.follows.count, 1)
    }

    func testAnInconclusiveFollowRetriesWhenTheSeasonReturns() async throws {
        let bus = RequestsEventBus.shared
        for dismiss in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
            ])
            server.followAction = { _ in
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
                server.readsFail = true
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let gap = try gap("s1e2", in: store)
            await store.toggleFollow(gap)
            XCTAssertNotNil(store.requestError)
            if dismiss { store.clearRequestError() }
            server.readsFail = false
            server.answers["season-2"] = Self.withdrawn(2)
            await store.retryRequestState(for: "season-1")
            XCTAssertEqual(store.requestState(for: gap), .notifying)
            XCTAssertNil(store.requestError)
            let sibling = try self.gap("s2e2", in: store)
            XCTAssertEqual(store.requestState(for: sibling), .none)
            await store.retryRequestState(for: "season-2")
            XCTAssertEqual(server.reads.last, "season-2")
            XCTAssertEqual(store.requestState(for: sibling), .none)
            XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
            XCTAssertEqual(server.follows.count, 1)
        }
    }

    func testALateSiblingReadCannotReverseADelayedFollowConfirmation() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let tapped = try gap("s1e2", in: store)
        let sibling = try gap("s2e2", in: store)
        await store.toggleFollow(tapped)

        server.readsFail = false
        let oldAnswer = Gate()
        server.heldReads["season-2"] = oldAnswer
        let retry = Task { await store.retryRequestState(for: "season-2") }
        await server.waitFor("sibling read", releasing: oldAnswer) { server.inFlight == 1 }
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        server.answers["season-2"] = Self.requestedBy(viewer: false, following: true, 2)
        await server.finishWhileHeld(oldAnswer) { await store.retryRequestState(for: "season-1") }
        oldAnswer.open()
        await retry.value

        XCTAssertEqual(store.requestState(for: tapped), .notifying)
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
        XCTAssertEqual(store.requestState(for: sibling), .notifying)
        XCTAssertEqual(server.reads.filter { $0 == "season-2" }.count, 4)
        XCTAssertEqual(server.follows.count, 1)
    }

    func testAFollowConfirmationDoesNotRestoreStaleSiblingCoverage() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        server.answers["season-2"] = Self.withdrawn(2)
        server.failingSeasons = ["season-2"]
        await store.reloadRequestStates()
        let sibling = try gap("s2e2", in: store)
        XCTAssertEqual(store.requestState(for: sibling), .none)
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let tapped = try gap("s1e2", in: store)
        await store.toggleFollow(tapped)
        XCTAssertEqual(store.requestState(for: tapped), .notifying)
        XCTAssertEqual(store.requestState(for: sibling), .none)
    }

    /// A lost follow confirmed by the tapped season's read shows on every
    /// season the request covers, even one whose own read failed.
    func testALostFollowConfirmedByOneSeasonShowsOnEverySeasonOfTheTitle() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.failingSeasons = ["season-2"]
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifying)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifying)
        XCTAssertNil(store.requestError)
    }

    /// The inverse: the tapped season's read fails, but another season the
    /// same request covers answers from this reconciliation's reads with the
    /// follow. That confirms it on every season, and the request screens hear.
    func testALostFollowConfirmedOnlyByASiblingSeasonShowsOnEverySeasonOfTheTitle() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.failingSeasons = ["season-1"]
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifying)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifying)
        XCTAssertNil(store.requestError)
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
    }

    /// A lost follow confirmed by a sibling season is not sent again: by
    /// then the title's open request may be another one the viewer never
    /// chose. Request screens that never cached the title (a search row the
    /// viewer did not open) hear nothing and catch up on their next load.
    func testALostFollowConfirmedByASiblingSeasonIsNotSentAgain() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        server.titleState = nil
        server.followAction = { on in
            server.answers["season-1"] = Self.requestable(1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.failingSeasons = ["season-1"]
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        await store.toggleFollow(first)
        XCTAssertNil(store.requestError)
        // Without a request ID, the sibling cannot confirm this season is still covered.
        XCTAssertEqual(store.requestState(for: first), .none)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifying)
        server.failingSeasons = []
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: first), .requestable)
        XCTAssertEqual(server.follows.map(\.on), [true])
        XCTAssertNil(bus.lastTitleState)
    }

    /// A request change heard from elsewhere while a lost follow is being
    /// settled does not outdate the settling reads: a sibling season that
    /// confirms the follow still settles it without a false failure.
    func testARequestChangeHeardWhileALostFollowSettlesDoesNotDiscardItsReads() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let reading = Gate()
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.failingSeasons = ["season-1"]
            server.heldReads["season-2"] = reading
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let tapped = try gap("s1e2", in: store)
        async let toggle: Void = store.toggleFollow(tapped)
        await server.untilRead("season-2", count: 2)
        await store.reloadRequestStates()
        // Season 1 answers again for the reload held until the follow settles.
        server.failingSeasons = []
        reading.open()
        await toggle
        XCTAssertNil(store.requestError)
        XCTAssertEqual(server.reads.filter { $0 == "season-1" }.count, 3)
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifying)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifying)
    }

    /// A request change heard while a follow sends is not dropped: once the
    /// follow settles, every loaded season is read again. Here the follow
    /// lands and Season 1 is already read again when the request is
    /// withdrawn; without that, it kept showing Notifying.
    func testARequestChangeHeardAfterAFollowsOwnReadIsReadOnceItSettles() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let reading = Gate()
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.heldReads["season-2"] = reading
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let tapped = try gap("s1e2", in: store)
        async let toggle: Void = store.toggleFollow(tapped)
        await server.untilRead("season-1", count: 2)
        await server.untilRead("season-2", count: 2)
        await server.waitFor("only the held read remaining") { server.inFlight <= 1 }
        for _ in 0..<10 { await Task.yield() }
        server.answers["season-1"] = Self.withdrawn(1)
        server.answers["season-2"] = Self.withdrawn(2)
        await store.reloadRequestStates()
        reading.open()
        await toggle
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .none)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .none)
    }

    /// The same when the follow fails outright, which reads nothing itself.
    func testARequestChangeHeardWhileAFollowFailsIsReadOnceItSettles() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        server.followAction = { _ in
            server.answers["season-1"] = Self.withdrawn(1)
            await store.reloadRequestStates()
            throw HTTPError.http(statusCode: 503, body: nil)
        }
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.reads, ["season-1", "season-1"])
        XCTAssertEqual(store.requestState(for: gap), .none)
    }

    func testARecordChangeRechecksDetailsWhenAFollowSucceeds() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        var refreshes: [RequestDetailCache.Key] = []
        let listener = bus.titleRefresh.sink { refreshes.append($0) }
        defer { listener.cancel() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        server.followAction = { _ in
            await store.reloadRequestStates()
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        }
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        await store.toggleFollow(card)
        XCTAssertEqual(store.requestState(for: card), .notifying)
        XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
        XCTAssertNil(bus.lastTitleState, "the request may have changed during the write")
    }

    func testUnfollowingClearsUncertaintyOnOtherLoadedSeasons() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, following: true, 1),
            "season-2": Self.requestedBy(viewer: false, following: true, 2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        server.failingSeasons = ["season-2"]
        await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer, followingOnly: true))
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .none)
        server.readsFail = true
        await store.toggleFollow(first)
        XCTAssertEqual(server.follows.map(\.on), [false])
        XCTAssertEqual(store.requestState(for: second), .notifyMe)
    }

    func testConfirmedUnfollowSupersedesAnUnverifiedFollowNotice() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        server.readsFail = true
        await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer, followingOnly: true))
        XCTAssertEqual(store.requestState(for: card), .none)
        await store.applyTitleState(.unfollowed(mediaType: .series, tmdbId: 42))
        XCTAssertEqual(store.requestState(for: card), .notifyMe)
    }

    func testTitleRefreshHoldsAnotherRailUntilItsSeasonAnswers() async throws {
        let bus = RequestsEventBus.shared
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        bus.requestTitleRefresh(.init(mediaType: .movie, tmdbId: 42))
        XCTAssertEqual(store.requestState(for: card), .notifyMe)
        server.readsFail = true
        bus.requestTitleRefresh(.init(mediaType: .series, tmdbId: 42))
        XCTAssertEqual(store.requestState(for: card), .none)
        await server.untilRead("season-1", count: 2)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .notifying)
    }

    func testAnInitialDetailReadDuringUnfollowDoesNotProveAReplacement() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        let initial = server.titleState
        server.titleState = nil
        let store = requestsStore(server)
        await load(store, "season-1")
        server.followAction = { _ in server.titleState = initial }
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(bus.lastTitleState?.following, false)
    }

    func testLoadedRailReceivesFollowBeforeAnotherTitlePublishes() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        XCTAssertEqual(store.requestState(for: card), .notifyMe)

        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        bus.publishTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
        bus.publishTitleState(.unfollowed(mediaType: .series, tmdbId: 99))
        XCTAssertEqual(store.requestState(for: card), .notifying)
        server.followAction = { _ in
            server.answers["season-1"] = Self.requestedBy(viewer: false, 1)
        }
        await store.toggleFollow(card)
        XCTAssertEqual(server.follows.map { $0.1 }, [false])
    }

    func testInitialSeasonReadCannotOutliveACoalescedTitleChange() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        let gate = Gate()
        server.heldReads["season-1"] = gate
        let loading = Task { await load(store, "season-1") }
        await server.waitFor("first read", releasing: gate) { !server.reads.isEmpty }
        // The new publication triggers a separate read before the first returns.
        server.readsFail = true
        bus.publishTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
        bus.publishTitleState(.unfollowed(mediaType: .series, tmdbId: 99))
        await server.waitFor("replacement read", releasing: gate) { server.reads.count == 2 }
        gate.open()
        await loading.value
        let card = try gap("s1e2", in: store)
        XCTAssertEqual(store.requestState(for: card), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .notifying)
    }

    func testOwnFollowReceiptCannotCarryCoverageToAReplacementRequest() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        server.followAnswer = RequestState(
            status: .pending, state: nil, requestable: false, reason: "already_requested",
            requestId: "replacement", following: true, requestedByViewer: false
        )
        server.readsFail = true
        await store.toggleFollow(first)
        XCTAssertEqual(store.requestState(for: first), .none)
        XCTAssertEqual(store.requestState(for: second), .none)
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "replacement")

        server.readsFail = false
        server.answers["season-1"] = Self.requestable(1)
        await store.retryDeferredRequests(including: "season-1")
        XCTAssertEqual(store.requestState(for: first), .requestable)
        XCTAssertEqual(store.requestState(for: second), .none)
    }

    func testReplacementTitleCannotRenewCoverageWhenTheSeasonReadFails() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        let replacement = RequestState(
            status: .pending, state: nil, requestable: false, reason: "already_requested",
            requestId: "replacement", following: true, requestedByViewer: false
        )
        server.readsFail = true
        await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: replacement))
        XCTAssertEqual(store.requestState(for: card), .none)
        server.readsFail = false
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .notifyMe)
    }

    func testFailedFollowRechecksAChangePublishedBeforeTheTap() async throws {
        for late in [false, true] {
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let card = try gap("s1e2", in: store)
            let queued = RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer)
            server.followAction = { _ in
                if !late { await store.applyTitleState(queued) }
                server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
                if late { throw HTTPError.http(statusCode: 503, body: nil) }
                throw APIv2Error.httpStatus(409)
            }
            await store.toggleFollow(card)
            if late { await store.applyTitleState(queued) }
            XCTAssertEqual(store.requestState(for: card), .notifying)
        }
    }

    func testTitleUnfollowCannotRestoreASiblingAfterTheRequestCloses() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, following: true, 1),
            "season-2": Self.requestedBy(viewer: false, following: true, 2),
        ])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let sibling = try gap("s2e2", in: store)
        await store.toggleFollow(try gap("s1e2", in: store))
        server.readsFail = false
        server.failingSeasons = ["season-2"]
        server.answers = ["season-1": Self.withdrawn(1), "season-2": Self.withdrawn(2)]
        await store.retryRequestState(for: "season-1")
        await store.applyTitleState(.unfollowed(mediaType: .series, tmdbId: 42))
        XCTAssertEqual(store.requestState(for: sibling), .none)
        server.failingSeasons = []
        await store.retryRequestState(for: "season-2")
        XCTAssertEqual(server.reads.filter { $0 == "season-2" }.count, 4)
        XCTAssertEqual(store.requestState(for: sibling), .none)
    }

    func testRequestingAnotherSeasonKeepsAnUnresolvedFollowHidden() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        await store.toggleFollow(first)
        server.create = { [weak store] _ in
            XCTAssertEqual(store?.requestState(for: first), EpisodeGapRequestState.none)
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        await store.request(second)
        XCTAssertEqual(store.requestState(for: second), .pending)
        XCTAssertEqual(store.requestState(for: first), .none)
    }

    func testRecoveryObservationDoesNotSuppressAnAcceptedUnfollow() async throws {
        let bus = RequestsEventBus.shared
        for delivered in [true, false] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            server.followAction = { [weak store] _ in
                let observation = RequestTitleStateUpdate(
                    mediaType: .series, tmdbId: 42, request: server.followAnswer, followingOnly: true
                )
                bus.publishTitleState(observation)
                if delivered { await store?.applyTitleState(observation) }
                server.readsFail = true
            }
            let card = try gap("s1e2", in: store)
            await store.toggleFollow(card)
            XCTAssertEqual(bus.lastTitleState?.following, false)
            XCTAssertEqual(store.requestState(for: card), .notifyMe)
        }
    }

    func testRecordChangeCannotBeLostBehindAnotherTitle() async throws {
        let bus = RequestsEventBus.shared
        for removal in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestable(1)])
            let store = requestsStore(server)
            await load(store, "season-1")
            let card = try gap("s1e2", in: store)
            server.readsFail = true
            let record = try Self.record()
            let unrelated = try Self.record(tmdbId: 99)
            for change in [record, unrelated] {
                if removal { bus.publishRemoval(change) } else { bus.publish(change) }
            }
            XCTAssertEqual(store.requestState(for: card), .none)
            await server.untilRead("season-1", count: 2)
            server.readsFail = false
            server.answers["season-1"] = Self.requested(1)
            await store.retryRequestState(for: "season-1")
            XCTAssertEqual(store.requestState(for: card), .requested)
        }
    }

    func testAcceptedFollowStillRefreshesOtherPagesWhenAnotherSeasonStartsSending() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        var refreshes: [RequestDetailCache.Key] = []
        let subscription = bus.titleRefresh.sink { refreshes.append($0) }
        defer { subscription.cancel() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let second = try gap("s2e2", in: store)
        server.create = { _ in throw APIv2Error.httpStatus(409) }
        server.checkingOwner = { [weak store] in
            server.checkingOwner = nil
            await store?.request(second)
        }
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
    }

    func testTitleRefreshHidesFollowWhileAnotherSeasonIsSending() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        server.create = { [weak store] _ in
            RequestsEventBus.shared.requestTitleRefresh(.init(mediaType: .series, tmdbId: 42))
            XCTAssertEqual(store?.requestState(for: first), EpisodeGapRequestState.none)
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        await store.request(try gap("s2e2", in: store))
        XCTAssertEqual(store.requestState(for: first), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: first), .notifying)
    }

    func testFollowReceiptDuringCreateHidesTheOldActionIfSeasonReadsFail() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        server.create = { _ in
            bus.publishTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        await store.request(try gap("s2e2", in: store))
        XCTAssertEqual(store.requestState(for: first), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: first), .notifying)
    }

    func testCancelledRailDoesNotStartAnotherSeasonRead() async {
        var lists = 0
        let store = EpisodeGapsStore(service: EpisodeGapsService(
            support: { .episodesOnly },
            unavailableEpisodes: { _, _ in
                lists += 1
                return []
            },
            requestState: { _, _ in throw CancellationError() },
            createRequest: { _, _ in throw CancellationError() },
            isCurrentOwner: { _ in true }
        ))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await store.load(season())
        }
        await cancelled.value
        XCTAssertEqual(lists, 0)
        await store.load(season())
        XCTAssertEqual(lists, 1)
    }

    func testOlderFollowRecoveryCannotHideANewerSeasonRequestAnswer() async throws {
        for (offline, refused) in [(false, false), (true, false), (false, true)] {
            let bus = RequestsEventBus.shared
            bus.reset()
            defer { bus.reset() }
            var refreshes: [RequestDetailCache.Key] = []
            let listener = bus.titleRefresh.sink { refreshes.append($0) }
            defer { listener.cancel() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
            ])
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let first = try gap("s1e2", in: store)
            let second = try gap("s2e2", in: store)
            server.followAction = { _ in
                server.readsFail = offline
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            server.create = { _ in
                if refused { throw APIv2Error.httpStatus(422) }
                return try Self.record()
            }
            let gate = Gate()
            var checkingRecovery = false
            server.checkingOwner = {
                server.checkingOwner = {
                    server.checkingOwner = nil
                    checkingRecovery = true
                    await gate.wait()
                }
            }
            let recovery = Task { await store.toggleFollow(first) }
            await server.waitFor("owner check after follow recovery", releasing: gate) { checkingRecovery }
            server.answers = [
                "season-1": Self.requestedBy(viewer: false, following: true, 1),
                "season-2": refused ? Self.requestable(2) : Self.requestedBy(viewer: true, 2),
            ]
            await store.request(second)
            gate.open()
            await recovery.value
            XCTAssertEqual(store.requestState(for: first), offline ? .none : .notifying)
            if refused {
                XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
                XCTAssertNotNil(store.requestError)
            } else {
                XCTAssertEqual(store.requestState(for: second), offline ? .pending : .requested)
                XCTAssertNil(store.requestError)
            }
        }
    }

    func testAcceptedFollowCannotOverwriteANewerSeasonAnswerDuringTheWrite() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        server.create = { _ in try Self.record() }
        server.followAction = { [weak store] _ in
            server.answers["season-2"] = Self.requested(2)
            await store?.request(second)
            server.readsFail = true
        }
        await store.toggleFollow(first)
        XCTAssertNil(bus.lastTitleState)
        XCTAssertEqual(store.requestState(for: first), .none)
        XCTAssertEqual(store.requestState(for: second), .requested)
        server.readsFail = false
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: first), .notifyMe)
    }

    func testAcceptedFollowDoesNotJoinSeasonReadsStartedBeforeItsReply() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        let oldRead = Gate()
        server.create = { _ in try Self.record() }
        var creating: Task<Void, Never>?
        server.followAction = { [weak store] _ in
            guard let store else { return }
            server.answers["season-2"] = Self.requested(2)
            server.heldReads["season-1"] = oldRead
            creating = Task { await store.request(second) }
            await server.waitFor("old season read", releasing: oldRead) {
                server.reads.filter { $0 == "season-1" }.count == 2
            }
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        }
        let toggle = Task { await store.toggleFollow(first) }
        await server.waitFor("post-follow read", releasing: oldRead) {
            server.reads.filter { $0 == "season-1" }.count == 3
        }
        oldRead.open()
        await toggle.value
        await creating?.value
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .requested)
    }

    func testAcceptedFollowWhileAnotherSeasonRequestIsStillSending() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        let reply = Gate()
        server.create = { _ in
            await reply.wait()
            return try Self.record()
        }
        var creating: Task<Void, Never>?
        server.followAction = { [weak store] _ in
            guard let store else { return }
            server.readsFail = true
            creating = Task { await store.request(second) }
            await server.waitFor("sibling request", releasing: reply) { !server.posts.isEmpty }
        }
        await store.toggleFollow(first)
        reply.open()
        await creating?.value
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .pending)
    }

    func testAcceptedFollowSurvivesAFailedReadDuringAnotherSeasonRequest() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestable(2),
        ])
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let first = try gap("s1e2", in: store)
        let second = try gap("s2e2", in: store)
        server.create = { _ in try Self.record() }
        server.followAction = { [weak store] _ in
            server.readsFail = true
            await store?.request(second)
        }
        await store.toggleFollow(first)
        XCTAssertEqual(store.requestState(for: first), .notifying)
        XCTAssertEqual(store.requestState(for: second), .pending)
    }

    func testAmbiguousTitleUpdatesCannotDiscardAnUnconfirmedFollow() async throws {
        let bus = RequestsEventBus.shared
        for followingOnly in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
            server.followAction = { _ in
                server.readsFail = true
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            let store = requestsStore(server)
            await load(store, "season-1")
            let card = try gap("s1e2", in: store)
            let started = ContinuousClock.now
            await store.toggleFollow(card)
            var other = server.followAnswer
            other.following = false
            let update = followingOnly
                ? RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: other, followingOnly: true)
                : .unfollowed(mediaType: .series, tmdbId: 42, startedAt: started)
            bus.publishTitleState(update)
            await store.applyTitleState(update)
            XCTAssertEqual(store.requestState(for: card), .none)
            await store.toggleFollow(card)
            XCTAssertEqual(server.follows.map(\.on), [true])

            server.readsFail = false
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            await store.retryRequestState(for: "season-1")
            XCTAssertEqual(store.requestState(for: card), .notifying)
            XCTAssertNil(store.requestError)
            XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
        }
    }

    func testARecordReloadCanConfirmAnUncertainFollow() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        await store.toggleFollow(card)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        await store.reloadRequestStates()
        XCTAssertEqual(store.requestState(for: card), .notifying)
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .series, tmdbId: 42)))
    }

    func testRemovalDuringRecoveredFollowOwnerCheckRefreshesOtherPages() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        var refreshes: [RequestDetailCache.Key] = []
        let listener = bus.titleRefresh.sink { refreshes.append($0) }
        defer { listener.cancel() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        await load(store, "season-1")
        let card = try gap("s1e2", in: store)
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        await store.toggleFollow(card)
        server.readsFail = false
        server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
        server.checkingOwner = { [weak store] in
            server.checkingOwner = nil
            await store?.reloadRequestStates(after: .removal)
        }
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(store.requestState(for: card), .notifying)
        XCTAssertNil(bus.lastTitleState)
        XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
    }

    func testAnUnfollowRechecksAReplacementThatWasIndependentlyFollowed() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        var refreshes: [RequestDetailCache.Key] = []
        let listener = bus.titleRefresh.sink { refreshes.append($0) }
        defer { listener.cancel() }
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        let store = requestsStore(server)
        server.followAction = { _ in
            server.titleState = RequestState(
                status: .pending, state: nil, requestable: false, reason: "already_requested",
                requestId: "replacement", following: true, requestedByViewer: false
            )
        }
        await load(store, "season-1")
        await store.toggleFollow(try gap("s1e2", in: store))
        XCTAssertNil(bus.lastTitleState)
        XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
    }

    func testAnAcceptedUnfollowRechecksAReplacementUnlessOnlyAnOldRecordWasRemoved() async throws {
        let bus = RequestsEventBus.shared
        let changes: [[EpisodeGapsStore.RecordChange]] = [
            [.removal], [.update], [.update, .removal], [.removal, .update],
        ]
        for queued in changes {
            bus.reset()
            defer { bus.reset() }
            var refreshes: [RequestDetailCache.Key] = []
            let listener = bus.titleRefresh.sink { refreshes.append($0) }
            defer { listener.cancel() }
            let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
            let store = requestsStore(server)
            server.followAction = { _ in
                // A record update does not replace the cached title annotation.
                for change in queued { await store.reloadRequestStates(after: change) }
                server.readsFail = true
            }
            await load(store, "season-1")
            let gap = try gap("s1e2", in: store)
            await store.toggleFollow(gap)
            XCTAssertEqual(server.follows.map(\.on), [false])
            if queued.contains(.update) {
                XCTAssertNil(bus.lastTitleState)
                XCTAssertEqual(refreshes, [.init(mediaType: .series, tmdbId: 42)])
            } else {
                XCTAssertEqual(bus.lastTitleState?.following, false)
                XCTAssertNil(bus.lastTitleState?.request)
                XCTAssertTrue(refreshes.isEmpty)
            }
            XCTAssertEqual(store.requestState(for: gap), .none)
        }
    }

    func testAQueuedFollowDoesNotRestoreCoverageInvalidatedByARecordChange() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        server.followAction = { _ in
            await store.reloadRequestStates()
            await store.applyTitleState(.init(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            server.readsFail = true
            throw HTTPError.http(statusCode: 503, body: nil)
        }
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.reads.count, 2)
        XCTAssertEqual(store.requestState(for: gap), .none)
        server.readsFail = false
        server.answers["season-1"] = Self.withdrawn(1)
        await store.retryRequestState(for: "season-1")
        XCTAssertEqual(server.reads.count, 3)
        XCTAssertEqual(store.requestState(for: gap), .none)
    }

    func testANewerToggleWinsWhileADelayedUpdateChecksItsOwner() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        var off = server.followAnswer
        off.following = false
        server.followAction = { _ in
            server.readsFail = true
            await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            server.checkingOwner = {
                // First the failed send checks the owner, then the deferred event does.
                server.checkingOwner = {
                    server.checkingOwner = nil
                    await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: off))
                }
            }
            throw HTTPError.http(statusCode: 503, body: nil)
        }
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(store.requestState(for: gap), .notifyMe)
    }

    /// A follow toggled on another screen while this page's own follow
    /// settles is read once it settles too. Here the follow fails outright
    /// (it reads nothing itself) while another window follows the title.
    func testAFollowToggledElsewhereWhileAFollowFailsIsReadOnceItSettles() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        let store = requestsStore(server)
        server.followAction = { _ in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: true, 1)
            await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: server.followAnswer))
            throw HTTPError.http(statusCode: 503, body: nil)
        }
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.reads, ["season-1", "season-1"])
        XCTAssertEqual(store.requestState(for: gap), .notifying)
    }

    /// The same when the follow lands and Season 1 is already read again
    /// when another window unfollows: without the held read, it kept
    /// showing Notifying.
    func testAFollowToggledElsewhereAfterAFollowsOwnReadIsReadOnceItSettles() async throws {
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, 1), "season-2": Self.requestedBy(viewer: false, 2),
        ])
        let reading = Gate()
        server.followAction = { on in
            server.answers["season-1"] = Self.requestedBy(viewer: false, following: on, 1)
            server.answers["season-2"] = Self.requestedBy(viewer: false, following: on, 2)
            server.heldReads["season-2"] = reading
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let tapped = try gap("s1e2", in: store)
        async let toggle: Void = store.toggleFollow(tapped)
        await server.untilRead("season-1", count: 2)
        await server.untilRead("season-2", count: 2)
        await server.waitFor("only the held read remaining") { server.inFlight <= 1 }
        for _ in 0..<10 { await Task.yield() }
        server.answers["season-1"] = Self.requestedBy(viewer: false, 1)
        server.answers["season-2"] = Self.requestedBy(viewer: false, 2)
        var off = server.followAnswer
        off.following = false
        await store.applyTitleState(RequestTitleStateUpdate(mediaType: .series, tmdbId: 42, request: off))
        server.readsFail = true
        reading.open()
        await toggle
        for id in ["season-1", "season-2"] {
            XCTAssertEqual(server.reads.filter { $0 == id }.count, 3, id)
        }
        XCTAssertEqual(store.requestState(for: try gap("s1e2", in: store)), .notifyMe)
        XCTAssertEqual(store.requestState(for: try gap("s2e2", in: store)), .notifyMe)
    }

    /// A season whose request was withdrawn or declined: nothing to follow.
    private static func withdrawn(_ number: Int) -> String {
        #"{"state":"none","season_number":\#(number),"following":false}"#
    }

    /// An unfollow whose answer was lost is confirmed only by a read that
    /// still offers the title to follow, not followed. A request closed
    /// meanwhile answers `none` with `following: false` by default: that
    /// says nothing about the unfollow, so the request screens hear
    /// nothing. With nothing left to follow, no error is shown either.
    func testALostUnfollowIsNotConfirmedByARequestClosedMeanwhile() async throws {
        let bus = RequestsEventBus.shared
        for siblingFails in [false, true] {
            bus.reset()
            defer { bus.reset() }
            let server = RequestServer(answers: [
                "season-1": Self.requestedBy(viewer: false, following: true, 1),
                "season-2": Self.requestedBy(viewer: false, following: true, 2),
            ])
            server.followAction = { _ in
                server.answers["season-1"] = Self.withdrawn(1)
                server.answers["season-2"] = siblingFails ? Self.withdrawn(2) : Self.requestedBy(viewer: false, 2)
                if siblingFails { server.failingSeasons = ["season-2"] }
                throw HTTPError.network(underlying: URLError(.timedOut))
            }
            let store = requestsStore(server)
            await load(store, "season-1", "season-2")
            let tapped = try gap("s1e2", in: store)
            let sibling = try gap("s2e2", in: store)
            await store.toggleFollow(tapped)
            XCTAssertEqual(server.reads.sorted(), ["season-1", "season-1", "season-2", "season-2"])
            XCTAssertNil(store.requestError)
            XCTAssertNil(bus.lastTitleState)
            XCTAssertEqual(store.requestState(for: tapped), .none)
            XCTAssertEqual(store.requestState(for: sibling), siblingFails ? .none : .notifyMe)

            server.failingSeasons = []
            await store.retryRequestState(for: "season-2")
            XCTAssertEqual(server.reads.count, siblingFails ? 5 : 4)
            XCTAssertEqual(store.requestState(for: sibling), siblingFails ? .none : .notifyMe)
        }
    }

    func testAnUncertainUnfollowClearsWhenTheTappedSeasonNoLongerOffersIt() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let server = RequestServer(answers: [
            "season-1": Self.requestedBy(viewer: false, following: true, 1),
            "season-2": Self.requestedBy(viewer: false, following: true, 2),
        ])
        server.followAction = { _ in
            server.readsFail = true
            throw HTTPError.network(underlying: URLError(.timedOut))
        }
        let store = requestsStore(server)
        await load(store, "season-1", "season-2")
        let tapped = try gap("s1e2", in: store)
        await store.toggleFollow(tapped)
        server.readsFail = false
        server.answers = ["season-1": Self.withdrawn(1), "season-2": Self.withdrawn(2)]
        await store.retryRequestState(for: "season-2")
        XCTAssertNotNil(store.requestError)
        await store.retryRequestState(for: "season-1")
        XCTAssertNil(store.requestError)
        XCTAssertNil(bus.lastTitleState)
        XCTAssertEqual(store.requestState(for: tapped), .none)
    }

    /// A follow the server refused with a problem says why, and the seasons
    /// are read again: the request may have changed meanwhile.
    func testAFollowTheServerRefusedReadsTheSeasonsAgain() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, 1)])
        server.followAction = { _ in
            server.answers["season-1"] = Self.requestable(1)
            throw APIv2Error.problem(APIv2Problem(
                type: "https://silo.example/problems/not_found", title: "Not found", status: 404, detail: "",
                instance: nil, errors: nil
            ))
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        await store.toggleFollow(gap)
        XCTAssertEqual(server.reads, ["season-1", "season-1"])
        XCTAssertNotNil(store.requestError)
        XCTAssertEqual(store.requestState(for: gap), .requestable)
    }

    func testARejectedUnfollowHidesAnUnverifiedOfferUntilForegroundRetry() async throws {
        let server = RequestServer(answers: ["season-1": Self.requestedBy(viewer: false, following: true, 1)])
        server.followAction = { _ in
            server.answers["season-1"] = Self.withdrawn(1)
            server.readsFail = true
            throw APIv2Error.problem(APIv2Problem(
                type: "https://silo.example/problems/not_found", title: "Not found", status: 404, detail: "",
                instance: nil, errors: nil
            ))
        }
        let store = requestsStore(server)
        await load(store, "season-1")
        let gap = try gap("s1e2", in: store)
        XCTAssertEqual(store.requestState(for: gap), .notifying)
        await store.toggleFollow(gap)
        XCTAssertNotNil(store.requestError)
        XCTAssertEqual(store.requestState(for: gap), .none)
        server.readsFail = false
        await store.retryDeferredRequests(including: "season-1")
        XCTAssertEqual(server.reads.count, 3)
        XCTAssertEqual(store.requestState(for: gap), .none)
    }

    /// A focused Fold card offers neither Request nor Notify me in the
    /// header: like its chip in the rail, it only folds the run back. The
    /// folded run card still does.
    func testTheHeaderOffersNothingOnAFoldCard() {
        let gaps = (2...5).map { number in
            EpisodeGap(
                seasonId: "season-1", episode: Self.episode("s1e\(number)", number: number, airDate: "2020-01-01"),
                kind: .missing, airDate: Date(timeIntervalSince1970: 0), art: .blank
            )
        }
        let stack = EpisodeGapStack(gaps: gaps)
        for state in [EpisodeGapRequestState.requestable, .notifyMe, .notifying, .notifyPending(following: true)] {
            XCTAssertNil(EpisodeGapHeroButton(entry: .fold(stack), requestState: state), "\(state)")
        }
        XCTAssertEqual(EpisodeGapHeroButton(entry: .stack(stack), requestState: .notifyMe), .notifyMe)
        XCTAssertEqual(EpisodeGapHeroButton(entry: .stack(stack), requestState: .requestable), .request)
        XCTAssertEqual(EpisodeGapHeroButton(entry: .gap(gaps[0]), requestState: .notifying), .notifying)
    }

    /// On someone else's request the header's main button reads Notify me or
    /// Notifying and toggles; while the toggle sends it waits.
    func testTheHeaderOffersNotifyOnSomeoneElsesRequest() {
        XCTAssertEqual(EpisodeGapHeroButton(kind: .missing, requestState: .notifyMe), .notifyMe)
        XCTAssertEqual(EpisodeGapHeroButton(kind: .missing, requestState: .notifying), .notifying)
        XCTAssertEqual(
            EpisodeGapHeroButton(kind: .missing, requestState: .notifyPending(following: true)),
            .notifyPending(following: true)
        )
        XCTAssertEqual(
            [EpisodeGapHeroButton.notifyMe, .notifying, .notifyPending(following: false)].map(\.isEnabled),
            [true, true, false]
        )
        // Focus stays on the button while a request or toggle sends, so it
        // does not jump to the next button (and a toggle's next press can
        // undo it); a press does nothing meanwhile.
        XCTAssertEqual(
            [EpisodeGapHeroButton.airs, .request, .requesting, .requested, .notifyMe, .notifying,
             .notifyPending(following: true)].map(\.keepsFocus),
            [false, true, true, false, true, true, true]
        )
        XCTAssertFalse(EpisodeGapHeroButton.requesting.isEnabled)
    }
}

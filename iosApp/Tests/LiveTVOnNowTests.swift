import SwiftUI
import XCTest
@testable import Silo

/// The landing view of Live TV: a card a channel, read whole from on-now and
/// read again when the schedule moves. What can go wrong is a card that says
/// the wrong thing for its item, a lineup shown half after a refused cursor,
/// and a view that either never refreshes or reads the lineup in a loop.
@MainActor
final class LiveTVOnNowTests: XCTestCase {
    private var scheduler: LiveTVManualScheduler!
    private var t0: Date { LiveTVManualScheduler.epoch }

    override func setUp() async throws {
        scheduler = LiveTVManualScheduler()
    }

    private func decode<T: Decodable>(_ json: String) throws -> T {
        try HTTPClient.makeJSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: The mark beside a title

    func testAProgramCarriesOneMarkAndLiveOnlyWhileItIsOn() throws {
        func program(_ marks: String) throws -> LiveTVProgram {
            try decode(#"{"id":"p","channel_id":"c","start_at":"2026-01-02T17:30:00.000Z","end_at":"2026-01-02T18:30:00.000Z","title":"Match"\#(marks)}"#)
        }
        let all = try program(#","is_live":true,"is_premiere":true,"is_new":true"#)
        let during = all.startAt.addingTimeInterval(60)
        XCTAssertEqual(all.mark(at: during), .live)
        XCTAssertEqual(all.mark(at: all.startAt.addingTimeInterval(-1)), .premiere, "Nothing is live before it starts")
        XCTAssertEqual(all.mark(at: all.endAt), .premiere)
        XCTAssertNil(all.playerMark(at: during), "The player has its own Live mark")
        XCTAssertEqual(try program(#","is_live":false,"is_new":true"#).mark(at: during), .new)
        XCTAssertEqual(try program(#","is_premiere":true"#).playerMark(at: during), .premiere)
        XCTAssertNil(try program("").mark(at: during))
        XCTAssertEqual(try program(#","kind":"sports""#).programKind, .sports)
        XCTAssertNil(try program(#","kind":"hologram""#).programKind, "A server can add kinds")
    }

    func testAScreenReaderSaysTheMarkAfterTheTitle() throws {
        let start = LiveTVManualScheduler.epoch
        var program = LiveTVFixtures.program("p", start: start, end: start.addingTimeInterval(3600))
        (program.isLive, program.isNew, program.subtitle) = (true, true, "Final")
        let block = LiveTVGuideBlock(channelId: "ch", start: program.startAt, end: program.endAt, program: program)
        let format = LiveTVFormat(zone: .gmt, locale: Locale(identifier: "en"))
        let channel = LiveTVChannel(id: "ch", name: "Sport")
        XCTAssertTrue(format.accessibilityLabel(for: block, channel: channel, isOnNow: true).contains("p, Live, Final"))
        XCTAssertTrue(format.accessibilityLabel(for: block, channel: channel, isOnNow: false).contains("p, New, Final"))
    }

    // MARK: A card from the wire

    func testACardOfAnEpisodeOnAirSaysWhatTheItemSays() throws {
        let item: LiveTVOnNowItem = try decode("""
        {"channel":{"id":"ch-8","number":"8","name":"Series Marathon","color":"orange","favorite":true,
                    "logo_url":"https://img.example/logo.webp"},
         "now":{"program":{"id":"p1","channel_id":"ch-8","start_at":"2026-01-02T17:30:00.000Z",
                           "end_at":"2026-01-02T18:30:00.000Z","title":"The Long Voyage","rating":"TV-14",
                           "is_new":true,"media_item_id":"episode:the_long_voyage-s02e05"},
                "summary":{"media_item_id":"episode:the_long_voyage-s02e05","type":"episode","title":"Landfall",
                           "series_title":"The Long Voyage","season_number":2,"episode_number":5,"runtime":52,
                           "content_rating":"TV-MA","genres":["Drama"],"overview":"A storm.",
                           "backdrop_url":"https://img.example/still.webp","backdrop_thumbhash":"3OcRJYB4d3h/iIeHeEh3eIhw+j3A"}},
         "next":{"program":{"id":"p2","channel_id":"ch-8","start_at":"2026-01-02T18:30:00.000Z",
                            "end_at":"2026-01-02T19:10:00.000Z","title":"The Glass Horizon"},
                 "summary":{"media_item_id":"movie:x","type":"movie","title":"The Glass Horizon"}}}
        """)

        let card = LiveTVOnNowCard(item)

        XCTAssertEqual(card.state, .onAir)
        XCTAssertEqual(card.heading, "The Long Voyage")
        XCTAssertEqual(card.episode, .init(season: 2, number: 5, title: "Landfall"))
        XCTAssertEqual(card.rating, "TV-MA", "the catalog's rating comes before the schedule's")
        XCTAssertEqual(card.runtimeMinutes, 52)
        XCTAssertEqual(card.mark(at: try XCTUnwrap(card.start)), .new)
        XCTAssertEqual(card.backdropUrl, "https://img.example/still.webp")
        XCTAssertEqual(card.upNext?.title, "The Glass Horizon")
        XCTAssertEqual(card.channel.color, "orange")
        XCTAssertEqual(card.channel.logoUrl, "https://img.example/logo.webp")
        XCTAssertTrue(card.channel.favorite)

        let at = try XCTUnwrap(card.start).addingTimeInterval(45 * 60)
        XCTAssertEqual(try XCTUnwrap(card.progress(at: at)), 0.75, accuracy: 0.001)
        XCTAssertEqual(card.minutesLeft(at: at), 15)
        // Once the slot is over the card shows no bar and no time left.
        XCTAssertNil(card.progress(at: at.addingTimeInterval(16 * 60)))
        XCTAssertNil(card.minutesLeft(at: at.addingTimeInterval(16 * 60)))
    }

    func testACardWithNoSummaryIsDrawnFromTheProgramAlone() throws {
        let item: LiveTVOnNowItem = try decode("""
        {"channel":{"id":"ch-1","name":"Movies"},
         "now":{"program":{"id":"p1","channel_id":"ch-1","start_at":"2026-01-02T17:30:00.000Z",
                           "end_at":"2026-01-02T19:22:00.000Z","title":"The Glass Horizon","rating":"PG-13"}}}
        """)
        let card = LiveTVOnNowCard(item)

        XCTAssertEqual(card.heading, "The Glass Horizon")
        XCTAssertNil(card.episode)
        XCTAssertEqual(card.rating, "PG-13")
        XCTAssertNil(card.backdropUrl)
        XCTAssertNil(card.upNext)
    }

    func testCardChoosesArtworkAndOnlyUsesTheMatchingPlaceholder() throws {
        var item = item("a")
        var summary = LiveTVProgramSummary(mediaItemId: "movie:1")
        summary.posterUrl = "https://img.example/poster"
        summary.posterThumbhash = "poster-hash"
        summary.backdropThumbhash = "wide-hash"
        var program = try XCTUnwrap(item.now?.program)
        program.imageUrl = "https://img.example/guide"
        item.now = LiveTVOnNowSlot(program: program, summary: summary)
        let poster = LiveTVOnNowCard(item)
        XCTAssertEqual(poster.posterUrl, summary.posterUrl)
        XCTAssertEqual(poster.posterThumbhash, "poster-hash")
        XCTAssertNil(poster.backdropThumbhash)

        item.now?.summary?.backdropUrl = "https://img.example/wide"
        let wide = LiveTVOnNowCard(item)
        XCTAssertEqual(wide.backdropUrl, "https://img.example/wide")
        XCTAssertEqual(wide.backdropThumbhash, "wide-hash")
        XCTAssertNil(wide.posterUrl)

        item.now?.summary = nil
        let guide = LiveTVOnNowCard(item)
        XCTAssertEqual(guide.backdropUrl, "https://img.example/guide")
        XCTAssertNil(guide.posterUrl)
    }

    func testAChannelWithNothingToPlayKeepsItsCard() throws {
        let items: [LiveTVOnNowItem] = try decode("""
        [{"channel":{"id":"ch-9","number":"9","name":"Quiet Signal","color":"not-a-color"},
          "next":{"program":{"id":"p9","channel_id":"ch-9","start_at":"2026-01-02T21:00:00.000Z",
                             "end_at":"2026-01-02T22:00:00.000Z","title":"Late Feature"}}}]
        """)
        let quiet = LiveTVOnNowCard(items[0])

        XCTAssertEqual(quiet.state, .nothingOn)
        XCTAssertNil(quiet.heading)
        XCTAssertNil(quiet.block)
        XCTAssertNil(quiet.progress(at: t0))
        XCTAssertEqual(quiet.upNext?.title, "Late Feature")
    }

    func testTheServersOwnArtworkPathsAreResolvedAgainstTheServerThatAnswered() throws {
        // A server that serves its own artwork answers root-relative paths;
        // one with object storage answers whole URLs. Both must load.
        let json = """
        {"channel":{"id":"ch-1","name":"Movies","logo_url":"/api/v2/artwork/tv-channel-images/ch-1/logo/w300.9b8e.webp?exp=1&sig=a%2Fb"},
         "now":{"program":{"id":"p1","channel_id":"ch-1","start_at":"2026-01-02T17:30:00.000Z",
                           "end_at":"2026-01-02T19:22:00.000Z","title":"The Glass Horizon"},
                "summary":{"media_item_id":"movie:x","type":"movie","title":"The Glass Horizon",
                           "backdrop_url":"/api/v2/artwork/k/backdrop/w780.3f6c.webp?exp=1&sig=c",
                           "poster_url":"https://cdn.example/bucket/poster.webp?X-Amz-Signature=d",
                           "logo_url":"/api/v2/artwork/k/logo/w500.3f6c.webp?exp=1&sig=e"}}}
        """
        let server = try XCTUnwrap(URL(string: "https://silo.example:8443/base/api/v2/tv/on-now?limit=100"))
        let item = try HTTPClient.makeJSONDecoder(artworkServerURL: server)
            .decode(LiveTVOnNowItem.self, from: Data(json.utf8))

        XCTAssertEqual(
            item.channel.logoUrl,
            "https://silo.example:8443/api/v2/artwork/tv-channel-images/ch-1/logo/w300.9b8e.webp?exp=1&sig=a%2Fb"
        )
        XCTAssertEqual(
            item.now?.summary?.backdropUrl, "https://silo.example:8443/api/v2/artwork/k/backdrop/w780.3f6c.webp?exp=1&sig=c"
        )
        XCTAssertEqual(item.now?.summary?.logoUrl, "https://silo.example:8443/api/v2/artwork/k/logo/w500.3f6c.webp?exp=1&sig=e")
        XCTAssertEqual(item.now?.summary?.posterUrl, "https://cdn.example/bucket/poster.webp?X-Amz-Signature=d")
    }

    func testAMonogramIsTheNamesInitialsAndNeverTheNumber() {
        XCTAssertEqual(LiveTVChannel(id: "a", number: "4", name: "Bench Collection").monogram, "BC")
        XCTAssertEqual(LiveTVChannel(id: "b", number: "2", name: "Drama").monogram, "DR")
        XCTAssertEqual(LiveTVChannel(id: "c", number: "3", name: "one series more").monogram, "OS")
    }

    func testGuideSummariesAreKeyedByTheirOwnIdWhateverTheDecoderDoesToKeys() throws {
        // An id with underscores, which a key-rewriting decoder would mangle.
        let page: LiveTVGuidePage = try decode("""
        {"items":[],"lineup_revision":"r","start":"2026-01-02T18:00:00.000Z","end":"2026-01-02T21:00:00.000Z",
         "server_time":"2026-01-02T18:10:00.000Z","timezone":"UTC",
         "summaries":{"movie:the_glass_horizon":{"media_item_id":"movie:the_glass_horizon","type":"movie",
                      "title":"The Glass Horizon","year":2024}}}
        """)
        XCTAssertEqual(page.summaries?["movie:the_glass_horizon"]?.year, 2024)
    }

    // MARK: Reading the pages

    private func item(_ id: String, endsIn seconds: TimeInterval? = 600, at now: Date? = nil) -> LiveTVOnNowItem {
        let now = now ?? scheduler.now
        let channel = LiveTVChannel(id: id, name: "Channel \(id)")
        guard let seconds else { return LiveTVOnNowItem(channel: channel) }
        return LiveTVOnNowItem(
            channel: channel,
            now: LiveTVOnNowSlot(program: LiveTVProgram(
                id: "\(id)-now", channelId: id, startAt: now.addingTimeInterval(-600),
                endAt: now.addingTimeInterval(seconds), title: "On \(id)"
            ))
        )
    }

    private func page(_ items: [LiveTVOnNowItem], next: String? = nil, revision: String = "rev-1") -> LiveTVOnNowPage {
        LiveTVOnNowPage(
            items: items, page: LiveTVPageInfo(hasMore: next != nil, nextCursor: next),
            lineupRevision: revision, serverTime: scheduler.now, timezone: "Europe/Berlin"
        )
    }

    func testHomeUsesOnlyConfiguredFiltersAndStopsAtEachRowsLimit() async throws {
        let rows: [LiveTVHomeRow] = try decode("""
        [
          {"id":"f","source":"favorites","item_limit":2,"title":"Picks","after":"movies","hidden":false,"available":true},
          {"id":"g","source":"group","group":"News","item_limit":1,"title":"","after":"omitted","hidden":false,"available":true},
          {"id":"c","source":"collection","collection_id":"sports","item_limit":1,"title":"Sports","after":"movies","hidden":false,"available":true},
          {"id":"x","source":"collection","item_limit":1,"title":"Missing filter","hidden":false,"available":true},
          {"id":"h","source":"favorites","item_limit":2,"title":"Hidden","hidden":true,"available":true},
          {"id":"u","source":"favorites","item_limit":2,"title":"Unavailable","hidden":false,"available":false}
        ]
        """)
        var requests: [LiveTVOnNowQuery] = []
        let result = await LiveTVHomeRail.load(
            rows: { rows }, supportsLive: true, timeZoneIsSet: true, isCurrent: { true }
        ) { query in
            requests.append(query)
            return self.page([self.item("a"), self.item("b", endsIn: nil), self.item("c")], next: "unused")
        }.rails
        XCTAssertEqual(requests.map(\.limit), [2, 1, 1])
        XCTAssertTrue(requests.allSatisfy { $0.cursor == nil })
        XCTAssertTrue(requests.first?.favoritesOnly == true)
        XCTAssertEqual(requests.dropFirst().first?.listing?.group, "News")
        XCTAssertEqual(requests.last?.collectionId, "sports")
        let favorites = try XCTUnwrap(result.first)
        XCTAssertEqual(favorites.timeZone, TimeZone(identifier: "Europe/Berlin"))
        XCTAssertEqual(favorites.items.map(\.id), ["a", "b"])
        XCTAssertEqual(favorites.destination, LiveTVHomeDestination(favoritesOnly: true))
        XCTAssertEqual(favorites.opening(item("a")).channel?.id, "a")
        XCTAssertNil(favorites.opening(item("b", endsIn: nil)).channel)
        let movies: ResolvedSection = try decode(#"{"id":"movies","section_type":"movies","title":"Movies"}"#)
        XCTAssertEqual(HomeFeedSlot.layout([movies], with: result).map(\.id),
                       ["tv-home/g", "movies", "tv-home/f", "tv-home/c"])
    }

    func testHomeDropsAnOutgoingProfileAndSkipsUnsupportedStations() async throws {
        let row = LiveTVHomeRow(id: "f", title: "", source: "favorites", itemLimit: 2, hidden: false, available: true)
        var live = item("stream")
        live.channel.mode = "live"
        let answer = page([live, item("scheduled")])
        let supported = await LiveTVHomeRail.load(
            rows: { [row] }, supportsLive: true, timeZoneIsSet: false, isCurrent: { true }
        ) { _ in answer }.rails
        XCTAssertEqual(supported.first?.timeZone, TimeZone.current)
        let expected = live.channel.supportsPlayback ? ["stream", "scheduled"] : ["scheduled"]
        XCTAssertEqual(supported.first?.items.map(\.id), expected)
        let scheduled = await LiveTVHomeRail.load(
            rows: { [row] }, supportsLive: false, timeZoneIsSet: false, isCurrent: { true }
        ) { _ in answer }.rails
        XCTAssertEqual(scheduled.first?.items.map(\.id), ["scheduled"])
        var current = true
        let stale = await LiveTVHomeRail.load(
            rows: { [row] }, supportsLive: true, timeZoneIsSet: false, isCurrent: { current }
        ) { _ in
            current = false
            return answer
        }
        XCTAssertTrue(stale.rails.isEmpty)
    }

    func testAFailedRefreshKeepsTheRowsOnHomeAndIsTriedAgainSoon() async throws {
        let favorites = LiveTVHomeRow(id: "f", title: "Picks", source: "favorites", itemLimit: 2, hidden: false, available: true)
        let sports = LiveTVHomeRow(id: "s", title: "", source: "collection", collectionId: "sports", itemLimit: 2,
                                   hidden: false, available: true)
        func load(
            _ previous: [LiveTVHomeRail], rowsFail: Error? = nil, favoritesFail: Error? = nil, sportsFail: Error? = nil
        ) async -> (rails: [LiveTVHomeRail], failed: Bool) {
            await LiveTVHomeRail.load(
                rows: { if let rowsFail { throw rowsFail } else { return [favorites, sports] } }, previous: previous,
                supportsLive: true, timeZoneIsSet: true, isCurrent: { true }
            ) { query in
                if let failure = query.favoritesOnly ? favoritesFail : sportsFail { throw failure }
                return self.page([self.item(query.favoritesOnly ? "a" : "b")])
            }
        }
        let first = await load([])
        XCTAssertEqual(first.rails.map(\.row.id), ["f", "s"])
        XCTAssertFalse(first.failed)

        let timeout = await load(first.rails, rowsFail: LiveTVFixtures.unreachable)
        XCTAssertEqual(timeout.rails, first.rails)
        XCTAssertTrue(timeout.failed)
        let oneRow = await load(first.rails, favoritesFail: LiveTVFixtures.unreachable)
        XCTAssertEqual(oneRow.rails.first, first.rails.first, "In its place, before the row that did answer")
        XCTAssertEqual(oneRow.rails.count, 2)
        XCTAssertTrue(oneRow.failed)

        // Rows that are gone, or not allowed any more, do go.
        let removed = await load(first.rails, sportsFail: LiveTVFixtures.notFound)
        XCTAssertEqual(removed.rails.map(\.row.id), ["f"])
        XCTAssertFalse(removed.failed)
        let disabled = await load(first.rails, rowsFail: LiveTVFixtures.problem("capability_disabled", status: 409))
        XCTAssertTrue(disabled.rails.isEmpty)
    }

    func testHomeRowsNeedBothAccessAndAnExplicitCapability() async throws {
        let answers: [LiveTVCapabilities] = try decode("""
        [{"state":"available","revision":"old","allowed":true},
         {"state":"available","revision":"yes","allowed":true,"home_rows":true},
         {"state":"available","revision":"no","allowed":false,"home_rows":true}]
        """)
        var index = 0
        let feature = LiveTVFeatureStore {
            defer { index += 1 }
            return answers[index]
        }
        await feature.refresh()
        XCTAssertNil(feature.homeRowsRevision)
        await feature.refresh()
        XCTAssertEqual(feature.homeRowsRevision, "yes")
        feature.invalidateRead()
        XCTAssertTrue(feature.isEnabled)
        XCTAssertNil(feature.homeRowsRevision)
        await feature.refresh()
        XCTAssertNil(feature.homeRowsRevision)
    }

    func testEveryPageIsReadOneAfterTheOtherInLineupOrder() async throws {
        var queries: [LiveTVOnNowQuery] = []
        let answer = try await LiveTVOnNowLoader.load(LiveTVOnNowRequest(favoritesOnly: true, backdropWidth: 640)) { query in
            queries.append(query)
            return query.cursor == nil ? self.page([self.item("a"), self.item("b")], next: "c1") : self.page([self.item("c")])
        }

        XCTAssertEqual(answer.items.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(queries.map(\.cursor), [nil, "c1"])
        XCTAssertEqual(queries.map(\.limit), [100, 100])
        XCTAssertTrue(queries.allSatisfy { $0.favoritesOnly && $0.backdropWidth == 640 })
    }

    func testARefusedCursorStartsAgainAndReplacesWhatWasRead() async throws {
        // The lineup changed between the first page and the second: the
        // first read's channels must not survive into the answer.
        var reads = 0
        let answer = try await LiveTVOnNowLoader.load(LiveTVOnNowRequest()) { query in
            reads += 1
            switch (reads, query.cursor) {
            case (1, nil): return self.page([self.item("old-a"), self.item("old-b")], next: "stale")
            case (2, "stale"?): throw LiveTVFixtures.problem("invalid_cursor", status: 400)
            case (3, nil): return self.page([self.item("new-a")], next: "fresh", revision: "rev-2")
            default: return self.page([self.item("new-b")], revision: "rev-2")
            }
        }

        XCTAssertEqual(answer.items.map(\.id), ["new-a", "new-b"])
        XCTAssertEqual(answer.lineupRevision, "rev-2")
        XCTAssertEqual(reads, 4)
    }

    func testAPageThatPromisesMoreWithNoCursorFailsTheRead() async {
        do {
            _ = try await LiveTVOnNowLoader.load(LiveTVOnNowRequest()) { _ in
                LiveTVOnNowPage(
                    items: [self.item("a")], page: LiveTVPageInfo(hasMore: true, nextCursor: nil),
                    lineupRevision: "rev-1", serverTime: self.scheduler.now, timezone: "UTC"
                )
            }
            XCTFail("a lineup with channels missing must not load as if it were whole")
        } catch {
            XCTAssertEqual(error as? LiveTVGuideLoader.ReadError, .pagingDidNotEnd)
        }
    }

    func testACursorThatKeepsBeingRefusedFailsTheRead() async {
        var reads = 0
        do {
            _ = try await LiveTVOnNowLoader.load(LiveTVOnNowRequest()) { query in
                reads += 1
                if query.cursor != nil { throw LiveTVFixtures.problem("invalid_cursor", status: 400) }
                return self.page([self.item("a")], next: "stale")
            }
            XCTFail("the read should have failed")
        } catch {
            XCTAssertEqual(LiveTVRefusal(error), .invalidCursor)
        }
        XCTAssertEqual(reads, 2 * (LiveTVGuideLoader.maxCursorRestarts + 1))
    }

    private func client(_ stub: APIv2TestStub) async throws -> APIv2Client {
        let name = "LiveTVOnNowTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl("https://tv.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile")
        return APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens,
                           isUpdateRequired: { false })
    }

    func testListsAskForPlayableChannelsAndTheLineupStartsAgainWhenItChanges() async throws {
        let stub = APIv2TestStub()
        let client = try await client(stub)
        let channels = "/api/v2/tv/channels"
        func page(_ id: String, next: String?, _ revision: String) -> APIv2TestStub.Reply {
            let more = next.map { #"{"has_more":true,"next_cursor":"\#($0)"}"# } ?? #"{"has_more":false}"#
            return .json(200, #"{"items":[{"id":"\#(id)","name":"\#(id)"}],"page":\#(more),"lineup_revision":"\#(revision)"}"#)
        }
        let refused = APIv2TestStub.Reply.json(400, #"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_cursor","title":"T","status":400,"detail":"D"}"#)
        stub.sequence(path: channels, [
            page("old", next: "stale", "1"), refused,
            page("older", next: "c1", "2"), page("moved", next: nil, "3"),
            page("a", next: "c2", "3"), page("b", next: nil, "3"),
        ])
        let lineup = try await client.liveTVChannels()
        XCTAssertEqual(lineup.items.map(\.id), ["a", "b"])
        XCTAssertEqual(lineup.lineupRevision, "3")

        let times = #""server_time":"2026-01-02T18:00:00.000Z","timezone":"UTC","lineup_revision":"3""#
        stub.reply(path: "/api/v2/tv/on-now", 200, #"{"items":[],\#(times)}"#)
        stub.reply(path: "/api/v2/tv/guide", 200,
                   #"{"items":[],"start":"2026-01-02T18:00:00.000Z","end":"2026-01-02T19:00:00.000Z",\#(times)}"#)
        _ = try await client.liveTVOnNowPage(LiveTVOnNowQuery(limit: 1))
        _ = try await client.liveTVGuidePage(LiveTVGuideQuery(start: t0, end: t0.addingTimeInterval(3600), limit: 1))
        #if os(macOS)
        let mode: String? = "scheduled"
        #else
        let mode: String? = nil
        #endif
        XCTAssertEqual(stub.requests.count, 8)
        for request in stub.requests { XCTAssertEqual(request.query["mode"], mode, request.path) }

        // One channel is asked for by its id, whatever its mode.
        _ = try await client.liveTVOnNowPage(LiveTVOnNowQuery(limit: 1, channelId: "a"))
        XCTAssertNil(stub.requests.last?.query["mode"])
    }

    func testAProgramReadSendsArtworkSizesOnlyWhenAsked() async throws {
        let stub = APIv2TestStub()
        let client = try await client(stub)
        stub.reply(path: "/api/v2/tv/programs/p1", 200,
                   #"{"id":"p1","channel_id":"a","start_at":"2026-01-02T18:00:00Z","end_at":"2026-01-02T19:00:00Z","title":"T"}"#)
        // An older server refuses a read with a parameter it does not know.
        _ = try await client.liveTVProgram(id: "p1", sizesArtwork: false)
        XCTAssertEqual(stub.requests.last?.query, [:])
        _ = try await client.liveTVProgram(id: "p1", sizesArtwork: true)
        XCTAssertEqual(stub.requests.last?.query, ["poster_width": "352", "backdrop_width": "640"])
    }

    // MARK: When it is read again

    /// A store over a server whose on-now answers `items()`.
    private final class Server {
        var items: () -> [LiveTVOnNowItem] = { [] }
        var supportsLive = false
        var revision = "rev-1"
        var onNowQueries: [LiveTVOnNowQuery] = []
        var collections: [LiveTVCollection] = []
        var collectionMembers: [String: Set<String>] = [:]
        var favoriteWrites = 0
        var onNowFailure: Error?
        var guideQueries = 0
        var guideGroups: [String?] = []
        var guideKinds: [LiveTVProgramKind?] = []
        var onNowAnswer: ((LiveTVOnNowQuery) throws -> LiveTVOnNowPage)?
        /// While true an On Now read waits, holding the answer it had
        /// worked out when it was asked.
        var holdsOnNow = false
        var favorites: [String: Bool] = [:]
        var favoriteLog: [String] = []
        var favoriteFailure: Error?
        var hiddenChannel: LiveTVChannel?
        var channelFailure: Error?
        var beforeHiddenReply: (() async -> Void)?
        var beforeSettingsReply: (() async -> Void)?
        var settingsFailure: Error?
        var saveFailure: Error?
        var lastChannelId: String?
        var holdFirstFavorite = false
        var refusedFavoriteCall: Int?
        var loseWriteResponse = false
        /// Seconds each favorite write takes, by call.
        var favoriteDelays: [Int] = []

        /// The lineup as the server holds it now, favorites included.
        func current() -> [LiveTVOnNowItem] {
            var items = self.items()
            for index in items.indices where favorites[items[index].id] != nil {
                items[index].channel.favorite = favorites[items[index].id] ?? false
            }
            return items
        }
    }

    private func store(_ server: Server) -> LiveTVStore {
        let scheduler = self.scheduler!
        return LiveTVStore(
            service: LiveTVService(
                channels: { LiveTVChannelList(items: server.current().map(\.channel), lineupRevision: server.revision) },
                supportsLive: { server.supportsLive },
                collections: { _ in LiveTVCollectionList(items: server.collections, lineupRevision: server.revision) },
                guidePage: { query in
                    server.guideQueries += 1
                    server.guideGroups.append(query.listing?.group)
                    server.guideKinds.append(query.listing?.kind)
                    let scope = query.collectionId.flatMap { server.collectionMembers[$0] }
                    return LiveTVGuidePage(
                        items: server.current().filter { scope?.contains($0.id) ?? true }.map { LiveTVGuideRow(channel: $0.channel, cells: []) },
                        lineupRevision: server.revision, start: query.start, end: query.end,
                        serverTime: scheduler.now, timezone: "Europe/Berlin"
                    )
                },
                onNowPage: { query in
                    server.onNowQueries.append(query)
                    if let failure = server.onNowFailure { throw failure }
                    if let answer = server.onNowAnswer { return try answer(query) }
                    // The answer is what the server knew when it was asked.
                    let scope = query.collectionId.flatMap { server.collectionMembers[$0] }
                    let items = server.current().filter { scope?.contains($0.id) ?? true }
                    let revision = server.revision
                    while server.holdsOnNow { try? await Task.sleep(for: .milliseconds(2)) }
                    return LiveTVOnNowPage(
                        items: items, lineupRevision: revision, serverTime: scheduler.now, timezone: "Europe/Berlin"
                    )
                },
                program: { _ in throw LiveTVFixtures.notFound },
                channel: { id in
                    if let failure = server.channelFailure { throw failure }
                    if let hidden = server.hiddenChannel, hidden.id == id {
                        await server.beforeHiddenReply?()
                        return hidden
                    }
                    guard let channel = server.current().first(where: { $0.id == id })?.channel else {
                        throw LiveTVFixtures.notFound
                    }
                    return channel
                },
                tune: { _ in throw LiveTVFixtures.notFound },
                setFavorite: { channelId, favorite in
                    let call = server.favoriteWrites
                    server.favoriteWrites += 1
                    if call < server.favoriteDelays.count {
                        try? await Task.sleep(for: .milliseconds(server.favoriteDelays[call]))
                    }
                    while call == 0 && server.holdFirstFavorite { await Task.yield() }
                    if call == server.refusedFavoriteCall { throw LiveTVFixtures.unreachable }
                    if let failure = server.favoriteFailure { throw failure }
                    server.favorites[channelId] = favorite
                    if server.loseWriteResponse { throw URLError(.timedOut) }
                    server.favoriteLog.append("\(channelId):\(favorite)")
                    server.revision += "+"
                },
                setCollectionHidden: { _, _ in },
                readSettings: {
                    if let failure = server.settingsFailure { throw failure }
                    let answer = LiveTVSettings(lastChannelId: server.lastChannelId)
                    await server.beforeSettingsReply?()
                    return answer
                },
                writeLastChannel: { id in
                    if let failure = server.saveFailure { throw failure }
                    server.lastChannelId = id
                },
                observeEvents: { _ in }
            ),
            scheduler: scheduler
        )
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    private func opened(_ server: Server) async -> LiveTVStore {
        let store = store(server)
        store.activate()
        await store.openLineup()
        store.showOnNow()
        await settle()
        return store
    }

    func testChannelChoicesRespectPlatformPlaybackSupport() async throws {
        let live = try JSONDecoder().decode(LiveTVChannel.self, from: Data(
            #"{"id":"stream","name":"News","mode":"live","listed":true}"#.utf8
        ))
        let scheduled = try JSONDecoder().decode(LiveTVChannel.self, from: Data(
            #"{"id":"library","name":"Movies","mode":"scheduled","listed":true}"#.utf8
        ))
        for lineup in [[live, scheduled], [live], []] {
            let server = Server()
            server.items = { lineup.map { LiveTVOnNowItem(channel: $0) } }
            server.lastChannelId = lineup.first?.id
            let store = await opened(server)
            store.showGuide()
            store.openChannelList()
            await settle()

            #if os(macOS)
            let expected = lineup.filter { $0.id == scheduled.id }.map(\.id)
            #else
            let expected = lineup.map(\.id)
            #endif
            XCTAssertEqual(store.onNow?.items.map(\.id), expected)
            XCTAssertEqual(store.guide?.rows.map(\.id), expected)
            XCTAssertEqual(store.lineupOnNow?.items.map(\.id), expected)
            XCTAssertEqual(store.startChannelId, expected.first)
            let resolved = await store.resolveChannel(live.id)
            XCTAssertEqual(resolved?.id, expected.first { $0 == live.id })
            XCTAssertNil(store.neighbour(of: scheduled.id, step: 1))
            store.closeChannelList()
            store.deactivate()
        }
    }

    func testHomeOpensTheLatestScopeOnceAndDropsAnOldProfilesSelection() {
        let store = store(Server())
        let channel = LiveTVChannel(id: "station", name: "Studio")
        store.search("yesterday")
        store.requestHomeDestination(LiveTVHomeDestination(channel: channel))
        store.requestHomeDestination(LiveTVHomeDestination(favoritesOnly: true))
        XCTAssertEqual(store.homeRequestID, 2)
        XCTAssertEqual(store.takeHomeDestination(), LiveTVHomeDestination(favoritesOnly: true))
        XCTAssertEqual(store.filter, .favorites)
        XCTAssertEqual(store.listing.search, "")
        XCTAssertNil(store.takeHomeDestination())

        store.requestHomeDestination(LiveTVHomeDestination(collectionId: "local", channel: channel))
        XCTAssertEqual(store.takeHomeDestination()?.channel, channel)
        XCTAssertEqual(store.filter, .collection("local"))
        store.requestHomeDestination(LiveTVHomeDestination(channel: channel))
        store.reset()
        XCTAssertNil(store.takeHomeDestination())
        XCTAssertEqual(store.filter, .all)
    }

    #if os(tvOS)
    func testClearingAnEmptySearchReturnsToTheSameChannelScope() {
        let store = store(Server())
        store.setFilter(.favorites)
        store.search("no matches")
        store.clearTVSearchOrFilters()
        XCTAssertEqual(store.listing.search, "")
        XCTAssertEqual(store.filter, .favorites)
        store.clearTVSearchOrFilters()
        XCTAssertEqual(store.filter, .all)

        store.setFilter(.all, group: "Drama")
        store.search("no matches")
        store.clearTVSearchOrFilters()
        XCTAssertEqual(store.listing.group, "Drama")
        XCTAssertEqual(store.listing.search, "")

        store.setFilter(.collection("Family"))
        store.search("no matches")
        store.clearTVSearchOrFilters()
        XCTAssertEqual(store.filter, .collection("Family"))
        XCTAssertEqual(store.listing.search, "")
    }
    #endif

    func testProgramKindNarrowsBothViewsAndIsReadAgainWhileOnScreen() async {
        let server = Server()
        let store = await opened(server)
        defer { store.deactivate() }
        store.setFilter(.favorites)
        store.setKind(.sports)
        store.showOnNow()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.filter, .favorites, "The type narrows the choice and does not replace it")
        XCTAssertEqual(server.onNowQueries.last?.listing?.kind, .sports)

        func ticks() async -> Int {
            let before = server.onNowQueries.count
            for _ in 0..<4 { scheduler.advance(by: LiveTVStore.clockTick); await settle() }
            return server.onNowQueries.count - before
        }
        let hidden = await ticks()
        XCTAssertEqual(hidden, 0, "Nobody sees the list")
        store.noteKindList(.guide, onScreen: true)
        let shown = await ticks()
        XCTAssertGreaterThan(shown, 0, "A match that starts on another channel is in no row that is held")

        store.showGuide()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(server.guideKinds.last, .sports)
        store.clearFilters()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(server.guideKinds.last, .some(nil))
    }

    func testAListOfOneKindSurvivesGettingShorterAndAnAnswerThatCameTooLate() async throws {
        let server = Server()
        server.supportsLive = true
        server.items = { ["a", "b", "c"].map { LiveTVOnNowItem(channel: LiveTVChannel(id: $0, name: $0)) } }
        let store = await opened(server)
        defer { store.deactivate() }
        let all = server.current()
        func page(_ items: [LiveTVOnNowItem], from start: Int, partial: Bool = false) throws -> LiveTVOnNowPage {
            var page = LiveTVOnNowPage(items: items, lineupRevision: server.revision, serverTime: scheduler.now, timezone: "Europe/Berlin")
            page.position = try decode(#"{"offset":\#(start),"total":\#(items.count)}"#)
            page.searchPartial = partial
            return page
        }
        func readAgain() async {
            for _ in 0..<3 { scheduler.advance(by: LiveTVStore.clockTick); await settle() }
        }
        store.noteKindList(.guide, onScreen: true)
        // The list opened further down.
        server.onNowAnswer = { _ in try page(all, from: 60) }
        store.setKind(.sports)
        store.showOnNow()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.onNow?.startOffset, 60)

        server.onNowAnswer = { _ in try page([], from: 60, partial: true) }
        await readAgain()
        XCTAssertEqual(store.onNow?.items.count, all.count, "The server did not say that nothing is on")

        server.onNowAnswer = { ($0.listing?.offset ?? 0) > 0 ? try page([], from: 60) : try page(all, from: 0) }
        await readAgain()
        XCTAssertEqual(store.onNow?.startOffset, 0)
        XCTAssertEqual(store.onNow?.items.count, all.count)
    }

    func testHomeGroupScopesBothViewsAndThePlayerUntilCleared() async {
        let server = Server()
        let store = await opened(server)
        defer { store.closeChannelList(); store.deactivate() }
        store.requestHomeDestination(LiveTVHomeDestination(group: "Drama"))
        _ = store.takeHomeDestination()
        store.showGuide()
        store.openChannelList()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.listing.group, "Drama")
        XCTAssertEqual(server.guideGroups.compactMap { $0 }.last, "Drama")
        XCTAssertEqual(server.onNowQueries.last?.listing?.group, "Drama")
        store.clearFilters()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertNil(server.guideGroups.last ?? nil)
        XCTAssertNil(server.onNowQueries.last?.listing?.group)
    }

    func testPlayerReadsLinkedCollectionsByIDAndRestoresAllAfterHide() async {
        let server = Server()
        server.items = { [self.item("one"), self.item("two")] }
        let linked = LiveTVCollection(id: "source", name: "News", channelIds: [], channelCount: 1, hidden: false)
        let local = LiveTVCollection(id: "local", name: "Films", channelIds: ["two"], hidden: false)
        server.collections = [linked, local]
        server.collectionMembers = [linked.id: ["one"], local.id: ["two"]]
        let store = await opened(server)
        defer { store.closeChannelList(); store.deactivate() }
        store.openChannelList()
        await settle()
        store.setFilter(.collection(linked.id))
        await settle()
        XCTAssertEqual(store.lineupOnNow?.items.map(\.id), ["one"])
        XCTAssertEqual(store.channelBrowserItems(search: "one")?.map(\.id), ["one"])
        store.setFilter(.collection(local.id))
        await settle()
        XCTAssertEqual(store.channelBrowserItems(search: "")?.map(\.id), ["two"])
        store.setFilter(.collection(linked.id))
        await settle()
        await store.hideCollection(linked)
        await settle()
        XCTAssertEqual(store.filter, .all)
        XCTAssertEqual(store.channelBrowserItems(search: "")?.map(\.id), ["one", "two"])
    }

    func testFallbackChannelListCombinesSearchAndFavoritesWithoutRevealingHiddenStations() async {
        let server = Server()
        let news = LiveTVChannel(id: "one", number: "7", name: "Harbor News", favorite: true)
        let film = LiveTVChannel(id: "two", number: "8", name: "Harbor Cinema")
        let hidden = LiveTVChannel(id: "unlisted", name: "Harbor Sports", listed: false)
        server.items = { [news, film, hidden].map { LiveTVOnNowItem(channel: $0) } }
        let store = await opened(server)
        defer { store.deactivate() }
        XCTAssertEqual(store.channelBrowserItems(search: "harbor")?.map(\.id), ["one", "two"])
        store.setFilter(.favorites)
        XCTAssertEqual(store.channelBrowserItems(search: "7 news")?.map(\.id), ["one"])
        XCTAssertEqual(store.channelBrowserItems(search: "cinema")?.map(\.id), [])
        store.clearFilters()
        XCTAssertEqual(store.channelBrowserItems(search: "")?.map(\.id), ["one", "two"])
    }

    func testWatchCanRestoreAHiddenScheduledChannel() async {
        let server = Server()
        server.items = { [] }
        server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        server.lastChannelId = "hidden"
        let store = await opened(server)
        XCTAssertEqual(store.startChannelId, "hidden")
        store.reset()
        XCTAssertNil(store.startChannelId)
        store.deactivate()
    }

    func testRepeatingTheSavedChannelDoesNotOverrideASettingsReply() async {
        let server = Server()
        server.lastChannelId = "news"
        let store = store(server)
        await store.loadSettings()

        server.lastChannelId = "movies"
        server.beforeSettingsReply = {
            server.beforeSettingsReply = nil
            await store.rememberChannel("news")
        }
        await store.loadSettings()

        XCTAssertEqual(server.lastChannelId, "movies")
        XCTAssertEqual(store.settings.lastChannelId, "movies")
    }

    func testSettingsUseTheNewestSuccessfulRead() async {
        let server = Server()
        let store = store(server)
        for failure: Error? in [LiveTVFixtures.unreachable, CancellationError(), nil] {
            store.reset()
            server.lastChannelId = "first"
            server.beforeSettingsReply = {
                server.beforeSettingsReply = nil
                server.lastChannelId = "second"
                server.settingsFailure = failure
                await store.loadSettings()
                server.settingsFailure = nil
            }
            await store.loadSettings()
            XCTAssertEqual(store.settings.lastChannelId, failure == nil ? "second" : "first")
        }
    }

    #if os(macOS)
    func testWatchKeepsTheHiddenStationThroughATemporaryLookupFailure() async {
        let server = Server()
        let listed = item("listed")
        server.items = { [listed] }
        server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        server.lastChannelId = "hidden"
        let store = await opened(server)
        defer { store.deactivate() }
        XCTAssertEqual(store.startChannelId, "hidden")

        server.channelFailure = LiveTVFixtures.unreachable
        await store.openLineup()
        XCTAssertEqual(store.startChannelId, "hidden")
        XCTAssertEqual(store.startChannelName, "Movies")
        XCTAssertNil(store.actionFailure)
        let offline = await store.resolveStartChannel()
        XCTAssertEqual(store.actionFailure, .watch)
        XCTAssertNil(offline, "Watch must not switch to another station on a failed read")

        server.channelFailure = nil
        let retried = await store.resolveStartChannel()
        XCTAssertEqual(retried?.id, "hidden")
        XCTAssertNil(store.actionFailure)
        server.hiddenChannel = nil
        await store.openLineup()
        XCTAssertEqual(store.startChannelId, "listed", "A confirmed 404 retires the saved choice")
        XCTAssertEqual(store.startChannelName, listed.channel.displayName)
    }

    func testWatchPrefersTheHiddenChannelJustTunedUntilItBecomesUnsupported() async {
        let server = Server()
        let listed = item("listed")
        server.items = { [listed] }
        server.lastChannelId = "listed"
        server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        let store = await opened(server)
        defer { store.deactivate() }

        server.beforeSettingsReply = {
            server.beforeSettingsReply = nil
            await store.rememberChannel("hidden")
        }
        await store.loadSettings()
        XCTAssertEqual(store.startChannelId, "hidden")
        server.hiddenChannel?.mode = "live"
        let unsupported = await store.resolveStartChannel()
        XCTAssertNil(unsupported)
        XCTAssertEqual(store.startChannelId, "listed")
    }

    func testWatchUsesTheChannelAtActivationAndFollowsANewerGuideRead() async {
        let server = Server()
        let listed = item("listed")
        server.items = { [listed] }
        server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        let store = await opened(server)
        defer { store.deactivate() }

        // The button first appears with the listed station. The saved
        // station resolves before the button action runs.
        XCTAssertEqual(store.startChannelId, "listed")
        let activate = { await store.resolveStartChannel() }
        server.lastChannelId = "hidden"
        await store.openLineup()
        let selected = await activate()
        XCTAssertEqual(selected?.id, "hidden")

        // While Watch is suspended, re-enter the guide and get a fresher
        // answer for the same station. Only the new answer may be played.
        server.beforeHiddenReply = {
            server.beforeHiddenReply = nil
            server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Updated", listed: false)
            await store.openLineup()
        }
        let refreshed = await activate()
        XCTAssertEqual(refreshed?.name, "Updated")
        XCTAssertEqual(store.startChannelName, "Updated")
        XCTAssertNil(store.actionFailure)
    }

    func testNewTuneRetiresPendingWatchEvenWhenSavingFails() async {
        let server = Server()
        server.lastChannelId = "hidden"
        server.hiddenChannel = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        let store = await opened(server)
        defer { store.deactivate() }

        server.beforeHiddenReply = {
            server.beforeHiddenReply = nil
            server.saveFailure = LiveTVFixtures.unreachable
            await store.rememberChannel("other")
        }
        let old = await store.resolveStartChannel()
        XCTAssertNil(old)
        XCTAssertNil(store.actionFailure)
        XCTAssertEqual(store.startChannelId, "hidden", "A failed write keeps the last saved choice")
    }

    func testLateWatchAnswerCannotRestoreAChannelAfterANewerRefusalOrProfileReset() async {
        let server = Server()
        let listed = item("listed")
        server.items = { [listed] }
        let hidden = LiveTVChannel(id: "hidden", name: "Movies", listed: false)
        server.hiddenChannel = hidden
        server.lastChannelId = hidden.id
        let store = await opened(server)
        defer { store.deactivate() }

        server.beforeHiddenReply = {
            server.beforeHiddenReply = nil
            server.hiddenChannel = nil
            await store.openLineup()
        }
        let removed = await store.resolveStartChannel()
        XCTAssertNil(removed)
        XCTAssertEqual(store.actionFailure, .watch)
        XCTAssertEqual(store.startChannelId, "listed")

        server.hiddenChannel = hidden
        await store.openLineup()
        server.beforeHiddenReply = {
            server.beforeHiddenReply = nil
            store.reset()
        }
        let stale = await store.resolveStartChannel()
        XCTAssertNil(stale)
        XCTAssertNil(store.startChannelId)
        XCTAssertNil(store.startChannelName)
        XCTAssertNil(store.actionFailure)
    }
    #endif

    func testEveryEventThatMovesWhatIsOnReadsOnNowAgain() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        XCTAssertEqual(server.onNowQueries.count, 1)

        func after(_ event: LiveTVEvent) async -> Int {
            let before = server.onNowQueries.count
            store.handle(event)
            scheduler.advance(by: 1)
            await settle()
            return server.onNowQueries.count - before
        }

        // A schedule change, whatever the revision.
        var reads = await after(LiveTVEvent(kind: .guideChanged, lineupRevision: "rev-1"))
        XCTAssertEqual(reads, 1)
        // A reconnect.
        reads = await after(LiveTVEvent(kind: .snapshot, lineupRevision: "rev-1"))
        XCTAssertEqual(reads, 1)
        // A lineup change with the revision already held changes nothing.
        reads = await after(LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-1"))
        XCTAssertEqual(reads, 0)
        // One with a new revision does.
        server.revision = "rev-2"
        reads = await after(LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-2"))
        XCTAssertEqual(reads, 1)
        store.deactivate()
    }

    func testAGuideChangeRightAfterThisProfilesOwnFavoriteIsNotDroppedAsItsEcho() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)

        await store.setFavorite(channelId: "a", favorite: true)
        await settle()
        let afterWrite = server.onNowQueries.count
        XCTAssertEqual(afterWrite, 2, "the write reads On Now once itself")

        // Within a second of the write, with the revision the write left:
        // a schedule rebuild the server folded into the same event.
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: store.lineupRevision))
        scheduler.advance(by: 1)
        await settle()

        XCTAssertEqual(server.onNowQueries.count, afterWrite + 1)
        store.deactivate()
    }

    func testOnNowIsReadAgainWhenTheFirstProgramOnScreenEndsAndNoSoonerThanTheFloor() async {
        let server = Server()
        let opening = scheduler.now
        // "a" ends in 5 s (a channel of clips), "b" in 90 s, "c" in 8 s but off screen.
        server.items = { [
            self.item("a", endsIn: 5, at: opening), self.item("b", endsIn: 90, at: opening),
            self.item("c", endsIn: 8, at: opening),
        ] }
        let store = await opened(server)
        store.noteOnNowCard("a", visible: true)
        store.noteOnNowCard("b", visible: true)

        scheduler.advance(by: LiveTVOnNowRefresh.floor - 1)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 1, "not before the floor, though a program ended at 5 s")

        scheduler.advance(by: 2)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 2)

        // With only "b" on screen the next read waits for its end.
        store.noteOnNowCard("a", visible: false)
        scheduler.advance(by: 40)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 2)
        scheduler.advance(by: 32)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 3)
        store.deactivate()
    }

    /// The cards start over when their number of columns changes.
    func testACardReplacedByANewOneIsStillOnScreen() async {
        let server = Server()
        let opening = scheduler.now
        server.items = { [self.item("a", endsIn: 30, at: opening)] }
        let store = await opened(server)
        store.noteOnNowCard("a", visible: true)
        store.noteOnNowCard("a", visible: true)
        store.noteOnNowCard("a", visible: false)

        scheduler.advance(by: 31)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 2, "read again when its program ends")
        store.deactivate()
    }

    #if os(iOS) || os(tvOS)
    /// Nothing else on screen shows the channel, so only the list's own row
    /// can ask for the next program.
    func testThePlayersListReadsAgainWhenAProgramInItEnds() async throws {
        let server = Server()
        let opening = scheduler.now
        server.supportsLive = true
        server.items = { [self.item("a", endsIn: 30, at: opening)] }
        let store = await opened(server)
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: LiveTVChannelBrowser(store: store, channelID: "a", select: { _ in }))
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(300))

        let before = server.onNowQueries.count
        scheduler.advance(by: 31)
        await settle()
        XCTAssertEqual(server.onNowQueries.count - before, 1)
        window.isHidden = true
        store.deactivate()
    }

    /// The player's list counts its rows only with live channels, which can be
    /// switched on or off while it is up. A card behind it keeps its count.
    func testThePlayersListGivesBackOnlyTheRowsItCounted() async throws {
        for (opens, closes) in [(false, false), (true, false), (false, true), (true, true)] {
            for behind in [true, false] {
                let server = Server()
                let opening = scheduler.now
                server.supportsLive = opens
                server.items = { [self.item("a", endsIn: 30, at: opening)] }
                let store = await opened(server)
                if behind { store.noteOnNowCard("a", visible: true) }

                let window = try makeTestWindow(frame: UIScreen.main.bounds)
                let host = UIHostingController(rootView: AnyView(LiveTVChannelBrowser(store: store, channelID: "a", select: { _ in })))
                window.rootViewController = host
                window.isHidden = false
                try await Task.sleep(for: .milliseconds(300))
                server.supportsLive = closes
                host.rootView = AnyView(EmptyView())
                try await Task.sleep(for: .milliseconds(300))
                window.isHidden = true

                let before = server.onNowQueries.count
                scheduler.advance(by: 31)
                await settle()
                XCTAssertEqual(server.onNowQueries.count - before, behind ? 1 : 0, "\(opens) to \(closes)")
                store.deactivate()
            }
        }
    }
    #endif

    func testAFailedRefreshIsTriedAgainWhileItsCardsAreOnScreen() async {
        let server = Server()
        let opening = scheduler.now
        server.items = { [self.item("a", endsIn: 30, at: opening)] }
        let store = await opened(server)
        store.noteOnNowCard("a", visible: true)

        // The read at the program's end fails.
        server.onNowFailure = LiveTVFixtures.unreachable
        scheduler.advance(by: 31)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 2)
        XCTAssertEqual(store.onNow?.items.map(\.id), ["a"], "the cards keep what they had")

        // It is asked again after the floor, and then answers.
        server.onNowFailure = nil
        scheduler.advance(by: LiveTVOnNowRefresh.floor + 1)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 3)
        XCTAssertEqual(store.onNowLoad, .loaded)
        store.deactivate()
    }

    func testChannelListFollowsTheWatchedProgramBeforeTheLineupCanRefresh() async throws {
        let server = Server()
        let first = item("a", endsIn: 4)
        let boundary = scheduler.now.addingTimeInterval(4)
        var adjacent = item("b", endsIn: 4)
        adjacent.next = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "b-next", channelId: "b", startAt: boundary,
            endAt: boundary.addingTimeInterval(32), title: "Next on b"
        ))
        server.items = { [first, adjacent] }
        let store = await opened(server)
        defer { store.deactivate() }
        store.openChannelList()
        try await waitUntil("player list loaded") { store.lineupOnNow != nil }

        // Only the station read has the upcoming clips.
        var watched = first
        watched.upcoming = [0, 1].map { index in
            LiveTVOnNowSlot(program: LiveTVProgram(
                id: "clip-\(index)", channelId: "a", startAt: boundary.addingTimeInterval(Double(index * 32)),
                endAt: boundary.addingTimeInterval(Double(index * 32 + 32)), title: "Clip \(index)"
            ))
        }
        watched.next = watched.upcoming?.first
        server.items = { [watched] }
        store.watchChannel("a")
        try await waitUntil("station loaded") { store.nowAndNext(for: "a").next?.program?.id == "clip-0" }
        let reads = server.onNowQueries.count
        XCTAssertEqual(store.channelBrowserItems(search: "")?.first?.now?.program.id, "a-now")

        scheduler.advance(by: 4)
        XCTAssertEqual(store.channelBrowserItems(search: "")?.compactMap { $0.now?.program.id }, ["clip-0", "b-next"])
        XCTAssertEqual(server.onNowQueries.count, reads)
    }

    func testAChannelWithoutAPictureNamesTheProgramItWaitsFor() async throws {
        let server = Server()
        var quiet = item("a")
        let start = scheduler.now.addingTimeInterval(26 * 3600)
        quiet.next = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "late", channelId: "a", startAt: start, endAt: start.addingTimeInterval(3600), title: "Late Feature"
        ))
        server.items = { [quiet] }
        let store = await opened(server)
        defer { store.deactivate() }
        store.watchChannel("a")
        try await waitUntil("station loaded") { store.nowAndNext(for: "a").next?.program?.id == "late" }

        let english = Locale(identifier: "en")
        let waiting: [LiveChannelSession.Phase] = [
            .nothingPlaying(between: false), .nothingPlaying(between: true), .startFailed(transient: false, reason: "Only 4K"),
        ]
        for phase in waiting {
            XCTAssertEqual(store.awaited(on: "a", in: phase, locale: english), .init(start: start, title: "Late Feature"))
        }
        let others: [LiveChannelSession.Phase] = [.tuning, .playing, .unreachable, .channelGone, .startFailed(transient: true)]
        for phase in others {
            XCTAssertNil(store.awaited(on: "a", in: phase, locale: english), "\(phase)")
        }

        // A start on another day says which.
        let format = LiveTVFormat(zone: .gmt, locale: english)
        let next = LiveTVOnNowCard.UpNext(start: start, title: "Late Feature")
        XCTAssertTrue(format.upNext(next, now: scheduler.now).contains(format.shortDay(start)))
        XCTAssertFalse(format.upNext(next, now: start.addingTimeInterval(-60)).contains(format.shortDay(start)))
    }

    func testNewerLineupWinsWhenTheStationReadFailsAfterAScheduleChange() async throws {
        let server = Server()
        let original = item("a")
        server.items = { [original] }
        let store = await opened(server)
        defer { store.deactivate() }
        store.watchChannel("a")
        await settle()
        server.onNowFailure = LiveTVFixtures.unreachable
        store.refreshWatchedChannel()
        scheduler.advance(by: 1)
        await settle()

        let boundary = scheduler.now.addingTimeInterval(4)
        var rebuilt = item("a")
        rebuilt.now = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "changed", channelId: "a", startAt: scheduler.now, endAt: boundary,
            title: "Changed"
        ))
        rebuilt.next = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "changed-next", channelId: "a", startAt: boundary,
            endAt: boundary.addingTimeInterval(32), title: "Changed next"
        ))
        server.onNowFailure = nil
        server.items = { [rebuilt] }
        store.openChannelList()
        try await waitUntil("new lineup loaded") { store.lineupOnNow != nil }
        XCTAssertEqual(store.channelBrowserItems(search: "")?.first?.now?.program.id, "changed")

        scheduler.advance(by: 4)
        XCTAssertEqual(store.channelBrowserItems(search: "")?.first?.now?.program.id, "changed-next")
    }

    func testOpenChannelListRefreshesOutsideFavoritesAtTheReadFloorAndStopsOnClose() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        store.setFilter(.favorites)
        await settle()
        server.items = { [self.item("a"), self.item("b", endsIn: 3)] }
        store.openChannelList()
        await settle()
        let reads = server.onNowQueries.count
        XCTAssertEqual(store.nowAndNext(for: "b").now?.program?.id, "b-now")

        server.items = { [self.item("a"), self.item("b", endsIn: nil)] }
        scheduler.advance(by: 19)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, reads)
        scheduler.advance(by: 2)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, reads + 1)
        XCTAssertEqual(server.onNowQueries.last?.favoritesOnly, false)
        XCTAssertNotNil(store.lineupOnNow?.item(for: "b"))
        XCTAssertNil(store.lineupOnNow?.item(for: "b")?.now)
        XCTAssertEqual(store.onNow?.items.map(\.id), ["a"])

        store.closeChannelList()
        scheduler.advance(by: 610)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, reads + 1)
        store.deactivate()
    }

    func testThePlayersChannelListReadsTheWholeLineupUnderAFilter() async {
        let server = Server()
        server.items = { [self.item("a"), self.item("b")] }
        let store = await opened(server)
        // The guide is on Favorites, whose answer holds "a" only.
        server.items = { [self.item("a")] }
        store.setFilter(.favorites)
        await settle()
        XCTAssertNil(store.nowAndNext(for: "b").now)

        server.items = { [self.item("a"), self.item("b")] }
        store.openChannelList()
        await settle()

        XCTAssertEqual(server.onNowQueries.last?.favoritesOnly, false)
        XCTAssertEqual(store.nowAndNext(for: "b").now?.program?.id, "b-now")
        XCTAssertEqual(store.filter, .favorites, "the guide's filter is left alone")
        XCTAssertEqual(store.onNow?.items.map(\.id), ["a"])

        // "a" crosses a program boundary. The filtered answer still names
        // the program that is over; the list's fresh read names the new one.
        scheduler.sleep(for: 700)
        var newer = item("a")
        newer.now = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "a-later", channelId: "a", startAt: scheduler.now.addingTimeInterval(-60),
            endAt: scheduler.now.addingTimeInterval(600), title: "Later on a"
        ))
        server.items = { [newer, self.item("b")] }
        // The list stays open: a schedule change reads it again by itself.
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.nowAndNext(for: "a").now?.program?.id, "a-later")

        // Closed, it is neither kept nor read.
        store.closeChannelList()
        XCTAssertNil(store.lineupOnNow)
        let before = server.onNowQueries.filter { !$0.favoritesOnly }.count
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(server.onNowQueries.filter { !$0.favoritesOnly }.count, before)
        store.deactivate()
    }

    func testAScheduleRebuildReplacesAProgramTheChannelListStillShows() async {
        // The replaced program's times still cover now, so only a new read
        // can tell: the list's answer must not go stale while it is open.
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        store.openChannelList()
        await settle()

        var rebuilt = item("a")
        rebuilt.now = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "a-rebuilt", channelId: "a", startAt: scheduler.now.addingTimeInterval(-600),
            endAt: scheduler.now.addingTimeInterval(600), title: "Rebuilt"
        ))
        server.items = { [rebuilt] }
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()

        XCTAssertEqual(store.nowAndNext(for: "a").now?.program?.id, "a-rebuilt")
        store.deactivate()
    }

    // MARK: Failures

    func testCardsScrollingAfterAFailedReadDoNotBypassTheFloor() async {
        let server = Server()
        let opening = scheduler.now
        server.items = { [self.item("a", endsIn: 30, at: opening), self.item("b", endsIn: 30, at: opening)] }
        let store = await opened(server)
        store.noteOnNowCard("a", visible: true)
        server.onNowFailure = LiveTVFixtures.unreachable
        scheduler.advance(by: 31)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 2, "the read at the program's end, which fails")

        // The viewer scrolls: cards come and go.
        for _ in 0..<5 {
            store.noteOnNowCard("b", visible: true)
            store.noteOnNowCard("b", visible: false)
            scheduler.advance(by: 1)
            await settle()
        }
        XCTAssertEqual(server.onNowQueries.count, 2, "nothing is asked before the floor")

        scheduler.advance(by: LiveTVOnNowRefresh.floor)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, 3)
        store.deactivate()
    }

    func testAFirstReadThatFailedIsTriedAgainWhileItsViewIsUp() async {
        // An Apple TV that woke before its network: no card is on screen,
        // only the failure, and there is no event to wait for.
        let server = Server()
        server.items = { [self.item("a")] }
        server.onNowFailure = LiveTVFixtures.unreachable
        let store = await opened(server)
        XCTAssertEqual(store.onNowLoad, .failed)
        XCTAssertNil(store.onNow)

        server.onNowFailure = nil
        scheduler.advance(by: LiveTVOnNowRefresh.floor + 1)
        await settle()

        XCTAssertEqual(store.onNowLoad, .loaded)
        XCTAssertEqual(store.onNow?.items.map(\.id), ["a"])
        store.deactivate()
    }

    func testAFailedReadForAnotherFilterDropsTheOldFiltersCards() async {
        let server = Server()
        server.items = { [self.item("a"), self.item("b")] }
        let store = await opened(server)
        XCTAssertEqual(store.onNow?.items.count, 2)

        // Favorites is picked as the connection drops.
        server.onNowFailure = LiveTVFixtures.unreachable
        store.setFilter(.favorites)
        await settle()

        XCTAssertNil(store.onNow, "every channel must not stand under Favorites")
        XCTAssertEqual(store.onNowLoad, .failed)
        store.deactivate()
    }

    func testANotFoundFromInFrontOfTheServerIsAFailedReadLikeAnyOther() async {
        let server = Server()
        server.items = { [self.item("a")] }
        server.onNowFailure = APIv2Error.httpStatus(404)
        let store = await opened(server)
        XCTAssertEqual(store.onNowLoad, .failed)

        server.onNowFailure = nil
        scheduler.advance(by: LiveTVOnNowRefresh.floor + 1)
        await settle()
        XCTAssertEqual(store.onNow?.items.map(\.id), ["a"])
        store.deactivate()
    }

    // MARK: Favorites against other reads

    func testAnAnswerAskedForBeforeAFavoriteWriteDoesNotTakeTheStarBack() async {
        let server = Server()
        server.items = { [self.item("a"), self.item("b")] }
        let store = await opened(server)

        // A refresh is on its way, worked out before the write.
        server.holdsOnNow = true
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()
        // Switch views before writing. This lets the new lineup arrive first
        // without an immediate On Now refresh hiding a stale star.
        store.showGuide()
        await store.setFavorite(channelId: "b", favorite: true)
        XCTAssertEqual(store.lineupRevision, server.revision)
        XCTAssertEqual(store.onNow?.item(for: "b")?.channel.favorite, true)

        // The older answer lands: it says "not a favorite".
        server.holdsOnNow = false
        await settle()
        XCTAssertEqual(store.onNow?.item(for: "b")?.channel.favorite, true, "the star does not bounce")

        store.showOnNow()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.onNow?.item(for: "b")?.channel.favorite, true)
        XCTAssertEqual(store.channel("b")?.favorite, true)
        store.deactivate()
    }

    func testTwoPressesOnOneStarAreWrittenInTheOrderTheyWerePressed() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        // The first write is the slower one.
        server.favoriteDelays = [40, 0]

        async let on: Void = store.setFavorite(channelId: "a", favorite: true)
        await Task.yield()
        async let off: Void = store.setFavorite(channelId: "a", favorite: false)
        _ = await (on, off)
        await settle()

        XCTAssertEqual(server.favoriteLog, ["a:true", "a:false"])
        XCTAssertEqual(store.onNow?.item(for: "a")?.channel.favorite, false)
        store.deactivate()
    }

    func testFirstAddCannotAcknowledgeALaterRefusedAdd() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        server.holdFirstFavorite = true
        server.refusedFavoriteCall = 2
        let add = Task { await store.setFavorite(channelId: "a", favorite: true) }
        await settle()
        XCTAssertEqual(server.favoriteWrites, 1)
        let remove = Task { await store.setFavorite(channelId: "a", favorite: false) }
        await settle()
        XCTAssertEqual(store.channel("a")?.favorite, false)
        let again = Task { await store.setFavorite(channelId: "a", favorite: true) }
        await settle()
        XCTAssertEqual(store.channel("a")?.favorite, true)
        server.holdFirstFavorite = false
        await add.value
        await remove.value
        await again.value

        XCTAssertEqual(server.favoriteLog, ["a:true", "a:false"])
        XCTAssertEqual(server.favoriteWrites, 3)
        XCTAssertEqual(store.actionFailure, .favorite)
        XCTAssertEqual(store.channel("a")?.favorite, false)
        XCTAssertEqual(store.onNow?.item(for: "a")?.channel.favorite, false)
        store.deactivate()
    }

    func testLostFavoriteResponseReconcilesWithTheSavedServerValue() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        server.loseWriteResponse = true
        await store.setFavorite(channelId: "a", favorite: true)
        await settle()
        XCTAssertEqual(store.channel("a")?.favorite, true)
        XCTAssertEqual(store.onNow?.item(for: "a")?.channel.favorite, true)
        store.deactivate()
    }

    func testARefusedFavoriteFlipsTheCardBack() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        server.favoriteFailure = LiveTVFixtures.unreachable

        await store.setFavorite(channelId: "a", favorite: true)

        XCTAssertEqual(store.onNow?.item(for: "a")?.channel.favorite, false)
        XCTAssertEqual(store.actionFailure, .favorite)
        store.deactivate()
    }

    // MARK: Only the view on screen is read

    func testAChangeReadsTheViewOnScreenAndTheOtherWhenItIsShown() async {
        let server = Server()
        server.items = { [self.item("a")] }
        let store = await opened(server)
        // The viewer has been to the Full Guide and is back on On Now.
        store.showGuide()
        await settle()
        store.showOnNow()
        await settle()
        let guideReads = server.guideQueries
        let onNowReads = server.onNowQueries.count

        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, onNowReads + 1)
        XCTAssertEqual(server.guideQueries, guideReads, "the grid is not on screen")

        // Shown again, the stale guide is read.
        store.showGuide()
        await settle()
        XCTAssertEqual(server.guideQueries, guideReads + 1)

        // And the other way round.
        let before = server.onNowQueries.count
        store.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: server.revision))
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, before, "the cards are not on screen")
        XCTAssertEqual(server.guideQueries, guideReads + 2)
        store.deactivate()
    }

    func testTheClockAsksNothingWhileNoCardIsOnScreen() {
        let items = [item("a", endsIn: 5)]
        XCTAssertNil(LiveTVOnNowRefresh.nextRead(items: items, visible: [], lastRead: t0))
        // A card with nothing on asks when the program it waits for starts.
        var waiting = item("w", endsIn: nil)
        waiting.next = LiveTVOnNowSlot(program: LiveTVProgram(
            id: "w-next", channelId: "w", startAt: t0.addingTimeInterval(90), endAt: t0.addingTimeInterval(3690), title: "Next"
        ))
        XCTAssertEqual(
            LiveTVOnNowRefresh.nextRead(items: [waiting, item("long", endsIn: 7200, at: t0)], visible: ["w", "long"], lastRead: t0),
            t0.addingTimeInterval(90)
        )
        // Cards that name no end ask again after the idle wait.
        XCTAssertEqual(
            LiveTVOnNowRefresh.nextRead(items: [item("q", endsIn: nil)], visible: ["q"], lastRead: t0),
            t0.addingTimeInterval(LiveTVOnNowRefresh.idle)
        )
    }

    func testAFilterReadsOnNowForThatFilterAndTheChannelListFollowsIt() async {
        let server = Server()
        server.items = { [self.item("a"), self.item("b")] }
        let store = await opened(server)

        store.setFilter(.favorites)
        await settle()

        XCTAssertEqual(server.onNowQueries.last?.favoritesOnly, true)
        // The player's channel list reads now and next from the same answer.
        XCTAssertEqual(store.nowAndNext(for: "b").now?.program?.id, "b-now")
        store.deactivate()
    }

    // MARK: The view choice

    func testTheViewTheViewerPicksIsRemembered() throws {
        let suite = "live-tv-view-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(LiveTVGuideViewChoice.initial, .fullGuide)
        XCTAssertEqual(LiveTVGuideViewChoice.remembered(in: defaults), .initial)
        for choice in LiveTVGuideViewChoice.allCases {
            choice.remember(in: defaults)
            XCTAssertEqual(LiveTVGuideViewChoice.remembered(in: defaults), choice)
        }
        // A value from a build that knew another view falls back to the first.
        defaults.set("deck", forKey: LiveTVGuideViewChoice.defaultsKey)
        XCTAssertEqual(LiveTVGuideViewChoice.remembered(in: defaults), .initial)
    }

    /// Time no guide listing covers comes as a program named after its
    /// channel. It must not read as one that ends.
    func testTimeWithoutListingsHasNoTitleCountdownOrNextProgram() throws {
        let item = try HTTPClient.makeJSONDecoder().decode(LiveTVOnNowItem.self, from: Data(#"""
        {"channel":{"id":"c","name":"Harbor","mode":"live","unplayable":"later_reason",
                    "matched":{"by":"upcoming","program_title":"Evening Report","program_start_at":"2026-01-02T21:00:00.000Z"}},
         "now":{"program":{"id":"p1","channel_id":"c","start_at":"2026-01-02T18:00:00.000Z","end_at":"2026-01-02T21:00:00.000Z",
                           "title":"Harbor","listing":"none"}},
         "next":{"program":{"id":"p2","channel_id":"c","start_at":"2026-01-02T21:00:00.000Z","end_at":"2026-01-02T22:00:00.000Z",
                            "title":"Evening Report"}}}
        """#.utf8))
        let now = Date(timeIntervalSince1970: 1_767_377_045)
        let card = LiveTVOnNowCard(item)
        XCTAssertTrue(card.isUnlisted)
        XCTAssertNil(card.heading)
        XCTAssertNil(card.minutesLeft(at: now))
        XCTAssertNil(card.upNext)
        XCTAssertEqual(card.found?.title, "Evening Report")
        XCTAssertTrue(card.channel.isUnplayable, "A reason this app does not know still counts")

        let programs = [try XCTUnwrap(item.now?.program), try XCTUnwrap(item.next?.program)]
        let row = LiveTVGuideChannelRow(channel: item.channel, blocks: programs.map {
            LiveTVGuideBlock(channelId: "c", start: $0.startAt, end: $0.endAt, program: $0)
        })
        XCTAssertTrue(row.blocks[0].isUnlisted)
        XCTAssertNil(row.blocks[0].detailProgram)
        XCTAssertEqual(row.nowAndNext(at: now).next?.program?.id, "p2")
    }
}

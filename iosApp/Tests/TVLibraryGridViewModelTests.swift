#if os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// The Apple TV library grid paints page 1 from the response cache, then
/// fetches it again once, so a title added or removed on the server shows
/// without a relaunch. A list that already holds a live page is left alone.
@MainActor
final class TVLibraryGridViewModelTests: XCTestCase {
    private let stub = APIv2TestStub()
    private var cacheKeys: [String] = []

    override func tearDown() async throws {
        for key in cacheKeys { ResponseCache.shared.remove(key) }
        cacheKeys = []
        try await super.tearDown()
    }

    private func api(session: URLSession? = nil) async throws -> SiloAPI {
        let name = "TVLibraryGridViewModelTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "tv-grid-test")
        await tokens.setServerUrl("https://tv-grid.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: session ?? stub.makeSession(), tokenStore: tokens)
        // Its own capability, so sizing the artwork never reaches the shared client.
        let capability = ImageSizeCapability(platformPrefersLargeImages: false) { throw URLError(.unsupportedURL) }
        return SiloAPI(http: http, tokenStore: tokens, imageSizeCapability: capability)
    }

    /// A grid opened over `ids` cached as the library's page 1. Nothing
    /// suspends between the cache write and the model's `init`, so the host
    /// app's own startup cannot clear the entry in between.
    private func cachedGrid(
        _ ids: [String], libraryId: Int, hasMore: Bool, filter: CatalogFilterState = .none, api: SiloAPI
    ) throws -> TVLibraryGridViewModel {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let items = try ids.map {
            try decoder.decode(BrowseItem.self, from: Data(#"{"content_id":"\#($0)","type":"movie","title":"\#($0)"}"#.utf8))
        }
        let key = CacheKey.tvLibrary(libraryId: libraryId, filterKey: filter.cacheKeyFragment)
        cacheKeys.append(key)
        ResponseCache.shared.set(
            CatalogResponse(items: items, total: items.count, totalExact: true, hasMore: hasMore), for: key
        )
        let model = TVLibraryGridViewModel(libraryId: libraryId, libraryType: "movies", initialFilter: filter, api: api)
        XCTAssertEqual(model.items.map(\.contentId), ids, "the cached page shows before any request")
        return model
    }

    private func page(_ ids: [String], nextCursor: String? = nil) -> APIv2TestStub.Reply {
        .json(200, Self.pageBody(ids, nextCursor: nextCursor))
    }

    nonisolated private static func pageBody(_ ids: [String], nextCursor: String? = nil) -> String {
        let items = ids.map { #"{"content_id":"\#($0)","type":"movie","title":"\#($0)"}"# }.joined(separator: ",")
        let page = nextCursor.map { #"{"has_more":true,"next_cursor":"\#($0)"}"# } ?? #"{"has_more":false}"#
        return #"{"items":[\#(items)],"page":\#(page),"total":\#(ids.count),"total_exact":true,"window_cursor":"w"}"#
    }

    func testLetterIndexIgnoresCurrentPrefixAndKeepsLibraryScope() async throws {
        stub.reply(.json(200, #"{"total":1,"letters":[{"letter":"A","count":1,"position":0}],"runs":[{"letter":"A","position":0}]}"#))
        var filter = CatalogFilterState.none
        filter.namePrefix = "Z"
        let model = TVLibraryGridViewModel(
            libraryId: 990_106, libraryType: "mixed", mediaScope: .movie, initialFilter: filter, api: try await api()
        )

        await model.loadLetterIndex()

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.path, "/api/v2/catalog/letters")
        let body = try XCTUnwrap(request.body)
        let query = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(query["library_id"] as? String, "990106")
        XCTAssertEqual(query["type"] as? String, "movie")
        XCTAssertNil(query["name_prefix"])
        XCTAssertEqual(model.availableLetters, ["A"])
        XCTAssertEqual(model.filter.namePrefix, "Z")
    }

    func testLetterSelectionPagesDisjointRunsAndStopsAtEachBoundary() async throws {
        let index = ##"""
        {"total":104,"letters":[{"letter":"#","count":1,"position":0},
          {"letter":"E","count":102,"position":1},{"letter":"F","count":1,"position":102}],
         "runs":[{"letter":"#","position":0},{"letter":"E","position":1},
          {"letter":"F","position":102},{"letter":"E","position":103}]}
        """##
        let first = (0..<100).map { "movie:eagle-\($0)" }
        stub.sequence([.json(200, index), page(first, nextCursor: "ignored"), page(["movie:earth"]),
                       page(["movie:Élite"]), page(["movie:2-fast"]), page(["movie:all"])])
        let model = TVLibraryGridViewModel(
            libraryId: 990_107, libraryType: "mixed", mediaScope: .movie, api: try await api()
        )
        await model.loadLetterIndex()
        XCTAssertEqual(model.availableLetters, ["#", "E", "F"])
        await model.jumpToPrefix("E")
        XCTAssertTrue(model.hasMore)
        await model.loadMoreIfNeeded()
        XCTAssertTrue(model.hasMore)
        await model.loadMoreIfNeeded()
        XCTAssertEqual(model.items.map(\.contentId), first + ["movie:earth", "movie:Élite"])
        XCTAssertFalse(model.hasMore)

        await model.jumpToPrefix("#")
        XCTAssertEqual(model.items.map(\.contentId), ["movie:2-fast"])
        XCTAssertFalse(model.hasMore)
        let queries = stub.requests.dropFirst().map(\.query)
        XCTAssertEqual(queries.map { $0["seek"] }, ["1", "101", "103", nil])
        XCTAssertEqual(queries.map { $0["limit"] }, ["100", "1", "1", "1"])
        for query in queries {
            XCTAssertEqual(query["type"], "movie")
            XCTAssertEqual(query["library_id"], "990107")
            XCTAssertNil(query["name_prefix"])
            XCTAssertNil(query["cursor"])
        }
        await model.jumpToPrefix(nil)
        XCTAssertEqual(model.items.map(\.contentId), ["movie:all"])
        XCTAssertNil(stub.requests.last?.query["seek"])
        XCTAssertNil(model.filter.namePrefix)
    }

    func testFavoriteRemovalReindexesBeforeLetterJumpAndPagination() async throws {
        // Removing A shifts Eagle to the front. Removing Eagle before paging
        // then shifts Élite, the second E run, from position 2 to 1.
        stub.sequence(path: "/api/v2/catalog/letters", [
            .json(200, """
                {"total":4,"letters":[{"letter":"A","count":1,"position":0},{"letter":"E","count":2,"position":1},{"letter":"F","count":1,"position":2}],
                 "runs":[{"letter":"A","position":0},{"letter":"E","position":1},{"letter":"F","position":2},{"letter":"E","position":3}]}
                """),
            .json(200, """
                {"total":3,"letters":[{"letter":"E","count":2,"position":0},{"letter":"F","count":1,"position":1}],
                 "runs":[{"letter":"E","position":0},{"letter":"F","position":1},{"letter":"E","position":2}]}
                """),
            .json(200, """
                {"total":2,"letters":[{"letter":"F","count":1,"position":0},{"letter":"E","count":1,"position":1}],
                 "runs":[{"letter":"F","position":0},{"letter":"E","position":1}]}
                """)
        ])
        stub.sequence(path: "/api/v2/catalog", [page(["movie:eagle"]), page(["movie:Élite"])])
        let libraryId = 990_109
        let gridKeys = CacheKey.tvLibrary(libraryId: libraryId, filterKey: "")
        var filter = CatalogFilterState.none
        filter.watchStatus = .favorited
        let model = TVLibraryGridViewModel(
            libraryId: libraryId, libraryType: "movies", initialFilter: filter, api: try await api()
        )
        await model.loadLetterIndex()

        ResponseCache.shared.removeAll(withPrefix: gridKeys)
        await model.jumpToPrefix("E")
        XCTAssertNil(stub.requests.last?.query["seek"], "The first E is now at position zero")
        XCTAssertEqual(model.availableLetters, ["E", "F"])
        XCTAssertTrue(model.hasMore)

        ResponseCache.shared.removeAll(withPrefix: gridKeys)
        await model.loadMoreIfNeeded()
        XCTAssertEqual(stub.requests.last?.query["seek"], "1")
        XCTAssertEqual(model.items.map(\.contentId), ["movie:Élite"])
        XCTAssertFalse(model.hasMore)
    }

    func testOlderServerUsesLiteralLettersAndNeverRequestsLiteralHash() async throws {
        stub.sequence([.json(404, "{}"), page(["movie:eagle"])])
        let model = TVLibraryGridViewModel(libraryId: 990_108, libraryType: "movies", api: try await api())
        await model.loadLetterIndex()
        XCTAssertNil(model.availableLetters)
        await model.jumpToPrefix("#")
        XCTAssertEqual(stub.requests.count, 1)
        await model.jumpToPrefix("E")
        XCTAssertEqual(stub.requests.last?.query["name_prefix"], "E")
        XCTAssertEqual(model.items.map(\.contentId), ["movie:eagle"])
    }

    func testCachedFirstPageIsRefetchedWhenTheGridOpens() async throws {
        stub.reply(page(["movie:new", "movie:old"]))
        let model = try cachedGrid(["movie:old"], libraryId: 990_101, hasMore: false, api: try await api())

        await model.loadInitial()

        XCTAssertEqual(stub.requestedPaths, ["/api/v2/catalog"])
        XCTAssertNil(stub.requests.first?.query["cursor"], "page 1 is read again")
        XCTAssertEqual(model.items.map(\.contentId), ["movie:new", "movie:old"])
    }

    func testCachedPageStaysUpWhileItIsRefetched() async throws {
        stub.reply(page(["movie:new", "movie:old"]))
        let model = try cachedGrid(["movie:old"], libraryId: 990_104, hasMore: false, api: try await api())
        // A watched or favorite change drops the cached library pages.
        ResponseCache.shared.remove(try XCTUnwrap(cacheKeys.last))
        stub.hold()

        let refresh = Task { await model.loadInitial() }
        try await stub.handler.waitForRequest(where: StubURLProtocol.path("/api/v2/catalog"))

        XCTAssertEqual(model.items.map(\.contentId), ["movie:old"], "the grid is not emptied for the refresh")
        stub.release()
        await refresh.value
        XCTAssertEqual(model.items.map(\.contentId), ["movie:new", "movie:old"])
    }

    func testEmptyRefreshKeepsTheCachedPageUntilItsReasonIsKnown() async throws {
        var filter = CatalogFilterState()
        filter.namePrefix = "Z"
        // The grid asks for a page of 100; the check for whether the library
        // has any titles asks for one, and waits here until the test lets it go.
        let isLibraryCheck: StubURLProtocol.Matcher = { $0.query["limit"] == "1" }
        let libraryCheck = StubURLProtocol.Gate()
        let handler = StubURLProtocol.Handler()
        let otherTitle = Self.pageBody(["movie:other"])
        let noTitles = Self.pageBody([])
        handler.route(isLibraryCheck) { _ in
            await libraryCheck.wait()
            return .json(otherTitle)
        }
        handler.route(StubURLProtocol.any) { _ in .json(noTitles) }
        let model = try cachedGrid(
            ["movie:old"], libraryId: 990_105, hasMore: false, filter: filter,
            api: try await api(session: handler.makeSession())
        )

        let refresh = Task { await model.loadInitial() }
        try await handler.waitForRequest(where: isLibraryCheck)

        XCTAssertEqual(model.items.map(\.contentId), ["movie:old"], "no empty state before its message is settled")
        await libraryCheck.open()
        await refresh.value
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.emptyReason, .noFilterMatches)
    }

    func testLargeLibrarySeeksAroundTheVisibleRowAndDropsOldReadsAfterFiltering() async throws {
        let server = StubURLProtocol.Handler()
        server.route(StubURLProtocol.any) { request in
            let start = Int(request.query["seek"] ?? "0") ?? 0
            let titles = (start..<min(start + 100, 5203)).map { "movie:\($0)" }
            let body = Self.pageBody(titles, nextCursor: start < 5200 ? "next" : nil)
                .replacingOccurrences(of: #""total":\#(titles.count)"#, with: #""total":5203"#)
            return .json(body)
        }
        let model = TVLibraryGridViewModel(
            libraryId: 990_116, libraryType: "mixed", mediaScope: .movie, api: try await api(session: server.makeSession())
        )
        await model.loadInitial()
        let pager = try XCTUnwrap(model.pager)
        XCTAssertEqual(pager.total, 5203)
        XCTAssertEqual(pager.item(at: 99)?.contentId, "movie:99")
        model.setPosterRowVisibility(5200..<5203, isVisible: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while pager.item(at: 5202) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pager.item(at: 5202)?.contentId, "movie:5202")
        XCTAssertNil(pager.item(at: 1800))
        let read = try XCTUnwrap(server.requests.first { $0.query["seek"] == "5200" })
        XCTAssertEqual(read.query["limit"], "3")
        XCTAssertEqual(read.query["type"], "movie")
        XCTAssertNil(read.query["cursor"])
        await model.jumpToPrefix("M")
        XCTAssertNil(model.pager)
        XCTAssertNil(pager.onChange)
    }

    func testServerIgnoringSeekFallsBackToOriginalCursor() async throws {
        let ids = (0..<100).map { "movie:\($0)" }
        let first = Self.pageBody(ids, nextCursor: "next")
            .replacingOccurrences(of: #""total":100"#, with: #""total":200"#)
        stub.sequence([.json(200, first), .json(200, first), page(["movie:last"])])
        let model = TVLibraryGridViewModel(libraryId: 990_117, libraryType: "movies", api: try await api())
        await model.loadInitial()
        model.setPosterRowVisibility(0..<6, isVisible: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.items.count == 100, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.pager)
        XCTAssertEqual(model.items.map(\.contentId), ids + ["movie:last"])
        XCTAssertEqual(stub.requests.last?.query["cursor"], "next")
    }

    func testLivePagedListIsLeftAloneWhenTheGridReappears() async throws {
        stub.sequence([page(["movie:a"], nextCursor: "cursor-2"), page(["movie:b"])])
        let model = try cachedGrid(["movie:old"], libraryId: 990_102, hasMore: true, api: try await api())
        await model.loadInitial()
        await model.loadMoreIfNeeded()
        XCTAssertEqual(model.items.map(\.contentId), ["movie:a", "movie:b"])

        // Coming back from a title page runs the grid's appear task again.
        await model.loadInitial()

        XCTAssertEqual(stub.requests.count, 2, "no request once a live page has arrived")
        XCTAssertEqual(model.items.map(\.contentId), ["movie:a", "movie:b"])
    }

    func testFailedRefreshKeepsTheCachedPageAndIsTriedAgain() async throws {
        stub.fail()
        let model = try cachedGrid(["movie:old"], libraryId: 990_103, hasMore: false, api: try await api())

        await model.loadInitial()

        XCTAssertEqual(model.items.map(\.contentId), ["movie:old"])
        XCTAssertNil(model.error, "a cached page stays up without an error")

        stub.reply(page(["movie:new", "movie:old"]))
        await model.loadInitial()

        XCTAssertEqual(model.items.map(\.contentId), ["movie:new", "movie:old"])
    }
}
#endif

import Foundation
import XCTest
@testable import Silo

@MainActor
final class LibraryCollectionDetailViewModelTests: XCTestCase {
    private func client(_ handler: StubURLProtocol.Handler) async throws -> (SiloAPI, TokenStore) {
        let name = "LibraryCollectionDetailTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                               defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "collection-test")
        await tokens.setServerUrl("https://collection.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: handler.makeSession(), tokenStore: tokens)
        return (SiloAPI(http: http, tokenStore: tokens), tokens)
    }

    override func tearDown() {
        ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogCollectionItems("mixed-review"))
        super.tearDown()
    }

    private func load(_ model: LibraryCollectionDetailViewModel, scope: LibraryVideoScope,
                      reset: Bool = true) async {
        await model.load(libraryId: 7, collectionId: "mixed-review", kind: .regular,
                         mediaScope: scope, reset: reset)
    }

    nonisolated private static func page(_ id: String, type: String, cursor: String? = nil) -> StubURLProtocol.Response {
        let paging = cursor.map { #""has_more":true,"next_cursor":"\#($0)""# } ?? #""has_more":false"#
        let json = #"{"items":[{"content_id":"\#(id)","type":"\#(type)","title":"\#(id)"}],"total":2,"total_exact":true,"window_cursor":"window","page":{\#(paging)}}"#
        return StubURLProtocol.Response(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
    }

    func testLateMovieResponseCannotReplaceSeriesRowsOrContinuation() async throws {
        let handler = StubURLProtocol.Handler()
        let oldGate = StubURLProtocol.Gate()
        handler.route(StubURLProtocol.any) { request in
            if request.query["type"] == "movie" {
                await oldGate.wait()
                return Self.page("film", type: "movie", cursor: "movie-next")
            }
            if request.query["cursor"] != nil { return Self.page("show-two", type: "series") }
            return Self.page("show-one", type: "series", cursor: "series-next")
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        let old = Task { await load(model, scope: .movie) }
        defer { old.cancel() }
        try await handler.waitForRequest { $0.query["type"] == "movie" }
        await load(model, scope: .series)
        await oldGate.open()
        await old.value
        XCTAssertEqual(model.items.map(\.contentId), ["show-one"])
        XCTAssertTrue(model.hasMore)
        await load(model, scope: .series, reset: false)
        XCTAssertEqual(model.items.map(\.contentId), ["show-one", "show-two"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(handler.requests.last?.query["cursor"], "series-next")
        XCTAssertEqual(handler.requests.last?.query["type"], "series")
        XCTAssertEqual(handler.requests.last?.query["library_id"], "7")
    }

    func testObsoleteCompletionCannotClearReplacementLoadingState() async throws {
        let handler = StubURLProtocol.Handler()
        let oldGate = StubURLProtocol.Gate()
        let newGate = StubURLProtocol.Gate()
        handler.route(StubURLProtocol.any) { request in
            let type = request.query["type"] ?? "movie"
            if type == "movie" { await oldGate.wait() } else { await newGate.wait() }
            return Self.page(type, type: type)
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        let old = Task { await load(model, scope: .movie) }
        defer { old.cancel() }
        try await handler.waitForRequest { $0.query["type"] == "movie" }
        let replacement = Task { await load(model, scope: .series) }
        defer { replacement.cancel() }
        try await handler.waitForRequest { $0.query["type"] == "series" }
        await oldGate.open()
        await old.value
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.isLoading)
        await newGate.open()
        await replacement.value
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.items.map(\.contentId), ["series"])
    }

    func testProfileChangeRejectsCachedRowsAndInFlightResponse() async throws {
        let handler = StubURLProtocol.Handler()
        let gate = StubURLProtocol.Gate()
        handler.expect(StubURLProtocol.any) { _ in Self.page("cached", type: "movie") }
        handler.route(StubURLProtocol.any) { _ in
            await gate.wait()
            return Self.page("late", type: "movie")
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        XCTAssertEqual(model.items.map(\.contentId), ["cached"])
        await tokens.setProfileId("profile-two")
        let pending = Task { await load(model, scope: .movie) }
        defer { pending.cancel() }
        try await handler.waitForRequest { $0.header("x-profile-id") == "profile-two" }
        XCTAssertTrue(model.items.isEmpty)
        await tokens.setProfileId("profile-three")
        await gate.open()
        await pending.value
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.error)
    }

    func testCancellationClearsLoadingAndAllowsRetry() async throws {
        let handler = StubURLProtocol.Handler()
        let gate = StubURLProtocol.Gate()
        handler.expect(StubURLProtocol.any) { _ in
            await gate.wait()
            return Self.page("cancelled", type: "series")
        }
        handler.route(StubURLProtocol.any) { _ in Self.page("retry", type: "series") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        let pending = Task { await load(model, scope: .series) }
        try await handler.waitForRequest { _ in true }
        pending.cancel()
        await pending.value
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.error)
        await load(model, scope: .series)
        XCTAssertEqual(model.items.map(\.contentId), ["retry"])
    }

    func testFailedRefreshKeepsEveryPreviouslyLoadedPage() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect(StubURLProtocol.any) { _ in
            Self.page("first", type: "movie", cursor: "second-page")
        }
        handler.expect(StubURLProtocol.any) { _ in Self.page("second", type: "movie") }
        handler.route(StubURLProtocol.any) { _ in throw URLError(.networkConnectionLost) }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        await load(model, scope: .movie, reset: false)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "second"])

        // Cache invalidation must not turn a failed refresh into an empty grid.
        ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogCollectionItems("mixed-review"))
        await load(model, scope: .movie)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "second"])
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(handler.requests.count, 3)
    }

    func testComingBackCostsOneReadAndKeepsEveryPage() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("second", type: "movie") }
        handler.route(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(model)
        await load(model, scope: .movie, reset: false)
        // A change to a title on the first page comes with that page.
        PersonalStateSync.invalidateItemState(contentId: "first")
        await open(model)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "second"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(handler.requests.count, 3)
    }

    /// A collection can hide watched titles. The one played from its own page
    /// was further down, so the first page alone doesn't show the change.
    func testATitleWatchedMeanwhileLeavesTheListAndThePlaceIsKept() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("watched", type: "movie") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("next", type: "movie") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(model)
        await load(model, scope: .movie, reset: false)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "watched"])

        ResponseCache.shared.noteTitleChanged("watched")
        await open(model)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "next"])
    }

    func testSyncedProgressWithoutAStopRefreshesLaterCardsOnceOnReturn() async throws {
        let handler = StubURLProtocol.Handler()
        let first = Self.page("first", type: "movie", cursor: "second-page")
        let movie = Self.page("download", type: "movie")
        let completed = StubURLProtocol.Response.json(#"""
        {"items":[{"content_id":"download","type":"movie","title":"download",
          "user_state":{"played":true,"is_favorite":false,"in_watchlist":false}}],
         "total":2,"total_exact":true,"page":{"has_more":false}}
        """#)
        handler.expect(StubURLProtocol.any) { _ in first }
        handler.expect(StubURLProtocol.any) { _ in movie }
        handler.route(StubURLProtocol.any) { $0.query["cursor"] == nil ? first : completed }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(model)
        await load(model, scope: .movie, reset: false)
        XCTAssertEqual(model.items.last?.contentId, "download")
        XCTAssertNotEqual(model.items.last?.userState?.played, true)

        let payload = #"{"type":"event","channel":"user_state","event":"user_state.changed","data":{"profile_id":"profile-one","content_id":"download","change":"progress"}}"#
        let frame = try JSONDecoder().decode(HomeWatchStateRealtime.Frame.self, from: Data(payload.utf8))
        XCTAssertTrue(frame.isWatchStateChange(profileID: "profile-one"))
        for _ in 0..<5 {
            ResponseCache.shared.noteTitlesChanged(frame.changedTitles)
        }
        XCTAssertEqual(handler.requests.count, 2)

        await open(model)
        XCTAssertEqual(model.items.map(\.contentId), ["first", "download"])
        XCTAssertEqual(model.items.last?.userState?.played, true)
        await open(model)
        XCTAssertEqual(model.items.last?.userState?.played, true)
        XCTAssertEqual(handler.requests.map { $0.query["cursor"] },
                       [nil, "second-page", nil, "second-page", nil])
    }

    func testThePageAskedForBeforeLeavingIsLoadedOnReturn() async throws {
        let handler = StubURLProtocol.Handler()
        let gate = StubURLProtocol.Gate()
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("second", type: "movie", cursor: "third-page") }
        handler.expect(StubURLProtocol.any) { _ in
            await gate.wait()
            return Self.page("late", type: "movie")
        }
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "second-page") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("third", type: "movie") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(model)
        await load(model, scope: .movie, reset: false)
        let scroll = Task { await load(model, scope: .movie, reset: false) }
        try await waitUntil("the third page") { handler.requests.count == 3 }

        await open(model)
        await gate.open()
        await scroll.value
        XCTAssertEqual(model.items.map(\.contentId), ["first", "second", "third"])
        XCTAssertFalse(model.isLoading)
    }

    func testAPageOpenedOfflineShowsWhatWasCachedAndIsReadOnReturn() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect(StubURLProtocol.any) { _ in Self.page("cached", type: "movie") }
        handler.expect(StubURLProtocol.any) { _ in throw URLError(.networkConnectionLost) }
        handler.route(StubURLProtocol.any) { _ in Self.page("fresh", type: "movie") }
        let (api, tokens) = try await client(handler)
        await open(LibraryCollectionDetailViewModel(api: api, tokens: tokens))

        let offline = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(offline)
        XCTAssertEqual(offline.items.map(\.contentId), ["cached"])
        await open(offline)
        XCTAssertEqual(offline.items.map(\.contentId), ["fresh"])
    }

    func testComingBackAsAnotherProfileReadsTheCollectionAgain() async throws {
        let handler = StubURLProtocol.Handler()
        handler.route(StubURLProtocol.any) { Self.page($0.header("x-profile-id") ?? "", type: "movie") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await open(model)
        XCTAssertEqual(model.items.map(\.contentId), ["profile-one"])

        await tokens.setProfileId("profile-two")
        await open(model)
        XCTAssertEqual(model.items.map(\.contentId), ["profile-two"])
    }

    private func open(_ model: LibraryCollectionDetailViewModel) async {
        await model.load(libraryId: 7, collectionId: "mixed-review", kind: .regular, mediaScope: .movie,
                         reset: true, keepsPlace: true)
    }
}

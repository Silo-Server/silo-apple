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

    private func load(_ model: LibraryCollectionDetailViewModel, scope: LibraryMediaScope?,
                      reset: Bool = true, keepsLaterPages: Bool = false) async {
        await model.load(libraryId: 7, collectionId: "mixed-review", kind: .regular,
                         mediaScope: scope, reset: reset, keepsLaterPages: keepsLaterPages)
    }

    nonisolated private static func page(_ id: String, type: String, cursor: String? = nil, total: Int = 2) -> StubURLProtocol.Response {
        let paging = cursor.map { #""has_more":true,"next_cursor":"\#($0)""# } ?? #""has_more":false"#
        let json = #"{"items":[{"content_id":"\#(id)","type":"\#(type)","title":"\#(id)"}],"total":\#(total),"total_exact":true,"window_cursor":"window","page":{\#(paging)}}"#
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

    func testComingBackToAnUnchangedCollectionKeepsItsLaterPages() async throws {
        let handler = StubURLProtocol.Handler()
        handler.route(StubURLProtocol.any) { request in
            request.query["cursor"] == nil
                ? Self.page("first", type: "movie", cursor: "second-page")
                : Self.page("second", type: "movie")
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        await load(model, scope: .movie, reset: false)

        await load(model, scope: .movie, keepsLaterPages: true)

        XCTAssertEqual(model.items.map(\.contentId), ["first", "second"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(handler.requests.count, 3, "an unchanged first page needs no later page again")
    }

    /// The server's number counts ebooks, which the app leaves out: it is not
    /// shown, but it still tells whether the collection changed.
    func testComingBackToACollectionWithAnEbookKeepsItsLaterPages() async throws {
        let handler = StubURLProtocol.Handler()
        let titles = (0..<8).map { #"{"content_id":"t\#($0)","type":"movie","title":"t\#($0)"}"# }.joined(separator: ",")
        handler.route(StubURLProtocol.any) { request in
            guard request.query["cursor"] == nil else { return Self.page("last", type: "movie", total: 10) }
            return .json(#"{"items":[\#(titles),{"content_id":"e","type":"ebook","title":"e"}],"total":10,"total_exact":true,"window_cursor":"w","page":{"has_more":true,"next_cursor":"second-page"}}"#)
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: nil)
        await load(model, scope: nil, reset: false)

        await load(model, scope: nil, keepsLaterPages: true)

        XCTAssertEqual(model.items.map(\.contentId), (0..<8).map { "t\($0)" } + ["last"])
        XCTAssertNil(model.totalItems)
        XCTAssertEqual(handler.requests.count, 3)
    }

    func testARefreshFindsAChangeBelowAnUnchangedFirstPage() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect({ $0.query["cursor"] != nil }) { _ in Self.page("second", type: "movie") }
        handler.route(StubURLProtocol.any) { request in
            request.query["cursor"] == nil
                ? Self.page("first", type: "movie", cursor: "second-page")
                : Self.page("swapped-in", type: "movie")
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        await load(model, scope: .movie, reset: false)

        await load(model, scope: .movie)

        XCTAssertEqual(model.items.map(\.contentId), ["first", "swapped-in"])
    }

    func testAServerThatRefusesEveryCursorLeavesTheTitlesOnScreen() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect({ $0.query["cursor"] != nil }) { _ in Self.page("second", type: "movie") }
        handler.route(StubURLProtocol.any) { request in
            guard request.query["cursor"] != nil else { return Self.page("first", type: "movie", cursor: "dead") }
            let problem = #"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_cursor","title":"Invalid cursor","status":400,"detail":"The catalog source changed. Restart from the first page."}"#
            return StubURLProtocol.Response(status: 400, headers: ["Content-Type": "application/problem+json"],
                                            body: Data(problem.utf8))
        }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        await load(model, scope: .movie, reset: false)

        await load(model, scope: .movie)

        XCTAssertEqual(model.items.map(\.contentId), ["first", "second"])
        XCTAssertFalse(model.isLoading)
    }

    func testAChangedCollectionIsReadAgainAsFarAsItWasShown() async throws {
        let handler = StubURLProtocol.Handler()
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "a") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("second", type: "movie", cursor: "b") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("new", type: "movie", cursor: "c") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("first", type: "movie", cursor: "d") }
        handler.expect(StubURLProtocol.any) { _ in Self.page("second", type: "movie") }
        let (api, tokens) = try await client(handler)
        let model = LibraryCollectionDetailViewModel(api: api, tokens: tokens)
        await load(model, scope: .movie)
        await load(model, scope: .movie, reset: false)

        await load(model, scope: .movie)
        XCTAssertEqual(model.items.map(\.contentId), ["new", "first"])
        XCTAssertTrue(model.hasMore)

        await load(model, scope: .movie, reset: false)
        XCTAssertEqual(model.items.map(\.contentId), ["new", "first", "second"])
        XCTAssertEqual(handler.requests.last?.query["cursor"], "d")
    }
}

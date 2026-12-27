import XCTest
@testable import Silo

/// A collection row's Explore all page shuffles the collection it lists.
/// Section reads don't name that collection, so the page finds it in the
/// profile's layout.
@MainActor
final class SectionCatalogShuffleTests: XCTestCase {
    private let settingsPath = "/api/v2/profile/sections/settings"

    private func model(_ stub: APIv2TestStub) async throws -> SectionCatalogViewModel {
        let name = "SectionCatalogShuffleTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "row-test")
        await tokens.setServerUrl("https://row.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        return SectionCatalogViewModel(api: SiloAPI(http: http, tokenStore: tokens), tokens: tokens)
    }

    private func target(_ id: String, type: String = "collection", scope: SectionCatalogTarget.Scope = .home,
                        mediaScope: LibraryVideoScope? = nil) -> SectionCatalogTarget {
        SectionCatalogTarget(
            ResolvedSection(id: id, sectionType: type, title: id, featured: nil, itemLimit: nil,
                            totalCount: nil, isCustom: nil, customized: nil, items: []),
            scope: scope, mediaScope: mediaScope
        )
    }

    private func row(_ id: String, config: String) -> String {
        #"{"id":"\#(id)","section_type":"collection","title":"\#(id)","default_title":"","featured":false,"item_limit":20,"hidden":false,"is_custom":true,"customized":false,"position":0,"config":\#(config)}"#
    }

    private func layout(_ rows: String...) -> String {
        #"{"items":[\#(rows.joined(separator: ","))]}"#
    }

    /// Loads the page and waits for the lookup that runs beside it.
    private func open(_ model: SectionCatalogViewModel, _ target: SectionCatalogTarget) async throws {
        await model.load(target, reset: true)
        try await waitForShuffle(model)
    }

    private func waitForShuffle(_ model: SectionCatalogViewModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isFindingShuffleScope {
            guard ContinuousClock.now < deadline else { return XCTFail("The lookup never ended") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func stub() -> APIv2TestStub {
        let stub = APIv2TestStub()
        stub.reply(200, #"{"items":[{"content_id":"e1","type":"episode","title":"One"}],"total":1,"total_exact":true,"page":{"has_more":false}}"#)
        return stub
    }

    func testCollectionRowShufflesTheCollectionItLists() async throws {
        let stub = stub()
        stub.reply(path: settingsPath, 200, layout(
            row("mine", config: #"{"user_collection_id":"c-holiday","library_collection_id":"lc-old"}"#),
            row("server", config: #"{"library_collection_id":"lc-award"}"#)
        ))
        let model = try await model(stub)

        try await open(model, target("mine"))
        XCTAssertEqual(model.items.map(\.contentId), ["e1"])
        XCTAssertEqual(model.shuffleScope, ShuffleScopeRequest(kind: .userCollection, id: "c-holiday"))
        XCTAssertEqual(stub.requests.last { $0.path == settingsPath }?.query["scope"], "home")

        try await open(model, target("server", scope: .library(7)))
        XCTAssertEqual(model.shuffleScope, ShuffleScopeRequest(kind: .libraryCollection, id: "lc-award"))
        XCTAssertEqual(stub.requests.last { $0.path == settingsPath }?.query["library_id"], "7")
    }

    func testRowsAShuffleCannotMatchOfferNone() async throws {
        let stub = stub()
        let model = try await model(stub)

        try await open(model, target("recent", type: "recently_added"))
        try await open(model, target("mine", scope: .library(7), mediaScope: .movie))

        XCTAssertNil(model.shuffleScope)
        XCTAssertFalse(stub.requestedPaths.contains(settingsPath))
    }

    func testRejectedCursorResolvesTheReplacementCollection() async throws {
        let stub = stub()
        let model = try await model(stub)
        let cards = (1...catalogGridLoadMoreLead).map {
            #"{"content_id":"old-\#($0)","type":"episode","title":"Old"}"#
        }.joined(separator: ",")
        let first = #"{"items":[\#(cards)],"page":{"has_more":true,"next_cursor":"old-next"},"total":20,"total_exact":true}"#
        let changed = #"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_cursor","title":"Invalid cursor","status":400,"detail":"The catalog source changed."}"#
        stub.sequence(path: "/api/v2/catalog", [.json(200, first), .json(400, changed)])
        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"user_collection_id":"old"}"#)))
        try await open(model, target("mine"))
        XCTAssertEqual(model.shuffleScope?.id, "old")
        XCTAssertTrue(model.hasMore)

        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"library_collection_id":"new"}"#)))
        stub.hold(path: settingsPath)
        defer { stub.release() }
        let restart = Task { await model.load(target("mine"), reset: false) }
        await stub.waitUntilHeld()
        XCTAssertNil(model.shuffleScope)
        stub.release()
        await restart.value
        XCTAssertEqual(model.items.map(\.contentId), ["e1"])
        try await waitForShuffle(model)
        XCTAssertEqual(model.shuffleScope, ShuffleScopeRequest(kind: .libraryCollection, id: "new"))
        XCTAssertEqual(stub.requests.filter { $0.path == "/api/v2/catalog" }.map { $0.query["cursor"] },
                       [nil, "old-next", nil])
    }

    func testFailedRefreshCannotPublishNewSettingsForRetainedCards() async throws {
        let stub = stub()
        let model = try await model(stub)
        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"user_collection_id":"old"}"#)))
        try await open(model, target("mine"))
        XCTAssertEqual(model.shuffleScope?.id, "old")

        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"user_collection_id":"new"}"#)))
        stub.reply(500, "{}")
        stub.hold(path: "/api/v2/catalog")
        defer { stub.release() }
        let refresh = Task { await model.load(target("mine"), reset: true) }
        await stub.waitUntilHeld()
        XCTAssertNil(model.shuffleScope)
        stub.release()
        await refresh.value
        try await waitForShuffle(model)
        XCTAssertEqual(model.items.map(\.contentId), ["e1"])
        XCTAssertNil(model.shuffleScope)
    }

    func testRefreshFollowsTheRow() async throws {
        let stub = stub()
        let model = try await model(stub)
        stub.reply(path: settingsPath, 500, "{}")
        try await open(model, target("mine"))
        XCTAssertNil(model.shuffleScope)
        XCTAssertEqual(model.items.map(\.contentId), ["e1"], "A failed lookup leaves the titles alone")

        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"user_collection_id":"c-holiday"}"#)))
        try await open(model, target("mine"))
        XCTAssertEqual(model.shuffleScope?.id, "c-holiday")

        // The row may list another collection by now, so its old one goes too.
        stub.reply(path: settingsPath, 500, "{}")
        try await open(model, target("mine"))
        XCTAssertNil(model.shuffleScope)

        stub.reply(path: settingsPath, 200, layout(row("mine", config: #"{"user_collection_id":"c-holiday"}"#)))
        try await open(model, target("mine"))
        XCTAssertNotNil(model.shuffleScope)

        // The row was removed elsewhere: its page is gone, and so is Shuffle.
        stub.reply(404, "{}")
        try await open(model, target("mine"))
        XCTAssertTrue(model.isUnavailable)
        XCTAssertNil(model.shuffleScope)
    }
}

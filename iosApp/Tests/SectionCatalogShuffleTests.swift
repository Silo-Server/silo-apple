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

    func testCollectionRowShufflesTheCollectionItLists() async throws {
        let stub = APIv2TestStub()
        let rows = [
            row("mine", config: #"{"user_collection_id":"c-holiday"}"#),
            row("server", config: #"{"library_collection_id":"lc-award"}"#),
        ].joined(separator: ",")
        stub.reply(path: settingsPath, 200, #"{"items":[\#(rows)]}"#)
        let model = try await model(stub)

        await model.findShuffleScope(target("mine"))
        XCTAssertEqual(model.shuffleScope, ShuffleScopeRequest(kind: .userCollection, id: "c-holiday"))
        XCTAssertEqual(stub.requests.last?.query["scope"], "home")

        await model.findShuffleScope(target("server", scope: .library(7)))
        XCTAssertEqual(model.shuffleScope, ShuffleScopeRequest(kind: .libraryCollection, id: "lc-award"))
        XCTAssertEqual(stub.requests.last?.query["library_id"], "7")
    }

    func testRowsShuffleCannotMatchOfferNone() async throws {
        let stub = APIv2TestStub()
        let model = try await model(stub)

        await model.findShuffleScope(target("recent", type: "recently_added"))
        await model.findShuffleScope(target("mine", scope: .library(7), mediaScope: .movie))

        XCTAssertNil(model.shuffleScope)
        XCTAssertFalse(model.isFindingShuffleScope)
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testFailedLookupIsRetriedByTheNextOne() async throws {
        let stub = APIv2TestStub()
        let model = try await model(stub)
        stub.reply(path: settingsPath, 500, "{}")
        await model.findShuffleScope(target("mine"))
        XCTAssertNil(model.shuffleScope)
        XCTAssertFalse(model.isFindingShuffleScope)

        stub.reply(path: settingsPath, 200, #"{"items":[\#(row("mine", config: #"{"user_collection_id":"c-holiday"}"#))]}"#)
        await model.findShuffleScope(target("mine"))
        XCTAssertEqual(model.shuffleScope?.id, "c-holiday")
    }
}

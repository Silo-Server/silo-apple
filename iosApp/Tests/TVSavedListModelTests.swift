#if os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// What the Apple TV watchlist shows while sort and filter answers come and go.
@MainActor
final class TVSavedListModelTests: XCTestCase {
    private var stub = APIv2TestStub()

    override func setUp() async throws {
        try await super.setUp()
        stub = APIv2TestStub()
    }

    private func model() async throws -> TVSavedListModel {
        let name = "TVSavedListModelTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil), defaults: defaults)
        await tokens.switchActiveServer(serverId: "tv-saved-list-test")
        await tokens.setServerUrl("https://tv-saved-list.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        let capability = ImageSizeCapability(platformPrefersLargeImages: false) { throw URLError(.unsupportedURL) }
        return TVSavedListModel(
            kind: .watchlist,
            api: SiloAPI(http: http, tokenStore: tokens, imageSizeCapability: capability),
            prefs: BrowsePrefsStore(defaults: defaults)
        )
    }

    private func card(_ id: String) -> String { #"{"content_id":"\#(id)","type":"movie","title":"\#(id)"}"# }

    private func page(_ ids: [String]) -> APIv2TestStub.Reply {
        .json(200, #"{"items":[\#(ids.map(card).joined(separator: ","))],"page":{"has_more":false},"total":\#(ids.count),"total_exact":true,"window_cursor":"w"}"#)
    }

    private func items(_ ids: [String]) throws -> [BrowseItem] {
        try ids.map { try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(card($0).utf8)) }
    }

    private var movies: CatalogFilterState {
        var filters = CatalogFilterState()
        filters.mediaScope = "movie"
        return filters
    }

    func testTheListHoldsStillUntilTheSortArrives() async throws {
        let model = try await model()
        let list = try items(["b", "a"])
        stub.reply(page(["a", "b"]))

        model.setArrangement(SavedListArrangement(sort: .title))
        XCTAssertEqual(model.visibleItems(list)?.map(\.contentId), ["b", "a"])
        XCTAssertTrue(model.isRearranging)

        await model.loadMatches()
        XCTAssertEqual(model.visibleItems(list)?.map(\.contentId), ["a", "b"])
        XCTAssertFalse(model.isRearranging)
    }

    func testClearingFiltersThatMatchedNothingDropsTheEmptyAnswer() async throws {
        let model = try await model()
        let list = try items(["b", "a"])
        stub.sequence([page([]), page(["a", "b"])])
        model.setArrangement(SavedListArrangement(sort: .title, filters: movies))
        await model.loadMatches()
        XCTAssertEqual(model.visibleItems(list)?.isEmpty, true)

        model.clearFilters()
        XCTAssertNil(model.visibleItems(list), "loading, not still \"No titles match\"")

        await model.loadMatches()
        XCTAssertEqual(model.visibleItems(list)?.map(\.contentId), ["a", "b"])
    }

    func testOnlyAFirstReadThatFailsShowsAnError() async throws {
        let model = try await model()
        let list = try items(["b", "a"])
        stub.sequence([.json(400, "{}"), page(["a", "b"]), .json(400, "{}")])
        model.setArrangement(SavedListArrangement(sort: .title))

        await model.loadMatches()
        XCTAssertNotNil(model.error)

        await model.loadMatches()
        XCTAssertNil(model.error, "trying again recovers")

        await model.loadMatches()
        XCTAssertNil(model.error, "a failed refresh keeps the titles showing")
        XCTAssertEqual(model.visibleItems(list)?.map(\.contentId), ["a", "b"])
    }

    func testFilterChoicesAreReadAgainOnlyWhileMissing() async throws {
        let model = try await model()
        let choices = #"{"genres":["Drama"],"studios":[],"networks":[],"countries":[],"content_ratings":[],"original_languages":[],"authors":[],"narrators":[],"series":[]}"#
        stub.sequence([.json(400, "{}"), .json(200, choices)])

        await model.loadFacets()
        XCTAssertNil(model.facets, "a failed read is not an empty set of choices")

        await model.loadFacetsIfMissing()
        await model.loadFacetsIfMissing()
        XCTAssertEqual(model.facets?.genres, ["Drama"])
        XCTAssertEqual(stub.requests.count, 2)
        XCTAssertEqual(stub.requests.last?.query["source"], "watchlist")
    }

    func testAReadOvertakenByALaterOneIsDropped() async throws {
        let model = try await model()
        let list = try items(["b", "a"])
        stub.sequence([page(["a"]), page(["a", "b"])])
        model.setArrangement(SavedListArrangement(filters: movies))
        stub.hold()
        let older = Task { await model.loadMatches() }
        await stub.waitUntilHeld()
        await model.loadMatches()
        stub.release()
        await older.value

        XCTAssertEqual(model.visibleItems(list)?.map(\.contentId), ["b", "a"])
    }
}
#endif

import Foundation
import XCTest
@testable import Silo

@MainActor
final class SearchPagingTests: XCTestCase {
    private let stub = APIv2TestStub()

    /// A search for "heat" whose first page has loaded.
    private func searchedModel() async throws -> (SearchViewModel, TokenStore) {
        let name = "SearchPagingTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "search-paging-test")
        await tokens.setServerUrl("https://search.example")
        await tokens.setProfileId("profile-one")
        let model = SearchViewModel(
            api: SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        )
        model.query = "heat"
        await model.performSearch()
        XCTAssertEqual(model.results.map(\.contentId), ["movie:heat"])
        return (model, tokens)
    }

    func testAFailedNextPageKeepsTheResultsAndCanBeReadAgain() async throws {
        stub.sequence([
            .json(200, Self.page("movie:heat", nextCursor: "page-2")),
            .failure(URLError(.networkConnectionLost)),
            .json(200, Self.page("movie:thief")),
        ])
        let (model, _) = try await searchedModel()

        await model.loadMore()
        XCTAssertEqual(model.contentState, .results)
        XCTAssertEqual(model.results.map(\.contentId), ["movie:heat"])

        await model.loadMore()
        XCTAssertEqual(model.results.map(\.contentId), ["movie:heat", "movie:thief"])
        XCTAssertEqual(stub.requests.last?.query["cursor"], "page-2")
    }

    /// The next page belongs to the owner of the first, so no retry of it can
    /// succeed; the search has to offer Try Again.
    func testANextPageOfAnotherOwnerOffersANewSearch() async throws {
        stub.reply(.json(200, Self.page("movie:heat", nextCursor: "page-2")))
        let (model, tokens) = try await searchedModel()
        await tokens.setProfileId("profile-two")

        await model.loadMore()
        guard case .failed = model.contentState else { return XCTFail("\(model.contentState)") }

        await model.performSearch()
        XCTAssertEqual(model.contentState, .results)
    }

    private static func page(_ id: String, nextCursor: String? = nil) -> String {
        let page = nextCursor.map { #"{"has_more":true,"next_cursor":"\#($0)"}"# } ?? #"{"has_more":false}"#
        return #"{"items":[{"content_id":"\#(id)","type":"movie","title":"\#(id)"}],"page":\#(page),"total":2,"total_exact":true,"window_cursor":"w"}"#
    }
}

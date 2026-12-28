import Foundation
import XCTest
@testable import Silo

/// What heads a collection's page: its description, and its own artwork or
/// else that of its first title that has any.
@MainActor
final class CollectionHeroTests: XCTestCase {
    private func api(_ stub: APIv2TestStub) async throws -> SiloAPI {
        let name = "CollectionHeroTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "collection-hero-test")
        await tokens.setServerUrl("https://library.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        stub.reply(path: "/api/v2/profile/sections/settings", 200, #"{"items":[]}"#)
        stub.reply(path: "/api/v2/profile/sections", 200, #"{"items":[]}"#)
        return SiloAPI(http: http, tokenStore: tokens)
    }

    /// A library collection's page, with the Collections tab answering `details`.
    private func libraryPlacement(details: String, status: Int = 200) async throws -> CollectionPlacementModel {
        let stub = APIv2TestStub()
        let api = try await api(stub)
        stub.reply(path: "/api/v2/library/7/collections", status, """
        {"library_id":"7","groups":[],"collections":[
          {"id":"c1","library_ids":["7"],"title":"Picks","collection_type":"manual","poster_url":"","item_count":3\(details)}
        ]}
        """)
        return CollectionPlacementModel(
            collectionId: "c1", title: "Picks", isUserCollection: false, sourceLibraryId: 7,
            api: api, loadLibraries: { LibrariesResponse(libraries: []) }, requestIdentity: { nil }
        )
    }

    private func titles() throws -> [BrowseItem] {
        let json = """
        [{"content_id":"a","type":"movie","title":"A"},
         {"content_id":"b","type":"movie","title":"B","backdrop_url":""},
         {"content_id":"c","type":"movie","title":"C","backdrop_url":"https://art.example/c.jpg","backdrop_thumbhash":"hash-c"},
         {"content_id":"d","type":"movie","title":"D","backdrop_url":"https://art.example/d.jpg"}]
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([BrowseItem].self, from: Data(json.utf8))
    }

    func testALibraryCollectionShowsItsOwnDescriptionAndArtwork() async throws {
        let model = try await libraryPlacement(
            details: #","description":"Hand picked.","backdrop_url":"/img/own.jpg","backdrop_thumbhash":"hash-own""#
        )
        let titles = try titles()
        XCTAssertNil(CollectionHeroBackdrop.resolve(placement: model, items: titles),
                     "a title's artwork must not show before the collection's own is known")

        await model.load()

        XCTAssertEqual(model.details?.description, "Hand picked.")
        XCTAssertEqual(CollectionHeroBackdrop.resolve(placement: model, items: titles),
                       .init(url: "https://library.example/img/own.jpg", thumbhash: "hash-own"))
    }

    func testACollectionWithoutArtworkBorrowsItsFirstTitlesThatHasAny() async throws {
        let model = try await libraryPlacement(details: #","description":" ","backdrop_url":"""#)
        await model.load()

        XCTAssertNil(model.details?.description)
        XCTAssertEqual(CollectionHeroBackdrop.resolve(placement: model, items: try titles()),
                       .init(url: "https://art.example/c.jpg", thumbhash: "hash-c"))
    }

    func testAFailedReadStillShowsATitlesArtwork() async throws {
        let model = try await libraryPlacement(details: "", status: 500)
        await model.load()

        XCTAssertEqual(CollectionHeroBackdrop.resolve(placement: model, items: try titles())?.url,
                       "https://art.example/c.jpg")
    }

    func testAPersonalCollectionShowsItsDescription() async throws {
        let stub = APIv2TestStub()
        let api = try await api(stub)
        stub.reply(path: "/api/v2/collections/capabilities", 200,
                   #"{"revision":"1","state":"available","allowed":true,"groups":false,"login_sharing":false}"#)
        let record = APIv2TestStub.Reply.json(
            200, #"{"id":"p1","name":"Mine","collection_type":"manual","description":"For rainy days."}"#,
            headers: ["ETag": #""v1""#]
        )
        stub.sequence(path: "/api/v2/collections/p1", [record, record])
        let model = CollectionPlacementModel(
            collectionId: "p1", title: "Mine", isUserCollection: true,
            api: api, loadLibraries: { LibrariesResponse(libraries: []) }, requestIdentity: { nil }
        )
        await model.loadDetails()

        XCTAssertEqual(model.details?.description, "For rainy days.")
        XCTAssertEqual(stub.requests.count, 1, "a page without pinning reads nothing about where it shows")

        await model.load()

        XCTAssertEqual(model.details?.description, "For rainy days.")
    }
}

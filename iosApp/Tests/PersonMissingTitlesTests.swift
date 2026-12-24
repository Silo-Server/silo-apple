import XCTest
@testable import Silo

/// The person page's Not in library view.
@MainActor
final class PersonMissingTitlesTests: XCTestCase {
    private let stub = APIv2TestStub()
    private let listPath = "/api/v2/catalog/people/7/missing-titles"
    private let capabilityPath = "/api/v2/capabilities/person-missing-titles"

    private func api() async throws -> (SiloAPI, TokenStore) {
        let name = "PersonMissingTitlesTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://requests.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile-one")
        return (SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens), tokens)
    }

    private static func page(_ ids: [Int], next: String? = nil) -> APIv2TestStub.Reply {
        let items = ids.map {
            #"{"media_type":"movie","tmdb_id":\#($0),"title":"Title \#($0)","availability":"missing","request":{"requestable":true},"roles":["Pilot"]}"#
        }
        let page = next.map { #"{"has_more":true,"next_cursor":"\#($0)"}"# } ?? #"{"has_more":false}"#
        return .json(200, #"{"tmdb_linked":true,"items":[\#(items.joined(separator: ","))],"page":\#(page)}"#)
    }

    private static func problem(_ type: String, _ status: Int) -> APIv2TestStub.Reply {
        .json(status, #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"T","status":\#(status),"detail":"D","instance":"urn:silo:request:1"}"#)
    }

    private var listCursors: [String?] {
        stub.requests.filter { $0.path == listPath }.map { $0.query["cursor"] }
    }

    /// The grid asks for more only when a new last card appears, so a page
    /// that adds none would end the list early.
    func testPagesThatAddNothingAreReadPast() async throws {
        let list = PersonMissingTitlesModel(personId: "7", filter: .movies, api: try await api().0)
        stub.sequence(path: listPath, [
            Self.page([], next: "a"), Self.page([1, 2], next: "b"),
            Self.page([2], next: "c"), Self.page([], next: "d"), Self.page([2, 3]),
        ])
        await list.loadMore()
        XCTAssertEqual(list.results.map(\.tmdbId), [1, 2])
        await list.loadMore()
        XCTAssertEqual(list.results.map(\.tmdbId), [1, 2, 3])
        XCTAssertFalse(list.hasMore)
        XCTAssertEqual(listCursors, [nil, "a", "b", "c", "d"])
    }

    /// The server refuses an old cursor for good once the viewer's access
    /// changed, so trying it again would never work.
    func testARefusedCursorStartsTheListOver() async throws {
        let list = PersonMissingTitlesModel(personId: "7", filter: .all, api: try await api().0)
        stub.sequence(path: listPath, [Self.page([1, 2], next: "a"), Self.problem("invalid_cursor", 400), Self.page([2])])
        await list.loadMore()
        await list.loadMore()
        XCTAssertEqual(list.results.map(\.tmdbId), [2])
        XCTAssertEqual(listCursors, [nil, "a", nil])
    }

    /// Requests turned off while the list is open, for everyone or for this
    /// viewer: no error, no switch, and no title left on screen.
    func testLosingRequestsClosesTheOpenList() async throws {
        for (refusal, capability) in [
            (Self.problem("capability_disabled", 409), #"{"state":"disabled","allowed":false}"#),
            (Self.problem("permission_denied", 403), #"{"state":"available","allowed":false}"#),
        ] {
            let requests = RequestsFeatureStore {
                RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
            }
            let page = PersonDetailViewModel(personId: "7", api: try await api().0, requests: requests)
            page.person = Person(id: "7", name: "Mara Quill", bio: nil, birthDate: nil, deathDate: nil, birthplace: nil,
                                 photoThumbhash: nil, tmdbId: "970000007", imdbId: nil, tvdbId: nil)
            stub.reply(path: capabilityPath, 200, #"{"state":"available","allowed":true}"#)
            stub.sequence(path: listPath, [Self.page([1], next: "a"), refusal])
            await page.checkMissingTitles()
            await page.openMissingTitles()
            XCTAssertEqual(page.missingTitles?.results.count, 1)

            stub.reply(path: capabilityPath, 200, capability)
            await page.loadMoreMissingTitles()
            XCTAssertNil(page.missingTitles)
            XCTAssertFalse(page.showsMissingTitlesSwitch)
        }
    }

    /// A create is not idempotent, and the card belongs to the profile that
    /// saw it.
    func testACardsRequestIsNeverResentOrSentForAnotherProfile() async throws {
        let (api, tokens) = try await api()
        let list = PersonMissingTitlesModel(personId: "7", filter: .all, api: api)
        stub.sequence(path: listPath, [Self.page([1, 2])])
        await list.loadMore()
        stub.reply(path: "/api/v2/requests", .failure(URLError(.networkConnectionLost)))
        await list.request(list.results[0])
        await list.request(list.results[0])
        XCTAssertFalse(list.offersRequest(list.results[0]))
        XCTAssertEqual(stub.requestedPaths.filter { $0 == "/api/v2/requests" }.count, 1)

        await tokens.setProfileId("profile-two")
        await list.request(list.results[1])
        XCTAssertEqual(stub.requestedPaths.filter { $0 == "/api/v2/requests" }.count, 1)
    }
}

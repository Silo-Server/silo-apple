import XCTest
@testable import Silo

/// The person page's Not in library view.
@MainActor
final class PersonMissingTitlesTests: XCTestCase {
    private let stub = APIv2TestStub()
    private let listPath = "/api/v2/catalog/people/7/missing-titles"
    private let capabilityPath = "/api/v2/capabilities/person-missing-titles"
    private let minePath = "/api/v2/requests/mine"
    private let createPath = "/api/v2/requests"

    private func api() async throws -> (SiloAPI, TokenStore) {
        stub.reply(path: minePath, 200, #"{"items":[],"page":{"has_more":false}}"#)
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

    private static func page(_ ids: [Int], next: String? = nil, requestable: Bool = true) -> APIv2TestStub.Reply {
        let items = ids.map {
            #"{"media_type":"movie","tmdb_id":\#($0),"title":"Title \#($0)","availability":"missing","request":{"requestable":\#(requestable)},"roles":["Pilot"]}"#
        }
        let page = next.map { #"{"has_more":true,"next_cursor":"\#($0)"}"# } ?? #"{"has_more":false}"#
        return .json(200, #"{"tmdb_linked":true,"items":[\#(items.joined(separator: ","))],"page":\#(page)}"#)
    }

    private static func pendingRecord() throws -> MediaRequest {
        try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(#"{"id":"r1","provider":"tmdb","media_type":"movie","tmdb_id":1,"title":"Title 1","status":"pending","outcome":"active","is_anime":false,"targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}"#.utf8))
    }

    private static func problem(_ type: String, _ status: Int) -> APIv2TestStub.Reply {
        .json(status, #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"T","status":\#(status),"detail":"D","instance":"urn:silo:request:1"}"#)
    }

    private func list(_ filter: PersonMediaFilter, _ api: SiloAPI) -> PersonMissingTitlesModel {
        PersonMissingTitlesModel(personId: "7", filter: filter, api: api, requests: PersonTitleRequests())
    }

    private var listCursors: [String?] {
        stub.requests.filter { $0.path == listPath }.map { $0.query["cursor"] }
    }

    /// The grid asks for more only when a new last card appears, so a page
    /// that adds none would end the list early.
    func testPagesThatAddNothingAreReadPast() async throws {
        let list = list(.movies, try await api().0)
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
        let list = list(.all, try await api().0)
        stub.sequence(path: listPath, [Self.page([1, 2], next: "a"), Self.problem("invalid_cursor", 400), Self.page([2])])
        await list.loadMore()
        await list.loadMore()
        XCTAssertEqual(list.results.map(\.tmdbId), [2])
        XCTAssertEqual(listCursors, [nil, "a", nil])
    }

    private func person(_ api: SiloAPI) -> PersonDetailViewModel {
        let page = PersonDetailViewModel(personId: "7", api: api, requests: RequestsFeatureStore {
            RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
        })
        page.person = Person(id: "7", name: "Mara Quill", bio: "Invented.", birthDate: "1979-04-12", deathDate: nil,
                             birthplace: nil, photoUrl: "https://requests.example/photo.jpg", photoThumbhash: nil, tmdbId: "970000007", imdbId: nil, tvdbId: nil)
        return page
    }

    private static let offered = #"{"state":"available","allowed":true}"#

    func testLateCapabilityResponseCannotRestoreWithdrawnSwitch() async throws {
        let page = person(try await api().0)
        stub.reply(path: capabilityPath, 200, Self.offered)
        await page.checkMissingTitles()
        XCTAssertTrue(page.showsMissingTitlesSwitch)
        stub.hold(path: capabilityPath)
        let older = Task { await page.checkMissingTitles() }
        await stub.waitUntilHeld()
        stub.reply(path: capabilityPath, 200, #"{"state":"disabled","allowed":false}"#)
        await page.checkMissingTitles()
        XCTAssertFalse(page.showsMissingTitlesSwitch)
        stub.release()
        await older.value
        XCTAssertFalse(page.showsMissingTitlesSwitch)
    }

    func testCompletedDownloadAwaitingImportBlocksCardRequestAcrossPages() async throws {
        defer { RequestsEventBus.shared.reset() }
        let list = list(.all, try await api().0)
        stub.sequence(path: listPath, [Self.page([2], next: "a"), Self.page([1])])
        let importing = #"{"id":"r1","provider":"tmdb","media_type":"movie","tmdb_id":1,"title":"Title 1","status":"completed","state":"processing","outcome":"active","is_anime":false,"targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T04:04:05.000Z"}"#
        stub.reply(path: minePath, 200, #"{"items":[\#(importing)],"page":{"has_more":false}}"#)
        await list.loadMore()
        XCTAssertTrue(list.offersRequest(try XCTUnwrap(list.results.first)))
        await list.loadMore()
        let title = try XCTUnwrap(list.results.last)
        XCTAssertEqual(title.tmdbId, 1)
        XCTAssertEqual(title.request.state, .processing)
        XCTAssertFalse(list.offersRequest(title))
        await list.request(title)
        XCTAssertEqual(stub.requestedPaths.filter { $0 == minePath }.count, 1)
        XCTAssertFalse(stub.methods.contains("POST"))
    }

    func testFailedOwnRequestsReadLeavesCardsBrowsableWithoutSending() async throws {
        defer { RequestsEventBus.shared.reset() }
        let list = list(.all, try await api().0)
        stub.reply(path: listPath, Self.page([1]))
        stub.reply(path: minePath, .failure(URLError(.notConnectedToInternet)))
        await list.loadMore()
        let title = try XCTUnwrap(list.results.first)
        XCTAssertFalse(list.offersRequest(title))
        await list.request(title)
        XCTAssertTrue(stub.requestedPaths.contains(minePath))
        XCTAssertFalse(stub.methods.contains("POST"))
    }

    /// Requests turned off while the list is open: no error, no switch, and
    /// no title left on screen.
    func testLosingRequestsClosesTheOpenList() async throws {
        let page = person(try await api().0)
        stub.reply(path: capabilityPath, 200, Self.offered)
        stub.sequence(path: listPath, [Self.page([1], next: "a"), Self.problem("capability_disabled", 409)])
        await page.checkMissingTitles()
        await page.openMissingTitles()
        XCTAssertEqual(page.missingTitles?.results.count, 1)

        stub.reply(path: capabilityPath, 200, #"{"state":"disabled","allowed":false}"#)
        await page.loadMoreMissingTitles()
        XCTAssertNil(page.missingTitles)
        XCTAssertFalse(page.showsMissingTitlesSwitch)
    }

    /// The access that decides the check doesn't change after a network
    /// failure, so nothing else would bring the switch back.
    func testRetryBringsBackTheSwitchAfterAFailedCheck() async throws {
        let page = person(try await api().0)
        stub.fail()
        await page.checkMissingTitles()
        XCTAssertFalse(page.showsMissingTitlesSwitch)
        stub.reply(path: capabilityPath, 200, Self.offered)
        await page.reload()
        XCTAssertTrue(page.showsMissingTitlesSwitch)
    }

    /// A create is not idempotent. After a lost answer, neither the card in
    /// another filter's list nor the title's own page may offer it again.
    func testAnUnconfirmedRequestIsNotOfferedAgain() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (api, _) = try await api()
        let page = person(api)
        stub.reply(path: capabilityPath, 200, Self.offered)
        stub.reply(path: listPath, Self.page([1]))
        stub.reply(path: createPath, .failure(URLError(.networkConnectionLost)))
        await page.checkMissingTitles()
        await page.openMissingTitles()
        let title = try XCTUnwrap(page.missingTitles?.results.first)
        stub.hold(path: createPath)
        let request = Task { await page.requestMissingTitle(title) }
        await stub.waitUntilHeld()
        await page.applyFilter(.movies)
        stub.release()
        await request.value

        let list = try XCTUnwrap(page.missingTitles)
        XCTAssertFalse(list.offersRequest(list.results[0]))
        await page.requestMissingTitle(list.results[0])
        XCTAssertEqual(stub.requestedPaths.filter { $0 == createPath }.count, 1)
        RequestDetailCache.shared.seed(list.results[0])
        XCTAssertNotEqual(RequestDetailCache.shared.requestState(mediaType: .movie, tmdbId: 1)?.requestable, true)

        // Another list learns that the server has it. This one's older card
        // still says it can be requested.
        let other = self.list(.all, api)
        stub.sequence(path: listPath, [Self.page([1], requestable: false)])
        await other.loadMore()
        XCTAssertFalse(list.offersRequest(list.results[0]))

        // A list read afterwards says the server never got it.
        await page.openMissingTitles()
        let fresh = try XCTUnwrap(page.missingTitles)
        XCTAssertTrue(fresh.offersRequest(fresh.results[0]))
    }

    /// The title's own page can lose the answer too, and it waits for a
    /// card's request that is still on its way.
    func testACardAndTheTitlesPageShareWhatIsUnconfirmed() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (api, _) = try await api()
        let list = list(.all, api)
        stub.reply(path: listPath, Self.page([1]))
        await list.loadMore()
        XCTAssertTrue(list.offersRequest(list.results[0]))
        stub.reply(path: "/api/v2/requests/detail/movie/1", 200, #"{"media_type":"movie","tmdb_id":1,"title":"Title 1","genres":[],"production_companies":[],"networks":[],"cast":[],"creators":[],"recommendations":[],"availability":"missing","request":{"requestable":true}}"#)
        let page = RequestDetailViewModel(mediaType: .movie, tmdbId: 1, api: api, cache: RequestDetailCache())
        await page.load()
        let lost = APIv2TestStub.Reply.failure(URLError(.networkConnectionLost))
        stub.sequence(path: createPath, [lost])
        await page.submitRequest()
        XCTAssertTrue(stub.requestedPaths.contains(createPath))
        XCTAssertFalse(list.offersRequest(list.results[0]))

        RequestsEventBus.shared.reset()
        stub.sequence(path: createPath, [lost])
        stub.hold(path: createPath)
        let sent = stub.requestedPaths.filter { $0 == createPath }.count
        let card = Task { await list.request(list.results[0]) }
        await stub.waitUntilHeld()
        XCTAssertEqual(page.primaryAction, .submitting)
        await page.submitRequest()
        XCTAssertEqual(stub.requestedPaths.filter { $0 == createPath }.count, sent + 1)
        stub.release()
        await card.value
        XCTAssertFalse(list.offersRequest(list.results[0]))

        // A record that arrives shows before the page has read the title again.
        RequestsEventBus.shared.reset()
        XCTAssertEqual(page.primaryAction, .request)
        page.applyRequestUpdate(try Self.pendingRecord())
        XCTAssertEqual(page.primaryAction, .status(.pending))
    }

    /// A filter change can start a read before the request is recorded.
    func testAPageOlderThanARequestDoesNotOfferItAgain() async throws {
        let list = list(.movies, try await api().0)
        stub.reply(path: listPath, Self.page([1]))
        stub.hold(path: listPath)
        let load = Task { await list.loadMore() }
        await stub.waitUntilHeld()
        list.applyRequestUpdate(try Self.pendingRecord())
        stub.release()
        await load.value
        XCTAssertFalse(list.offersRequest(try XCTUnwrap(list.results.first)))
    }

    func testAPageOlderThanALostAnswerDoesNotOfferItAgain() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (api, _) = try await api()
        let first = list(.all, api), second = list(.movies, api)
        stub.reply(path: listPath, Self.page([1]))
        stub.reply(path: createPath, .failure(URLError(.networkConnectionLost)))
        await first.loadMore()
        stub.hold(path: listPath)
        let load = Task { await second.loadMore() }
        await stub.waitUntilHeld()
        await first.request(first.results[0])
        stub.release()
        await load.value
        XCTAssertFalse(second.offersRequest(try XCTUnwrap(second.results.first)))
    }

    func testACardsRequestIsNotSentForAnotherProfile() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (api, tokens) = try await api()
        let list = list(.all, api)
        stub.reply(path: listPath, Self.page([1]))
        await list.loadMore()
        await tokens.setProfileId("profile-two")
        await list.request(list.results[0])
        XCTAssertFalse(stub.requestedPaths.contains(createPath))
    }

    /// The filter picked under Not in library is applied to the library
    /// while its first read can still be on the way.
    func testANewFilterReplacesALibraryReadOnItsWay() async throws {
        let page = person(try await api().0)
        stub.reply(200, #"{"items":[{"content_id":"m1","type":"movie","title":"Paper Orchard"}],"total":1,"total_exact":true,"page":{"has_more":false}}"#)
        stub.hold()
        let first = Task { await page.applyFilter(.series) }
        await stub.waitUntilHeld()
        await page.applyFilter(.movies)
        stub.release()
        await first.value
        XCTAssertEqual(page.items.count, 1)
        XCTAssertFalse(page.isLoadingItems)
    }
}

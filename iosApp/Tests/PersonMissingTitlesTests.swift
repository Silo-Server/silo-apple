import Foundation
import SwiftUI
import XCTest
@testable import Silo

/// A person's titles missing from the library
/// (`GET /api/v2/catalog/people/{id}/missing-titles`) and the capability that
/// gates the person page's Not in library view, decoded from the vendored
/// server fixtures.
final class PersonMissingTitlesTests: XCTestCase {
    private var stub = APIv2TestStub()

    override func setUp() {
        super.setUp()
        stub = APIv2TestStub()
    }

    private func api() async throws -> SiloAPI {
        try await apiAndTokens().0
    }

    private func apiAndTokens() async throws -> (SiloAPI, TokenStore) {
        let name = "PersonMissingTitlesTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://silo.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile-one")
        return (SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens), tokens)
    }

    private func fixture(_ name: String, setting members: [String: Any] = [:]) -> String {
        APIv2FixtureTestSupport.text(named: name, bundleClass: Self.self, setting: members)
    }

    private func title(reason: String?, requestable: Bool, status: String? = nil) throws -> PersonMissingTitle {
        var request: [String: Any] = ["requestable": requestable]
        if let reason { request["reason"] = reason }
        if let status { request["status"] = status }
        let object: [String: Any] = [
            "media_type": "movie", "tmdb_id": 949, "title": "Heat", "availability": "missing",
            "in_watchlist": false, "roles": ["Vincent Hanna"], "request": request,
        ]
        return try HTTPClient.makeJSONDecoder().decode(
            PersonMissingTitle.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // MARK: List

    func testListReadsOnePageOfTheFilteredTitlesWithRolesForTheActingProfile() async throws {
        let api = try await api()
        stub.reply(200, fixture("list_person_missing_titles_ok"))

        let list = try await api.personMissingTitles(personId: "7", mediaType: .series, limit: 60)

        let sent = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.path, "/api/v2/catalog/people/7/missing-titles")
        XCTAssertEqual(sent.query["media_type"], "series")
        XCTAssertEqual(sent.query["limit"], "60")
        XCTAssertNil(sent.query["cursor"])
        XCTAssertEqual(sent.header("X-Profile-Id"), "profile-one")
        XCTAssertTrue(list.tmdbLinked)
        let heat = try XCTUnwrap(list.items.first)
        XCTAssertEqual(heat.result.title, "Heat")
        XCTAssertEqual(heat.result.tmdbId, 949)
        XCTAssertEqual(heat.result.mediaType, .movie)
        XCTAssertTrue(heat.result.request.requestable)
        XCTAssertEqual(heat.rolesLine, "Lead Detective, Producer")
        XCTAssertNil(list.nextCursor)

        _ = try await api.personMissingTitles(personId: "7", mediaType: .all, limit: 60, cursor: "c1")
        XCTAssertEqual(stub.requests.last?.query["media_type"], "all")
        XCTAssertEqual(stub.requests.last?.query["cursor"], "c1")
    }

    // MARK: Paging

    private static let path = "/api/v2/catalog/people/7/missing-titles"

    /// One page of the list: titles with the given TMDB IDs, and the cursor
    /// of the next page when there is one.
    private func page(_ ids: [Int], next: String? = nil) throws -> String {
        let items: [[String: Any]] = ids.map { id in [
            "media_type": "movie", "tmdb_id": id, "title": "Title \(id)", "availability": "missing",
            "in_watchlist": false, "roles": ["Self"], "request": ["requestable": true],
        ] }
        var info: [String: Any] = ["has_more": next != nil]
        if let next { info["next_cursor"] = next }
        let body: [String: Any] = ["tmdb_linked": true, "items": items, "page": info]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    @MainActor
    private func ids(_ model: PersonMissingTitlesModel) -> [Int] {
        model.list?.items.map(\.result.tmdbId) ?? []
    }

    @MainActor
    func testScrollingFollowsNextCursorUntilTheLastPage() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1, 2], next: "c1")),
            .json(200, try page([3, 4], next: "c2")),
            .json(200, try page([5])),
        ])

        await model.load(personId: "7", mediaType: .movie)
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertTrue(model.hasMore)
        XCTAssertNil(stub.requests.last?.query["cursor"])

        await model.loadMore()
        XCTAssertEqual(stub.requests.last?.query["cursor"], "c1")
        XCTAssertEqual(stub.requests.last?.query["media_type"], "movie")
        await model.loadMore()
        XCTAssertEqual(stub.requests.last?.query["cursor"], "c2")
        XCTAssertEqual(ids(model), [1, 2, 3, 4, 5])
        XCTAssertFalse(model.hasMore)

        let sent = stub.requests.count
        await model.loadMore()
        XCTAssertEqual(stub.requests.count, sent, "the last page ends the list")
    }

    @MainActor
    func testAFailedLaterPageKeepsTheTitlesAndRetriesTheSameCursor() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1, 2], next: "c1")),
            .failure(URLError(.networkConnectionLost)),
            .json(200, try page([3])),
        ])
        await model.load(personId: "7", mediaType: .all)

        await model.loadMore()
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertTrue(model.moreFailed)
        XCTAssertFalse(model.failed)

        await model.loadMore()
        XCTAssertEqual(stub.requests.last?.query["cursor"], "c1")
        XCTAssertEqual(ids(model), [1, 2, 3])
        XCTAssertFalse(model.moreFailed)
        XCTAssertFalse(model.hasMore)
    }

    /// A cursor belongs to one filter: a new filter starts from its first
    /// page, and a cursor the server rejects starts the list over.
    @MainActor
    func testANewFilterOrARejectedCursorStartsFromTheFirstPage() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(200, try page([2], next: "s1")),
            .json(400, refusedCursor),
            .json(200, try page([2, 3])),
        ])
        await model.load(personId: "7", mediaType: .movie)
        await model.load(personId: "7", mediaType: .series)
        XCTAssertNil(stub.requests.last?.query["cursor"])
        XCTAssertEqual(stub.requests.last?.query["media_type"], "series")
        XCTAssertEqual(ids(model), [2])

        await model.loadMore()
        XCTAssertEqual(stub.requests.suffix(2).map { $0.query["cursor"] }, ["s1", nil])
        XCTAssertEqual(ids(model), [2, 3])
        XCTAssertFalse(model.moreFailed)
    }

    /// The server refuses a cursor when the viewer's access or the person's
    /// TMDB link changed. The list starts over once; a second refusal in a
    /// row is a failed page with the usual retry, not another restart.
    @MainActor
    func testARefusedCursorRestartsOnceInARow() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(400, refusedCursor),
            .json(200, try page([1], next: "c2")),
            .json(400, refusedCursor),
            .json(200, try page([2])),
        ])
        await model.load(personId: "7", mediaType: .all)

        // The restart reads on to c2, which the server refuses again.
        await model.loadMore()
        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", nil, "c2"])
        XCTAssertTrue(model.moreFailed)
        XCTAssertEqual(ids(model), [1])

        await model.loadMore()
        XCTAssertEqual(stub.requests.last?.query["cursor"], "c2")
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertFalse(model.moreFailed)
    }

    // MARK: Capability and toggle

    func testToggleNeedsTheCapabilityAndATMDBLinkedPerson() async throws {
        let api = try await api()
        stub.reply(200, fixture("get_person_missing_titles_capability_ok"))
        let available = await api.personMissingTitlesAvailable()
        XCTAssertEqual(available, true)
        XCTAssertEqual(stub.requests.last?.path, "/api/v2/capabilities/person-missing-titles")
        XCTAssertEqual(stub.requests.last?.header("X-Profile-Id"), "profile-one")

        stub.reply(200, fixture("get_person_missing_titles_capability_ok", setting: ["state": "unconfigured"]))
        let unconfigured = await api.personMissingTitlesAvailable()
        XCTAssertEqual(unconfigured, false)
        // A profile blocked from requests: the list would answer 403.
        stub.reply(200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false]))
        let blocked = await api.personMissingTitlesAvailable()
        XCTAssertEqual(blocked, false)
        // The contract requires `allowed`; a capability without it fails closed.
        stub.reply(200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": NSNull()]))
        let unstated = await api.personMissingTitlesAvailable()
        XCTAssertEqual(unstated, false)
        // An older server has no such capability.
        stub.reply(404, fixture("not_found"))
        let older = await api.personMissingTitlesAvailable()
        XCTAssertEqual(older, false)

        XCTAssertTrue(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: "1223786"))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: nil))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: " "))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: false, tmdbId: "1223786"))
    }

    // MARK: Requests off

    /// With requests off every card would carry the same badge; the list
    /// says so once instead, and other reasons keep their badges.
    func testRequestsOffShowsNoBadgeWhileOtherReasonsKeepTheirs() throws {
        XCTAssertNil(try title(reason: "requests_disabled", requestable: false).cardProgress)
        let limited = try title(reason: "quota_exceeded", requestable: false)
        XCTAssertEqual(limited.cardProgress?.display, .unavailable(reason: "quota_exceeded"))
        let pending = try title(reason: "already_requested", requestable: false, status: "pending")
        XCTAssertEqual(pending.cardProgress?.display, .pending)
        XCTAssertNil(try title(reason: nil, requestable: true).cardProgress)
    }

    private static let requestsOffPage = #"{"tmdb_linked":true,"items":[{"media_type":"movie","tmdb_id":1,"title":"Title 1","availability":"missing","in_watchlist":false,"roles":[],"request":{"requestable":false,"reason":"requests_disabled"}}],"page":{"has_more":false}}"#

    /// The requests status decides what a card does, read again on every
    /// first-page load. The note shows only while the server's requests
    /// switch is off; a status that is unavailable for another reason keeps
    /// cards inert without it. A list that says requests are off overrides a
    /// cached "on": its titles neither open the request page nor offer
    /// Request until the status agrees.
    @MainActor
    func testRequestsAccessFollowsTheStatusReadOnEveryLoad() async throws {
        var status: RequestsFeatureStatus?
        var probes = 0
        let features = RequestsFeatureStore(probe: {
            probes += 1
            guard let status else { throw URLError(.timedOut) }
            return status
        })
        let model = PersonMissingTitlesModel(api: try await api(), features: features)
        stub.reply(path: Self.path, 200, try page([1]))

        await model.load(personId: "7", mediaType: .all)
        let open = try XCTUnwrap(model.list?.items.first)
        XCTAssertEqual(probes, 1, "entering the view asks for the status")
        XCTAssertFalse(model.requestsAccess.opensRequestPage, "inert until the status is known")
        XCTAssertFalse(model.requestsAccess.offersRequest(for: open))
        XCTAssertFalse(model.requestsAccess.showsOffNote)

        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertEqual(probes, 2, "a reload asks again while the status is unknown")

        status = RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertTrue(model.requestsAccess.opensRequestPage)
        XCTAssertTrue(model.requestsAccess.offersRequest(for: open))
        XCTAssertFalse(model.requestsAccess.showsOffNote)

        status = RequestsFeatureStatus(requestsEnabled: false, state: "disabled", allowed: true)
        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertFalse(model.requestsAccess.opensRequestPage)
        XCTAssertTrue(model.requestsAccess.showsOffNote)

        status = RequestsFeatureStatus(requestsEnabled: true, state: "unconfigured", allowed: true)
        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertFalse(model.requestsAccess.opensRequestPage)
        XCTAssertFalse(model.requestsAccess.showsOffNote, "the switch is on: no note")

        status = RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
        stub.reply(path: Self.path, 200, Self.requestsOffPage)
        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertFalse(model.requestsAccess.opensRequestPage)
        XCTAssertTrue(model.requestsAccess.showsOffNote)
    }

    // MARK: One-tap Request

    private static let createPath = "/api/v2/requests"

    /// A create whose outcome is unknown may have reached the server, and the
    /// contract marks it non-retryable: Request stays held, with no second
    /// POST, until a read of the title confirms its state.
    @MainActor
    func testAnUncertainRequestIsNeverSentTwice() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        stub.fail(.timedOut)

        await model.request(title)
        await model.request(title)

        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1)
        XCTAssertEqual(model.heldNote, RequestErrorCopy.unconfirmedSubmitMessage)
    }

    /// Recovery from an uncertain create must not replace the list of a
    /// filter the viewer switched to while the POST was out.
    @MainActor
    func testAnUncertainRequestLeavesANewerFilterAlone() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, try page([2, 3]))])
        await model.load(personId: "7", mediaType: .movie)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        stub.hold(path: Self.createPath)

        let sending = Task { await model.request(title) }
        await stub.waitUntilHeld()
        await model.load(personId: "7", mediaType: .series)
        stub.release()
        await sending.value

        XCTAssertEqual(ids(model), [2, 3])
        XCTAssertEqual(stub.requests.filter { $0.path == Self.path }.map { $0.query["media_type"] }, ["movie", "series"])
    }

    /// A failed Request's note belongs to the list it was tried on.
    @MainActor
    func testARequestErrorClearsWhenTheListChanges() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, try page([2]))])
        await model.load(personId: "7", mediaType: .movie)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.json(404, fixture("not_found"))])
        await model.request(title)
        XCTAssertNotNil(model.actionError)

        await model.load(personId: "7", mediaType: .series)
        XCTAssertNil(model.actionError)
    }

    // MARK: Restarts and live paging

    private var refusedCursor: String {
        fixture("list_person_missing_titles_not_found", setting: [
            "type": "https://siloserver.org/docs/api/v2/problems/invalid_cursor", "title": "Invalid cursor",
            "status": 400, "detail": "cursor does not match this request",
        ])
    }

    /// The automatic restart after a refused cursor can fail too. The grid
    /// then offers a retry, and the retry starts from page one rather than
    /// sending the refused cursor again.
    @MainActor
    func testAFailedRestartOffersARetryFromThePageOne() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(400, refusedCursor),
            .failure(URLError(.timedOut)),
            .json(200, try page([1, 2])),
        ])
        await model.load(personId: "7", mediaType: .all)

        await model.loadMore()
        XCTAssertTrue(model.moreFailed)
        XCTAssertEqual(ids(model), [1])

        await model.loadMore()
        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", nil, nil])
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertFalse(model.moreFailed)
    }

    /// A restart that brings back the same cards leaves the grid's last card
    /// on screen, and it will not ask for the next page again: the model
    /// reads it itself.
    @MainActor
    func testARestartThatLeavesMorePagesKeepsPaging() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(400, refusedCursor),
            .json(200, try page([1], next: "c2")),
            .json(200, try page([2])),
        ])
        await model.load(personId: "7", mediaType: .all)

        await model.loadMore()

        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", nil, "c2"])
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertFalse(model.hasMore)
    }

    /// The list pages live, so a page can hold only titles already shown.
    /// Nothing new means no new last card to ask for more: read on.
    @MainActor
    func testAPageOfOnlyShownTitlesReadsTheNextOne() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1, 2], next: "c1")),
            .json(200, try page([2], next: "c2")),
            .json(200, try page([3])),
        ])
        await model.load(personId: "7", mediaType: .all)

        await model.loadMore()

        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", "c2"])
        XCTAssertEqual(ids(model), [1, 2, 3])
    }

    // MARK: Person page

    private static let creditsPath = "/api/v2/catalog"

    private static let creditsPage = #"{"items":[{"content_id":"movie:heat","type":"movie","title":"Heat"}],"page":{"has_more":false},"total":1,"total_exact":true,"window_cursor":"w"}"#

    @MainActor
    private func personPage(view: PersonFilmographyView) async throws -> PersonDetailViewModel {
        let viewModel = PersonDetailViewModel(personId: "7", api: try await api(), features: enabledFeatures())
        viewModel.person = Person(id: "7", name: "Al Pacino", bio: nil, birthDate: nil, deathDate: nil,
            birthplace: nil, photoThumbhash: nil, tmdbId: "1158", imdbId: nil, tvdbId: nil)
        viewModel.missingTitlesAvailable = true
        viewModel.availableFilters = [.all, .movies]
        viewModel.filmographyView = view
        return viewModel
    }

    private func creditTypes() -> [String?] {
        stub.requests.filter { $0.path == Self.creditsPath }.map { $0.query["type"] }
    }

    /// Filtering Not in library reads only that list; returning to In
    /// library reads the credits again for a filter the library has.
    @MainActor
    func testFilteringTheMissingListLeavesTheLibraryCreditsUnread() async throws {
        let viewModel = try await personPage(view: .library)
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.reply(path: Self.path, 200, try page([1]))
        await viewModel.applyFilter(.movies)
        await viewModel.selectView(.missing)

        await viewModel.applyFilter(.series)
        XCTAssertEqual(creditTypes(), ["movie"])

        await viewModel.selectView(.library)
        XCTAssertEqual(viewModel.selectedFilter, .all)
        XCTAssertEqual(creditTypes(), ["movie", nil])
        XCTAssertEqual(viewModel.items.map(\.contentId), ["movie:heat"])
    }

    /// A new filter supersedes a credits read still on its way.
    @MainActor
    func testANewFilterSupersedesAnOutstandingCreditsRead() async throws {
        let viewModel = try await personPage(view: .library)
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.hold(path: Self.creditsPath)

        let first = Task { await viewModel.applyFilter(.movies) }
        await stub.waitUntilHeld()
        await viewModel.applyFilter(.all)
        stub.release()
        await first.value

        XCTAssertEqual(viewModel.items.map(\.contentId), ["movie:heat"])
        XCTAssertFalse(viewModel.isLoadingItems)
    }

    /// A refresh whose capability probe fails keeps the toggle as it was;
    /// only an answer (or an older server's 404) changes it.
    @MainActor
    func testAFailedCapabilityProbeKeepsTheToggle() async throws {
        let viewModel = try await personPage(view: .missing)
        let capabilityPath = "/api/v2/capabilities/person-missing-titles"
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.reply(path: Self.path, 200, try page([1]))
        stub.reply(path: capabilityPath, 500, fixture("not_found", setting: ["status": 500, "title": "Internal Server Error"]))

        await viewModel.reload()
        XCTAssertTrue(viewModel.missingTitlesAvailable)
        XCTAssertEqual(viewModel.activeView, .missing)

        stub.reply(path: capabilityPath, 404, fixture("not_found"))
        await viewModel.reload()
        XCTAssertFalse(viewModel.missingTitlesAvailable)
    }

    /// Apple TV asks for the next page a few rows before the end, and not
    /// from the first row of a longer list, so a first page does not fetch
    /// the second at once. A list that fits in one row asks from its last
    /// card.
    func testAppleTVAsksForTheNextPageAFewRowsBeforeTheEnd() {
        func asks(_ index: Int, of count: Int, hasMore: Bool = true) -> Bool {
            PersonMissingTitlesModel.asksForNextPage(atIndex: index, itemCount: count, columnCount: 6, hasMore: hasMore)
        }
        XCTAssertFalse(asks(0, of: 60))
        XCTAssertFalse(asks(41, of: 60))
        XCTAssertTrue(asks(42, of: 60))
        XCTAssertTrue(asks(59, of: 60))
        XCTAssertFalse(asks(59, of: 60, hasMore: false))
        XCTAssertFalse(asks(5, of: 10), "a short first page waits for its second row")
        XCTAssertTrue(asks(6, of: 10))
        for count in 1...6 {
            for index in 0..<count {
                XCTAssertEqual(asks(index, of: count), index == count - 1, "a first page of \(count) in one row")
            }
        }
    }

    // MARK: Round 2

    /// Every first page the viewer starts gets its own automatic restart.
    @MainActor
    func testAReloadGetsItsOwnRestartAfterARefusedCursor() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(400, refusedCursor),
            .json(200, try page([1], next: "c2")),
            .json(400, refusedCursor),
            .json(200, try page([1], next: "c3")),
            .json(400, refusedCursor),
            .json(200, try page([1, 2])),
        ])
        await model.load(personId: "7", mediaType: .all)
        await model.loadMore()
        XCTAssertTrue(model.moreFailed)

        await model.load(personId: "7", mediaType: .all, force: true)
        await model.loadMore()

        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", nil, "c2", nil, "c3", nil])
        XCTAssertEqual(ids(model), [1, 2])
        XCTAssertFalse(model.moreFailed)
    }

    /// Reading on past pages of only shown titles stops at a cursor already
    /// read, and after three such pages in a row, with the retry showing.
    @MainActor
    func testReadingOnPastShownTitlesIsBounded() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1, 2], next: "c1")),
            .json(200, try page([2], next: "c2")),
            .json(200, try page([1], next: "c1")),
            .json(200, try page([3])),
        ])
        await model.load(personId: "7", mediaType: .all)
        await model.loadMore()
        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "c1", "c2"])
        XCTAssertTrue(model.moreFailed)

        stub.sequence(path: Self.path, [
            .json(200, try page([1, 2], next: "d1")),
            .json(200, try page([2], next: "d2")),
            .json(200, try page([1], next: "d3")),
            .json(200, try page([2], next: "d4")),
            .json(200, try page([3])),
        ])
        await model.load(personId: "7", mediaType: .all, force: true)
        let sent = stub.requests.count
        await model.loadMore()
        XCTAssertEqual(stub.requests.dropFirst(sent).map { $0.query["cursor"] }, ["d1", "d2", "d3"])
        XCTAssertTrue(model.moreFailed)
    }

    /// Losing the capability on a refresh, while Not in library shows a
    /// filter the library lacks, lands on In library with a filter it has.
    @MainActor
    func testLosingTheCapabilityReturnsToALibraryFilterWithTitles() async throws {
        let viewModel = try await personPage(view: .missing)
        stub.reply(path: Self.path, 200, try page([1]))
        await viewModel.applyFilter(.series)
        let creditsPage = Self.creditsPage
        let emptyCredits = #"{"items":[],"page":{"has_more":false},"total":0,"total_exact":true,"window_cursor":"w"}"#
        let unavailable = fixture("get_person_missing_titles_capability_ok", setting: ["state": "unconfigured"])
        let missingPage = try page([1])
        stub.handler.reset()
        stub.handler.route(StubURLProtocol.any) { request in
            switch request.path {
            case Self.creditsPath: .json(request.query["type"] == "series" ? emptyCredits : creditsPage)
            case "/api/v2/capabilities/person-missing-titles": .json(unavailable)
            default: .json(missingPage)
            }
        }

        await viewModel.reload()

        XCTAssertEqual(viewModel.activeView, .library)
        XCTAssertEqual(viewModel.selectedFilter, .all)
        XCTAssertEqual(viewModel.items.map(\.contentId), ["movie:heat"])
    }

    private static func ownRecord(tmdbId: Int, status: String, state: String? = nil) -> String {
        let stateMember = state.map { #","state":"\#($0)""# } ?? ""
        return #"{"id":"request-\#(tmdbId)","provider":"tmdb","media_type":"movie","tmdb_id":\#(tmdbId),"title":"Title \#(tmdbId)","status":"\#(status)"\#(stateMember),"outcome":"active","is_anime":false,"targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}"#
    }

    /// A list read that started before a request must not bring back the
    /// state from before it when it lands.
    @MainActor
    func testAReadStartedBeforeARequestKeepsTheRequestedState() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.hold(path: Self.path)
        let refresh = Task { await model.load(personId: "7", mediaType: .all, force: true) }
        await stub.waitUntilHeld()
        stub.sequence(path: Self.createPath, [.json(201, Self.ownRecord(tmdbId: 1, status: "pending"))])

        await model.request(title)
        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
        stub.release()
        await refresh.value

        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
    }

    private static let requestedPage = #"{"tmdb_linked":true,"items":[{"media_type":"movie","tmdb_id":1,"title":"Title 1","availability":"missing","in_watchlist":false,"roles":[],"request":{"requestable":false,"status":"pending","reason":"already_requested"}}],"page":{"has_more":false}}"#

    /// A read that confirms the held title takes its "not confirmed" note
    /// with it.
    @MainActor
    func testConfirmingAHeldTitleClearsItsNote() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, Self.requestedPage)])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        await model.request(title)
        XCTAssertEqual(model.heldNote, RequestErrorCopy.unconfirmedSubmitMessage)

        await model.load(personId: "7", mediaType: .all, force: true)

        XCTAssertFalse(model.isHeld(title))
        XCTAssertNil(model.heldNote)
    }

    /// The "not confirmed" note shows while the held title is in view, and
    /// a record for the title releases its hold from any filter.
    @MainActor
    func testTheHeldNoteFollowsTheTitleInView() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, try page([2]))])
        await model.load(personId: "7", mediaType: .movie)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        await model.request(title)
        XCTAssertEqual(model.heldNote, RequestErrorCopy.unconfirmedSubmitMessage)
        XCTAssertNil(model.actionError)

        await model.load(personId: "7", mediaType: .series)
        XCTAssertNil(model.heldNote)
        XCTAssertTrue(model.isHeld(title))

        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.ownRecord(tmdbId: 1, status: "pending").utf8))
        model.applyRequestUpdate(record)
        XCTAssertFalse(model.isHeld(title))
    }

    /// A refusal for a request sent from another filter does not show
    /// above the list the viewer switched to.
    @MainActor
    func testARequestErrorFromAnotherFilterStaysOffTheNewList() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1])), .json(200, try page([2, 3]))])
        await model.load(personId: "7", mediaType: .movie)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.json(404, fixture("not_found"))])
        stub.hold(path: Self.createPath)

        let sending = Task { await model.request(title) }
        await stub.waitUntilHeld()
        await model.load(personId: "7", mediaType: .series)
        stub.release()
        await sending.value

        XCTAssertNil(model.actionError)
    }

    @MainActor
    private func enabledFeatures() -> RequestsFeatureStore {
        RequestsFeatureStore(probe: { RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true) })
    }

    /// While a title is held, its poster does not open the request page,
    /// which would offer Request again from the stale card.
    @MainActor
    func testAHeldTitleDoesNotOpenTheRequestPage() async throws {
        let model = PersonMissingTitlesModel(api: try await api(), features: enabledFeatures())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        XCTAssertTrue(model.opensRequestPage(title, access: model.requestsAccess))
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])

        await model.request(title)

        XCTAssertFalse(model.opensRequestPage(title, access: model.requestsAccess))
        XCTAssertFalse(model.offersRequest(title, access: model.requestsAccess))
    }

    /// While the first create is out, the poster does not open the request
    /// page either: it would offer Request again for the same title.
    @MainActor
    func testARequestingTitleDoesNotOpenTheRequestPage() async throws {
        let model = PersonMissingTitlesModel(api: try await api(), features: enabledFeatures())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        stub.hold(path: Self.createPath)

        let sending = Task { await model.request(title) }
        await stub.waitUntilHeld()
        XCTAssertFalse(model.opensRequestPage(title, access: model.requestsAccess))
        stub.release()
        await sending.value
    }

    /// A page of titles already shown whose next cursor is the one just
    /// sent ends in the retry instead of stalling with more to read. A last
    /// page of titles already shown just ends the list.
    @MainActor
    func testAPageThatRepeatsItsCursorEndsInTheRetry() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(200, try page([1], next: "c1")),
        ])
        await model.load(personId: "7", mediaType: .all)

        await model.loadMore()

        XCTAssertTrue(model.moreFailed)
        XCTAssertEqual(stub.requests.filter { $0.path == Self.path }.count, 2)

        stub.sequence(path: Self.path, [.json(200, try page([1], next: "c2")), .json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all, force: true)
        await model.loadMore()
        XCTAssertFalse(model.moreFailed)
        XCTAssertFalse(model.hasMore)
    }

    /// A create refused as already available (a series the library holds
    /// under the same TVDB ID but another TMDB ID) shows the title as in the
    /// library instead of offering Request again.
    @MainActor
    func testAnAlreadyAvailableConflictShowsTheTitleInTheLibrary() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, fixture("not_found", setting: [
            "type": "https://siloserver.org/docs/api/v2/problems/conflict",
            "status": 409, "title": "Conflict", "detail": "The media is already available in the library.",
        ]))
        stub.reply(path: Self.detailPath, 200, Self.requestableDetail)

        await model.request(title)

        let shown = try XCTUnwrap(model.list?.items.first)
        XCTAssertFalse(shown.result.request.requestable)
        XCTAssertEqual(shown.cardProgress?.display, .inLibrary)
    }

    private static let availableDetail = #"{"media_type":"movie","tmdb_id":1,"title":"Title 1","genres":[],"production_companies":[],"networks":[],"cast":[],"creators":[],"recommendations":[],"availability":"available","library_content_id":"movie:title-1","request":{"requestable":false,"reason":"already_available"}}"#

    private static let detailPath = "/api/v2/requests/detail/movie/1"

    /// A detail that still calls the title missing and requestable.
    private static let requestableDetail = availableDetail
        .replacingOccurrences(of: #""availability":"available""#, with: #""availability":"missing""#)
        .replacingOccurrences(of: #""library_content_id":"movie:title-1","#, with: "")
        .replacingOccurrences(of: #""requestable":false,"reason":"already_available""#, with: #""requestable":true"#)

    /// A conflict whose detail shows the library item keeps the card in the
    /// library over a later list that calls the title requestable.
    @MainActor
    func testALibraryItemFoundAfterAConflictOutlastsAFilterSwitch() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media is already available in the library."))
        stub.reply(path: Self.detailPath, 200, Self.availableDetail)
        await model.request(title)
        stub.sequence(path: Self.path, [.json(200, try page([1]))])

        await model.load(personId: "7", mediaType: .movie)

        let shown = try XCTUnwrap(model.list?.items.first)
        XCTAssertEqual(shown.cardProgress?.display, .inLibrary)
        XCTAssertEqual(shown.result.libraryContentId, "movie:title-1")
    }

    /// A card shown in the library after a conflict, with no library item
    /// to open, does not open the request page: it would offer Request
    /// again.
    @MainActor
    func testAnInLibraryCardWithoutAnItemDoesNotOpenTheRequestPage() async throws {
        let model = PersonMissingTitlesModel(api: try await api(), features: enabledFeatures())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media is already available in the library."))
        stub.reply(path: Self.detailPath, 200, Self.requestableDetail)

        await model.request(title)

        let shown = try XCTUnwrap(model.list?.items.first)
        XCTAssertEqual(shown.cardProgress?.display, .inLibrary)
        XCTAssertFalse(model.opensRequestPage(shown, access: model.requestsAccess))
    }

    /// A conflict's detail read that answers after the profile switched and
    /// the list was read again leaves the new profile's card and note alone.
    @MainActor
    func testAConflictDetailAfterAnOwnerSwitchLeavesTheNewList() async throws {
        let (api, tokens) = try await apiAndTokens()
        let model = PersonMissingTitlesModel(api: api, bus: RequestsEventBus())
        stub.reply(path: Self.path, 200, try page([1]))
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media already has an active request."))
        stub.reply(path: Self.detailPath, 200, Self.availableDetail)
        stub.hold(path: Self.detailPath)
        let sending = Task { await model.request(title) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")
        await model.load(personId: "7", mediaType: .all, force: true)

        stub.release()
        await sending.value

        let shown = try XCTUnwrap(model.list?.items.first)
        XCTAssertTrue(shown.result.request.requestable)
        XCTAssertEqual(shown.result.availability, .missing)
        XCTAssertNil(model.actionError)
    }

    /// A conflict whose detail could not be read settles nothing for later
    /// reads: a refresh shows the request the server reports.
    @MainActor
    func testARefreshAfterAnUnreadConflictShowsTheServersState() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media already has an active request."))
        stub.reply(path: Self.detailPath, 503, fixture("not_found", setting: ["status": 503]))
        await model.request(title)
        let pending = #"{"tmdb_linked":true,"items":[{"media_type":"movie","tmdb_id":1,"title":"Title 1","availability":"missing","in_watchlist":false,"roles":[],"request":{"requestable":false,"status":"pending","reason":"already_requested"}}],"page":{"has_more":false}}"#
        stub.sequence(path: Self.path, [.json(200, pending)])

        await model.load(personId: "7", mediaType: .all, force: true)

        XCTAssertEqual(model.list?.items.first?.result.request.reason, "already_requested")
    }

    /// A title shown in the library after a conflict stays so only over
    /// reads that call it requestable again: requests turned off shows.
    @MainActor
    func testAnAlreadyAvailableConflictYieldsToALaterRefusal() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media is already available in the library."))
        stub.reply(path: Self.detailPath, 200, Self.requestableDetail)
        await model.request(title)
        XCTAssertEqual(model.list?.items.first?.result.request.reason, "already_available")
        stub.sequence(path: Self.path, [.json(200, Self.requestsOffPage)])

        await model.load(personId: "7", mediaType: .all, force: true)

        XCTAssertEqual(model.list?.items.first?.result.request.reason, RequestState.requestsDisabledReason)
    }

    private func conflict(_ detail: String) -> String {
        fixture("not_found", setting: [
            "type": "https://siloserver.org/docs/api/v2/problems/conflict",
            "status": 409, "title": "Conflict", "detail": detail,
        ])
    }

    /// A detail read after a conflict or an unconfirmed create shows the
    /// title as the detail does: in the library, with its library item.
    @MainActor
    func testADetailReadShowsTheTitleInTheLibrary() async throws {
        for createReply: APIv2TestStub.Reply in [
            .json(409, conflict("The media is already available in the library.")),
            .failure(URLError(.timedOut)),
        ] {
            stub.reset()
            let model = PersonMissingTitlesModel(api: try await api())
            stub.sequence(path: Self.path, [.json(200, try page([1]))])
            await model.load(personId: "7", mediaType: .all)
            let title = try XCTUnwrap(model.list?.items.first)
            stub.sequence(path: Self.createPath, [createReply])
            stub.reply(path: Self.detailPath, 200, Self.availableDetail)

            await model.request(title)

            let shown = try XCTUnwrap(model.list?.items.first)
            XCTAssertEqual(shown.result.availability, .available, "\(createReply)")
            XCTAssertEqual(shown.result.libraryContentId, "movie:title-1", "\(createReply)")
            XCTAssertEqual(shown.cardProgress?.display, .inLibrary, "\(createReply)")
        }
    }

    /// A conflict whose detail cannot be read may be a duplicate request as
    /// well as a title in the library: the card stops offering Request and
    /// claims neither.
    @MainActor
    func testAConflictWithoutADetailShowsNoState() async throws {
        let model = PersonMissingTitlesModel(api: try await api(), features: enabledFeatures())
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media already has an active request."))
        stub.reply(path: Self.detailPath, 503, fixture("not_found", setting: ["status": 503]))

        await model.request(title)

        let shown = try XCTUnwrap(model.list?.items.first)
        XCTAssertNil(shown.cardProgress)
        XCTAssertFalse(model.offersRequest(shown, access: model.requestsAccess))
    }

    /// Pull-to-refresh reads the first page again at the normal size, not
    /// every title scrolled through.
    @MainActor
    func testARefreshReadsTheFirstPageAgain() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page(Array(1...60), next: "c1")),
            .json(200, try page(Array(61...120), next: "c2")),
            .json(200, try page(Array(1...60), next: "c1")),
        ])
        await model.load(personId: "7", mediaType: .all)
        await model.loadMore()

        await model.load(personId: "7", mediaType: .all, force: true)

        let limits = stub.requests.filter { $0.path == Self.path }.map { $0.query["limit"] }
        XCTAssertEqual(limits, ["60", "60", "60"])
        XCTAssertEqual(ids(model), Array(1...60))
    }

    /// Entering Not in library reads the requests status again even when
    /// its list is already loaded.
    @MainActor
    func testEnteringNotInLibraryReadsTheRequestsStatus() async throws {
        var probes = 0
        let features = RequestsFeatureStore(probe: {
            probes += 1
            return RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
        })
        let viewModel = PersonDetailViewModel(personId: "7", api: try await api(), features: features)
        viewModel.person = Person(id: "7", name: "Al Pacino", bio: nil, birthDate: nil, deathDate: nil,
            birthplace: nil, photoThumbhash: nil, tmdbId: "1158", imdbId: nil, tvdbId: nil)
        viewModel.missingTitlesAvailable = true
        viewModel.availableFilters = [.all, .movies]
        stub.reply(path: Self.path, 200, try page([1]))
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        await viewModel.selectView(.missing)
        XCTAssertEqual(probes, 1)
        await viewModel.selectView(.library)

        await viewModel.selectView(.missing)

        XCTAssertEqual(probes, 2)
    }

    private static let capabilityPath = "/api/v2/capabilities/person-missing-titles"

    /// A requests status change re-checks the capability: a profile denied
    /// requests loses the list and the toggle, and gets both back once
    /// requests are open to it again, without reopening the page.
    @MainActor
    func testTheToggleFollowsTheCapabilityWhenRequestsChange() async throws {
        let viewModel = try await personPage(view: .missing)
        stub.reply(path: Self.path, 200, try page([1]))
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        await viewModel.reloadMissingTitles()
        XCTAssertNotNil(viewModel.missingTitles.list)

        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false]))
        await viewModel.requestsStatusChanged()
        XCTAssertFalse(viewModel.showsViewToggle)
        XCTAssertEqual(viewModel.activeView, .library)
        XCTAssertEqual(viewModel.filmographyView, .library)
        XCTAssertNil(viewModel.missingTitles.list)

        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok"))
        await viewModel.requestsStatusChanged()
        XCTAssertTrue(viewModel.showsViewToggle)
        XCTAssertEqual(viewModel.activeView, .library, "the toggle comes back without a jump")

        await viewModel.selectView(.missing)
        XCTAssertEqual(viewModel.missingTitles.list.map { $0.items.map(\.result.tmdbId) }, [1])
    }

    /// The list refused for this profile (403) is an access loss: the list
    /// goes, the toggle hides, and the capability is read again.
    @MainActor
    func testARefusedListHidesTheToggle() async throws {
        let viewModel = try await personPage(view: .missing)
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false]))
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(403, fixture("not_found", setting: [
                "type": "https://siloserver.org/docs/api/v2/problems/permission_denied",
                "status": 403, "title": "Permission denied",
            ])),
        ])
        await viewModel.reloadMissingTitles()

        await viewModel.missingTitles.loadMore()

        XCTAssertNil(viewModel.missingTitles.list)
        XCTAssertFalse(viewModel.showsViewToggle)
        XCTAssertEqual(stub.requests.filter { $0.path == Self.capabilityPath }.count, 1)
    }

    /// Titles read while requests were off are read again once a fresh
    /// status says requests are on, so the note and inert cards go.
    @MainActor
    func testTitlesReadWhileRequestsWereOffReloadWhenTheyTurnOn() async throws {
        var enabled = false
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: "available", allowed: true)
        })
        let model = PersonMissingTitlesModel(api: try await api(), features: features)
        stub.sequence(path: Self.path, [.json(200, Self.requestsOffPage), .json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        XCTAssertTrue(model.requestsAccess.showsOffNote)
        enabled = true

        await model.load(personId: "7", mediaType: .all)

        XCTAssertEqual(stub.requests.filter { $0.path == Self.path }.count, 2)
        XCTAssertFalse(model.requestsAccess.showsOffNote)
        XCTAssertTrue(model.requestsAccess.isUsable)
    }

    /// An older capability answer that lands after a newer one is ignored.
    @MainActor
    func testAnOlderCapabilityAnswerDoesNotUndoANewerOne() async throws {
        let viewModel = try await personPage(view: .library)
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.sequence(path: Self.capabilityPath, [
            .json(200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false])),
        ])
        stub.hold(path: Self.capabilityPath)
        let older = Task { await viewModel.requestsStatusChanged() }
        await stub.waitUntilHeld()
        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok"))

        await viewModel.requestsStatusChanged()
        stub.release()
        await older.value

        XCTAssertTrue(viewModel.showsViewToggle)
    }

    @MainActor
    private func requestsOffFeatures() -> RequestsFeatureStore {
        // The server's real shape with requests switched off.
        RequestsFeatureStore(probe: { RequestsFeatureStatus(requestsEnabled: false, state: "available", allowed: false) })
    }

    @MainActor
    private func requestsOffPersonPage() async throws -> PersonDetailViewModel {
        let viewModel = PersonDetailViewModel(personId: "7", api: try await api(), features: requestsOffFeatures())
        viewModel.person = Person(id: "7", name: "Al Pacino", bio: nil, birthDate: nil, deathDate: nil,
            birthplace: nil, photoThumbhash: nil, tmdbId: "1158", imdbId: nil, tvdbId: nil)
        viewModel.availableFilters = [.all, .movies]
        return viewModel
    }

    /// With requests off, only the capability tells a blocked profile: going
    /// back to a loaded Not in library list reads it again, and a denied
    /// answer drops the list and selects In library.
    @MainActor
    func testReturningToTheListReadsTheCapabilityAgain() async throws {
        let viewModel = try await requestsOffPersonPage()
        viewModel.missingTitlesAvailable = true
        stub.reply(path: Self.path, 200, Self.requestsOffPage)
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        await viewModel.selectView(.missing)
        XCTAssertNotNil(viewModel.missingTitles.list)
        await viewModel.selectView(.library)
        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false]))

        await viewModel.selectView(.missing)

        XCTAssertFalse(viewModel.showsViewToggle)
        XCTAssertEqual(viewModel.filmographyView, .library)
        XCTAssertNil(viewModel.missingTitles.list)
    }

    /// Coming back to the app reads the capability again, so a profile
    /// unblocked while requests are off gets the toggle back, and the
    /// requests status, so a list on screen follows the requests switch.
    @MainActor
    func testComingBackToTheAppReadsTheCapabilityAgain() async throws {
        @MainActor final class RequestsSwitch { var on = false }
        let requests = RequestsSwitch()
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: requests.on, state: "available", allowed: requests.on)
        })
        let viewModel = PersonDetailViewModel(personId: "7", api: try await api(), features: features)
        viewModel.person = Person(id: "7", name: "Al Pacino", bio: nil, birthDate: nil, deathDate: nil,
            birthplace: nil, photoThumbhash: nil, tmdbId: "1158", imdbId: nil, tvdbId: nil)
        viewModel.availableFilters = [.all, .movies]
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok"))

        await viewModel.returnedToForeground()

        XCTAssertTrue(viewModel.showsViewToggle)

        // Only the requests switch moves while the app is away: the cards
        // of the Not in library list on screen follow it both ways.
        requests.on = true
        stub.reply(path: Self.path, 200, try page([1]))
        await viewModel.selectView(.missing)
        let model = viewModel.missingTitles
        let title = try XCTUnwrap(model.list?.items.first)
        XCTAssertTrue(model.offersRequest(title, access: model.requestsAccess))
        requests.on = false
        await viewModel.returnedToForeground()
        XCTAssertFalse(model.offersRequest(title, access: model.requestsAccess))
        requests.on = true
        await viewModel.returnedToForeground()
        XCTAssertTrue(model.offersRequest(title, access: model.requestsAccess))
    }

    /// A reload's capability answer that a newer probe overtook while the
    /// reload waited on the credits is not applied.
    @MainActor
    func testAReloadDoesNotApplyAnOvertakenCapabilityAnswer() async throws {
        actor Counter {
            private var count = 0
            func next() -> Int { count += 1; return count }
        }
        let viewModel = try await personPage(view: .library)
        let credits = StubURLProtocol.Gate()
        let firstCapability = StubURLProtocol.Gate()
        let capabilityReads = Counter()
        let allowed = fixture("get_person_missing_titles_capability_ok")
        let denied = fixture("get_person_missing_titles_capability_ok", setting: ["allowed": false])
        let (creditsPage, creditsPath, capabilityPath) = (Self.creditsPage, Self.creditsPath, Self.capabilityPath)
        stub.handler.reset()
        stub.handler.route(StubURLProtocol.any) { request in
            switch request.path {
            case creditsPath:
                await credits.wait()
                return .json(creditsPage)
            case capabilityPath:
                guard await capabilityReads.next() == 1 else { return .json(denied) }
                await firstCapability.wait()
                return .json(allowed)
            default:
                return .json("{}")
            }
        }
        let reload = Task { await viewModel.reload() }
        while await firstCapability.waiterCount == 0 { await Task.yield() }
        await firstCapability.open()
        while viewModel.newestCapabilityAnswer < 1 { await Task.yield() }
        await viewModel.requestsStatusChanged()
        XCTAssertFalse(viewModel.showsViewToggle)

        await credits.open()
        await reload.value

        XCTAssertFalse(viewModel.showsViewToggle)
    }

    /// A held title that a later page returns again takes that page's
    /// request state, though the duplicate card is not added.
    @MainActor
    func testAHeldTitleOnALaterPageTakesItsState() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1, 2], next: "c1"))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        await model.request(title)
        XCTAssertTrue(model.isHeld(title))
        let requested = #"{"media_type":"movie","tmdb_id":1,"title":"Title 1","availability":"missing","in_watchlist":false,"roles":[],"request":{"requestable":false,"status":"pending","reason":"already_requested"}}"#
        let later = #"{"media_type":"movie","tmdb_id":3,"title":"Title 3","availability":"missing","in_watchlist":false,"roles":[],"request":{"requestable":true}}"#
        stub.sequence(path: Self.path, [.json(200, #"{"tmdb_linked":true,"items":[\#(requested),\#(later)],"page":{"has_more":false}}"#)])

        await model.loadMore()

        XCTAssertEqual(ids(model), [1, 2, 3])
        XCTAssertFalse(model.isHeld(title))
        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
    }

    /// A refresh that fails over titles read while requests were off does
    /// not keep saying requests are off, keeps Request unavailable, and
    /// offers to try again.
    @MainActor
    func testAFailedRefreshDropsTheStaleOffNote() async throws {
        var enabled = false
        let features = RequestsFeatureStore(probe: {
            RequestsFeatureStatus(requestsEnabled: enabled, state: "available", allowed: enabled)
        })
        let model = PersonMissingTitlesModel(api: try await api(), features: features)
        stub.sequence(path: Self.path, [
            .json(200, Self.requestsOffPage),
            .json(500, fixture("not_found", setting: ["status": 500, "title": "Internal Server Error"])),
        ])
        await model.load(personId: "7", mediaType: .all)
        XCTAssertTrue(model.requestsAccess.showsOffNote)
        enabled = true

        await model.load(personId: "7", mediaType: .all, force: true)

        XCTAssertFalse(model.requestsAccess.showsOffNote)
        XCTAssertFalse(model.requestsAccess.isUsable)
        XCTAssertTrue(model.refreshFailed)
    }

    /// A Request tapped after a profile switch is not sent for the new
    /// profile: the list belongs to the profile it was read for.
    @MainActor
    func testARequestAfterAProfileSwitchIsNotSent() async throws {
        let (api, tokens) = try await apiAndTokens()
        let model = PersonMissingTitlesModel(api: api)
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        await tokens.setProfileId("profile-two")

        await model.request(title)

        XCTAssertFalse(stub.requests.contains { $0.method == "POST" })
        XCTAssertNil(model.list)
        XCTAssertTrue(model.failed)
    }

    /// A refresh that answers after the profile switched forgets the old
    /// profile's list and offers Retry, which reads it for the new one.
    @MainActor
    func testARefreshAcrossAProfileSwitchForgetsTheList() async throws {
        let (api, tokens) = try await apiAndTokens()
        let model = PersonMissingTitlesModel(api: api)
        stub.reply(path: Self.path, 200, try page([1]))
        await model.load(personId: "7", mediaType: .all)
        stub.hold(path: Self.path)
        let refreshing = Task { await model.load(personId: "7", mediaType: .all, force: true) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")

        stub.release()
        await refreshing.value

        XCTAssertNil(model.list)
        XCTAssertFalse(model.refreshFailed)
        XCTAssertTrue(model.failed)
    }

    private static let emptyPage = #"{"tmdb_linked":true,"items":[],"page":{"has_more":false}}"#

    /// A refresh that fails over an empty list offers Retry instead of the
    /// old empty state.
    @MainActor
    func testAFailedRefreshOfAnEmptyListOffersRetry() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, Self.emptyPage),
            .json(503, fixture("not_found", setting: ["status": 503, "title": "Service Unavailable"])),
        ])
        await model.load(personId: "7", mediaType: .all)
        XCTAssertTrue(model.showsEmptyState)

        await model.load(personId: "7", mediaType: .all, force: true)

        XCTAssertTrue(model.refreshFailed)
        XCTAssertFalse(model.showsEmptyState)
    }

    /// After a failed refresh, the stale cursor is not read, and coming
    /// back to the list reads it again.
    @MainActor
    func testAFailedRefreshStopsPagingAndReloadsOnReturn() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [
            .json(200, try page([1], next: "c1")),
            .json(503, fixture("not_found", setting: ["status": 503, "title": "Service Unavailable"])),
            .json(200, try page([1])),
        ])
        await model.load(personId: "7", mediaType: .all)
        await model.load(personId: "7", mediaType: .all, force: true)
        XCTAssertTrue(model.refreshFailed)

        await model.loadMore()
        XCTAssertEqual(stub.requests.filter { $0.path == Self.path }.count, 2)
        XCTAssertFalse(model.moreFailed)

        await model.load(personId: "7", mediaType: .all)
        XCTAssertEqual(stub.requests.filter { $0.path == Self.path }.count, 3)
        XCTAssertFalse(model.refreshFailed)
    }

    /// A later page that lists a title shown in the library after a
    /// conflict as requestable again keeps it in the library.
    @MainActor
    func testALaterPageKeepsAConflictSettledHere() async throws {
        let model = PersonMissingTitlesModel(api: try await api())
        stub.sequence(path: Self.path, [.json(200, try page([1, 2], next: "c1"))])
        await model.load(personId: "7", mediaType: .all)
        let title = try XCTUnwrap(model.list?.items.first)
        stub.reply(path: Self.createPath, 409, conflict("The media is already available in the library."))
        stub.reply(path: Self.detailPath, 200, Self.requestableDetail)
        await model.request(title)
        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
        stub.sequence(path: Self.path, [.json(200, try page([1, 3]))])

        await model.loadMore()

        XCTAssertEqual(ids(model), [1, 2, 3])
        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
    }

    /// Going back to a list already read keeps its cards inert until the
    /// capability and the requests status have answered.
    @MainActor
    func testReturningToTheListKeepsCardsInertUntilTheReadsAnswer() async throws {
        let viewModel = try await personPage(view: .library)
        stub.reply(path: Self.path, 200, try page([1]))
        stub.reply(path: Self.creditsPath, 200, Self.creditsPage)
        stub.reply(path: Self.capabilityPath, 200, fixture("get_person_missing_titles_capability_ok"))
        await viewModel.selectView(.missing)
        let model = viewModel.missingTitles
        let title = try XCTUnwrap(model.list?.items.first)
        XCTAssertTrue(model.offersRequest(title, access: model.requestsAccess))
        await viewModel.selectView(.library)
        stub.hold(path: Self.capabilityPath)

        let returning = Task { await viewModel.selectView(.missing) }
        await stub.waitUntilHeld()
        XCTAssertFalse(model.offersRequest(title, access: model.requestsAccess))
        XCTAssertFalse(model.opensRequestPage(title, access: model.requestsAccess))
        stub.release()
        await returning.value

        XCTAssertTrue(model.offersRequest(title, access: model.requestsAccess))
    }

    /// A create that answers after the profile switched and the list was
    /// read again for the new profile leaves that profile's card alone.
    @MainActor
    func testACreateAnsweringAfterAnOwnerSwitchLeavesTheNewList() async throws {
        for createReply: APIv2TestStub.Reply in [
            .json(409, conflict("The media already has an active request.")),
            .failure(URLError(.timedOut)),
        ] {
            stub.reset()
            let (api, tokens) = try await apiAndTokens()
            let model = PersonMissingTitlesModel(api: api, bus: RequestsEventBus())
            stub.reply(path: Self.path, 200, try page([1]))
            await model.load(personId: "7", mediaType: .all)
            let title = try XCTUnwrap(model.list?.items.first)
            stub.sequence(path: Self.createPath, [createReply])
            stub.hold(path: Self.createPath)
            let sending = Task { await model.request(title) }
            await stub.waitUntilHeld()
            await tokens.setProfileId("profile-two")
            await model.load(personId: "7", mediaType: .all, force: true)

            stub.release()
            await sending.value

            let shown = try XCTUnwrap(model.list?.items.first, "\(createReply)")
            XCTAssertFalse(model.isHeld(shown), "\(createReply)")
            XCTAssertTrue(shown.result.request.requestable, "\(createReply)")
            XCTAssertNil(model.actionError, "\(createReply)")
            XCTAssertFalse(stub.requests.contains { $0.path == Self.detailPath }, "\(createReply)")
        }
    }

    /// A request change published while the list is out of view still
    /// reaches its cards.
    @MainActor
    func testARequestPublishedElsewhereReachesTheList() async throws {
        let bus = RequestsEventBus()
        let model = PersonMissingTitlesModel(api: try await api(), bus: bus)
        stub.sequence(path: Self.path, [.json(200, try page([1]))])
        await model.load(personId: "7", mediaType: .all)
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.ownRecord(tmdbId: 1, status: "pending").utf8))

        bus.publish(record)
        for _ in 0..<1000 where model.list?.items.first?.result.request.requestable == true { await Task.yield() }

        XCTAssertEqual(model.list?.items.first?.result.request.requestable, false)
    }

    #if os(iOS)
    /// Whether each title's card is a button, and how tall its Request
    /// button is (nil without one), as VoiceOver finds them.
    @MainActor
    private func cards(_ model: PersonMissingTitlesModel) async throws
        -> (isButton: [String: Bool], requestHeight: [String: CGFloat]) {
        let section = PersonMissingTitlesSection(model: model, onRetry: {}, onRequest: { _ in })
            .environment(AppRouter())
        return try await AccessibilityTree.read(section, waitingFor: "Title 1") { nodes in
            var isButton: [String: Bool] = [:]
            var requestHeight: [String: CGFloat] = [:]
            for node in nodes {
                let label = node.accessibilityLabel ?? ""
                for title in ["Title 1", "Title 2"] {
                    if label.hasPrefix(title) {
                        isButton[title] = isButton[title] == true || node.accessibilityTraits.contains(.button)
                    } else if label.hasSuffix(", " + title) {
                        requestHeight[title] = node.accessibilityFrame.height
                    }
                }
            }
            return (isButton, requestHeight)
        }
    }

    /// A card is a button only while it opens something: not while requests
    /// are off or their status is unknown, nor for a held title or one in the
    /// library with no item to open. Its Request button is tall enough to touch.
    @MainActor
    func testOnlyACardThatOpensSomethingIsAButton() async throws {
        AccessibilityTree.setEnabled(true)
        defer { AccessibilityTree.setEnabled(false) }
        var status: RequestsFeatureStatus?
        let features = RequestsFeatureStore(probe: {
            guard let status else { throw URLError(.timedOut) }
            return status
        })
        let model = PersonMissingTitlesModel(api: try await api(), features: features)
        stub.reply(path: Self.path, 200, try page([1, 2]))
        await model.load(personId: "7", mediaType: .all)
        var shown = try await cards(model)
        XCTAssertEqual(shown.isButton, ["Title 1": false, "Title 2": false], "status unknown")

        status = RequestsFeatureStatus(requestsEnabled: false, state: "disabled", allowed: true)
        await model.load(personId: "7", mediaType: .all, force: true)
        shown = try await cards(model)
        XCTAssertEqual(shown.isButton, ["Title 1": false, "Title 2": false], "requests off")

        status = RequestsFeatureStatus(requestsEnabled: true, state: "available", allowed: true)
        await model.load(personId: "7", mediaType: .all, force: true)
        shown = try await cards(model)
        XCTAssertEqual(shown.isButton, ["Title 1": true, "Title 2": true], "requests on")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(shown.requestHeight["Title 1"]), 44)

        let titles = try XCTUnwrap(model.list?.items)
        stub.reply(path: Self.createPath, 409, conflict("The media is already available in the library."))
        stub.reply(path: Self.detailPath, 200, Self.requestableDetail)
        await model.request(titles[0])
        stub.sequence(path: Self.createPath, [.failure(URLError(.timedOut))])
        await model.request(titles[1])
        shown = try await cards(model)
        XCTAssertEqual(shown.isButton, ["Title 1": false, "Title 2": false], "in the library, and held")
    }
    #endif
}

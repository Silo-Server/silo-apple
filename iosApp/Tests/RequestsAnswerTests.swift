import Foundation
import XCTest
@testable import Silo

/// What the Requests pages show once the server has answered: an accepted
/// change stays on screen when the read after it fails, an unfinished or
/// failed search is not an empty result, and a card shows one request only.
@MainActor
final class RequestsAnswerTests: XCTestCase {
    private var stub = APIv2TestStub()

    private static let mine = "/api/v2/requests/mine"
    private static let detailPath = "/api/v2/requests/detail/movie/949"
    private static let offline = APIv2TestStub.Reply.failure(URLError(.notConnectedToInternet))
    private static let pending = #"{"requestable":false,"status":"pending","state":"pending","reason":"already_requested","request_id":"own"}"#
    private static let requestable = #"{"requestable":true}"#

    override func setUp() async throws {
        stub = APIv2TestStub()
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
    }

    private func api() async throws -> SiloAPI {
        let name = "RequestsAnswerTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://requests.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile-one")
        return SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
    }

    private static func record(_ id: String = "own", outcome: String = "active", tmdbId: Int = 949) -> String {
        #"{"id":"\#(id)","provider":"tmdb","media_type":"movie","tmdb_id":\#(tmdbId),"title":"Heat","status":"pending","outcome":"\#(outcome)","is_anime":false,"targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}"#
    }

    private static func list(_ records: String...) -> APIv2TestStub.Reply {
        .json(200, #"{"items":[\#(records.joined(separator: ","))],"page":{"has_more":false}}"#)
    }

    private static func detail(request: String) -> String {
        #"{"media_type":"movie","tmdb_id":949,"title":"Heat","genres":[],"production_companies":[],"networks":[],"cast":[],"creators":[],"recommendations":[],"availability":"missing","request":\#(request)}"#
    }

    /// A title page that has read `request` and the user's own records.
    private func page(request: String, own: APIv2TestStub.Reply) async throws -> RequestDetailViewModel {
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: try await api(), cache: RequestDetailCache())
        stub.reply(path: Self.detailPath, 200, Self.detail(request: request))
        stub.reply(path: Self.mine, own)
        await model.load()
        return model
    }

    // MARK: An accepted change, then a failed read

    func testAnAcceptedCreateStaysOnThePageWhenTheNextReadFails() async throws {
        let model = try await page(request: Self.requestable, own: Self.list())
        XCTAssertEqual(model.primaryAction, .request)

        stub.reply(path: "/api/v2/requests", 201, Self.record())
        stub.reply(path: Self.detailPath, Self.offline)
        await model.submitRequest()

        XCTAssertEqual(model.primaryAction, .status(.pending))
        XCTAssertTrue(model.canCancel)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1, "an accepted create is not sent again")
    }

    func testAnAcceptedCancelStaysOnThePageWhenTheNextReadFails() async throws {
        let model = try await page(request: Self.pending, own: Self.list(Self.record()))
        XCTAssertTrue(model.canCancel)

        stub.reply(path: "/api/v2/requests/own/cancel", 200, Self.record(outcome: "cancelled"))
        stub.reply(path: Self.detailPath, Self.offline)
        await model.cancel()

        XCTAssertFalse(model.canCancel)
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.primaryAction, .retry, "a cancelled request still counts against the limit")
        XCTAssertNotNil(model.actionErrorMessage)

        stub.reply(path: Self.detailPath, 200, Self.detail(request: #"{"requestable":false,"reason":"quota_exceeded"}"#))
        stub.reply(path: Self.mine, Self.list(Self.record(outcome: "cancelled")))
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.unavailable(reason: "quota_exceeded")))
    }

    func testReopeningOfflineAfterCancelCannotRestorePendingOrSendAgain() async throws {
        let api = try await api()
        let cache = RequestDetailCache()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        stub.reply(path: Self.detailPath, 200, Self.detail(request: Self.pending))
        stub.reply(path: Self.mine, Self.list(Self.record()))
        await model.load()
        XCTAssertTrue(model.canCancel)

        stub.reply(path: "/api/v2/requests/own/cancel", 200, Self.record(outcome: "cancelled"))
        stub.reply(path: Self.detailPath, Self.offline)
        stub.reply(path: Self.mine, Self.offline)
        await model.cancel()
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        XCTAssertEqual(reopened.primaryAction, .retry)
        XCTAssertNil(reopened.record)
        XCTAssertNil(reopened.progress)
        await reopened.load()
        XCTAssertEqual(reopened.primaryAction, .retry)
        XCTAssertFalse(reopened.canCancel)
        await reopened.cancel()
        await reopened.submitRequest()
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1)
    }

    func testReopeningAfterApprovalDropsPendingEvenWhileOwnReadIsOutstanding() async throws {
        let api = try await api()
        let cache = RequestDetailCache()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        stub.reply(path: Self.detailPath, 200, Self.detail(request: Self.pending))
        stub.reply(path: Self.mine, Self.list(Self.record()))
        await model.load()
        XCTAssertTrue(model.canCancel)

        let approved = Self.pending.replacingOccurrences(of: "pending", with: "approved")
        stub.reply(path: Self.detailPath, 200, Self.detail(request: approved))
        stub.reply(path: Self.mine, Self.offline)
        stub.hold(path: Self.mine)
        let refresh = Task { await model.load() }
        await stub.waitUntilHeld()
        XCTAssertFalse(model.canCancel)
        XCTAssertFalse(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache).canCancel)
        stub.release()
        await refresh.value

        stub.reply(path: Self.detailPath, Self.offline)
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        XCTAssertEqual(reopened.primaryAction, .status(.onTheWay))
        XCTAssertNil(reopened.record)
        await reopened.load()
        XCTAssertEqual(reopened.progress?.display, .onTheWay)
        XCTAssertFalse(reopened.canCancel)
        await reopened.cancel()
        XCTAssertFalse(stub.methods.contains("POST"))
    }

    /// An auto-approved request can fail before the create is answered.
    func testACreateThatFailedAtOnceCanBeRequestedAgain() async throws {
        let model = try await page(request: Self.requestable, own: Self.list())
        stub.reply(path: "/api/v2/requests", 201, Self.record(outcome: "failed"))
        stub.reply(path: Self.detailPath, Self.offline)
        await model.submitRequest()

        XCTAssertEqual(model.primaryAction, .request)
        XCTAssertEqual(model.endedRequest?.id, "own")
    }

    /// Approved, declined or replaced by someone else's request before the
    /// next read, whose list of own requests then fails.
    func testAnAnswerTheTitleHasMovedPastIsNotOfferedForCancel() async throws {
        let approved = #"{"requestable":false,"status":"approved","state":"approved","reason":"already_requested","request_id":"own"}"#
        let replaced = #"{"requestable":false,"status":"pending","state":"pending","reason":"already_requested"}"#
        let autoApproved = Self.record().replacingOccurrences(of: #""status":"pending""#, with: #""status":"approved""#)
        let cases: [(answer: String, title: String, expected: RequestPrimaryAction)] = [
            (Self.record(), approved, .status(.onTheWay)), (Self.record(), Self.requestable, .retry),
            (Self.record(), replaced, .status(.pending)), (autoApproved, Self.requestable, .retry),
        ]
        for (answer, title, expected) in cases {
            let model = try await page(request: Self.requestable, own: Self.list())
            stub.reply(path: "/api/v2/requests", 201, answer)
            stub.reply(path: Self.detailPath, 200, Self.detail(request: title))
            stub.reply(path: Self.mine, Self.offline)
            await model.submitRequest()

            XCTAssertEqual(model.primaryAction, expected, title)
            XCTAssertFalse(model.canCancel)

            // The title leaves out a finished download until it is imported.
            guard title == approved else { continue }
            stub.reply(path: Self.detailPath, 200, Self.detail(request: Self.requestable))
            await model.load()
            XCTAssertEqual(model.primaryAction, .retry)
        }
    }

    func testAnAcceptedCancelDropsOnlyItsRowWhenTheNextReadFails() async throws {
        let api = try await api()
        let model = MyRequestsViewModel(api: api)
        let cache = RequestDetailCache.shared
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let detail = try HTTPClient.makeJSONDecoder().decode(
            RequestMediaDetail.self, from: Data(Self.detail(request: Self.pending).utf8)
        )
        cache.store(detail)
        stub.sequence(path: Self.mine, [Self.list(Self.record(), Self.record("other", tmdbId: 1)), Self.offline])
        stub.reply(path: "/api/v2/requests/own/cancel", 200, Self.record(outcome: "cancelled"))
        await model.load()
        let own = try XCTUnwrap(model.buckets.flatMap(\.requests).first { $0.id == "own" })

        let lookup = RequestsEventBus.shared.beginTitleLookup(key)
        defer { RequestsEventBus.shared.finishTitleLookup(lookup) }
        await model.cancel(own)

        XCTAssertFalse(RequestsEventBus.shared.isTitleLookupCurrent(lookup))
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api)
        XCTAssertEqual(reopened.primaryAction, .retry)
        XCTAssertNil(reopened.record)
        XCTAssertEqual(model.buckets.flatMap(\.requests).map(\.id), ["other"])
        XCTAssertNil(model.actionErrorMessage)
    }

    // MARK: Whose request a title page shows

    /// The server leaves `request_id` out unless the request belongs to this
    /// account or the viewer is an admin.
    func testAnOlderRequestDoesNotDescribeSomeoneElsesActiveOne() async throws {
        // A request that landed keeps the outcome `active`.
        let landed = Self.record().replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"available""#)
        for own in [Self.record(outcome: "failed"), landed] {
            for id in ["", #","request_id":"someone""#] {
                let active = #"{"requestable":false,"status":"downloading","state":"processing","reason":"already_requested"\#(id)}"#
                let model = try await page(request: active, own: Self.list(own))
                XCTAssertEqual(model.primaryAction, .status(.onTheWay), id)
                XCTAssertEqual(model.progress?.display, .onTheWay, id)
                XCTAssertNil(model.displayedRecord, id)
            }
        }
        let alone = try await page(request: Self.requestable, own: Self.list(Self.record(outcome: "failed")))
        XCTAssertEqual(alone.displayedRecord?.id, "own")
        XCTAssertEqual(alone.progress?.display, .needsAttention(.failed, reason: nil))
    }

    // MARK: Hub search

    private func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The page draws a count when it is neither searching nor finished.
    func testTheHubIsSearchingFromTheFirstCharacter() async throws {
        let hub = RequestsHubViewModel(api: try await api())
        hub.query = "h"
        hub.onQueryChanged()
        XCTAssertTrue(hub.isSearching)
        hub.query = ""
        hub.onQueryChanged()
        XCTAssertFalse(hub.isSearching)
    }

    func testAFailedHubSearchIsNotAnEmptyAnswer() async throws {
        let hub = RequestsHubViewModel(api: try await api())
        stub.reply(path: "/api/v2/requests/search", Self.offline)
        hub.query = "heat"
        hub.onQueryChanged()
        await until { !stub.requests.isEmpty && !hub.isSearching }
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertFalse(hub.isSearching)
        XCTAssertFalse(hub.hasSearched)
        XCTAssertNotNil(hub.searchError)

        stub.reply(path: "/api/v2/requests/search", 200, #"{"page":1,"total_pages":1,"total_results":0,"results":[]}"#)
        hub.onQueryChanged()
        XCTAssertNil(hub.searchError)
        await until { hub.hasSearched }
        XCTAssertTrue(hub.hasSearched, "Try Again searches for the same text")
    }
}

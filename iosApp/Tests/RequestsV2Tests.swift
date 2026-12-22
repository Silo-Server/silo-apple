import Combine
import Foundation
import XCTest
@testable import Silo

/// Media requests on `/api/v2/requests`: wire shapes, exact statuses,
/// profile scoping, bounded cursor paging, problem copy, and the
/// uncertain-outcome hold for the two `non_retryable` mutations.
final class RequestsV2Tests: XCTestCase {
    private var stub = APIv2TestStub()

    private static let record = #"{"id":"request-one","provider":"tmdb","media_type":"movie","tmdb_id":949,"title":"Heat","status":"pending","outcome":"active","is_anime":false,"targets":[],"created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}"#
    private static let result = #"{"media_type":"movie","tmdb_id":949,"title":"Heat","availability":"missing","request":{"requestable":true}}"#
    private static let detail = #"{"media_type":"movie","tmdb_id":949,"title":"Heat","genres":[],"production_companies":[],"networks":[],"cast":[],"creators":[],"recommendations":[],"availability":"missing","request":{"requestable":true}}"#

    override func setUp() {
        super.setUp()
        stub = APIv2TestStub()
    }

    private func tokens(profile: String? = "profile-one") async throws -> TokenStore {
        let name = "RequestsV2Tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://requests.example")
        // A profile proof belongs to a signed-in account.
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        if let profile { await tokens.setProfileId(profile) }
        return tokens
    }

    private func client(profile: String? = "profile-one",
                        captureBarrier: (@Sendable (TokenStore) async -> Void)? = nil) async throws -> (APIv2Client, TokenStore) {
        let tokens = try await tokens(profile: profile)
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens,
            requestCaptureBarrier: { await captureBarrier?(tokens) })
        return (APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false }), tokens)
    }

    private static func problem(_ type: String, _ status: Int, _ detail: String) -> String {
        #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"T","status":\#(status),"detail":"\#(detail)","instance":"urn:silo:request:1"}"#
    }

    private func heatInput(_ type: RequestMediaType = .movie) -> CreateRequestInput {
        CreateRequestInput(mediaType: type, tmdbId: 949, tvdbId: nil, imdbId: "tt0113277", title: "Heat",
                           year: 1995, overview: nil, posterPath: "/heat.jpg", backdropPath: nil)
    }

    // MARK: Reads

    func testDiscoverDecodesTheItemsEnvelopeWithoutAPage() async throws {
        let (api, _) = try await client()
        stub.reply(200, #"{"items":[{"key":"trending_movies","title":"Trending","page":1,"total_pages":9,"total_results":180,"next_page":3,"results":[\#(Self.result)]}]}"#)
        let layout = try await api.requestDiscoverLayout()
        let sections = layout.sections
        XCTAssertEqual(sections.map(\.key), ["trending_movies"])
        XCTAssertEqual(sections.first?.nextPage, 3)
        XCTAssertEqual(sections.first?.results.first?.tmdbId, 949)
        // A server without layouts sends no row order.
        XCTAssertTrue(layout.rowOrder.isEmpty)
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/v2/requests/discover")
        XCTAssertEqual(request.header("X-Profile-Id"), "profile-one")
    }

    func testDiscoverReadsTheLayoutsRowOrderAndPagesARow() async throws {
        let (api, _) = try await client()
        stub.reply(200, #"{"items":[{"key":"r_anime","title":"Anime","page":1,"total_pages":4,"total_results":80,"results":[\#(Self.result)]}],"row_order":[{"key":"r_anime","type":"tmdb_discover","title":"Anime"},{"key":"studios","type":"studios","title":"Studios"}]}"#)
        let layout = try await api.requestDiscoverLayout()
        XCTAssertEqual(layout.rowOrder.map(\.key), ["r_anime", "studios"])

        stub.reply(200, #"{"key":"r_anime","title":"Anime","page":2,"total_pages":4,"total_results":80,"next_page":4,"results":[\#(Self.result)]}"#)
        let page = try await api.requestDiscoverRow(key: "r_anime", page: 2)
        XCTAssertEqual(page.nextPage, 4)
        let request = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(request.path, "/api/v2/requests/discover/rows/r_anime")
        XCTAssertEqual(request.query["page"], "2")
    }

    func testStatusCountsOnlyWhenAllowedAndAvailable() async throws {
        let (api, _) = try await client()
        let cases: [(String, Bool)] = [
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true}"#, true),
            // A blocked account: the domain is on, this viewer may not use it.
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":false}"#, false),
            (#"{"requests_enabled":false,"rating_restrictions_enforced":false,"revision":"r","state":"not_configured","allowed":false}"#, false),
            // Allowed, but the domain is not available.
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"disabled","allowed":true}"#, false),
            // The contract requires `allowed`; a response without it fails
            // closed even when everything else says available.
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available"}"#, false),
        ]
        for (body, expected) in cases {
            stub.reply(200, body)
            let status = try await api.requestsStatus()
            XCTAssertEqual(status.isAvailable, expected, body)
        }
        XCTAssertEqual(Set(stub.requestedPaths), ["/api/v2/requests/status"])
    }

    func testSearchSendsTheContractQueryAndRefusesBlankText() async throws {
        let (api, _) = try await client()
        stub.reply(200, #"{"page":2,"total_pages":3,"total_results":41,"results":[\#(Self.result)]}"#)
        let page = try await api.searchRequestMedia(query: "heat", mediaType: .movie, page: 2)
        XCTAssertEqual(page.results.count, 1)
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.path, "/api/v2/requests/search")
        XCTAssertEqual(request.query, ["q": "heat", "media_type": "movie", "page": "2"])

        do {
            _ = try await api.searchRequestMedia(query: "  ", mediaType: .all, page: 1)
            XCTFail("A blank search must not be sent")
        } catch APIv2RequestsError.emptySearchQuery { }
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testDetailAndCreateRefuseSearchOnlyMediaTypesBeforeDispatch() async throws {
        let (api, _) = try await client()
        for type in [RequestMediaType.all, .unknown] {
            do {
                _ = try await api.requestMediaDetail(mediaType: type, tmdbId: 949)
                XCTFail("detail: \(type) is not a path value")
            } catch APIv2RequestsError.unsupportedMediaType { }
            do {
                _ = try await api.createRequest(heatInput(type))
                XCTFail("create: \(type) is not a body value")
            } catch APIv2RequestsError.unsupportedMediaType { }
        }
        XCTAssertTrue(stub.requests.isEmpty)

        stub.reply(200, Self.detail)
        let detail = try await api.requestMediaDetail(mediaType: .series, tmdbId: 1399)
        XCTAssertEqual(detail.tmdbId, 949)
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/requests/detail/series/1399"])
    }

    func testRequestStateDecodesWhenPresentAbsentOrUnknown() async throws {
        let (api, _) = try await client()
        func record(_ id: String, state: String?) -> String {
            let member = state.map { #","state":"\#($0)""# } ?? ""
            return Self.record
                .replacingOccurrences(of: #""id":"request-one""#, with: #""id":"\#(id)""#)
                .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed""# + member)
        }
        stub.reply(200, #"{"items":[\#(record("new", state: "processing")),\#(record("old", state: nil)),\#(record("newer", state: "archived"))],"page":{"has_more":false}}"#)
        let records = try await api.myRequests()
        XCTAssertEqual(records.map(\.id), ["new", "old", "newer"])
        XCTAssertEqual(records.map(\.state), [.processing, nil, .unknown])

        // The title detail's compact state carries the same member.
        let active = #""request":{"status":"completed","state":"processing","requestable":false,"reason":"already_requested","request_id":"request-one","following":false,"requested_by_viewer":true}"#
        for (body, expected) in [
            (Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#, with: active), RequestUserState.processing),
            (Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#, with: active.replacingOccurrences(of: "processing", with: "archived")), .unknown),
        ] {
            stub.reply(200, body)
            let detail = try await api.requestMediaDetail(mediaType: .movie, tmdbId: 949)
            XCTAssertEqual(detail.request.state, expected)
        }
        stub.reply(200, Self.detail)
        let requestable = try await api.requestMediaDetail(mediaType: .movie, tmdbId: 949)
        XCTAssertNil(requestable.request.state)
    }

    func testEveryOperationNeedsASelectedProfile() async throws {
        let (api, _) = try await client(profile: nil)
        do {
            _ = try await api.requestsStatus()
            XCTFail("A profile-scoped read must not run without a profile")
        } catch HTTPError.requestIdentityChanged { }
        do {
            _ = try await api.myRequests()
            XCTFail("A profile-scoped list must not run without a profile")
        } catch HTTPError.requestIdentityChanged { }
        XCTAssertTrue(stub.requests.isEmpty)
    }

    // MARK: My requests paging

    func testMyRequestsFollowsCursorsAndFailsInsteadOfTruncating() async throws {
        let (api, _) = try await client()
        stub.sequence([
            .json(200, #"{"items":[\#(Self.record)],"page":{"has_more":true,"next_cursor":"c1"}}"#),
            .json(200, #"{"items":[\#(Self.record)],"page":{"has_more":false}}"#),
        ])
        let records = try await api.myRequests()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(stub.requests.map(\.query), [["limit": "50"], ["limit": "50", "cursor": "c1"]])

        for body in [#"{"items":[],"page":{"has_more":true}}"#,
                     #"{"items":[],"page":{"has_more":true,"next_cursor":"same"}}"#] {
            stub.reset()
            stub.reply(200, body)
            do {
                _ = try await api.myRequests()
                XCTFail("A broken continuation must fail the load: \(body)")
            } catch APIv2Error.incompleteRequestList { }
        }
    }

    func testScopedVersionUsesMatchingOfferForIntentAndSettings() async throws {
        let (api, _) = try await client()
        stub.reply(200, #"""
        {"offer":"","options":[],"upgrade":true,"versions":[{"version":"both","requires_approval":true,
         "offer":"series-2-4","options":[{"key":"profile","label":"Quality","default":"high","choices":[{"value":"high","label":"HD"}]}]}]}
        """#)
        let offer = try await api.requestOptions(mediaType: .series, tmdbId: 949, seasons: [2, 4])
        XCTAssertEqual(stub.requests.first?.query["seasons"], "2,4")
        XCTAssertEqual(stub.requests.first?.path, "/api/v2/requests/options/series/949")
        let settings = try XCTUnwrap(offer.settings(version: "both"))
        var input = heatInput(.series)
        input.apply(settings, seasons: [2, 4])
        stub.reply(201, Self.record)
        _ = try await api.createRequest(input)
        let data = try XCTUnwrap(stub.requests.last?.body)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["seasons"] as? [Int], [2, 4])
        XCTAssertEqual(body["options_offer"] as? String, "series-2-4")
        XCTAssertEqual(body["options"] as? [String: String], ["profile": "high"])
        let intent = try XCTUnwrap(body["intent"] as? [String: Any])
        XCTAssertEqual(intent["selection"] as? String, "both")
        XCTAssertEqual(intent["offer"] as? String, "series-2-4")
        XCTAssertEqual(intent["version"] as? Int, 1)
    }

    // MARK: Mutations

    @MainActor
    func testPlayableSeriesKeepsPlaybackAndOffersMissingSeasonsWithoutAVersionGrant() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "season_requests_supported":true,"request_selections_supported":true}
        """#)
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .series, tmdbId: 8, api: api,
                                           cache: RequestDetailCache(), features: features)
        stub.sequence(path: "/api/v2/requests/mine", [.json(200, #"{"items":[]}"#)])
        stub.sequence(path: "/api/v2/requests/detail/series/8", [
            .json(200, #"""
            {"media_type":"series","tmdb_id":8,"title":"Test","availability":"available","library_content_id":"series-8",
             "request":{"requestable":true},"seasons":[
               {"season_number":1,"availability":"available","requested":false},
               {"season_number":2,"availability":"missing","requested":false}]}
            """#),
        ])
        stub.sequence(path: "/api/v2/requests/options/series/8", [.json(200, #"{"offer":"","options":[]}"#)])
        await model.load()
        XCTAssertEqual(model.primaryAction, .openInLibrary(contentId: "series-8"))
        XCTAssertTrue(model.canShowOptions)
        XCTAssertTrue(model.canRequestFromOptions)
    }

    @MainActor
    func testUpcomingSeasonCanLoadSettingsAfterTitleOfferConflicts() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "season_requests_supported":true,"request_options_supported":true,"request_selections_supported":true}
        """#)
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .series, tmdbId: 8, api: api,
                                           cache: RequestDetailCache(), features: features)
        stub.sequence(path: "/api/v2/requests/mine", [.json(200, #"{"items":[]}"#)])
        stub.sequence(path: "/api/v2/requests/detail/series/8", [
            .json(200, #"""
            {"media_type":"series","tmdb_id":8,"title":"Test","availability":"available","library_content_id":"series-8",
             "request":{"requestable":true},"seasons":[
               {"season_number":1,"availability":"available","requested":false},
               {"season_number":2,"availability":"missing","requested":false}]}
            """#),
        ])
        stub.sequence(path: "/api/v2/requests/options/series/8", [
            .json(409, Self.problem("conflict", 409, "Already available")),
            .json(200, #"{"offer":"upcoming","options":[]}"#),
        ])
        await model.load()
        XCTAssertFalse(model.offerFailed)
        XCTAssertEqual(model.primaryAction, .openInLibrary(contentId: "series-8"))
        XCTAssertTrue(model.canShowOptions)
        XCTAssertEqual(model.detail?.requestableSeasons.map(\.seasonNumber), [2])
        var draft = try XCTUnwrap(model.initialDraft)
        XCTAssertNil(draft.settings)
        draft.selectSeasons([2])
        XCTAssertNil(draft.settings)
        let scoped = try await model.readOptions(seasons: draft.seasons, editing: nil)
        draft.install(scoped, for: [2])
        XCTAssertEqual(draft.settings?.optionsOffer, "upcoming")
        XCTAssertEqual(stub.requests.last?.query, ["seasons": "2"])
        XCTAssertTrue(stub.requests.allSatisfy { $0.method == "GET" })
    }

    @MainActor
    func testLostPendingEditWaitsUntilItsRecordShowsTheSentSettings() async throws {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        defer { defaults.set(savedProfile, forKey: SharedStorage.profileIdKey) }
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"{"requests_enabled":true,"state":"available","allowed":true,"request_options_supported":true}"#)
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
            cache: RequestDetailCache(), features: features)
        let mine = Self.record.replacingOccurrences(of: #""targets":[]"#, with: #""requested_by_profile_id":"profile-one","targets":[]"#)
        func list(folder: String) -> String {
            let saved = mine.replacingOccurrences(of: #""targets":[]"#,
                with: #""options":[{"label":"Library folder","value_label":"\#(folder)"}],"targets":[]"#)
            return #"{"items":[\#(saved)]}"#
        }
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/options/movie/949", 200, #"{"offer":"first","options":[]}"#)
        stub.sequence(path: "/api/v2/requests/request-one/options", [.failure(URLError(.networkConnectionLost))])
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, list(folder: "Folder 1")), .failure(URLError(.notConnectedToInternet)),
            .json(200, list(folder: "Folder 1")), .json(200, list(folder: "Folder 2")),
        ])
        await model.load()
        let pending = try XCTUnwrap(model.titleRecords.first)
        XCTAssertTrue(model.canEdit(pending))
        let pendingOffer = try HTTPClient.makeJSONDecoder().decode(RequestOffer.self, from: Data(#"""
        {"offer":"changed","options":[{"key":"folder","label":"Library folder","default":"one",
         "choices":[{"value":"one","label":"Folder 1"},{"value":"two","label":"Folder 2"}]}]}
        """#.utf8))
        let settings = try XCTUnwrap(pendingOffer.settings(picks: ["folder": "two"]))
        await model.submit(settings: settings, seasons: [], editing: pending.id)
        XCTAssertTrue(model.isSubmissionUnconfirmed)
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
        await model.load()
        XCTAssertTrue(model.isSubmissionUnconfirmed, "the request still has its old settings")
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
        await model.load()
        XCTAssertFalse(model.isSubmissionUnconfirmed)
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1)
    }

    // MARK: One of several requests for a title

    private static func detail(showing id: String, status: String) -> String {
        detail.replacingOccurrences(of: #""request":{"requestable":true}"#, with: #"""
        "request":{"status":"\#(status)","requestable":false,"reason":"already_requested","request_id":"\#(id)","following":true,"requested_by_viewer":true}
        """#)
    }

    private static func ownRecord(_ id: String, outcome: String = "active") -> String {
        record(id, outcome: outcome, createdAt: "2026-01-02T03:04:05.000Z")
            .replacingOccurrences(of: #""targets":[]"#, with: #""requested_by_profile_id":"profile-one","targets":[]"#)
    }

    private static let twoCopies = #"""
    {"offer":"","options":[],"selections":[
      {"id":"copy-hd","version":"standard","status":"pending","requested_by_viewer":true,"following":true,"can_cancel":true},
      {"id":"copy-4k","version":"uhd","status":"queued","requested_by_viewer":true,"following":true,"can_cancel":true}]}
    """#

    /// A title with two copies requested, and a card that shows the first.
    @MainActor
    private func twoCopiesModel(submissionHold: Duration = .seconds(60)) async throws
        -> (model: RequestDetailViewModel, mine: MyRequestsViewModel, card: [RequestMediaResult], tokens: TokenStore) {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        RequestsEventBus.shared.reset()
        addTeardownBlock { @MainActor in
            defaults.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "request_options_supported":true,"request_selections_supported":true}
        """#)
        await features.refresh()
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-hd", status: "pending"))
        stub.reply(path: "/api/v2/requests/options/movie/949", 200, Self.twoCopies)
        stub.reply(path: "/api/v2/requests/mine", 200,
                   #"{"items":[\#(Self.ownRecord("copy-hd")),\#(Self.ownRecord("copy-4k"))]}"#)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: features, submissionHold: submissionHold)
        await model.load()
        var card = [try HTTPClient.makeJSONDecoder().decode(RequestMediaResult.self, from: Data(Self.result.utf8))]
        card[0].request = try XCTUnwrap(model.detail?.request)
        stub.reply(path: "/api/v2/requests/selections/copy-hd/cancel", 200, Self.ownRecord("copy-hd", outcome: "cancelled"))
        return (model, MyRequestsViewModel(api: api, features: features), card, tokens)
    }

    @MainActor
    func testCancellingOneCopyWithoutAFreshReadLeavesTheTitleUnknown() async throws {
        let (model, _, cards, _) = try await twoCopiesModel()
        var card = cards
        let bus = RequestsEventBus.shared
        let before = card[0].request
        stub.sequence(path: "/api/v2/requests/detail/movie/949", [.failure(URLError(.notConnectedToInternet))])

        await model.changeSelection(try XCTUnwrap(model.offer?.selections?.first))
        card.applyRequestUpdate(try XCTUnwrap(bus.lastUpdate))
        XCTAssertEqual(card[0].request, before, "one cancelled copy does not make the title requestable")
        XCTAssertNil(bus.lastTitleState, "the state from before the cancel is not news")
        XCTAssertTrue(RequestDetailCache.shared.needsRefresh(.init(mediaType: .movie, tmdbId: 949)))

        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-4k", status: "queued"))
        await model.load()
        card.applyTitleState(try XCTUnwrap(bus.lastTitleState))
        XCTAssertEqual(card[0].request.requestId, "copy-4k")
    }

    @MainActor
    func testProfileChangeDuringTheReadAfterACancelPublishesNoTitleState() async throws {
        let (model, _, _, tokens) = try await twoCopiesModel()
        stub.hold(path: "/api/v2/requests/detail/movie/949")
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        let cancel = Task { await model.changeSelection(selection) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")
        RequestsEventBus.shared.reset()
        stub.release()
        await cancel.value
        XCTAssertNil(RequestsEventBus.shared.lastTitleState)
    }

    @MainActor
    func testSavingOneCopysSettingsDoesNotReplaceTheTitleState() async throws {
        let (model, _, cards, _) = try await twoCopiesModel()
        var card = cards
        card[0].request = try HTTPClient.makeJSONDecoder().decode(
            RequestMediaDetail.self, from: Data(Self.detail(showing: "copy-4k", status: "queued").utf8)).request
        let before = card[0].request
        stub.reply(path: "/api/v2/requests/copy-hd/options", 200, Self.ownRecord("copy-hd"))
        await model.submit(settings: RequestSettings(optionsOffer: "o", options: ["folder": "one"], intent: nil),
                           seasons: [], editing: "copy-hd")
        XCTAssertEqual(model.submittedCount, 1)
        card.applyRequestUpdate(try XCTUnwrap(RequestsEventBus.shared.lastUpdate))
        XCTAssertEqual(card[0].request, before)
        XCTAssertNotNil(RequestsEventBus.shared.lastTitleState, "cards follow the title read instead")
    }

    @MainActor
    func testCancellingOneCopyInMyRequestsTakesTheTitleStateFromTheServer() async throws {
        let (model, mine, cards, _) = try await twoCopiesModel()
        var card = cards
        let bus = RequestsEventBus.shared
        let before = card[0].request
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-4k", status: "queued"))

        await mine.cancel(try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" }))
        card.applyRequestUpdate(try XCTUnwrap(bus.lastUpdate))
        XCTAssertEqual(card[0].request, before)
        card.applyTitleState(try XCTUnwrap(bus.lastTitleState))
        XCTAssertEqual(card[0].request.requestId, "copy-4k")
    }

    @MainActor
    func testProfileChangeAfterAMyRequestsCancelReadsNoTitleState() async throws {
        let (model, mine, _, tokens) = try await twoCopiesModel()
        let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" })
        let reads = stub.requestedPaths.filter { $0.contains("/detail/") }.count
        stub.hold(path: "/api/v2/requests/mine")
        let cancel = Task { await mine.cancel(copy) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")
        RequestsEventBus.shared.reset()
        stub.release()
        await cancel.value
        XCTAssertEqual(stub.requestedPaths.filter { $0.contains("/detail/") }.count, reads)
        XCTAssertNil(RequestsEventBus.shared.lastTitleState)
    }

    private static let titleKey = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)

    private static func folder(_ name: String) -> RequestSettings {
        RequestSettings(optionsOffer: "o", options: ["folder": name], intent: nil,
                        choices: [SavedRequestOption(version: nil, destination: nil, label: "Library folder", valueLabel: name)])
    }

    private static let uhd = RequestSettings(
        optionsOffer: "4k", options: [:], intent: RequestIntent(selection: "uhd", offer: "4k"))

    private var writes: [String] { stub.requests.filter { $0.method == "POST" }.map(\.path) }

    /// Loses the answer to a settings save for the Standard copy.
    @MainActor
    private func loseSave(_ model: RequestDetailViewModel) async {
        stub.sequence(path: "/api/v2/requests/copy-hd/options", [.failure(URLError(.networkConnectionLost))])
        await model.submit(settings: Self.folder("Folder 2"), seasons: [], editing: "copy-hd")
        XCTAssertTrue(model.isSubmissionUnconfirmed)
    }

    @MainActor
    func testAnUnconfirmedSaveHoldsOnlyItsOwnCopy() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        await loseSave(model)
        await model.submit(settings: Self.folder("Folder 2"), seasons: [], editing: "copy-hd")
        XCTAssertEqual(writes, ["/api/v2/requests/copy-hd/options"], "the lost save is never resent by itself")

        stub.reply(path: "/api/v2/requests", 201, Self.ownRecord("copy-new"))
        await model.submit(settings: Self.uhd, seasons: [])
        XCTAssertEqual(writes.last, "/api/v2/requests", "another copy can be requested")
        stub.reply(path: "/api/v2/requests/selections/copy-4k/cancel", 200, Self.ownRecord("copy-4k", outcome: "cancelled"))
        await model.changeSelection(try XCTUnwrap(model.offer?.selections?.last))
        XCTAssertEqual(writes.last, "/api/v2/requests/selections/copy-4k/cancel")
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage, "the save is still in doubt")
    }

    /// The failed read asks every open page to read again, as `RequestDetailView` does.
    @MainActor
    func testALostSaveStaysReportedWhileTheTitleCannotBeRead() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        for path in ["detail/movie/949", "mine"] {
            stub.sequence(path: "/api/v2/requests/" + path, Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 4))
        }
        var again: Task<Void, Never>?
        let page = RequestsEventBus.shared.titleRefresh.sink { again = model.refreshTitle($0) }
        defer { page.cancel() }

        await loseSave(model)
        await (try XCTUnwrap(again)).value
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
    }

    @MainActor
    func testASaveThatNeverLandedCanBeSentAgainAfterTheHold() async throws {
        let (model, _, _, _) = try await twoCopiesModel(submissionHold: .milliseconds(50))
        await loseSave(model)
        let held = { model.isHeld(settings: Self.folder("Folder 2"), seasons: [], editing: "copy-hd") }
        for _ in 0..<250 where held() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(held())
        await model.load()
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage, "time alone settles nothing")
        XCTAssertEqual(writes.count, 1)

        stub.reply(path: "/api/v2/requests/copy-hd/options", 200, Self.ownRecord("copy-hd"))
        await model.submit(settings: Self.folder("Folder 2"), seasons: [], editing: "copy-hd")
        XCTAssertEqual(writes.count, 2)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testCancellingTheHeldCopySettlesItsSave() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        await loseSave(model)
        stub.reply(path: "/api/v2/requests/mine", 200,
                   #"{"items":[\#(Self.ownRecord("copy-hd", outcome: "cancelled")),\#(Self.ownRecord("copy-4k"))]}"#)
        await model.changeSelection(try XCTUnwrap(model.offer?.selections?.first))
        XCTAssertFalse(model.isSubmissionUnconfirmed)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testOnlyTheProfilesOwnNewMatchingRecordConfirmsACreate() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        func uhd(_ id: String) -> String {
            Self.ownRecord(id).replacingOccurrences(of: #""targets":[]"#, with: #""requested_version":"uhd","targets":[]"#)
        }
        func list(_ records: String...) { stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[\#(records.joined(separator: ","))]}"#) }
        list(uhd("known"))
        await model.load()
        stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
        await model.submit(settings: Self.uhd, seasons: [])
        XCTAssertTrue(model.isSubmissionUnconfirmed, "it was there before")
        list(uhd("known"), uhd("sibling").replacingOccurrences(of: "profile-one", with: "profile-two"))
        await model.load()
        XCTAssertTrue(model.isSubmissionUnconfirmed, "another profile's request")
        list(uhd("known"), Self.ownRecord("other-version"))
        await model.load()
        XCTAssertTrue(model.isSubmissionUnconfirmed, "another version")
        list(uhd("known"), uhd("new"))
        await model.load()
        XCTAssertFalse(model.isSubmissionUnconfirmed)
    }

    @MainActor
    func testRequesting4KWhileStandardIsActiveTakesTheTitleStateFromTheServer() async throws {
        let (model, _, cards, _) = try await twoCopiesModel()
        var card = cards
        let bus = RequestsEventBus.shared
        let before = card[0].request
        stub.reply(path: "/api/v2/requests", 201, Self.ownRecord("copy-new"))
        await model.submit(settings: Self.uhd, seasons: [])
        XCTAssertEqual(model.submittedCount, 1)
        card.applyRequestUpdate(try XCTUnwrap(bus.lastUpdate))
        XCTAssertEqual(card[0].request, before, "the new copy does not speak for the title")
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "copy-hd")
    }

    /// Two copies are cancelled in turn, and the first cancel's title read is
    /// still running when the second one's starts.
    @MainActor
    func testTheNewestReadAfterTwoCancelsWinsInEitherOrder() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let owner = api.ownerSnapshot
        let bus = RequestsEventBus.shared
        let path = "/api/v2/requests/detail/movie/949"

        // The older read answers last.
        stub.sequence(path: path, [.json(200, Self.detail(showing: "copy-4k", status: "queued")), .json(200, Self.detail)])
        stub.hold(path: path)
        var older = Task { await bus.refreshTitleState(Self.titleKey, api: api, owner: owner) }
        await stub.waitUntilHeld()
        await bus.refreshTitleState(Self.titleKey, api: api, owner: owner)
        stub.release()
        await older.value
        XCTAssertEqual(bus.lastTitleState?.request?.requestable, true)

        // The older read answers, or fails, first.
        for reply in [APIv2TestStub.Reply.json(200, Self.detail), .failure(URLError(.notConnectedToInternet))] {
            stub.sequence(path: path, [reply])
            stub.hold(path: path)
            older = Task { await bus.refreshTitleState(Self.titleKey, api: api, owner: owner) }
            await stub.waitUntilHeld()
            let newer = bus.beginTitleLookup(Self.titleKey)
            stub.release()
            await older.value
            XCTAssertTrue(bus.isTitleLookupCurrent(newer), "an older read must not cancel a newer one")
            bus.finishTitleLookup(newer)
        }
    }

    @MainActor
    func testAFailedReadAfterACancelClearsMountedCards() async throws {
        let (model, mine, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let bus = RequestsEventBus.shared
        let shown = Self.result.replacingOccurrences(of: #""request":{"requestable":true}"#,
            with: #""request":{"status":"pending","requestable":false,"reason":"already_requested","request_id":"copy-hd"}"#)
        stub.reply(path: "/api/v2/requests/discover", 200, #"""
        {"items":[{"key":"trending_movies","title":"Trending","page":1,"total_pages":1,"total_results":1,"results":[\#(shown)]}]}
        """#)
        let hub = RequestsHubViewModel(api: api)
        let loaded = await hub.load()
        XCTAssertTrue(loaded)
        func state() -> RequestState? { hub.carousels.first?.results.first?.request }
        XCTAssertEqual(state()?.requestId, "copy-hd")
        // What the mounted hub does with the bus.
        let mounted = bus.titleStateWithheld.sink { hub.withholdTitleState($0) }
        defer { mounted.cancel() }

        // Lists warm the detail cache with the same read, so every one fails.
        stub.sequence(path: "/api/v2/requests/detail/movie/949",
                      Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 8))
        await mine.cancel(try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" }))
        hub.applyRequestUpdate(try XCTUnwrap(bus.lastUpdate))
        XCTAssertNil(bus.lastTitleState)
        XCTAssertNil(state()?.requestId)
        XCTAssertNil(state()?.status)
        XCTAssertEqual(state()?.requestable, false, "unknown is not the same as free to request")
    }

    /// This page's cancel is still reading the title when a cancel in My
    /// Requests reads it again and gets an answer.
    @MainActor
    func testAnOlderFailedPageReadKeepsTheNewerTitleState() async throws {
        let (model, mine, _, _) = try await twoCopiesModel()
        let bus = RequestsEventBus.shared
        let path = "/api/v2/requests/detail/movie/949"
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        let other = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-4k" })
        stub.reply(path: path, 200, Self.detail(showing: "copy-4k", status: "queued"))
        stub.sequence(path: path, [.failure(URLError(.notConnectedToInternet))])
        stub.hold(path: path)
        let cancel = Task { await model.changeSelection(selection) }
        await stub.waitUntilHeld()
        stub.reply(path: "/api/v2/requests/selections/copy-4k/cancel", 200, Self.ownRecord("copy-4k"))
        await mine.cancel(other)
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "copy-4k")
        var withheld = 0
        let listener = bus.titleStateWithheld.sink { _ in withheld += 1 }
        defer { listener.cancel() }
        stub.release()
        await cancel.value
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "copy-4k")
        XCTAssertEqual(withheld, 0)
    }

    @MainActor
    func testALostCreateOnThePageRefreshesTheCards() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-new", status: "queued"))
        stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
        await model.submit(settings: Self.uhd, seasons: [])
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.request?.requestId, "copy-new")
        XCTAssertEqual(writes, ["/api/v2/requests"])
    }

    @MainActor
    func testALostCancelOnAnOlderServersPageRefreshesTheCards() async throws {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        addTeardownBlock { @MainActor in
            defaults.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let (model, _) = try await followModel(
            detail: Self.detail(showing: "copy-hd", status: "pending"), mine: #"{"items":[\#(Self.ownRecord("copy-hd"))]}"#)
        XCTAssertTrue(model.canCancel)
        stub.sequence(path: "/api/v2/requests/copy-hd/cancel", [.failure(URLError(.networkConnectionLost))])
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.cancel()
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.request?.requestable, true)
    }

    @MainActor
    func testALostCancelInMyRequestsRefreshesTheCards() async throws {
        let (model, mine, _, _) = try await twoCopiesModel()
        let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" })
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-4k", status: "queued"))
        stub.sequence(path: "/api/v2/requests/selections/copy-hd/cancel", [.failure(URLError(.networkConnectionLost))])
        await mine.cancel(copy)
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.request?.requestId, "copy-4k")
    }

    @MainActor
    func testProfileChangeAfterALostMyRequestsCancelReadsNoTitleState() async throws {
        let path = "/api/v2/requests/detail/movie/949"
        let (model, mine, _, tokens) = try await twoCopiesModel()
        let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" })
        let reads = stub.requestedPaths.filter { $0 == path }.count
        stub.sequence(path: "/api/v2/requests/selections/copy-hd/cancel", [.failure(URLError(.networkConnectionLost))])
        stub.hold(path: "/api/v2/requests/mine")
        let cancel = Task { await mine.cancel(copy) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")
        RequestsEventBus.shared.reset()
        stub.release()
        await cancel.value
        XCTAssertEqual(stub.requestedPaths.filter { $0 == path }.count, reads)
        XCTAssertNil(RequestsEventBus.shared.lastTitleState)
    }

    /// My Requests could not read the title after a cancel; the page can.
    @MainActor
    func testALaterPageLoadRestoresAWithheldTitle() async throws {
        let (model, mine, _, _) = try await twoCopiesModel()
        let bus = RequestsEventBus.shared
        let path = "/api/v2/requests/detail/movie/949"
        stub.sequence(path: path, Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 8))
        await mine.cancel(try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" }))
        XCTAssertNil(bus.lastTitleState)

        stub.sequence(path: path, [])
        stub.reply(path: path, 200, Self.detail(showing: "copy-4k", status: "queued"))
        await model.load()
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "copy-4k")
        let published = bus.lastTitleState
        await model.load()
        XCTAssertEqual(bus.lastTitleState, published, "an ordinary load is not news")
    }

    @MainActor
    func testRecommendationCardsFollowTitleChanges() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        let other = Self.result.replacingOccurrences(of: "949", with: "950")
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail(showing: "copy-hd", status: "pending")
            .replacingOccurrences(of: #""recommendations":[]"#, with: #""recommendations":[\#(other)]"#))
        await model.load()
        XCTAssertEqual(model.recommendations.first?.request.requestable, true)
        let queued = try HTTPClient.makeJSONDecoder().decode(
            RequestMediaDetail.self, from: Data(Self.detail(showing: "copy-new", status: "queued").utf8)).request
        model.applyTitleStateUpdate(RequestTitleStateUpdate(mediaType: .movie, tmdbId: 950, request: queued))
        XCTAssertEqual(model.recommendations.first?.request, queued)
        XCTAssertEqual(model.detail?.request.requestId, "copy-hd")
        model.withholdTitleState(.init(mediaType: .movie, tmdbId: 950))
        XCTAssertEqual(model.recommendations.first?.request, RequestDetailCache.unknownRequest)
        let record = try HTTPClient.makeJSONDecoder().decode(
            MediaRequest.self, from: Data(Self.ownRecord("copy-new").replacingOccurrences(of: "949", with: "950").utf8))
        model.applyRequestUpdate(RequestRecordUpdate(record: record))
        XCTAssertEqual(model.recommendations.first?.request.requestId, "copy-new")
    }

    @MainActor
    func testTheRequestButtonDoesNotWaitForTheUsersOwnList() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.sequence(path: "/api/v2/requests/status", [.json(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "request_options_supported":true,"request_selections_supported":true}
        """#)])
        await features.refresh()
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/options/movie/949", 200, #"{"offer":"first","options":[]}"#)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: features)
        stub.hold(path: "/api/v2/requests/mine")
        let load = Task { await model.load() }
        await stub.waitUntilHeld()
        for _ in 0..<100 where model.offer == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.primaryAction, .request)

        // Nothing says which of the listed requests were there before.
        stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
        await model.submitRequest()
        XCTAssertEqual(writes, ["/api/v2/requests"])
        XCTAssertEqual(model.titleRecords.count, 2)
        XCTAssertTrue(model.isSubmissionUnconfirmed)
        stub.release()
        await load.value
        XCTAssertTrue(model.isSubmissionUnconfirmed)
    }

    @MainActor
    func testTheUsersOwnStatusDoesNotWaitForRequestOptions() async throws {
        let (loaded, _, _, tokens) = try await twoCopiesModel()
        XCTAssertNotNil(loaded.record)
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.sequence(path: "/api/v2/requests/status", [.json(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,"request_selections_supported":true}
        """#)])
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: features)
        stub.hold(path: "/api/v2/requests/options/movie/949")
        let load = Task { await model.load() }
        await stub.waitUntilHeld()
        for _ in 0..<100 where model.record == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.titleRecords.count, 2)
        XCTAssertNil(model.offer)
        stub.release()
        await load.value
        XCTAssertEqual(model.offer?.selections?.count, 2)
    }

    // MARK: Writes and the reads around them

    private static let titlePath = "/api/v2/requests/detail/movie/949"
    private static let minePath = "/api/v2/requests/mine"

    private static func own(_ id: String, version: String) -> String {
        ownRecord(id).replacingOccurrences(of: #""targets":[]"#, with: #""requested_version":"\#(version)","targets":[]"#)
    }

    private static func list(_ records: String...) -> String { #"{"items":[\#(records.joined(separator: ","))]}"# }

    /// A lost create looks itself up while the user sends another one.
    @MainActor
    func testALateLookupDoesNotUnlockALaterSubmission() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
        let list = stub.hold(path: Self.minePath)
        let first = Task { await model.submit(settings: Self.uhd, seasons: []) }
        await stub.waitUntilHeld()
        try await waitUntil("the options to return") { await model.offer != nil }
        XCTAssertFalse(model.isSubmitting, "another choice can be sent meanwhile")

        stub.reply(path: "/api/v2/requests", 201, Self.own("copy-new", version: "standard"))
        let post = stub.hold(path: "/api/v2/requests")
        let standard = RequestSettings(optionsOffer: "hd", options: [:], intent: RequestIntent(selection: "standard", offer: "hd"))
        let second = Task { await model.submit(settings: standard, seasons: []) }
        await stub.waitUntilHeld()
        await list.open()
        await first.value
        XCTAssertTrue(model.isSubmitting, "the second request is still on its way")
        await post.open()
        await second.value
        XCTAssertFalse(model.isSubmitting)
        XCTAssertEqual(writes.count, 2)
    }

    /// The server fills in every aired season it lacks, so only a record for
    /// exactly those can be the lost create.
    @MainActor
    func testACreateWithoutSeasonsIsConfirmedOnlyByTheSeasonsTheServerPicks() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(path: "/api/v2/requests/status", 200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "season_requests_supported":true,"request_options_supported":true,"request_selections_supported":true}
        """#)
        await features.refresh()
        func season(_ number: Int, _ fields: String, availability: String = "missing") -> String {
            #"{"season_number":\#(number),"availability":"\#(availability)","requested":false\#(fields)}"#
        }
        func record(_ id: String, _ seasons: String) -> String {
            Self.ownRecord(id).replacingOccurrences(of: #""media_type":"movie","tmdb_id":949"#,
                with: #""media_type":"series","tmdb_id":8,"seasons":\#(seasons)"#)
        }
        let dated = [
            season(1, #","episode_count":8,"air_date":"2020-01-01""#, availability: "available"),
            season(2, #","episode_count":8,"air_date":"2021-01-01""#, availability: "partial"),
            season(3, #","episode_count":8,"air_date":"2022-01-01""#),
            season(4, #","episode_count":8,"air_date":"2999-01-01""#),
            season(5, #","episode_count":0"#),
        ]
        for (seasons, known) in [(dated, true), ([season(2, ""), season(3, "")], false)] {
            stub.reply(path: "/api/v2/requests/detail/series/8", 200, #"""
            {"media_type":"series","tmdb_id":8,"title":"Test","availability":"missing",
             "request":{"requestable":true},"seasons":[\#(seasons.joined(separator: ","))]}
            """#)
            stub.reply(path: "/api/v2/requests/options/series/8", 200, #"{"offer":"first","options":[]}"#)
            stub.reply(path: Self.minePath, 200, Self.list())
            let model = RequestDetailViewModel(mediaType: .series, tmdbId: 8, api: api,
                                               cache: RequestDetailCache(), features: features)
            await model.load()
            stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
            await model.submit(settings: nil, seasons: [])
            XCTAssertTrue(model.isSubmissionUnconfirmed)
            stub.reply(path: Self.minePath, 200, Self.list(record("elsewhere", "[3]")))
            await model.load()
            XCTAssertTrue(model.isSubmissionUnconfirmed, "a request for one season is another request")
            stub.reply(path: Self.minePath, 200, Self.list(record("elsewhere", "[3]"), record("sent", "[2,3]")))
            await model.load()
            XCTAssertEqual(model.isSubmissionUnconfirmed, !known)
        }
    }

    /// The write lands after the title was read, so only the list shows it.
    @MainActor
    func testAWriteOnlyTheListConfirmsReadsTheTitleOnceMore() async throws {
        let bus = RequestsEventBus.shared
        for cancels in [true, false] {
            for answers in [true, false] {
                let (model, _, _, _) = try await twoCopiesModel()
                let reads = stub.requestedPaths.filter { $0 == Self.titlePath }.count
                stub.sequence(path: Self.titlePath, [
                    .json(200, Self.detail(showing: "copy-hd", status: "pending")),
                    answers ? .json(200, Self.detail(showing: "copy-new", status: "queued")) : .failure(URLError(.timedOut)),
                ])
                var withheld = 0
                let listener = bus.titleStateWithheld.sink { _ in withheld += 1 }
                defer { listener.cancel() }
                if cancels {
                    stub.sequence(path: "/api/v2/requests/selections/copy-hd/cancel", [.failure(URLError(.networkConnectionLost))])
                    stub.reply(path: Self.minePath, 200, Self.list(Self.ownRecord("copy-hd", outcome: "cancelled"), Self.ownRecord("copy-4k")))
                    await model.changeSelection(try XCTUnwrap(model.offer?.selections?.first))
                } else {
                    stub.sequence(path: "/api/v2/requests", [.failure(URLError(.networkConnectionLost))])
                    stub.reply(path: Self.minePath, 200, Self.list(Self.ownRecord("copy-hd"), Self.own("copy-new", version: "uhd")))
                    await model.submit(settings: Self.uhd, seasons: [])
                }
                XCTAssertEqual(stub.requestedPaths.filter { $0 == Self.titlePath }.count, reads + 2, "once more, and only once")
                XCTAssertEqual(bus.lastTitleState?.request?.requestId, answers ? "copy-new" : nil)
                XCTAssertEqual(withheld, answers ? 0 : 1)
            }
        }
    }

    /// Lists that were being read while a title changed show the change.
    @MainActor
    func testAListReadBeforeATitleChangedShowsTheChange() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let bus = RequestsEventBus.shared
        let row = #"{"key":"trending_movies","title":"Trending","page":1,"total_pages":1,"total_results":1,"results":[\#(Self.result)]}"#
        stub.reply(path: "/api/v2/requests/discover", 200, #"{"items":[\#(row)]}"#)
        stub.reply(path: "/api/v2/requests/discover/rows/trending_movies", 200, row)
        stub.reply(path: "/api/v2/requests/search", 200, #"{"page":1,"total_pages":1,"total_results":1,"results":[\#(Self.result)]}"#)
        stub.reply(path: "/api/v2/requests/detail/movie/950", 200, Self.detail.replacingOccurrences(of: "949", with: "950")
            .replacingOccurrences(of: #""recommendations":[]"#, with: #""recommendations":[\#(Self.result)]"#))
        let queued = try HTTPClient.makeJSONDecoder().decode(
            RequestMediaDetail.self, from: Data(Self.detail(showing: "copy-new", status: "queued").utf8)).request

        let hub = RequestsHubViewModel(api: api)
        let search = RequestsHubViewModel(api: api)
        search.query = "Heat"
        let discover = RequestDiscoverRowViewModel(key: "trending_movies", title: "Trending", api: api)
        let page = RequestDetailViewModel(mediaType: .movie, tmdbId: 950, api: api,
                                          cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        let surfaces: [(path: String, read: @MainActor () async -> Void, shown: @MainActor () -> RequestState?)] = [
            ("/api/v2/requests/discover", { await hub.load() }, { hub.carousels.first?.results.first?.request }),
            ("/api/v2/requests/search", {
                search.onQueryChanged()
                for _ in 0..<250 where !search.hasSearched { try? await Task.sleep(for: .milliseconds(20)) }
            }, { search.searchResults.first?.request }),
            ("/api/v2/requests/discover/rows/trending_movies", { await discover.loadMore() }, { discover.results.first?.request }),
            ("/api/v2/requests/detail/movie/950", { await page.load() }, { page.recommendations.first?.request }),
        ]
        for (index, surface) in surfaces.enumerated() {
            stub.hold(path: surface.path)
            let read = Task { await surface.read() }
            await stub.waitUntilHeld()
            let withholds = index.isMultiple(of: 2)
            if withholds {
                bus.titleChanged(Self.titleKey)
                bus.settleTitle(Self.titleKey, with: nil, readStartedAt: .now)
            } else {
                bus.publishTitleState(RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: queued))
            }
            stub.release()
            await read.value
            XCTAssertEqual(surface.shown(), withholds ? RequestDetailCache.unknownRequest : queued, surface.path)
        }
        // A list read after the change speaks for itself.
        await hub.load()
        XCTAssertEqual(hub.carousels.first?.results.first?.request.requestable, true)
    }

    /// "Your requests" sits above discovery, so it must not arrive later.
    @MainActor
    func testTheHubsFirstRenderWaitsForDiscoveryAndTheUsersOwnList() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let discoverPath = "/api/v2/requests/discover"
        stub.reply(path: discoverPath, 200, #"""
        {"items":[{"key":"trending_movies","title":"Trending","page":1,"total_pages":1,"total_results":1,"results":[\#(Self.result)]}]}
        """#)
        let hub = RequestsHubViewModel(api: api)
        let first = stub.hold(path: Self.minePath)
        let load = Task { await hub.load() }
        await stub.waitUntilHeld()
        for _ in 0..<100 where hub.carousels.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(hub.carousels.count, 1)
        XCTAssertTrue(hub.isLoading)
        // A read that overtakes this one is still the first render.
        stub.hold(path: Self.minePath)
        let newer = Task { await hub.load() }
        await stub.waitUntilHeld()
        XCTAssertTrue(hub.isLoading)
        await first.open()
        stub.release()
        _ = await load.value
        let succeeded = await newer.value
        XCTAssertTrue(succeeded)
        XCTAssertFalse(hub.isLoading)
        XCTAssertEqual(hub.myRequests.count, 2)

        stub.hold(path: Self.minePath)
        let refresh = Task { await hub.load() }
        await stub.waitUntilHeld()
        XCTAssertFalse(hub.isLoading, "a refresh keeps the content")
        stub.release()
        _ = await refresh.value

        for failing in [discoverPath, Self.minePath] {
            let hub = RequestsHubViewModel(api: api)
            stub.sequence(path: failing, Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 8))
            let succeeded = await hub.load()
            stub.sequence(path: failing, [])
            XCTAssertFalse(succeeded)
            XCTAssertFalse(hub.isLoading)
            XCTAssertNil(hub.error)
            XCTAssertEqual(hub.carousels.isEmpty, failing == discoverPath)
            XCTAssertEqual(hub.myRequests.isEmpty, failing == Self.minePath)
        }
    }

    @MainActor
    func testTheUsersOwnListSettlesACancelWhileTitleReadsFail() async throws {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        addTeardownBlock { @MainActor in
            defaults.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let (model, _) = try await followModel(
            detail: Self.detail(showing: "copy-hd", status: "pending"), mine: Self.list(Self.ownRecord("copy-hd")))
        let failures = Array(repeating: APIv2TestStub.Reply.failure(URLError(.notConnectedToInternet)), count: 20)
        stub.sequence(path: "/api/v2/requests/copy-hd/cancel", [.failure(URLError(.networkConnectionLost))])
        stub.sequence(path: Self.titlePath, failures)
        stub.sequence(path: Self.minePath, failures)
        await model.cancel()
        XCTAssertTrue(model.isCancelUnconfirmed)

        stub.sequence(path: Self.minePath, [])
        stub.reply(path: Self.minePath, 200, Self.list(Self.ownRecord("copy-hd")))
        let reads = stub.requestedPaths.filter { $0 == Self.minePath }.count
        stub.hold(path: Self.titlePath)
        let left = Task { await model.load() }
        await stub.waitUntilHeld()
        left.cancel()
        await left.value
        stub.release()
        XCTAssertEqual(stub.requestedPaths.filter { $0 == Self.minePath }.count, reads, "a cancelled load reads nothing more")
        XCTAssertTrue(model.isCancelUnconfirmed)

        await model.load()
        XCTAssertFalse(model.isCancelUnconfirmed)
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertTrue(model.canCancel)
    }

    /// The refreshed options can still list the copy, or already omit it.
    @MainActor
    func testACopyWhoseCancelIsInDoubtOffersNoActionUntilTheListSettlesIt() async throws {
        let cancelPath = "/api/v2/requests/selections/copy-hd/cancel"
        for omitted in [true, false] {
            let (model, _, _, _) = try await twoCopiesModel()
            let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" })
            let other = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-4k" })
            let selection = try XCTUnwrap(model.offer?.selections?.first)
            XCTAssertTrue(model.canEdit(copy))
            stub.sequence(path: cancelPath, [.failure(URLError(.networkConnectionLost))])
            if omitted {
                stub.reply(path: "/api/v2/requests/options/movie/949", 200, #"""
                {"offer":"","options":[],"selections":[
                  {"id":"copy-4k","version":"uhd","status":"queued","requested_by_viewer":true,"following":true,"can_cancel":true}]}
                """#)
            }
            stub.hold(path: Self.minePath)
            let cancel = Task { await model.changeSelection(selection) }
            await stub.waitUntilHeld()
            for _ in 0..<100 where model.isSubmitting { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(model.isSubmitting)
            XCTAssertEqual(model.offer?.selections?.count, omitted ? 1 : 2)
            XCTAssertFalse(model.canEdit(copy))
            XCTAssertTrue(model.canEdit(other))
            let sent = stub.requestedPaths.filter { $0 == cancelPath }.count
            if !omitted {
                let again = Task { await model.changeSelection(selection) }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(stub.requestedPaths.filter { $0 == cancelPath }.count, sent, "never resent while in doubt")
                stub.release()
                await again.value
            }
            stub.release()
            await cancel.value
            XCTAssertTrue(model.canEdit(copy), "the list still shows it active")
        }
    }

    /// The user's own list keeps failing after the cancel's answer was lost.
    @MainActor
    private func loseCancel(_ model: RequestDetailViewModel, path: String, _ cancel: () async -> Void) async {
        stub.sequence(path: Self.minePath,
                      Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 20))
        stub.sequence(path: path, [.failure(URLError(.networkConnectionLost))])
        await cancel()
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedCancelMessage)
    }

    @MainActor
    func testALostCancelOfACopyHoldsItForALimitedTime() async throws {
        let (model, _, _, _) = try await twoCopiesModel(submissionHold: .seconds(2))
        let path = "/api/v2/requests/selections/copy-hd/cancel"
        let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-hd" })
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        await loseCancel(model, path: path) { await model.changeSelection(selection) }
        XCTAssertFalse(model.canCancel(selection))
        XCTAssertFalse(model.canEdit(copy))

        await expectEventually("the hold never ended") { await model.canCancel(selection) }
        XCTAssertTrue(model.canEdit(copy))
        await model.load()
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedCancelMessage, "time alone settles nothing")
        XCTAssertEqual(writes, [path], "never resent by itself")

        stub.sequence(path: path, [.json(409, #"{"type":"https://siloserver.org/problems/conflict","title":"Conflict","status":409,"detail":"Already sent."}"#)])
        await model.changeSelection(selection)
        XCTAssertEqual(writes, [path, path])
        let messages = try XCTUnwrap(model.actionErrorMessage).components(separatedBy: "\n")
        XCTAssertEqual(messages.count, 2, "the new error shows beside the notice")
        XCTAssertEqual(messages.last, RequestErrorCopy.unconfirmedCancelMessage)
    }

    @MainActor
    func testAnEarlierHoldCannotReleaseALaterCancelOfTheSameCopy() async throws {
        let (model, _, _, _) = try await twoCopiesModel(submissionHold: .seconds(3))
        let path = "/api/v2/requests/selections/copy-hd/cancel"
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        await loseCancel(model, path: path) { await model.changeSelection(selection) }
        let firstHeld = ContinuousClock.now
        stub.sequence(path: Self.minePath, [])
        await model.load()
        XCTAssertTrue(model.canCancel(selection), "the list still shows it active")

        try await Task.sleep(until: firstHeld + .seconds(1.5))
        let secondSent = ContinuousClock.now
        await loseCancel(model, path: path) { await model.changeSelection(selection) }
        await expectEventually("the second hold never ended") { await model.canCancel(selection) }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - secondSent, .seconds(3))
    }

    @MainActor
    func testTheListClearsTheNoticeOfALostCancelOfACopy() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        await loseCancel(model, path: "/api/v2/requests/selections/copy-hd/cancel") {
            await model.changeSelection(selection)
        }
        XCTAssertTrue(model.isCancelUnconfirmed)
        stub.sequence(path: Self.minePath, [])
        stub.reply(path: Self.minePath, 200,
                   Self.list(Self.ownRecord("copy-hd", outcome: "cancelled"), Self.ownRecord("copy-4k")))
        await model.load()
        XCTAssertFalse(model.isCancelUnconfirmed)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testALostCancelOnAnOlderServersPageHoldsItForALimitedTime() async throws {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        addTeardownBlock { @MainActor in
            defaults.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let (model, _) = try await followModel(
            detail: Self.detail(showing: "copy-hd", status: "pending"), mine: Self.list(Self.ownRecord("copy-hd")),
            submissionHold: .seconds(2))
        stub.reply(path: Self.titlePath, 200, Self.detail(showing: "copy-hd", status: "pending"))
        let path = "/api/v2/requests/copy-hd/cancel"
        await loseCancel(model, path: path) { await model.cancel() }
        XCTAssertFalse(model.canCancel)
        await expectEventually("the hold never ended") { await model.canCancel }
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedCancelMessage, "time alone settles nothing")
        XCTAssertEqual(writes, [path], "never resent by itself")
        stub.sequence(path: Self.minePath, [])
        stub.reply(path: Self.minePath, 200, Self.list(Self.ownRecord("copy-hd")))
        await model.load()
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertTrue(model.canCancel)
    }

    @MainActor
    func testAPrefetchRestoresAWithheldTitle() async throws {
        let (_, _, _, tokens) = try await twoCopiesModel()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let bus = RequestsEventBus.shared
        var card = [try HTTPClient.makeJSONDecoder().decode(RequestMediaResult.self, from: Data(Self.result.utf8))]
        let shown = bus.titleChanges.sink { card.applyTitleState($0) }
        defer { shown.cancel() }
        let dropped = bus.titleStateWithheld.sink { card.withholdTitleState($0) }
        defer { dropped.cancel() }
        bus.titleChanged(Self.titleKey)
        bus.settleTitle(Self.titleKey, with: nil, readStartedAt: .now)
        XCTAssertEqual(card[0].request, RequestDetailCache.unknownRequest)
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.record.utf8))
        RequestDetailCache.shared.prefetch([record], api: api)
        for _ in 0..<100 where card[0].request.requestId == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(card[0].request.requestId, "copy-hd")
    }

    /// The buttons return with the title, however long the user's list is.
    @MainActor
    func testAnAcceptedCancelDoesNotWaitForTheUsersOwnList() async throws {
        let (model, mine, _, _) = try await twoCopiesModel()
        stub.reply(path: "/api/v2/requests/selections/copy-4k/cancel", 200, Self.ownRecord("copy-4k", outcome: "cancelled"))
        await mine.load()
        let copy = try XCTUnwrap(model.titleRecords.first { $0.id == "copy-4k" })

        stub.hold(path: Self.minePath)
        let onPage = Task { await model.changeSelection(try XCTUnwrap(model.offer?.selections?.first)) }
        await stub.waitUntilHeld()
        for _ in 0..<100 where model.isSubmitting { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.isSubmitting)
        XCTAssertNotNil(model.offer, "the title's options are in")
        XCTAssertEqual(model.titleRecords.first { $0.id == "copy-hd" }?.outcome, .cancelled)
        stub.release()
        try await onPage.value

        stub.hold(path: Self.minePath)
        let inList = Task { await mine.cancel(copy) }
        await stub.waitUntilHeld()
        XCTAssertFalse(mine.isBusy(copy))
        XCTAssertEqual(mine.buckets.flatMap(\.requests).map(\.id), ["copy-hd"], "the row goes with the answer")
        let reads = stub.requestedPaths.filter { $0 == Self.minePath }.count
        mine.applyRequestUpdate(try XCTUnwrap(RequestsEventBus.shared.lastUpdate).record)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stub.requestedPaths.filter { $0 == Self.minePath }.count, reads, "its own echo is not news")
        stub.release()
        await inList.value
    }

    @MainActor
    func testAnAcceptedCancelOnAnOlderServersPageDoesNotWaitForTheList() async throws {
        let defaults = SharedDefaults.shared
        let savedProfile = defaults.string(forKey: SharedStorage.profileIdKey)
        defaults.set("profile-one", forKey: SharedStorage.profileIdKey)
        addTeardownBlock { @MainActor in
            defaults.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let (model, _) = try await followModel(
            detail: Self.detail(showing: "copy-hd", status: "pending"), mine: Self.list(Self.ownRecord("copy-hd")))
        stub.reply(path: "/api/v2/requests/copy-hd/cancel", 200, Self.ownRecord("copy-hd", outcome: "cancelled"))
        stub.reply(path: Self.titlePath, 200, Self.detail)
        stub.reply(path: Self.minePath, 200, Self.list())
        stub.hold(path: Self.minePath)
        let cancel = Task { await model.cancel() }
        await stub.waitUntilHeld()
        for _ in 0..<100 where model.isCancelling { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.isCancelling)
        XCTAssertFalse(model.canCancel)
        XCTAssertEqual(model.primaryAction, .request)
        stub.release()
        await cancel.value
    }

    @MainActor
    func testLeavingThePageDoesNotCountAsAFailedRead() async throws {
        let (model, _, _, _) = try await twoCopiesModel()
        let bus = RequestsEventBus.shared
        var withheld = 0
        let listener = bus.titleStateWithheld.sink { _ in withheld += 1 }
        defer { listener.cancel() }
        bus.titleChanged(Self.titleKey)
        stub.hold(path: Self.titlePath)
        let load = Task { await model.load() }
        await stub.waitUntilHeld()
        load.cancel()
        await load.value
        XCTAssertEqual(withheld, 0)
        XCTAssertFalse(model.offerFailed)
        stub.release()
        await model.load()
        XCTAssertEqual(bus.lastTitleState?.request?.requestId, "copy-hd")
    }

    @MainActor
    func testOlderServersLetAnyProfileOfTheAccountCancel() async throws {
        let (_, selections, _, _) = try await twoCopiesModel()
        var record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.record.utf8))
        record.requestedByProfileId = "profile-two"
        XCTAssertFalse(selections.canCancel(record))
        let older = try await myRequestsModel()
        XCTAssertTrue(older.canCancel(record))
    }

    @MainActor
    func testRowsNameTheVersionAndSeasonsOfTheirRequest() throws {
        func record(_ fields: String) throws -> MediaRequest {
            try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(
                Self.record.replacingOccurrences(of: #""targets":[]"#, with: fields + #","targets":[]"#).utf8))
        }
        func meta(_ record: MediaRequest) -> String { RequestRowCopy.meta(record, progress: RequestProgress(record: record)) }
        let standard = try record(#""requested_version":"standard","seasons":[2]"#)
        let uhd = try record(#""requested_version":"uhd","seasons":[2]"#)
        XCTAssertNotEqual(meta(standard), meta(uhd))
        XCTAssertTrue(meta(uhd).hasSuffix("4K · Season 2"), meta(uhd))
        XCTAssertTrue(RequestMediaCard(record: uhd, onTap: {}).accessibilityTitle.contains("4K · Season 2"))
        let result = try record(#""result_labels":["Dub","Original"]"#)
        XCTAssertTrue(meta(result).hasSuffix("Dub + Original"), meta(result))
        #if os(tvOS)
        let row = TVRequestRow(id: "mine", title: "Mine", items: [.record(standard), .record(uhd)])
        XCTAssertNotEqual(TVRequestsPage.marqueeContent(row.items[0], row: row).metaParts,
                          TVRequestsPage.marqueeContent(row.items[1], row: row).metaParts)
        #endif
    }

    @MainActor
    func testOneTapUsesDefaultsOnceAndExpiredChoicesRequireConfirmation() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"{"requests_enabled":true,"state":"available","allowed":true,"request_options_supported":true}"#)
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
            cache: RequestDetailCache(), features: features)
        let original = #"{"offer":"first","options":[{"key":"folder","label":"Location","default":"home","choices":[{"value":"home","label":"Home"}]}]}"#
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        stub.reply(path: "/api/v2/requests", 422, Self.problem("validation_failed", 422, "Expired"))
        stub.sequence(path: "/api/v2/requests/options/movie/949", [
            .json(200, original), .json(200, #"{"offer":"new","options":[]}"#),
        ])
        await model.load()
        await model.submitRequest()
        XCTAssertTrue(model.showsOptions)
        XCTAssertEqual(model.offer?.offer, "new")
        await model.submitRequest()
        let writes = stub.requests.filter { $0.method == "POST" }
        XCTAssertEqual(writes.count, 1)
        let data = try XCTUnwrap(writes.first?.body)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["options_offer"] as? String, "first")
        XCTAssertEqual(body["options"] as? [String: String], ["folder": "home"])
        XCTAssertNil(body["intent"])
    }

    @MainActor
    func testAccountResetInvalidatesAnOpenRequestForm() async throws {
        let (model, features) = try await followModel(detail: Self.detail)
        features.reset()
        await model.submitRequest()
        XCTAssertTrue(stub.requests.isEmpty)
    }

    @MainActor
    func testProfilelessCancellationUsesAccountEndpoint() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        let model = try await myRequestsModel()
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.record.utf8))
        stub.sequence([.json(200, Self.record), .json(200, #"{"items":[]}"#)])
        await model.cancel(record)
        XCTAssertEqual(stub.requests.first?.path, "/api/v2/requests/request-one/cancel")
    }

    func testSelectionMutationsAddressOnlyTheChosenRequest() async throws {
        let (api, _) = try await client()
        stub.sequence([Self.noContent, Self.noContent, .json(200, Self.record)])
        try await api.followRequestSelection(id: "one", following: true)
        try await api.followRequestSelection(id: "one", following: false)
        _ = try await api.cancelRequest(id: "two", reason: nil, selection: true)
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "DELETE", "POST"])
        XCTAssertEqual(stub.requestedPaths, [
            "/api/v2/requests/selections/one/follow",
            "/api/v2/requests/selections/one/follow",
            "/api/v2/requests/selections/two/cancel",
        ])
    }

    func testSeasonCardMutationsPreserveTheCatalogSeason() async throws {
        let (api, _) = try await client()
        let season = "series:signal-harbor-S01"
        stub.reply(200, #"{"state":"requestable","season_number":1,"request":{"catalog_season_id":"series:signal-harbor-S01","media_type":"series","tmdb_id":900000041,"title":"Signal Harbor","seasons":[1]}}"#)
        let read = try await api.catalogRequestState(seasonId: season)
        let offer = try XCTUnwrap(read.answer.request)
        stub.reply(201, Self.record)
        _ = try await api.createRequest(offer, owner: read.owner)
        let post = try XCTUnwrap(stub.requests.last?.body)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post) as? [String: Any])
        XCTAssertEqual(body["catalog_season_id"] as? String, season)

        stub.reply(200, Self.followedState)
        _ = try await api.followRequestMedia(mediaType: .series, tmdbId: offer.tmdbId, catalogSeasonId: season, owner: read.owner)
        XCTAssertEqual(stub.requests.last?.query, ["catalog_season_id": season])
        stub.reply(.response(StubURLProtocol.Response(status: 204, headers: [:], body: Data())))
        let beforeDelete = stub.requests.count
        try await api.unfollowRequestMedia(mediaType: .series, tmdbId: offer.tmdbId, catalogSeasonId: season, owner: read.owner)
        XCTAssertEqual(stub.requests.count, beforeDelete + 1)
        let deletion = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(deletion.method, "DELETE")
        XCTAssertEqual(deletion.path, "/api/v2/requests/follows/series/\(offer.tmdbId)")
        XCTAssertEqual(deletion.query, ["catalog_season_id": season])
    }

    func testCreateSendsTheContractBodyAndRequires201() async throws {
        let (api, _) = try await client()
        stub.reply(201, Self.record)
        let created = try await api.createRequest(heatInput())
        XCTAssertEqual(created.id, "request-one")
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/v2/requests")
        XCTAssertEqual(request.header("X-Profile-Id"), "profile-one")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body["media_type"] as? String, "movie")
        XCTAssertEqual(body["tmdb_id"] as? Int, 949)
        XCTAssertEqual(body["imdb_id"] as? String, "tt0113277")
        XCTAssertEqual(body["poster_path"] as? String, "/heat.jpg")
        XCTAssertNil(body["catalog_season_id"])
        XCTAssertNil(body["tvdb_id"], "absent members are omitted, not null")

        // Any other 2xx means the server acted but did not answer as the
        // contract says: an uncertain outcome, never a silent success.
        stub.reply(200, Self.record)
        do {
            _ = try await api.createRequest(heatInput())
            XCTFail("Create requires exactly 201")
        } catch {
            XCTAssertTrue(RequestMutationFailure.isUncertain(error), "\(error)")
        }
    }

    func testCancelEncodesTheOpaqueIdAndSendsAnEmptyBody() async throws {
        let (api, _) = try await client()
        stub.reply(200, Self.record)
        _ = try await api.cancelRequest(id: "a/b?c", reason: nil)
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "POST")
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.percentEncodedPath, "/api/v2/requests/a%2Fb%3Fc/cancel")
        XCTAssertNil(components.query)
        XCTAssertEqual(request.bodyString, "{}")
    }

    func testRemoveFailedDeletesTheEncodedIdAndRequiresNoContent() async throws {
        let (api, _) = try await client()
        stub.reply(.response(StubURLProtocol.Response(status: 204, headers: [:], body: Data())))
        try await api.removeFailedRequest(id: "a/b?c")
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "DELETE")
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.percentEncodedPath, "/api/v2/requests/a%2Fb%3Fc")
        XCTAssertEqual(request.header("X-Profile-Id"), "profile-one")

        stub.reset()
        stub.reply(409, Self.problem("conflict", 409, "The request is not in a state that allows this action."))
        do {
            try await api.removeFailedRequest(id: "request-one")
            XCTFail("a request that is no longer failed is refused")
        } catch {
            XCTAssertFalse(RequestMutationFailure.isUncertain(error), "\(error)")
            XCTAssertTrue(RequestMutationFailure.isRemoveConflict(error))
        }
    }

    /// Remove shows only on a server that advertises it, and only while the
    /// viewer may use requests at all.
    @MainActor
    func testRemoveIsSupportedOnlyWhenTheServerAdvertisesIt() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let store = RequestsFeatureStore(api: api)
        let cases: [(String, Bool)] = [
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true,"remove_failed_supported":true}"#, true),
            // An older server omits the flag.
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true}"#, false),
            (#"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":false,"remove_failed_supported":true}"#, false),
        ]
        for (body, expected) in cases {
            stub.reply(path: "/api/v2/requests/status", 200, body)
            await store.refresh()
            XCTAssertEqual(store.removeFailedSupported, expected, body)
        }
        store.reset()
        XCTAssertFalse(store.removeFailedSupported)
    }

    /// The server's rule: a failed request that delivered nothing. One that
    /// delivered a quality before failing is the record of that copy.
    func testOnlyAFailureThatDeliveredNothingIsRemovable() throws {
        func record(status: String = "approved", outcome: String, targets: [String]) throws -> MediaRequest {
            let json = Self.record
                .replacingOccurrences(of: #""status":"pending","outcome":"active""#,
                    with: #""status":"\#(status)","outcome":"\#(outcome)""#)
                .replacingOccurrences(of: #""targets":[]"#,
                    with: #""targets":[\#(targets.map { #"{"quality":"1080p","status":"\#($0)"}"# }.joined(separator: ","))]"#)
            return try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(json.utf8))
        }
        XCTAssertTrue(try record(outcome: "failed", targets: ["failed"]).isRemovable)
        XCTAssertTrue(try record(outcome: "failed", targets: []).isRemovable)
        XCTAssertFalse(try record(outcome: "failed", targets: ["completed", "failed"]).isRemovable,
                       "HD arrived before 4K failed")
        XCTAssertFalse(try record(status: "pending", outcome: "active", targets: []).isRemovable)
        XCTAssertFalse(try record(outcome: "declined", targets: []).isRemovable)
        XCTAssertFalse(try record(outcome: "cancelled", targets: []).isRemovable)
    }

    func testRemoveFailed401IsNotRefreshedOrReplayed() async throws {
        let (api, tokens) = try await client()
        try await assertSentOnceAfter401(tokens, path: "/api/v2/requests/request-one") {
            try await api.removeFailedRequest(id: "request-one")
        }
    }

    func testFailuresSplitIntoDefiniteAndUncertainWithoutResending() async throws {
        let (api, _) = try await client()
        let definite: [APIv2TestStub.Reply] = [
            .failure(URLError(.cannotConnectToHost)),
            .json(409, Self.problem("conflict", 409, "The media already has an active request.")),
        ]
        let uncertain: [APIv2TestStub.Reply] = [
            .failure(URLError(.networkConnectionLost)),
            .failure(URLError(.timedOut)),
            .json(201, #"{"id":"#),
        ]
        for (reply, expected) in definite.map({ ($0, false) }) + uncertain.map({ ($0, true) }) {
            stub.reset()
            stub.reply(reply)
            do {
                _ = try await api.createRequest(heatInput())
                XCTFail("Expected a failure for \(reply)")
            } catch {
                XCTAssertEqual(RequestMutationFailure.isUncertain(error), expected, "\(error)")
            }
            XCTAssertEqual(stub.requests.count, 1, "create is never resent: \(reply)")
        }
    }

    func testCreate401IsNotRefreshedOrReplayed() async throws {
        let (api, tokens) = try await client()
        try await assertSentOnceAfter401(tokens, path: "/api/v2/requests") {
            _ = try await api.createRequest(self.heatInput())
        }
    }

    func testCancel401IsNotRefreshedOrReplayed() async throws {
        let (api, tokens) = try await client()
        try await assertSentOnceAfter401(tokens, path: "/api/v2/requests/request-one/cancel") {
            _ = try await api.cancelRequest(id: "request-one", reason: nil)
        }
    }

    /// Every request except a token refresh gets a 401, and the refresh would
    /// succeed, so only the transport's retry-safety allowlist can stop the
    /// refresh and the second dispatch of a `non_retryable` mutation.
    private func assertSentOnceAfter401(_ tokens: TokenStore, path: String,
                                        _ call: () async throws -> Void) async throws {
        _ = await tokens.saveTokens(accessToken: "old-access", refreshToken: "old-refresh")
        stub.reply(path: "/api/v2/auth/refresh", 200,
                   #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":900}"#)
        stub.reply(401, "{}")
        do {
            try await call()
            XCTFail("the 401 is the answer")
        } catch {}
        XCTAssertEqual(stub.requestedPaths, [path], "no token refresh and no second dispatch")
        let accessToken = await tokens.getAccessToken()
        XCTAssertEqual(accessToken, "old-access")
    }

    /// Once create or cancel has captured its owner, an owner change cannot
    /// prove the server never acted: the transport raises the same error just
    /// before sending and after the response. Both mutations report it as an
    /// uncertain outcome instead of a definite failure.
    func testOwnerChangeAfterCaptureMakesAMutationUncertain() async throws {
        let calls: [(String, (APIv2Client) async throws -> Void, Int)] = [
            ("create", { _ = try await $0.createRequest(self.heatInput()) }, 201),
            ("cancel", { _ = try await $0.cancelRequest(id: "request-one", reason: nil) }, 200),
        ]
        for (name, call, status) in calls {
            stub.reset()
            let (blocked, _) = try await client(captureBarrier: { await $0.setProfileId("profile-two") })
            do {
                try await call(blocked)
                XCTFail("\(name): must not dispatch for a replaced owner")
            } catch APIv2RequestsError.outcomeUnknownOwnerChanged { }
            XCTAssertTrue(stub.requests.isEmpty, name)

            stub.reset()
            let (api, tokens) = try await client()
            stub.reply(status, Self.record)
            stub.hold()
            let task = Task { try await call(api) }
            await stub.waitUntilHeld()
            await tokens.setProfileToken("replacement")
            stub.release()
            do {
                try await task.value
                XCTFail("\(name): a response for a replaced owner cannot publish")
            } catch {
                XCTAssertEqual(error as? APIv2RequestsError, .outcomeUnknownOwnerChanged, name)
                XCTAssertTrue(RequestMutationFailure.isUncertain(error), name)
            }
            XCTAssertEqual(stub.requests.count, 1, name)
        }

        // Reads keep the ordinary fence error: nothing to hold.
        stub.reset()
        let (api, tokens) = try await client()
        stub.reply(200, Self.detail)
        stub.hold()
        let read = Task { _ = try await api.requestMediaDetail(mediaType: .movie, tmdbId: 949) }
        await stub.waitUntilHeld()
        await tokens.setProfileToken("replacement")
        stub.release()
        do {
            try await read.value
            XCTFail("A read for a replaced owner cannot publish")
        } catch HTTPError.authorityChanged { }
    }

    // MARK: Error copy

    func testProblemCopyUsesTheServerDetailForCollapsedConflicts() {
        func copy(_ type: String, _ status: Int, _ detail: String) throws -> String {
            let data = Data(Self.problem(type, status, detail).utf8)
            let problem = try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: data)
            return RequestErrorCopy.message(for: APIv2Error.problem(problem))
        }
        XCTAssertEqual(try copy("conflict", 409, "The media is already available in the library."),
                       "The media is already available in the library.")
        XCTAssertEqual(try copy("rate_limited", 429, "Request quota exceeded: 5 of 5 requests used in the last 7 days."),
                       "Request quota exceeded: 5 of 5 requests used in the last 7 days.")
        XCTAssertEqual(try copy("validation_failed", 422, "The request did not pass validation; see errors."),
                       "That request couldn't be submitted")
        XCTAssertEqual(try copy("capability_disabled", 409, "requests is disabled"), "Requests are turned off")
        XCTAssertEqual(try copy("client_upgrade_required", 410, "Upgrade"), UpdateRequirement.appMessage)
    }

    // MARK: Uncertain hold on the detail page

    @MainActor
    func testUncertainCreateHoldsTheActionUntilAFreshRead() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        stub.sequence([
            .json(200, Self.detail),
            .json(200, #"{"items":[]}"#),
            .failure(URLError(.networkConnectionLost)),
            .failure(URLError(.notConnectedToInternet)),
        ])
        await model.load()
        XCTAssertEqual(model.primaryAction, .request)

        await model.submitRequest()
        XCTAssertEqual(model.primaryAction, .status(.unavailable(reason: RequestErrorCopy.unconfirmedToken)))
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1, "held create is never resent")

        // The server's detail shows a request, but only the user's own list
        // can say that it is this one.
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#,
            with: #""request":{"requestable":false,"status":"pending","reason":"already_requested","request_id":"request-one"}"#))
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.pending))
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[\#(Self.record)]}"#)
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.pending))
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testDetailOpensTheLibraryOnlyWithoutAnActiveRequest() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .series, tmdbId: 1399, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        // A title in the library, with the given request state.
        func inLibrary(_ request: String) -> String {
            Self.detail
                .replacingOccurrences(of: #""availability":"missing""#,
                    with: #""availability":"available","library_content_id":"series-1""#)
                .replacingOccurrences(of: #""request":{"requestable":true}"#, with: #""request":\#(request)"#)
        }
        let cases: [(String, RequestPrimaryAction)] = [
            (#"{"requestable":false,"reason":"already_available"}"#, .openInLibrary(contentId: "series-1")),
            // A request for the missing seasons, on its way or failed.
            (#"{"requestable":false,"reason":"already_requested","status":"downloading","state":"processing"}"#,
             .status(.onTheWay)),
            (#"{"requestable":false,"reason":"already_requested","status":"completed","state":"partially_available"}"#,
             .status(.onTheWay)),
            (#"{"requestable":false,"reason":"already_requested","status":"queued","state":"failed"}"#,
             .status(.needsAttention(.failed, reason: nil))),
            // A server without `state`: availability decides, as before.
            (#"{"requestable":false,"reason":"already_requested","status":"downloading"}"#,
             .openInLibrary(contentId: "series-1")),
        ]
        for (request, expected) in cases {
            stub.reply(200, inLibrary(request))
            await model.load()
            XCTAssertEqual(model.primaryAction, expected, request)
        }
    }

    @MainActor
    func testFinishedDownloadTheTitleAnnotationMissedIsNotRequestableAgain() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        // The title reads as requestable, but the user's own request has
        // finished downloading and waits on the library.
        let downloaded = Self.record
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"processing""#)
        stub.sequence([
            .json(200, Self.detail),
            .json(200, #"{"items":[\#(downloaded)]}"#),
        ])
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.onTheWay))
        XCTAssertEqual(model.progress?.shortLabel, "Adding to library")
        XCTAssertFalse(model.canCancel)
    }

    @MainActor
    func testAFailedRequestIsTheStatusAndTheActionReadsRequestAgain() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        // The server calls the title requestable again: the user's request
        // failed, so it no longer blocks a new one.
        let failed = Self.record
            .replacingOccurrences(of: #""outcome":"active""#, with: #""outcome":"failed","state":"failed""#)
        stub.sequence([
            .json(200, Self.detail),
            .json(200, #"{"items":[\#(failed)]}"#),
        ])
        await model.load()
        XCTAssertEqual(model.primaryAction, .request)
        XCTAssertEqual(model.endedRequest?.id, "request-one")
        XCTAssertEqual(model.progress?.display, .needsAttention(.failed, reason: nil))
    }

    @MainActor
    func testUncertainCancelOnTheDetailPageIsNeverResent() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        let pendingDetail = Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#,
            with: #""request":{"requestable":false,"status":"pending","reason":"already_requested","request_id":"request-one"}"#)
        stub.sequence([
            .json(200, pendingDetail),
            .json(200, #"{"items":[\#(Self.record)]}"#),
            .json(200, pendingDetail),
            .json(200, #"{"items":[\#(Self.record)]}"#),
            .failure(URLError(.networkConnectionLost)),
            // The refresh after the uncertain cancel fails too.
            .failure(URLError(.notConnectedToInternet)),
        ])
        await model.load()
        XCTAssertTrue(model.canCancel)

        stub.hold(path: "/api/v2/requests/mine")
        let older = Task { await model.load() }
        await stub.waitUntilHeld()
        await model.cancel()
        stub.release()
        await older.value
        XCTAssertFalse(model.canCancel, "an unconfirmed cancel holds until a fresh read")
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedCancelMessage)
        await model.cancel()
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1, "held cancel is never resent")
    }

    @MainActor
    func testOlderReadCannotRestoreACancelledRequest() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        let mine = "/api/v2/requests/mine"
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: mine, 200, #"{"items":[\#(Self.record)]}"#)
        await model.load()
        XCTAssertTrue(model.canCancel)

        stub.hold(path: mine)
        let older = Task { await model.load() }
        await stub.waitUntilHeld()
        stub.sequence([.failure(URLError(.networkConnectionLost))])
        stub.reply(path: mine, 200, #"{"items":[]}"#)
        await model.cancel()
        XCTAssertNil(model.record)
        stub.release()
        await older.value

        XCTAssertNil(model.record)
        XCTAssertFalse(model.canCancel)
        XCTAssertNil(cache.ownRecord(.init(mediaType: .movie, tmdbId: 949)))
    }

    // MARK: Remove in My Requests

    private static let failedRecord = record
        .replacingOccurrences(of: #""status":"pending","outcome":"active""#, with: #""status":"approved","outcome":"failed""#)
        .replacingOccurrences(of: #""targets":[]"#, with: #""targets":[{"quality":"1080p","status":"failed"}]"#)
    private static let noContent = APIv2TestStub.Reply.response(StubURLProtocol.Response(status: 204, headers: [:], body: Data()))

    /// The list reads and removes, without the detail prefetch a list read
    /// starts.
    private static func listAndRemoveCalls(_ stub: APIv2TestStub) -> [String] {
        stub.requests.compactMap { request in
            guard !request.path.contains("/detail/") else { return nil }
            return "\(request.method) \(request.path.split(separator: "/").last ?? "")"
        }
    }

    @MainActor
    private func myRequestsModel() async throws -> MyRequestsViewModel {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        return MyRequestsViewModel(api: api)
    }

    @MainActor
    func testRemovingAFailedRequestDropsItsRowAndSaysSo() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            .json(200, #"{"items":[]}"#),
        ])
        stub.sequence(path: "/api/v2/requests/request-one", [Self.noContent])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        await model.remove(failed)

        XCTAssertTrue(model.buckets.isEmpty, "the list is read again and the row is gone")
        XCTAssertEqual(model.notice, "Request removed")
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(Self.listAndRemoveCalls(stub), ["GET mine", "DELETE request-one", "GET mine"])
    }

    /// The server answered, so the row goes even when the read after it
    /// fails; a 404 means it was already removed elsewhere.
    @MainActor
    func testAnAnsweredRemoveDropsTheRowWithoutAFreshRead() async throws {
        for answer in [Self.noContent, .json(404, Self.problem("not_found", 404, "The request was not found."))] {
            stub.reset()
            let model = try await myRequestsModel()
            stub.sequence(path: "/api/v2/requests/mine", [
                .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
                .failure(URLError(.notConnectedToInternet)),
            ])
            stub.sequence(path: "/api/v2/requests/request-one", [answer])
            await model.load()
            let failed = try XCTUnwrap(model.buckets.first?.requests.first)

            await model.remove(failed)

            XCTAssertTrue(model.buckets.isEmpty, "\(answer)")
            XCTAssertEqual(model.notice, "Request removed", "\(answer)")
            XCTAssertNil(model.actionErrorMessage, "\(answer)")
        }
    }

    /// A list read that started before the remove answers after it: its
    /// older answer must not bring the removed row back.
    @MainActor
    func testAnOlderListReadCannotBringBackARemovedRow() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            // The pull-to-refresh read, answered before the delete.
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            .json(200, #"{"items":[]}"#),
        ])
        stub.sequence(path: "/api/v2/requests/request-one", [Self.noContent])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        stub.hold(path: "/api/v2/requests/mine")
        let olderRead = Task { await model.load() }
        await stub.waitUntilHeld()
        await model.remove(failed)
        XCTAssertTrue(model.buckets.isEmpty)
        stub.release()
        await olderRead.value

        XCTAssertTrue(model.buckets.isEmpty, "the older read's answer is dropped")
    }

    /// The hub's rail too: a read that started before a removal still lists
    /// the request, and the row stays out.
    @MainActor
    func testAnOlderHubReadCannotBringBackARemovedRow() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let hub = RequestsHubViewModel(api: api)
        stub.reply(path: "/api/v2/requests/discover", 200, #"{"items":[]}"#)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[\#(Self.failedRecord)]}"#)
        await hub.load()
        let failed = try XCTUnwrap(hub.myRequests.first)

        stub.hold(path: "/api/v2/requests/mine")
        let olderRead = Task { await hub.load() }
        await stub.waitUntilHeld()
        hub.applyRemoval(failed)
        stub.release()
        let installed = await olderRead.value

        XCTAssertTrue(installed, "a removal does not overtake the hub's read")
        XCTAssertTrue(hub.myRequests.isEmpty, "the older read does not bring the row back")
        XCTAssertNil(RequestDetailCache.shared.ownRecord(.init(mediaType: failed.mediaType, tmdbId: failed.tmdbId)),
                     "nor does it cache the removed record for the title's page")

        // A late mutation answer for the removed request doesn't either.
        let late = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.record.utf8))
        XCTAssertEqual(late.id, failed.id)
        hub.applyRequestUpdate(RequestRecordUpdate(record: late))
        XCTAssertTrue(hub.myRequests.isEmpty, "a late update does not bring the row back")
    }

    /// On the tvOS hub, holds belong to the action model; a later successful
    /// hub read, not only the action's own re-read, settles them.
    @MainActor
    func testALaterHubReadSettlesAHeldHubAction() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/request-one", [.failure(URLError(.networkConnectionLost))])
        let failed = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.failedRecord.utf8))

        await model.remove(failed, refresh: { false })
        XCTAssertTrue(model.isActionUnconfirmed(failed), "the action's own read failed")

        await model.settleHolds { true }
        XCTAssertFalse(model.isActionUnconfirmed(failed))
        XCTAssertNil(model.actionErrorMessage)
    }

    /// Another mounted list (a second window) drops the row a removal
    /// elsewhere deleted, and a read it started earlier can't bring it back.
    @MainActor
    func testARemovalElsewhereDropsTheRowFromThisList() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
        ])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        stub.hold(path: "/api/v2/requests/mine")
        let olderRead = Task { await model.load() }
        await stub.waitUntilHeld()
        model.applyRemoval(failed)
        stub.release()
        await olderRead.value

        XCTAssertTrue(model.buckets.isEmpty)
    }

    /// A lost remove gives up its slot before its re-read. If a fresh read
    /// settles the hold and the user removes again meanwhile, the first
    /// remove finishing must not free the second one's slot while its DELETE
    /// is still out.
    @MainActor
    func testAFinishedActionLeavesALaterClaimOnTheSameRequestBusy() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
        ])
        stub.sequence(path: "/api/v2/requests/request-one", [.failure(URLError(.networkConnectionLost)), Self.noContent])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        let (signal, answer) = AsyncStream<Void>.makeStream()
        let firstRemove = Task {
            await model.remove(failed, refresh: {
                for await _ in signal { break }
                return false
            })
        }
        for _ in 0..<500 where !model.isActionUnconfirmed(failed) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.load()
        XCTAssertFalse(model.isActionUnconfirmed(failed), "a fresh read settles the hold")

        stub.hold(path: "/api/v2/requests/request-one")
        let secondRemove = Task { await model.remove(failed, refresh: { true }) }
        await stub.waitUntilHeld()
        XCTAssertTrue(model.isBusy(failed))

        answer.yield()
        await firstRemove.value
        XCTAssertTrue(model.isBusy(failed), "the second remove still holds its slot")

        stub.release()
        await secondRemove.value
        XCTAssertFalse(model.isBusy(failed))
    }

    /// A re-read releases only the holds it can speak for: one that became
    /// uncertain while the read was running stays held.
    @MainActor
    func testAReadReleasesOnlyHoldsOlderThanIt() async throws {
        let model = try await myRequestsModel()
        let other = Self.failedRecord
            .replacingOccurrences(of: #""id":"request-one""#, with: #""id":"request-two""#)
            .replacingOccurrences(of: #""tmdb_id":949"#, with: #""tmdb_id":500"#)
        stub.sequence(path: "/api/v2/requests/mine", [.json(200, #"{"items":[\#(Self.failedRecord),\#(other)]}"#)])
        stub.sequence(path: "/api/v2/requests/request-one", [.failure(URLError(.networkConnectionLost))])
        stub.sequence(path: "/api/v2/requests/request-two", [.failure(URLError(.networkConnectionLost))])
        await model.load()
        let rows = try XCTUnwrap(model.buckets.first?.requests)
        let first = try XCTUnwrap(rows.first { $0.id == "request-one" })
        let second = try XCTUnwrap(rows.first { $0.id == "request-two" })

        let (signal, answer) = AsyncStream<Void>.makeStream()
        let firstRemove = Task {
            await model.remove(first, refresh: {
                for await _ in signal { break }
                return true
            })
        }
        for _ in 0..<500 where !model.isActionUnconfirmed(first) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isActionUnconfirmed(first))
        // The second remove is lost too, and its own read fails.
        await model.remove(second, refresh: { false })
        XCTAssertTrue(model.isActionUnconfirmed(second))

        answer.yield()
        await firstRemove.value

        XCTAssertFalse(model.isActionUnconfirmed(first), "the read settles the hold it started after")
        XCTAssertTrue(model.isActionUnconfirmed(second), "it says nothing about a later hold")
        XCTAssertEqual(stub.requests.filter { $0.method == "DELETE" }.count, 2)
    }

    /// An admin retried the request after the list loaded: the server refuses
    /// the remove, and the list shows the request on its way again.
    @MainActor
    func testARefusedRemoveReReadsTheListAndSaysWhatHappened() async throws {
        let model = try await myRequestsModel()
        let retried = Self.record.replacingOccurrences(of: #""status":"pending""#, with: #""status":"approved""#)
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            .json(200, #"{"items":[\#(retried)]}"#),
        ])
        stub.sequence(path: "/api/v2/requests/request-one", [
            .json(409, Self.problem("conflict", 409, "The request is not in a state that allows this action.")),
        ])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        await model.remove(failed)

        let row = try XCTUnwrap(model.buckets.first?.requests.first)
        XCTAssertEqual(row.outcome, .active)
        XCTAssertFalse(row.isRemovable)
        XCTAssertEqual(model.actionErrorMessage, "This request changed since the list loaded, so it wasn't removed.")
        XCTAssertNil(model.notice)
    }

    /// Remove is `non_retryable`: a lost answer holds the row's action until
    /// a fresh list read shows what the server did, and is never resent.
    @MainActor
    func testAnUncertainRemoveHoldsUntilAFreshReadAndIsNeverResent() async throws {
        let model = try await myRequestsModel()
        stub.sequence(path: "/api/v2/requests/mine", [
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
            // The read after the lost answer fails too.
            .failure(URLError(.notConnectedToInternet)),
            .json(200, #"{"items":[\#(Self.failedRecord)]}"#),
        ])
        stub.sequence(path: "/api/v2/requests/request-one", [.failure(URLError(.networkConnectionLost))])
        await model.load()
        let failed = try XCTUnwrap(model.buckets.first?.requests.first)

        await model.remove(failed)
        XCTAssertTrue(model.isActionUnconfirmed(failed))
        XCTAssertEqual(model.actionErrorMessage, "We couldn't confirm the removal. Reopen My Requests to check it.")
        await model.remove(failed)
        XCTAssertEqual(stub.requests.filter { $0.method == "DELETE" }.count, 1, "a held remove is never resent")

        await model.load()
        XCTAssertFalse(model.isActionUnconfirmed(failed), "the fresh read settles it")
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testProfileChangeDuringOwnRecordReadKeepsAnUnconfirmedCreateHeld() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        // The shared store would carry the capabilities of a signed-in simulator.
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        let mine = "/api/v2/requests/mine"
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: mine, 200, #"{"items":[],"page":{"has_more":false}}"#)
        await model.load()

        stub.sequence([.failure(URLError(.networkConnectionLost))])
        stub.hold(path: mine)
        let submit = Task { await model.submitRequest() }
        await stub.waitUntilHeld()
        await tokens.setProfileId("profile-two")
        stub.release()
        await submit.value

        XCTAssertTrue(model.isSubmissionUnconfirmed)
        XCTAssertFalse(model.primaryAction.isInteractive)
    }

    @MainActor
    func testCreateInterruptedByAnOwnerChangeHoldsWithoutReReading() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        stub.reply(200, Self.detail)
        await model.load()
        XCTAssertEqual(model.primaryAction, .request)

        stub.reply(201, Self.record)
        stub.hold()
        let submit = Task { await model.submitRequest() }
        await stub.waitUntilHeld()
        await tokens.setProfileToken("replacement")
        stub.release()
        await submit.value

        XCTAssertEqual(model.primaryAction, .status(.unavailable(reason: RequestErrorCopy.unconfirmedToken)))
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedSubmitMessage)
        // The title read, then the user's own requests; nothing after the POST.
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET", "POST"], "no re-read under the replaced owner")
        await model.submitRequest()
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1, "held create is never resent")
    }

    // MARK: Which request speaks for a title

    private static func record(_ id: String, outcome: String, createdAt: String, status: String = "pending") -> String {
        Self.record
            .replacingOccurrences(of: #""id":"request-one""#, with: #""id":"\#(id)""#)
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"\#(status)""#)
            .replacingOccurrences(of: #""outcome":"active""#, with: #""outcome":"\#(outcome)""#)
            .replacingOccurrences(of: #""created_at":"2026-01-02T03:04:05.000Z""#, with: #""created_at":"\#(createdAt)""#)
    }

    @MainActor
    func testCancellingANewerRequestDoesNotBringBackAnOlderDecline() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: cache, features: RequestsFeatureStore(api: api))
        // Declined, requested again, then that second request cancelled.
        let declined = Self.record("declined", outcome: "declined", createdAt: "2026-01-02T03:04:05.000Z")
        let cancelled = Self.record("cancelled", outcome: "cancelled", createdAt: "2026-02-02T03:04:05.000Z")
        stub.sequence([
            .json(200, Self.detail),
            .json(200, #"{"items":[\#(declined),\#(cancelled)]}"#),
        ])
        await model.load()
        XCTAssertNil(model.record)
        XCTAssertNil(model.endedRequest)
        XCTAssertEqual(model.primaryAction, .request)
        XCTAssertNil(cache.ownRecord(.init(mediaType: .movie, tmdbId: 949)), "the next first frame agrees")
    }

    @MainActor
    func testAnOldFailureDoesNotOverrideATitleNowInTheLibrary() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: RequestsFeatureStore(api: api))
        let inLibrary = Self.detail
            .replacingOccurrences(of: #""availability":"missing""#,
                with: #""availability":"available","library_content_id":"movie-1""#)
            .replacingOccurrences(of: #""request":{"requestable":true}"#,
                with: #""request":{"requestable":false,"reason":"already_available"}"#)
        let failed = Self.record("failed", outcome: "failed", createdAt: "2026-01-02T03:04:05.000Z")
        stub.sequence([
            .json(200, inLibrary),
            .json(200, #"{"items":[\#(failed)]}"#),
        ])
        await model.load()
        XCTAssertEqual(model.primaryAction, .openInLibrary(contentId: "movie-1"))
        XCTAssertNil(model.endedRequest)
        XCTAssertEqual(model.progress?.display, .inLibrary)
    }

    // MARK: No request administration

    /// Request administration stays in the web admin: probing the feature
    /// and opening a title someone else requested read only the viewer's
    /// own request surface, never `/api/v2/admin/requests`.
    @MainActor
    func testRequestsNeverReachTheAdminModerationAPI() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        stub.reply(path: "/api/v2/requests/status", 200,
            #"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true}"#)
        let store = RequestsFeatureStore(api: api)
        await store.refresh()
        XCTAssertTrue(store.isEnabled)

        let requestedBySomeoneElse = Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#,
            with: #""request":{"requestable":false,"status":"pending","reason":"already_requested"}"#)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, requestedBySomeoneElse)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: store)
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.pending))
        XCTAssertFalse(model.canCancel, "someone else's request offers no action")

        XCTAssertEqual(stub.requestedPaths,
            ["/api/v2/requests/status", "/api/v2/requests/detail/movie/949", "/api/v2/requests/mine"])
    }

    // MARK: Follow

    private static let followedState = #"{"status":"pending","state":"pending","requestable":false,"reason":"already_requested","request_id":"request-two","following":true,"requested_by_viewer":false}"#
    private static let statusWithFollow = #"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true,"follow_supported":true}"#
    private static let statusWithoutFollow = #"{"requests_enabled":true,"rating_restrictions_enforced":false,"revision":"r","state":"available","allowed":true}"#

    /// Heat, already requested by another profile on the server.
    private static func requestedByOther(following: Bool = false, byViewer: Bool = false) -> String {
        Self.detail.replacingOccurrences(of: #""request":{"requestable":true}"#,
            with: #""request":{"requestable":false,"status":"pending","state":"pending","reason":"already_requested","request_id":"request-two","following":\#(following),"requested_by_viewer":\#(byViewer)}"#)
    }

    func testStatusDecodesFollowSupport() async throws {
        let (api, _) = try await client()
        stub.reply(200, Self.statusWithFollow)
        let supported = try await api.requestsStatus()
        XCTAssertEqual(supported.followSupported, true)
        stub.reply(200, Self.statusWithoutFollow)
        let older = try await api.requestsStatus()
        XCTAssertNil(older.followSupported, "an older server without the field reads as unsupported")
    }

    func testFollowPutsTheTitleAndDecodesItsState() async throws {
        let (api, _) = try await client()
        stub.reply(200, Self.followedState)
        let state = try await api.followRequestMedia(mediaType: .series, tmdbId: 1396)
        XCTAssertEqual(state.following, true)
        XCTAssertEqual(state.requestedByViewer, false)
        XCTAssertEqual(state.reason, "already_requested")
        XCTAssertEqual(state.requestId, "request-two")
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "PUT")
        XCTAssertEqual(request.path, "/api/v2/requests/follows/series/1396")
        XCTAssertEqual(request.header("X-Profile-Id"), "profile-one")
    }

    func testUnfollowDeletesTheTitleAndRequiresNoContent() async throws {
        let (api, _) = try await client()
        stub.reply(.response(StubURLProtocol.Response(status: 204, headers: [:], body: Data())))
        try await api.unfollowRequestMedia(mediaType: .movie, tmdbId: 949)
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/v2/requests/follows/movie/949")

        stub.reply(200, "{}")
        do {
            try await api.unfollowRequestMedia(mediaType: .movie, tmdbId: 949)
            XCTFail("only 204 is success")
        } catch APIv2Error.httpStatus(let status) {
            XCTAssertEqual(status, 200)
        }
    }

    func testFollowRefusesAnUnrequestableTypeBeforeSending() async throws {
        let (api, _) = try await client()
        do {
            _ = try await api.followRequestMedia(mediaType: .all, tmdbId: 949)
            XCTFail("expected a refusal")
        } catch let error as APIv2RequestsError {
            XCTAssertEqual(error, .unsupportedMediaType)
        }
        XCTAssertTrue(stub.requests.isEmpty)
    }

    @MainActor
    private func followModel(status: String = RequestsV2Tests.statusWithFollow,
                             detail: String = RequestsV2Tests.requestedByOther(),
                             cache: RequestDetailCache? = nil,
                             mine: String = #"{"items":[],"page":{"has_more":false}}"#,
                             submissionHold: Duration = .seconds(60))
        async throws -> (RequestDetailViewModel, RequestsFeatureStore) {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        stub.reply(path: "/api/v2/requests/status", 200, status)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, detail)
        stub.reply(path: "/api/v2/requests/mine", 200, mine)
        let features = RequestsFeatureStore(api: api)
        await features.refresh()
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
            cache: cache ?? RequestDetailCache(), features: features, submissionHold: submissionHold)
        await model.load()
        stub.reset()
        return (model, features)
    }

    @MainActor
    func testFollowAndUnfollowFlipTheSameAction() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        XCTAssertTrue(model.canFollow)
        XCTAssertFalse(model.isFollowing)

        stub.reply(200, Self.followedState)
        await model.toggleFollow()
        XCTAssertTrue(model.isFollowing)
        XCTAssertTrue(model.canFollow, "the action stays on screen; only its label flips")
        XCTAssertEqual(model.followNotice, RequestDetailViewModel.followedNotice)
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.following, true, "cards hear about it")

        stub.reply(.response(StubURLProtocol.Response(status: 204, headers: [:], body: Data())))
        await model.toggleFollow()
        XCTAssertFalse(model.isFollowing)
        XCTAssertTrue(model.canFollow)
        XCTAssertEqual(model.followNotice, RequestDetailViewModel.unfollowedNotice)
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.following, false)

        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "DELETE"])
        XCTAssertEqual(Set(stub.requestedPaths), ["/api/v2/requests/follows/movie/949"])
    }

    @MainActor
    func testUnfollowClearsOtherRequestsForTheTitleWithoutReplacingTheirState() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        let (sender, _) = try await followModel(detail: Self.requestedByOther(following: true))
        let newer = Self.requestedByOther(following: true)
            .replacingOccurrences(of: "request-two", with: "request-three")
            .replacingOccurrences(of: #""state":"pending""#, with: #""state":"processing""#)
        let (receiver, _) = try await followModel(detail: newer)
        let (own, _) = try await followModel(detail: Self.requestedByOther(following: true, byViewer: true))
        let ownState = own.detail?.request
        var expected = try XCTUnwrap(receiver.detail?.request)
        expected.following = false

        stub.reply(Self.noContent)
        await sender.toggleFollow()
        let update = try XCTUnwrap(RequestsEventBus.shared.lastTitleState)
        receiver.applyTitleStateUpdate(update)
        own.applyTitleStateUpdate(update)

        XCTAssertEqual(receiver.detail?.request, expected)
        XCTAssertEqual(own.detail?.request, ownState)
    }

    @MainActor
    func testFollowIsOfferedOnlyForSomeoneElsesRequestOnAServerThatSupportsIt() async throws {
        let (own, _) = try await followModel(detail: Self.requestedByOther(following: true, byViewer: true))
        XCTAssertFalse(own.canFollow, "the viewer's own request already notifies them")

        let (unsupported, _) = try await followModel(status: Self.statusWithoutFollow)
        XCTAssertFalse(unsupported.canFollow)

        let (requestable, _) = try await followModel(detail: Self.detail)
        XCTAssertFalse(requestable.canFollow, "a title nobody requested is requested, not followed")
    }

    @MainActor
    func testAnotherProfileOnTheSameAccountCanFollow() async throws {
        // `/mine` lists the whole account, so it returns the request another
        // profile made; the server says this profile didn't make it.
        let (model, _) = try await followModel(mine: #"{"items":[\#(Self.record)],"page":{"has_more":false}}"#)
        XCTAssertNotNil(model.displayedRecord)
        XCTAssertTrue(model.canFollow)
    }

    @MainActor
    func testAFailedFollowKeepsTheStateAndShowsTheError() async throws {
        let (model, features) = try await followModel()
        // Following is switched off server-side between the page load and the tap.
        stub.reply(path: "/api/v2/requests/follows/movie/949", 409,
            Self.problem("capability_disabled", 409, "The requests capability is disabled by an administrator."))
        stub.reply(path: "/api/v2/requests/status", 200,
            #"{"requests_enabled":false,"rating_restrictions_enforced":false,"revision":"r","state":"disabled","allowed":true}"#)
        await model.toggleFollow()

        XCTAssertFalse(model.isFollowing)
        XCTAssertNil(model.followNotice)
        XCTAssertEqual(model.actionErrorMessage, "Requests are turned off")
        XCTAssertFalse(features.isEnabled, "a capability problem refreshes the feature gate")
        XCTAssertFalse(model.canFollow, "and the action goes with it")
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET"])
    }

    @MainActor
    func testAFollowToggleReachesCardsAndTheNextFirstFrame() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let card = try decoder.decode(RequestMediaResult.self, from: Data(Self.result.utf8))
        let other = try decoder.decode(RequestMediaResult.self,
            from: Data(Self.result.replacingOccurrences(of: #""tmdb_id":949"#, with: #""tmdb_id":500"#).utf8))
        let followed = try decoder.decode(RequestState.self, from: Data(Self.followedState.utf8))
        let update = RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: followed)

        var cards = [card, other]
        cards.applyTitleState(update)
        XCTAssertEqual(cards[0].request.following, true)
        XCTAssertNil(cards[1].request.following, "other titles keep their state")

        let cache = RequestDetailCache()
        cache.seed(card)
        cache.applyTitleState(update)
        XCTAssertEqual(cache.firstFrameDetail(.init(mediaType: .movie, tmdbId: 949))?.request.following, true)
    }

    func testFollowAndUnfollowRefreshTheSessionAndReplayAfterA401() {
        for method in ["PUT", "DELETE"] {
            XCTAssertTrue(HTTPClient.shouldAttemptRefresh(path: "/api/v2/requests/follows/movie/949", method: method),
                "\(method) is naturally idempotent")
        }
    }

    func testRepeatedTitleStatePublicationsAreDistinct() throws {
        let followed = try HTTPClient.makeJSONDecoder().decode(RequestState.self, from: Data(Self.followedState.utf8))
        XCTAssertNotEqual(RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: followed),
            RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: followed),
            "observers must hear a toggle that repeats the previous state")
    }

    @MainActor
    func testFollowIsOfferedOnlyWhileTheRequestIsPendingOrOnTheWay() async throws {
        func detail(state: String) -> String {
            Self.requestedByOther().replacingOccurrences(of: #""state":"pending""#, with: #""state":"\#(state)""#)
        }
        let (processing, _) = try await followModel(detail: detail(state: "processing"))
        XCTAssertTrue(processing.canFollow)
        for ended in ["declined", "failed", "cancelled", "available"] {
            let (model, _) = try await followModel(detail: detail(state: ended))
            XCTAssertFalse(model.canFollow, "\(ended) has nothing on its way to follow")
        }
    }

    @MainActor
    func testExternalConfirmationDuringRecoverySuppressesTheFollowError() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        stub.fail(.networkConnectionLost)
        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 503, "")
        var state = try XCTUnwrap(model.detail?.request)
        state.following = true
        stub.hold(path: path)
        let follow = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: state, followingOnly: true))
        stub.release()
        await follow.value

        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testMatchingFollowUpdateClearsAnErrorAfterRecoveryDisagreed() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        stub.fail(.timedOut)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther())
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.toggleFollow()
        XCTAssertNotNil(model.actionErrorMessage)
        model.applyTitleStateUpdate(.unfollowed(mediaType: .movie, tmdbId: 949))
        XCTAssertNotNil(model.actionErrorMessage)
        var state = try XCTUnwrap(model.detail?.request)
        state.following = true
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: state))
        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testEarlierFollowThatFinishesLaterRefreshesDetail() async throws {
        try await checkOverlappingFollow(duringRecovery: false)
        try await checkOverlappingFollow(duringRecovery: true)
        try await checkOverlappingFollow(duringRecovery: false, followingOnly: true)
    }

    @MainActor
    private func checkOverlappingFollow(duringRecovery: Bool, followingOnly: Bool = false) async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        let startedAt = ContinuousClock.now
        stub.fail(.networkConnectionLost)
        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 200, Self.requestedByOther())
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        var state = try XCTUnwrap(model.detail?.request)
        state.following = true
        if duringRecovery { stub.hold(path: "/api/v2/requests/mine") }
        let toggle = Task { await model.toggleFollow() }
        if duringRecovery {
            await stub.waitUntilHeld()
        } else {
            await toggle.value
        }
        XCTAssertFalse(model.isFollowing)

        // The other page started first, but the server accepted its PUT last.
        stub.reply(path: path, 200, Self.requestedByOther(following: true))
        model.applyTitleStateUpdate(.init(
            mediaType: .movie, tmdbId: 949, request: state, followingOnly: followingOnly, startedAt: startedAt
        ))
        await expectEventually("fresh follow state") { await model.isFollowing }
        if duringRecovery {
            stub.release()
            await toggle.value
        }
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(stub.requestedPaths.filter { $0 == path }.count, 2)
    }

    @MainActor
    func testLateFollowReceiptHoldsWritesWhenItsRecheckFails() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        let started = ContinuousClock.now
        var receipt = try XCTUnwrap(model.detail?.request)
        receipt.following = true
        stub.sequence([.failure(URLError(.timedOut)), .json(200, Self.requestedByOther()), .json(200, #"{"items":[]}"#)])
        await model.toggleFollow()
        XCTAssertFalse(model.needsFollowRetry)
        stub.reset()
        stub.reply(422, Self.problem("validation_failed", 422, "Invalid request"))
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: receipt, startedAt: started))
        XCTAssertTrue(model.needsFollowRetry)
        let expected = RequestErrorCopy.message(forToken: "validation_failed")
        await expectEventually("late receipt recheck failed") { await model.actionErrorMessage == expected }
        await model.toggleFollow()
        XCTAssertTrue(model.needsFollowRetry)
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET", "GET", "GET"])
    }

    @MainActor
    func testFollowConfirmationCannotClearAnUnconfirmedCancel() async throws {
        defer { RequestsEventBus.shared.reset() }
        let mine = #"{"items":[\#(Self.record)]}"#
        let (model, _) = try await followModel(mine: mine)
        var receipt = try XCTUnwrap(model.detail?.request)
        receipt.following = true
        stub.fail(.networkConnectionLost)
        await model.toggleFollow()
        XCTAssertTrue(model.needsFollowRetry)
        await model.cancel()
        XCTAssertTrue(model.isCancelUnconfirmed)
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: receipt))
        XCTAssertEqual(model.actionErrorMessage, RequestErrorCopy.unconfirmedCancelMessage)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.load()
        XCTAssertFalse(model.isCancelUnconfirmed)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testRejectedFollowRechecksAQueuedConfirmation() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        for duringSend in [true, false] {
            let (model, _) = try await followModel()
            let state = try HTTPClient.makeJSONDecoder().decode(RequestState.self, from: Data(Self.followedState.utf8))
            let earlier = RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: state)
            bus.publishTitleState(earlier)
            let path = "/api/v2/requests/follows/movie/949"
            stub.reply(path: path, 503, "")
            stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
            stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
            stub.hold(path: path)
            let sending = Task { await model.toggleFollow() }
            await stub.waitUntilHeld()
            if duringSend { model.applyTitleStateUpdate(earlier) }
            stub.release()
            await sending.value
            if !duringSend { model.applyTitleStateUpdate(earlier) }
            XCTAssertTrue(model.isFollowing)
            XCTAssertNil(model.actionErrorMessage)
            XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET"])
        }
    }

    @MainActor
    func testQueuedUnfollowCannotReleaseAnUncertainFollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let (model, _) = try await followModel()
        bus.publishTitleState(.unfollowed(mediaType: .movie, tmdbId: 949))
        let queued = try XCTUnwrap(bus.lastTitleState)

        stub.fail(.networkConnectionLost)
        await model.toggleFollow()
        // SwiftUI delivers the earlier publication after the recovery read failed.
        model.applyTitleStateUpdate(queued)
        XCTAssertNotNil(model.actionErrorMessage)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET", "GET", "GET"])
    }

    @MainActor
    func testOlderRecoveryReadCannotReleaseAnotherPagesUncertainFollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let (other, _) = try await followModel(detail: Self.requestedByOther(following: true))
        let (model, _) = try await followModel()
        stub.fail(.networkConnectionLost)
        stub.sequence([.failure(URLError(.networkConnectionLost)), .json(200, Self.requestedByOther())])
        stub.hold(path: "/api/v2/requests/detail/movie/949")
        let older = Task { await other.toggleFollow() }
        await stub.waitUntilHeld()
        await model.toggleFollow()
        stub.release()
        await older.value

        let confirmation = try XCTUnwrap(bus.lastTitleState)
        model.applyTitleStateUpdate(confirmation)
        XCTAssertNotNil(model.actionErrorMessage)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.last?.method, "GET")
        XCTAssertEqual(stub.requests.filter { $0.method == "PUT" }.count, 1)
    }

    @MainActor
    func testExternalConfirmationReleasesAnUncertainFollowForReversal() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        stub.fail(.networkConnectionLost)
        await model.toggleFollow()
        var state = try XCTUnwrap(model.detail?.request)
        state.following = true
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: state, followingOnly: true))
        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
        stub.reply(path: "/api/v2/requests/follows/movie/949", 204, "")
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.last?.method, "DELETE")
        XCTAssertFalse(model.isFollowing)
    }

    @MainActor
    func testRetryAfterUncertainFollowReadsUntilTheServerAnswers() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        let processing = Self.requestedByOther()
            .replacingOccurrences(of: #""state":"pending""#, with: #""state":"processing""#)
        let (matching, _) = try await followModel(detail: processing)
        let (replacement, _) = try await followModel(
            detail: processing.replacingOccurrences(of: "request-two", with: "request-three"))
        var expected = try XCTUnwrap(matching.detail?.request)
        expected.following = true
        let newer = try XCTUnwrap(replacement.detail?.request)
        let (model, _) = try await followModel()
        stub.fail(.networkConnectionLost)
        await model.toggleFollow()
        await model.toggleFollow()
        XCTAssertTrue(model.needsFollowRetry)
        XCTAssertNotNil(model.actionErrorMessage)
        XCTAssertFalse(model.isFollowing)

        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET", "GET", "GET", "GET", "GET"])
        XCTAssertFalse(model.needsFollowRetry)
        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
        let confirmation = try XCTUnwrap(RequestsEventBus.shared.lastTitleState)
        matching.applyTitleStateUpdate(confirmation)
        replacement.applyTitleStateUpdate(confirmation)
        XCTAssertEqual(matching.detail?.request, expected)
        XCTAssertEqual(replacement.detail?.request, newer)

        stub.reply(path: "/api/v2/requests/follows/movie/949", 204, "")
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.last?.method, "DELETE")
        XCTAssertFalse(model.isFollowing)
    }

    @MainActor
    func testFollowReadCannotSuppressAnAcceptedUnfollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let (model, _) = try await followModel(detail: Self.requestedByOther(following: true), cache: cache)
        let path = "/api/v2/requests/follows/movie/949"
        stub.reply(path: path, 204, "")
        stub.hold(path: path)
        let unfollow = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        let observation = RequestTitleStateUpdate(
            mediaType: .movie, tmdbId: 949, request: model.detail?.request, followingOnly: true
        )
        bus.publishTitleState(observation)
        model.applyTitleStateUpdate(observation)
        stub.fail(.timedOut)
        stub.release()
        await unfollow.value
        XCTAssertFalse(model.isFollowing)
        XCTAssertEqual(cache.requestState(mediaType: .movie, tmdbId: 949)?.following, false)
        XCTAssertEqual(bus.lastTitleState?.following, false)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testDelayedFollowResponseDoesNotUndoANewerUnfollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        for coalesced in [false, true] {
            bus.reset()
            let cache = RequestDetailCache.shared
            let (model, _) = try await followModel(cache: cache)
            let path = "/api/v2/requests/follows/movie/949"
            stub.reply(path: path, 200, Self.followedState)
            stub.hold(path: path)
            let follow = Task { await model.toggleFollow() }
            await stub.waitUntilHeld()

            // The server accepted the follow, then another page reversed it.
            let reversal = RequestTitleStateUpdate.unfollowed(mediaType: .movie, tmdbId: 949)
            bus.publishTitleState(reversal)
            let latest = coalesced ? RequestTitleStateUpdate.unfollowed(mediaType: .series, tmdbId: 949) : reversal
            if coalesced { bus.publishTitleState(latest) }
            XCTAssertEqual(bus.lastTitleState, latest)
            model.applyTitleStateUpdate(latest)
            stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther())
            stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
            stub.release()
            await follow.value

            XCTAssertFalse(model.isFollowing)
            XCTAssertNil(model.followNotice)
            XCTAssertEqual(cache.requestState(mediaType: .movie, tmdbId: 949)?.following, false)
            XCTAssertEqual(bus.lastTitleState, latest)
            XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET"])
        }
    }

    @MainActor
    func testRetryCannotPublishAnOlderFollowAfterACoalescedUnfollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let (model, _) = try await followModel(cache: cache)
        stub.fail(.networkConnectionLost)
        await model.toggleFollow()

        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        stub.hold(path: path)
        let retry = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        // SwiftUI delivers only the second title to the waiting page.
        bus.publishTitleState(.unfollowed(mediaType: .movie, tmdbId: 949))
        let unrelated = RequestTitleStateUpdate.unfollowed(mediaType: .series, tmdbId: 949)
        bus.publishTitleState(unrelated)
        model.applyTitleStateUpdate(unrelated)
        stub.reply(path: path, 200, Self.requestedByOther())
        stub.release()
        await retry.value

        XCTAssertFalse(model.isFollowing)
        XCTAssertNil(model.followNotice)
        XCTAssertEqual(cache.requestState(mediaType: .movie, tmdbId: 949)?.following, false)
        XCTAssertEqual(bus.lastTitleState, unrelated)
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET", "GET", "GET", "GET"])
    }

    @MainActor
    func testUnfollowDuringReadOnlyRetryWinsWhileOwnRecordsLoad() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        try await checkUnfollowDuringRecovery(retryOnTap: false)
        try await checkUnfollowDuringRecovery(retryOnTap: true)
    }

    @MainActor
    private func checkUnfollowDuringRecovery(retryOnTap: Bool) async throws {
        let (model, _) = try await followModel()
        stub.fail(.networkConnectionLost)
        if retryOnTap { await model.toggleFollow() }

        let mine = "/api/v2/requests/mine"
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: mine, 200, #"{"items":[]}"#)
        stub.hold(path: mine)
        let retry = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        XCTAssertTrue(model.isFollowing)
        model.applyTitleStateUpdate(.unfollowed(mediaType: .movie, tmdbId: 949))
        stub.release()
        await retry.value

        XCTAssertFalse(model.isFollowing)
        XCTAssertNil(model.followNotice)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testAnUncertainFollowHoldsUntilAReReadShowsTheResult() async throws {
        addTeardownBlock { @MainActor in RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        stub.sequence([
            .failure(URLError(.networkConnectionLost)),
            .json(200, Self.requestedByOther(following: true)),
            .json(200, #"{"items":[],"page":{"has_more":false}}"#),
        ])
        await model.toggleFollow()

        XCTAssertTrue(model.isFollowing, "the re-read shows the follow landed")
        XCTAssertFalse(model.isTogglingFollow)
        XCTAssertNil(model.actionErrorMessage, "a follow that landed is not reported as failed")
        XCTAssertEqual(model.followNotice, RequestDetailViewModel.followedNotice)
        XCTAssertEqual(RequestsEventBus.shared.lastTitleState?.following, true, "cards hear about it")
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET"])

        // Lost again, and this time the re-read shows it did not land.
        stub.reset()
        stub.sequence([
            .failure(URLError(.networkConnectionLost)),
            .json(200, Self.requestedByOther(following: true)),
            .json(200, #"{"items":[],"page":{"has_more":false}}"#),
        ])
        await model.toggleFollow()

        XCTAssertTrue(model.isFollowing)
        XCTAssertNotNil(model.actionErrorMessage)
        XCTAssertNil(model.followNotice)
    }

    @MainActor
    func testRefreshWithoutAnOpenDetailWithholdsCachedFollowActions() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let (_, features) = try await followModel(detail: Self.requestedByOther(following: true), cache: cache,
            mine: #"{"items":[\#(Self.record)],"page":{"has_more":false}}"#)
        let title = cache.firstFrameDetail(key)?.title
        bus.requestTitleRefresh(key)
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache, features: features)
        XCTAssertEqual(reopened.detail?.title, title)
        XCTAssertNil(reopened.progress)
        XCTAssertFalse(reopened.canCancel)
        XCTAssertFalse(reopened.canFollow)
        XCTAssertFalse(reopened.isFollowing)
        XCTAssertNil(cache.requestState(mediaType: .movie, tmdbId: 949)?.requestId)
    }

    @MainActor
    func testInvalidatedPartialSeriesCanRetryBeforeOpeningLibrary() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        let series = Self.requestedByOther()
            .replacingOccurrences(of: "movie", with: "series")
            .replacingOccurrences(of: #""availability":"missing""#,
                with: #""availability":"available","library_content_id":"series-1""#)
        cache.store(try HTTPClient.makeJSONDecoder().decode(RequestMediaDetail.self, from: Data(series.utf8)))
        cache.invalidateRequestState(.init(mediaType: .series, tmdbId: 949))
        let model = RequestDetailViewModel(mediaType: .series, tmdbId: 949, api: api, cache: cache)
        stub.fail(.timedOut)
        await model.load()
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertNotNil(model.actionErrorMessage)
    }

    @MainActor
    func testReopeningAnInvalidatedTitleCanRetry() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        cache.storeOwnRecord(try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(Self.record.utf8)))
        cache.invalidateRequestState(.init(mediaType: .movie, tmdbId: 949))
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        stub.fail(.timedOut)
        await model.load()
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertNotNil(model.actionErrorMessage)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.load()
        XCTAssertEqual(model.primaryAction, .request)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testTitleRefreshWithholdsAnOldRecordOnReopen() throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let key = RequestDetailCache.Key(mediaType: .series, tmdbId: 949)
        let json = Self.record.replacingOccurrences(of: "movie", with: "series")
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(json.utf8))
        cache.storeOwnRecord(record)
        let original = try XCTUnwrap(cache.firstFrameDetail(key))
        XCTAssertEqual(original.request.requestId, record.id)

        bus.requestTitleRefresh(key)
        let reopened = RequestDetailViewModel(mediaType: .series, tmdbId: 949, cache: cache)
        XCTAssertEqual(reopened.detail?.title, record.title)
        XCTAssertNil(reopened.detail?.request.requestId)
        XCTAssertNotEqual(reopened.primaryAction, .status(.pending))
        XCTAssertNil(reopened.progress)
        XCTAssertFalse(reopened.canCancel)

        cache.store(original)
        XCTAssertFalse(RequestDetailViewModel(mediaType: .series, tmdbId: 949, cache: cache).canCancel)
        cache.storeOwnRecords([record], startedAt: .now)
        let refreshed = RequestDetailViewModel(mediaType: .series, tmdbId: 949, cache: cache)
        XCTAssertEqual(refreshed.primaryAction, .status(.pending))
        XCTAssertTrue(refreshed.canCancel)
    }

    @MainActor
    func testUnfollowBeforeFirstRecommendationSeedPreservesRequestDetails() throws {
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .series, tmdbId: 949)
        let decoder = HTTPClient.makeJSONDecoder()
        let json = Self.requestedByOther(following: true).replacingOccurrences(of: "movie", with: "series")
        let card = try decoder.decode(RequestMediaResult.self, from: Data(json.utf8))
        cache.applyTitleState(.unfollowed(mediaType: .series, tmdbId: 949))
        cache.seed(card)
        let request = try XCTUnwrap(cache.firstFrameDetail(key)?.request)
        XCTAssertEqual(request.following, false)
        XCTAssertEqual(request.requestId, "request-two")
        XCTAssertEqual(request.status, .pending)
        cache.store(try decoder.decode(RequestMediaDetail.self, from: Data(json.utf8)))
        XCTAssertEqual(cache.firstFrameDetail(key)?.request.following, true)
    }

    @MainActor
    func testTitleRefreshSurvivesAFollowBeforeTheFirstCardSeed() throws {
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let decoder = HTTPClient.makeJSONDecoder()
        let followed = try decoder.decode(RequestState.self, from: Data(Self.followedState.utf8))
        let receipt = RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: followed)
        cache.invalidateRequestState(key)
        cache.applyTitleState(receipt)

        var older = try decoder.decode(RequestMediaResult.self, from: Data(Self.result.utf8))
        older.request = followed
        older.request.following = false
        cache.seed(older)
        XCTAssertEqual(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).primaryAction, .retry)

        cache.applyTitleState(receipt)
        cache.seed(older)
        XCTAssertTrue(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).isFollowing)
        cache.applyTitleState(.unfollowed(mediaType: .movie, tmdbId: 949))
        older.request.following = true
        cache.seed(older)
        XCTAssertFalse(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).isFollowing)
    }

    @MainActor
    func testTitleRefreshSurvivesOlderPrefetchAndCardTap() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let decoder = HTTPClient.makeJSONDecoder()
        let records = try ["949", "500"].map { id in
            try decoder.decode(MediaRequest.self, from: Data(Self.record.replacingOccurrences(of: "949", with: id).utf8))
        }
        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/detail/movie/500", 200, Self.detail.replacingOccurrences(of: "949", with: "500"))
        stub.hold(path: path)
        cache.prefetch(records, api: api)
        await stub.waitUntilHeld()
        bus.requestTitleRefresh(key)
        stub.release()
        try await waitUntil("the next queued title to finish") {
            await cache.firstFrameDetail(.init(mediaType: .movie, tmdbId: 500)) != nil
        }
        XCTAssertNil(cache.requestState(mediaType: .movie, tmdbId: 949)?.following)
        var card = try decoder.decode(RequestMediaResult.self, from: Data(Self.result.utf8))
        card.request = try decoder.decode(RequestState.self, from: Data(Self.followedState.utf8))
        cache.seed(card)
        XCTAssertEqual(cache.firstFrameDetail(key)?.title, card.title)
        XCTAssertNil(cache.firstFrameDetail(key)?.request.following)
        XCTAssertNil(cache.firstFrameDetail(key)?.request.requestedByViewer)
    }

    @MainActor
    func testSupersededFollowRefreshesPeersEvenWhenRecoveryFails() async throws {
        let bus = RequestsEventBus.shared
        bus.reset()
        defer { bus.reset() }
        let cache = RequestDetailCache.shared
        let (model, _) = try await followModel(cache: cache)
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        var refreshes: [RequestDetailCache.Key] = []
        let listener = bus.titleRefresh.sink { title in
            refreshes.append(title)
            model.refreshTitle(title)
        }
        defer { listener.cancel() }
        let path = "/api/v2/requests/follows/movie/949"
        stub.reply(path: path, 200, Self.followedState)
        stub.hold(path: path)
        let toggle = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        bus.publishTitleState(.unfollowed(mediaType: .movie, tmdbId: 949))
        stub.fail(.timedOut)
        stub.release()
        await toggle.value

        XCTAssertEqual(refreshes, [key])
        XCTAssertTrue(cache.needsRefresh(key))
        XCTAssertTrue(model.needsFollowRetry)
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET"])
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        await reopened.load()
        XCTAssertEqual(reopened.primaryAction, .retry)
    }

    @MainActor
    func testSupersededUnfollowShowsAFailedStatusCheck() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let (model, _) = try await followModel(detail: Self.requestedByOther(following: true))
        let path = "/api/v2/requests/follows/movie/949"
        stub.reply(path: path, 204, "")
        stub.hold(path: path)
        let toggle = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        bus.publishTitleState(.unfollowed(mediaType: .movie, tmdbId: 949))
        let unrelated = RequestTitleStateUpdate.unfollowed(mediaType: .series, tmdbId: 949)
        bus.publishTitleState(unrelated)
        XCTAssertEqual(bus.lastTitleState, unrelated)
        model.applyTitleStateUpdate(unrelated)
        stub.fail(.timedOut)
        stub.release()
        await toggle.value
        XCTAssertNotNil(model.actionErrorMessage)

        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: false))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.map(\.method), ["DELETE", "GET", "GET", "GET", "GET"])
        XCTAssertFalse(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testFollowConfirmationCannotReleaseAnIndependentTitleRefresh() async throws {
        defer { RequestsEventBus.shared.reset() }
        let (model, _) = try await followModel()
        stub.fail(.timedOut)
        await model.toggleFollow()
        await model.refreshTitle(.init(mediaType: .movie, tmdbId: 949))?.value
        var state = try XCTUnwrap(model.detail?.request)
        state.following = true
        model.applyTitleStateUpdate(.init(mediaType: .movie, tmdbId: 949, request: state, followingOnly: true))
        XCTAssertNotNil(model.actionErrorMessage)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.map(\.method), ["PUT", "GET", "GET", "GET", "GET", "GET", "GET"])
        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testAnOlderMineReadCannotUndoACancelOrANewRequest() throws {
        let cache = RequestDetailCache()
        let decoder = HTTPClient.makeJSONDecoder()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let pending = try decoder.decode(MediaRequest.self, from: Data(Self.record.utf8))
        let cancelledJSON = Self.record.replacingOccurrences(of: "active", with: "cancelled")
        let cancelled = try decoder.decode(MediaRequest.self, from: Data(cancelledJSON.utf8))
        let otherJSON = Self.record.replacingOccurrences(of: "949", with: "950")
        let other = try decoder.decode(MediaRequest.self, from: Data(otherJSON.utf8))
        let now = ContinuousClock.now
        cache.storeOwnRecords([pending], startedAt: now.advanced(by: .seconds(-3)))
        let beforeCancel = now.advanced(by: .seconds(-2))
        cache.storeOwnRecord(cancelled)
        cache.storeOwnRecords([pending, other], startedAt: beforeCancel)
        XCTAssertFalse(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).canCancel)
        XCTAssertEqual(cache.ownRecord(.init(mediaType: .movie, tmdbId: 950))?.id, other.id)

        let beforeCreate = now.advanced(by: .seconds(-1))
        cache.storeOwnRecord(pending)
        cache.storeOwnRecords([], startedAt: beforeCreate)
        XCTAssertEqual(cache.ownRecord(key)?.id, pending.id)
        XCTAssertTrue(cache.hasCurrentOwnRecords(for: key))
        cache.storeOwnRecords([], startedAt: .now)
        XCTAssertNil(cache.ownRecord(key))
    }

    @MainActor
    func testAnOlderMineReadSkipsOnlyTheRemovedRequest() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let failedJSON = Self.record("failed", outcome: "failed", createdAt: "2025-01-02T03:04:05.000Z")
        let failed = try decoder.decode(MediaRequest.self, from: Data(failedJSON.utf8))
        let active = try decoder.decode(MediaRequest.self, from: Data(Self.record.utf8))
        let approvedJSON = Self.record.replacingOccurrences(of: "pending", with: "approved")
        let approved = try decoder.decode(MediaRequest.self, from: Data(approvedJSON.utf8))
        let replacementJSON = Self.record.replacingOccurrences(of: "request-one", with: "replacement")
        let replacement = try decoder.decode(MediaRequest.self, from: Data(replacementJSON.utf8))
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let now = ContinuousClock.now
        let cases: [([MediaRequest], [MediaRequest], MediaRequest?)] = [
            ([failed], [failed], nil),
            ([], [failed], nil),
            ([failed, active], [failed], nil),
            ([failed, active], [failed, approved], approved),
            ([failed, active], [failed, replacement], replacement),
            ([], [failed, active], active),
        ]
        for (records, delayed, expected) in cases {
            let cache = RequestDetailCache()
            cache.storeOwnRecords(records, startedAt: now.advanced(by: .seconds(-2)))
            let beforeRemoval = now.advanced(by: .seconds(-1))
            cache.forgetOwnRecord(failed)
            cache.storeOwnRecords(delayed, startedAt: beforeRemoval)
            XCTAssertEqual(cache.ownRecord(key), expected)
            let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache)
            XCTAssertEqual(reopened.canCancel, expected?.status == .pending)
            XCTAssertTrue(cache.hasCurrentOwnRecords(for: key))
            cache.storeOwnRecords([active], startedAt: .now)
            XCTAssertEqual(cache.ownRecord(key)?.id, active.id)
        }
    }

    @MainActor
    func testAnOlderMineReadCannotSettleAnInvalidatedTitle() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let record = try decoder.decode(MediaRequest.self, from: Data(Self.record.utf8))
        let otherJSON = Self.record.replacingOccurrences(of: "949", with: "950")
        let other = try decoder.decode(MediaRequest.self, from: Data(otherJSON.utf8))
        let detail = try decoder.decode(RequestMediaDetail.self, from: Data(Self.detail.utf8))
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        for stale in [[record, other], []] {
            let cache = RequestDetailCache()
            cache.storeOwnRecord(record)
            let startedAt = ContinuousClock.now.advanced(by: .seconds(-1))
            cache.invalidateRequestState(key)
            cache.store(detail)
            cache.storeOwnRecords(stale, startedAt: startedAt)
            let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache)
            XCTAssertFalse(reopened.canCancel)
            XCTAssertEqual(reopened.primaryAction, .retry)
            XCTAssertEqual(cache.ownRecord(.init(mediaType: .movie, tmdbId: 950))?.id, stale.last?.id)

            let retryStartedAt = ContinuousClock.now
            cache.storeOwnRecords([record], startedAt: retryStartedAt.advanced(by: .seconds(1)))
            cache.storeOwnRecords([], startedAt: startedAt)
            cache.storeOwnRecords([], startedAt: retryStartedAt)
            XCTAssertTrue(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).canCancel)
        }
    }

    @MainActor
    func testReopenedTitleUsesMineThatConfirmedTheDownloadBeforeDetail() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let downloaded = Self.record
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"processing""#)
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(downloaded.utf8))
        cache.storeOwnRecord(record)
        cache.invalidateRequestState(key)
        cache.storeOwnRecords([record], startedAt: .now)
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        XCTAssertEqual(reopened.primaryAction, .retry)
        stub.fail(.timedOut)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        await reopened.load()
        XCTAssertEqual(reopened.primaryAction, .status(.onTheWay))
        await reopened.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])

        cache.invalidateRequestState(key)
        await reopened.refreshTitle(key)?.value
        XCTAssertEqual(reopened.primaryAction, .retry)
        XCTAssertFalse(reopened.canCancel)
    }

    @MainActor
    func testTitleRefreshWaitsForMineBeforeOfferingAnotherRequest() async throws {
        let downloaded = Self.record
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"processing""#)
        let mine = #"{"items":[\#(downloaded)]}"#
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let (model, _) = try await followModel(detail: Self.detail, cache: cache, mine: mine)
        XCTAssertEqual(model.primaryAction, .status(.onTheWay))

        cache.invalidateRequestState(key)
        stub.fail(.timedOut)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        await model.refreshTitle(key)?.value
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertFalse(model.canCancel)
        XCTAssertNotNil(model.actionErrorMessage)
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let reopened = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
        XCTAssertEqual(reopened.primaryAction, .retry)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])

        stub.sequence([.failure(URLError(.timedOut))])
        await reopened.load()
        XCTAssertEqual(reopened.primaryAction, .retry)
        XCTAssertNotNil(reopened.actionErrorMessage)

        stub.reply(path: "/api/v2/requests/mine", 200, mine)
        await model.load()
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(model.primaryAction, .status(.onTheWay))
        cache.invalidateRequestState(key)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.refreshTitle(key)?.value
        XCTAssertEqual(model.primaryAction, .request)
        XCTAssertEqual(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).primaryAction, .request)
    }

    @MainActor
    func testInvalidationWithNoCachedRecordStillWaitsForMine() async throws {
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let (model, _) = try await followModel(detail: Self.detail, cache: cache)
        cache.invalidateRequestState(key)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.fail(.timedOut)
        stub.hold(path: "/api/v2/requests/mine")
        let refresh = model.refreshTitle(key)
        await stub.waitUntilHeld()
        XCTAssertEqual(model.primaryAction, .retry)
        stub.release()
        await refresh?.value
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertEqual(RequestDetailViewModel(mediaType: .movie, tmdbId: 949, cache: cache).primaryAction, .retry)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])

        let downloaded = Self.record
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"processing""#)
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[\#(downloaded)]}"#)
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.onTheWay))
    }

    @MainActor
    func testTitleRefreshProtectsAnActiveRecordAnotherPageLoaded() async throws {
        let cache = RequestDetailCache()
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        let (model, _) = try await followModel(detail: Self.detail, cache: cache)
        XCTAssertEqual(model.primaryAction, .request)

        // Another page learned about the download after this one opened.
        let downloaded = Self.record
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"completed","state":"processing""#)
        let record = try HTTPClient.makeJSONDecoder().decode(MediaRequest.self, from: Data(downloaded.utf8))
        cache.storeOwnRecords([record], startedAt: .now)
        cache.invalidateRequestState(key)
        stub.fail(.timedOut)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        await model.refreshTitle(key)?.value
        XCTAssertEqual(model.primaryAction, .retry)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])
    }

    @MainActor
    func testTitleRefreshWithholdsCancelUntilMineConfirmsTheRecord() async throws {
        let mine = #"{"items":[\#(Self.record)]}"#
        let (model, _) = try await followModel(detail: Self.detail, mine: mine)
        XCTAssertTrue(model.canCancel)
        let key = RequestDetailCache.Key(mediaType: .movie, tmdbId: 949)
        stub.fail(.timedOut)
        let refresh = model.refreshTitle(key)
        XCTAssertFalse(model.canCancel)
        await refresh?.value
        XCTAssertFalse(model.canCancel)

        let pending = Self.requestedByOther(byViewer: true).replacingOccurrences(of: "request-two", with: "request-one")
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, pending)
        await model.load() // Only the detail succeeds.
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertNotNil(model.actionErrorMessage)
        XCTAssertFalse(model.canCancel)
        await model.cancel()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET", "GET", "GET"])

        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.detail)
        stub.reply(path: "/api/v2/requests/mine", 200, mine)
        await model.load()
        XCTAssertTrue(model.canCancel)
    }

    @MainActor
    func testFailedTitleRefreshBlocksAStaleRequest() async throws {
        let (model, _) = try await followModel(detail: Self.detail)
        XCTAssertEqual(model.primaryAction, .request)
        stub.fail(.timedOut)
        let refresh = model.refreshTitle(.init(mediaType: .movie, tmdbId: 949))
        XCTAssertEqual(model.primaryAction, .retry)
        await refresh?.value
        XCTAssertEqual(model.primaryAction, .retry)
        XCTAssertNotNil(model.actionErrorMessage)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: false))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.submitRequest()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])
        await model.load()
        XCTAssertEqual(model.primaryAction, .status(.pending))
        XCTAssertNil(model.actionErrorMessage)
    }

    @MainActor
    func testFailedRefreshOnMountedPageHoldsFollow() async throws {
        let bus = RequestsEventBus.shared
        defer { bus.reset() }
        let (model, _) = try await followModel()
        stub.fail(.timedOut)
        await model.refreshTitle(.init(mediaType: .movie, tmdbId: 949))?.value
        XCTAssertNotNil(model.actionErrorMessage)

        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        await model.toggleFollow()
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET", "GET", "GET"])
        XCTAssertTrue(model.isFollowing)
        XCTAssertNil(model.actionErrorMessage)
        XCTAssertEqual(model.followToggledCount, 0)
    }

    @MainActor
    func testQueuedTitleRefreshYieldsToANewerRead() async throws {
        let (model, _) = try await followModel()
        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 200, Self.requestedByOther(following: true))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[]}"#)
        let queued = model.refreshTitle(.init(mediaType: .movie, tmdbId: 949))
        // A foreground read starts before the queued refresh can run.
        await model.load()
        await queued?.value
        XCTAssertTrue(model.isFollowing)
        XCTAssertEqual(stub.requestedPaths.filter { $0 == path }.count, 1)
    }

    @MainActor
    func testTitleRefreshReplacesAnOlderDetailReadWithoutPatching() async throws {
        let cache = RequestDetailCache()
        let (model, _) = try await followModel(cache: cache)
        await model.refreshTitle(.init(mediaType: .series, tmdbId: 949))?.value
        await model.refreshTitle(.init(mediaType: .movie, tmdbId: 950))?.value
        XCTAssertTrue(stub.requests.isEmpty)

        let path = "/api/v2/requests/detail/movie/949"
        stub.reply(path: path, 200, Self.requestedByOther())
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
        stub.hold(path: path)
        let older = Task { await model.load() }
        await stub.waitUntilHeld()
        stub.reply(path: path, 200, Self.requestedByOther(following: true))
        await model.refreshTitle(.init(mediaType: .movie, tmdbId: 949))?.value
        XCTAssertTrue(model.isFollowing)
        stub.release()
        await older.value
        XCTAssertTrue(model.isFollowing)
        XCTAssertEqual(cache.requestState(mediaType: .movie, tmdbId: 949)?.following, true)
    }

    @MainActor
    func testTitleUpdateInvalidatesAnOlderDetailReadEvenWithoutAPatch() async throws {
        for followingOnly in [false, true] {
            let tokens = try await tokens()
            let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
            let cache = RequestDetailCache()
            let path = "/api/v2/requests/detail/movie/949"
            let decoder = HTTPClient.makeJSONDecoder()
            if followingOnly {
                let older = Self.requestedByOther().replacingOccurrences(of: "request-two", with: "request-one")
                cache.store(try decoder.decode(RequestMediaDetail.self, from: Data(older.utf8)))
            }
            let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)
            stub.reply(path: path, 200, Self.requestedByOther(following: followingOnly))
            stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
            var state = try decoder.decode(RequestState.self, from: Data(Self.followedState.utf8))
            state.following = !followingOnly
            stub.hold(path: path)
            let load = Task { await model.load() }
            await stub.waitUntilHeld()
            model.applyTitleStateUpdate(RequestTitleStateUpdate(
                mediaType: .movie, tmdbId: 949, request: state, followingOnly: followingOnly))
            if followingOnly {
                XCTAssertEqual(model.detail?.request.requestId, "request-one")
            }
            stub.reply(path: path, 200, Self.requestedByOther(following: !followingOnly))
            stub.release()
            await load.value
            XCTAssertEqual(model.detail?.request.following, !followingOnly)
            XCTAssertEqual(cache.requestState(mediaType: .movie, tmdbId: 949)?.following, !followingOnly)
            stub.reset()
        }
    }

    @MainActor
    func testRequestDetailIgnoresAnotherProfilesFollowAndReload() async throws {
        let tokens = try await tokens()
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let cache = RequestDetailCache()
        let decoder = HTTPClient.makeJSONDecoder()
        cache.store(try decoder.decode(RequestMediaDetail.self, from: Data(Self.requestedByOther().utf8)))
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api, cache: cache)

        await tokens.setProfileId("profile-two")
        cache.clear()
        let followed = try decoder.decode(RequestState.self, from: Data(Self.followedState.utf8))
        model.applyTitleStateUpdate(RequestTitleStateUpdate(mediaType: .movie, tmdbId: 949, request: followed))
        XCTAssertFalse(model.isFollowing)
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        await model.load()
        XCTAssertNil(cache.requestState(mediaType: .movie, tmdbId: 949))
        XCTAssertTrue(stub.requests.isEmpty, "a stale page cannot read under the new profile")
    }

    @MainActor
    func testADetailReadThatOverlapsAFollowCannotUndoIt() async throws {
        let (model, _) = try await followModel()
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther())
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
        stub.reply(path: "/api/v2/requests/follows/movie/949", 200, Self.followedState)
        stub.hold(path: "/api/v2/requests/detail/movie/949")
        let load = Task { await model.load() }
        await stub.waitUntilHeld()

        await model.toggleFollow()
        XCTAssertTrue(model.isFollowing)
        // The server now has the follow; the parked read predates it.
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, Self.requestedByOther(following: true))
        stub.release()
        await load.value

        XCTAssertTrue(model.isFollowing, "the stale read is read again, not installed")
        XCTAssertEqual(stub.requestedPaths.filter { $0 == "/api/v2/requests/detail/movie/949" }.count, 2)
    }

    @MainActor
    func testUnfollowKeepsADetailReadThatLandedWhileItRan() async throws {
        let (model, _) = try await followModel(detail: Self.requestedByOther(following: true))
        XCTAssertTrue(model.isFollowing)
        stub.reply(path: "/api/v2/requests/detail/movie/949",
            200, Self.requestedByOther(following: true).replacingOccurrences(of: #""state":"pending""#, with: #""state":"processing""#))
        stub.reply(path: "/api/v2/requests/mine", 200, #"{"items":[],"page":{"has_more":false}}"#)
        stub.reply(path: "/api/v2/requests/follows/movie/949", 204, "")
        stub.hold(path: "/api/v2/requests/follows/movie/949")
        let toggle = Task { await model.toggleFollow() }
        await stub.waitUntilHeld()
        await model.load()
        stub.release()
        await toggle.value

        XCTAssertFalse(model.isFollowing)
        XCTAssertEqual(model.detail?.request.state, .processing, "the newer read's state survives the unfollow")
    }
}

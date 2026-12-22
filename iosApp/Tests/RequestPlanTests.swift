import XCTest
@testable import Silo

final class RequestPlanTests: XCTestCase {
    private func offer(_ json: String) throws -> RequestOffer {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(RequestOffer.self, from: Data(json.utf8))
    }

    func testAutomaticUsesOnlyValidOfferedDefaults() throws {
        let source = try offer(#"""
        {"offer":"automatic","options":[
          {"key":"Field_A","label":"Location","default":"home","choices":[{"value":"home","label":"Home"}]},
          {"key":"B","label":"Quality","default":"old","choices":[{"value":"new","label":"New"}]}
        ]}
        """#)
        XCTAssertNil(source.settings())
        let chosen = try XCTUnwrap(source.settings(picks: ["B": "new"]))
        XCTAssertEqual(chosen.optionsOffer, "automatic")
        XCTAssertEqual(chosen.options, ["Field_A": "home", "B": "new"])
        XCTAssertNil(chosen.intent)
        XCTAssertNil(source.settings(picks: ["B": "new", "stale": "old"]))
    }

    func testUpgradeRequiresAnExactOfferedVersionAndItsOwnSettings() throws {
        let source = try offer(#"""
        {"upgrade":true,"offer":"automatic","options":[],"versions":[
          {"version":"uhd","includes":["standard"],"offer":"token","requires_approval":true,
           "profiles":[{"version":"standard","editable":false,"label":"HD"}],
           "options":[{"key":"copy","version":"uhd","label":"Quality","default":"high","choices":[{"value":"high","label":"High"}]}]}
        ]}
        """#)
        XCTAssertNil(source.settings())
        XCTAssertNil(source.settings(version: "both"))
        let settings = try XCTUnwrap(source.settings(version: "uhd"))
        XCTAssertEqual(settings.intent?.selection, "uhd")
        XCTAssertEqual(settings.intent?.offer, "token")
        XCTAssertEqual(settings.optionsOffer, "token")
        XCTAssertEqual(settings.options, ["copy": "high"])
        XCTAssertNil(try offer(#"{"automatic_unavailable":true,"offer":"","options":[]}"#).settings())
    }

    func testSeriesUpgradeCannotUseTitleOrOutdatedSeasonOffers() throws {
        let title = try offer(#"""
        {"upgrade":true,"offer":"","options":[],"versions":[
          {"version":"uhd","available_seasons":[1,2],"offer":"preview","requires_approval":false,"options":[]}
        ]}
        """#)
        let scoped = try offer(#"""
        {"upgrade":true,"offer":"","options":[],"versions":[
          {"version":"uhd","offer":"exact","requires_approval":false,"options":[]}
        ]}
        """#)
        var draft = RequestPlanDraft(title: title, isSeries: true)
        draft.chooseVersion("uhd")
        XCTAssertNil(draft.settings)
        draft.selectSeasons([1])
        XCTAssertNil(draft.settings)
        draft.install(scoped, for: [1])
        XCTAssertEqual(draft.settings?.intent?.offer, "exact")
        draft.selectSeasons([2])
        draft.install(scoped, for: [1])
        XCTAssertNil(draft.settings)
        draft.selectSeasons([3])
        draft.install(scoped, for: [3])
        XCTAssertNil(draft.settings)
    }

    func testOnlyOriginalProfileCanWithdrawAnUnsentQueuedPlan() throws {
        func queued(_ flag: Bool) throws -> MediaRequest {
            let data = Data(#"""
            {"id":"a","media_type":"movie","tmdb_id":1,"title":"Test","status":"queued","outcome":"active",
            "requested_by_profile_id":"owner","can_withdraw_prepared":\#(flag),"created_at":0,"updated_at":0}
            """#.utf8)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(MediaRequest.self, from: data)
        }
        XCTAssertFalse(try queued(false).canWithdraw(profileId: "owner"))
        XCTAssertFalse(try queued(true).canWithdraw(profileId: "other"))
        XCTAssertTrue(try queued(true).canWithdraw(profileId: "owner"))
    }

    func testSelectionOwnershipAndCancellationAreIndependentForEachCopy() throws {
        let source = try offer(#"""
        {"offer":"","options":[],"selections":[
          {"id":"a","version":"uhd","status":"queued","requested_by_viewer":true,"can_cancel":true,"following":true},
          {"id":"b","version":"standard","status":"approved","requested_by_viewer":false,"can_cancel":false,"following":true}
        ]}
        """#)
        let active = try XCTUnwrap(source.selections)
        XCTAssertEqual(active.filter(\.canCancel).map(\.id), ["a"])
        XCTAssertEqual(active.filter { !$0.requestedByViewer && $0.following }.map(\.id), ["b"])
    }

    func testCreateKeepsOpaqueKeysAndOmitsEmptySeasonScope() throws {
        let source = try offer(#"""
        {"offer":"token","options":[{"key":"profileID","label":"Quality","default":"A","choices":[{"value":"A","label":"High"}]}]}
        """#)
        var input = CreateRequestInput(mediaType: .movie, tmdbId: 1, tvdbId: nil, imdbId: nil,
                                       title: "Test", year: nil, overview: nil, posterPath: nil, backdropPath: nil)
        input.apply(try XCTUnwrap(source.settings()), seasons: [])
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(input)) as? [String: Any])
        XCTAssertNil(body["seasons"])
        XCTAssertNil(body["intent"])
        XCTAssertEqual(body["options"] as? [String: String], ["profileID": "A"])
        XCTAssertEqual(body["options_offer"] as? String, "token")
    }

    func testSessionRefreshReplaysOnlySelectionFollows() {
        for method in ["PUT", "DELETE"] {
            XCTAssertEqual(APIv2MutationCatalog.operation(method: method,
                path: "/api/v2/requests/selections/one/follow")?.replaysAfterRefresh, true)
        }
        for path in ["/api/v2/requests/selections/one/cancel", "/api/v2/requests/one/options"] {
            XCTAssertEqual(APIv2MutationCatalog.operation(method: "POST", path: path)?.replaysAfterRefresh, false)
        }
    }

    func testExpiredExplicitChoiceCannotFallBackToAutomatic() throws {
        let fresh = try offer(#"""
        {"offer":"automatic","options":[],"versions":[
          {"version":"standard","offer":"new","requires_approval":false,"options":[]}
        ]}
        """#)
        var draft = RequestPlanDraft(title: fresh, isSeries: false, requireVersion: true)
        XCTAssertNil(draft.settings)
        draft.chooseVersion("standard")
        XCTAssertEqual(draft.settings?.intent?.offer, "new")
    }

    func testANewerOfferKeepsOnlyChoicesItAllowsAndNeverWidensThem() throws {
        func title(_ token: String, versions: [String] = ["standard", "uhd"]) throws -> RequestOffer {
            let entries = versions.map {
                #"{"version":"\#($0)","offer":"\#(token)","requires_approval":false,"options":[{"key":"\#(token)-q","label":"Quality","default":"a","choices":[{"value":"a","label":"A"},{"value":"b","label":"B"}]}]}"#
            }
            return try offer(#"{"offer":"\#(token)","options":[],"versions":[\#(entries.joined(separator: ","))]}"#)
        }
        let first = try title("one")
        var movie = RequestPlanDraft(title: first, isSeries: false)
        movie.chooseVersion("uhd")
        movie.pick("b", for: "one-q")

        let same = movie.carried(onto: RequestPlanDraft(title: first, isSeries: false), requestable: [])
        XCTAssertEqual(same.settings?.options, ["one-q": "b"])
        XCTAssertFalse(same.choicesChanged)

        let renewed = movie.carried(onto: RequestPlanDraft(title: try title("two"), isSeries: false), requestable: [])
        XCTAssertEqual(renewed.settings?.intent, RequestIntent(selection: "uhd", offer: "two"))
        XCTAssertEqual(renewed.settings?.options, ["two-q": "a"])
        XCTAssertTrue(renewed.choicesChanged, "its settings belonged to the old offer")

        var gone = movie.carried(onto: RequestPlanDraft(title: try title("three", versions: ["standard"]), isSeries: false), requestable: [])
        XCTAssertNil(gone.settings, "a lost version must not become an automatic request")
        XCTAssertTrue(gone.choicesChanged)
        gone = gone.carried(onto: RequestPlanDraft(title: try title("four", versions: ["standard"]), isSeries: false), requestable: [])
        XCTAssertNil(gone.settings, "nor after another refresh")
        XCTAssertTrue(gone.choicesChanged)
        gone.chooseVersion("standard")
        XCTAssertNotNil(gone.settings)
        XCTAssertFalse(gone.choicesChanged)

        var series = RequestPlanDraft(title: first, isSeries: true)
        series.selectSeasons([2, 3])
        series.install(first, for: [2, 3])
        series.chooseVersion("uhd")
        series.pick("b", for: "one-q")
        var kept = series.carried(onto: RequestPlanDraft(title: first, isSeries: true), requestable: [2, 3])
        XCTAssertEqual(kept.seasons, [2, 3])
        XCTAssertNil(kept.settings, "the seasons need their own new offer")
        kept.install(first, for: [2, 3])
        XCTAssertEqual(kept.settings?.options, ["one-q": "b"])
        XCTAssertFalse(kept.choicesChanged)

        let fewer = series.carried(onto: RequestPlanDraft(title: first, isSeries: true), requestable: [3])
        XCTAssertEqual(fewer.seasons, [3])
        XCTAssertTrue(fewer.choicesChanged)
        let none = series.carried(onto: RequestPlanDraft(title: first, isSeries: true), requestable: [4])
        XCTAssertNil(none.settings, "named seasons must not become every season")
        XCTAssertTrue(none.choicesChanged)
    }

    func testAdministrativeClosureStaysDistinctFromAnOwnersCancellation() throws {
        let data = Data(#"""
        {"id":"a","media_type":"movie","tmdb_id":1,"title":"Test","status":"queued","outcome":"cancelled",
         "targets":[{"status":"failed","closed":true,"variant":"4K"}],"created_at":0,"updated_at":0}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let record = try decoder.decode(MediaRequest.self, from: data)
        XCTAssertTrue(record.wasClosed)
        XCTAssertFalse(record.isRemovable)
        XCTAssertFalse(record.canWithdraw(profileId: "owner"))
    }

    func testOnlyGeneratedRequestLabelsAreTranslated() {
        XCTAssertEqual(RequestOptionLabel(field: "Quality profile"), .qualityProfile)
        XCTAssertEqual(RequestOptionLabel(field: "Library folder"), .libraryFolder)
        XCTAssertEqual(RequestOptionLabel(field: "Library folder", value: "Folder 12"), .folder(12))
        XCTAssertEqual(RequestOptionLabel(destination: "Destination 2"), .destination(2))

        XCTAssertEqual(RequestOptionLabel(field: "Quality profile", value: "Folder 1"), .verbatim("Folder 1"))
        XCTAssertEqual(RequestOptionLabel(field: "Custom", value: "Folder 1"), .verbatim("Folder 1"))
        XCTAssertEqual(RequestOptionLabel(field: "Library folder", value: "Folder 01"), .verbatim("Folder 01"))
        XCTAssertEqual(RequestOptionLabel(field: "Library folder", value: "Movies"), .verbatim("Movies"))
        XCTAssertEqual(RequestOptionLabel(destination: "Destination 1 HD"), .verbatim("Destination 1 HD"))
    }

    func testCopyLabelOmitsMatchingDestinationAndKeepsDistinctDestinations() {
        let field = "Quality profile"
        XCTAssertEqual(RequestOption.heading(version: "standard", displayVersion: "Standard", destination: "Standard",
                                             label: field), "Standard · Quality profile")
        XCTAssertEqual(RequestOption.heading(version: "uhd", displayVersion: "4K", destination: "UHD",
                                             label: field), "4K · Quality profile")
        XCTAssertEqual(RequestOption.heading(version: "uhd", displayVersion: "4K", destination: "Cinema",
                                             label: field), "4K · Cinema · Quality profile")
    }

    func testPlayableSeriesCanStillRequestOnlyMissingSeasonsWithoutAVersionGrant() throws {
        let data = Data(#"""
        {"media_type":"series","tmdb_id":8,"title":"Test","availability":"available","library_content_id":"series-8",
         "request":{"requestable":true},"seasons":[
           {"season_number":1,"availability":"available","requested":false},
           {"season_number":2,"availability":"missing","requested":false},
           {"season_number":3,"availability":"missing","requested":true}]}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let detail = try decoder.decode(RequestMediaDetail.self, from: data)
        XCTAssertEqual(detail.libraryContentId, "series-8")
        XCTAssertEqual(detail.requestableSeasons.map(\.seasonNumber), [2])
        let source = try offer(#"{"offer":"","options":[]}"#)
        var draft = RequestPlanDraft(title: source, isSeries: true)
        draft.selectSeasons([2])
        draft.install(source, for: [2])
        let settings = try XCTUnwrap(draft.settings)
        XCTAssertNil(settings.intent)
    }

    func testApprovedListRowCannotInferCancellationFromEmptyTargets() throws {
        let data = Data(#"""
        {"id":"a","media_type":"movie","tmdb_id":1,"title":"Test","status":"approved","outcome":"active",
         "requested_by_profile_id":"owner","targets":[],"created_at":0,"updated_at":0}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let record = try decoder.decode(MediaRequest.self, from: data)
        XCTAssertFalse(record.canWithdraw(profileId: "owner"))
    }

    func testListCancellationAllowsProfilelessRecordsButNotOtherProfiles() throws {
        let data = Data(#"""
        {"id":"a","media_type":"movie","tmdb_id":1,"title":"Test","status":"pending","outcome":"active",
         "requested_by_profile_id":"","created_at":0,"updated_at":0}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var record = try decoder.decode(MediaRequest.self, from: data)
        XCTAssertTrue(record.canWithdraw(profileId: "owner"))
        record.requestedByProfileId = nil
        XCTAssertTrue(record.canWithdraw(profileId: "owner"))
        record.requestedByProfileId = "sibling"
        XCTAssertFalse(record.canWithdraw(profileId: "owner"))
    }
}

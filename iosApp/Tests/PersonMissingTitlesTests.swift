import Foundation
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
        let name = "PersonMissingTitlesTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://silo.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile-one")
        return SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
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

    func testListReadsTheFilteredTitlesWithRolesForTheActingProfile() async throws {
        let api = try await api()
        stub.reply(200, fixture("list_person_missing_titles_ok"))

        let list = try await api.personMissingTitles(personId: "7", mediaType: .series)

        let sent = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.path, "/api/v2/catalog/people/7/missing-titles")
        XCTAssertEqual(sent.query["media_type"], "series")
        XCTAssertEqual(sent.header("X-Profile-Id"), "profile-one")
        XCTAssertTrue(list.tmdbLinked)
        let heat = try XCTUnwrap(list.items.first)
        XCTAssertEqual(heat.result.title, "Heat")
        XCTAssertEqual(heat.result.tmdbId, 949)
        XCTAssertEqual(heat.result.mediaType, .movie)
        XCTAssertTrue(heat.result.request.requestable)
        XCTAssertEqual(heat.rolesLine, "Vincent Hanna, Producer")
        XCTAssertFalse(list.requestsOff)

        _ = try await api.personMissingTitles(personId: "7", mediaType: .all)
        XCTAssertEqual(stub.requests.last?.query["media_type"], "all")
    }

    // MARK: Capability and toggle

    func testToggleNeedsTheCapabilityAndATMDBLinkedPerson() async throws {
        let api = try await api()
        stub.reply(200, fixture("get_person_missing_titles_capability_ok"))
        let available = await api.personMissingTitlesAvailable()
        XCTAssertTrue(available)
        XCTAssertEqual(stub.requests.last?.path, "/api/v2/capabilities/person-missing-titles")
        XCTAssertEqual(stub.requests.last?.header("X-Profile-Id"), "profile-one")

        stub.reply(200, fixture("get_person_missing_titles_capability_ok", setting: ["state": "unconfigured"]))
        let unconfigured = await api.personMissingTitlesAvailable()
        XCTAssertFalse(unconfigured)
        // An older server has no such capability.
        stub.reply(404, fixture("not_found"))
        let older = await api.personMissingTitlesAvailable()
        XCTAssertFalse(older)

        XCTAssertTrue(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: "1223786"))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: nil))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: true, tmdbId: " "))
        XCTAssertFalse(PersonFilmographyView.showsToggle(capabilityAvailable: false, tmdbId: "1223786"))
    }

    // MARK: Requests off

    /// With requests off every card would carry the same badge; the list
    /// says so once instead, and other reasons keep their badges.
    func testRequestsOffIsOneNoteRatherThanABadgeOnEveryCard() throws {
        let off = try title(reason: "requests_disabled", requestable: false)
        XCTAssertNil(off.cardProgress)
        XCTAssertTrue(PersonMissingTitles(tmdbLinked: true, items: [off]).requestsOff)

        let limited = try title(reason: "quota_exceeded", requestable: false)
        XCTAssertEqual(limited.cardProgress?.display, .unavailable(reason: "quota_exceeded"))
        XCTAssertFalse(PersonMissingTitles(tmdbLinked: true, items: [limited]).requestsOff)

        let pending = try title(reason: "already_requested", requestable: false, status: "pending")
        XCTAssertEqual(pending.cardProgress?.display, .pending)
        XCTAssertNil(try title(reason: nil, requestable: true).cardProgress)
    }
}

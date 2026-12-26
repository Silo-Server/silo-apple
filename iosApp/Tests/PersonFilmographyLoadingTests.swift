import Foundation
import XCTest
@testable import Silo

/// A person's credits load beside the person, and again for each filter. A
/// read that was overtaken or cancelled must not decide what the page shows.
@MainActor
final class PersonFilmographyLoadingTests: XCTestCase {
    private let handler = StubURLProtocol.Handler()
    private let gate = StubURLProtocol.Gate()

    nonisolated private static let personPath = "/api/v2/catalog/people/42"

    private func client(_ handler: StubURLProtocol.Handler) async throws -> SiloAPI {
        let name = "PersonFilmographyLoadingTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "person-test")
        await tokens.setServerUrl("https://person.example")
        await tokens.setProfileId("profile-one")
        return SiloAPI(http: HTTPClient(session: handler.makeSession(), tokenStore: tokens), tokenStore: tokens)
    }

    /// A page whose first credits read matching `held` waits for `gate`.
    private func makeModel(holding held: @escaping @Sendable (StubURLProtocol.Request) -> Bool) async throws -> PersonDetailViewModel {
        handler.expect({ Self.isCredits($0) && held($0) }) { [gate] request in
            await gate.wait()
            return Self.page(request)
        }
        handler.route(StubURLProtocol.path("/api/v2/catalog")) { Self.page($0) }
        handler.route(StubURLProtocol.any) { _ in
            .json(#"{"id":"42","name":"Ada","bio":"b","birth_date":"1980-01-01","photo_url":"/p.jpg"}"#)
        }
        return PersonDetailViewModel(personId: "42", api: try await client(handler))
    }

    /// The filmography itself, not the one-title reads that decide which
    /// filters to offer.
    nonisolated private static func isCredits(_ request: StubURLProtocol.Request) -> Bool {
        request.path == "/api/v2/catalog" && request.query["limit"] != "1"
    }

    /// One title named after the type asked for.
    nonisolated private static func page(_ request: StubURLProtocol.Request) -> StubURLProtocol.Response {
        let type = request.query["type"] ?? "movie"
        return .json(#"{"items":[{"content_id":"\#(type)-1","type":"\#(type)","title":"T"}],"page":{"has_more":false},"total":1,"total_exact":true,"window_cursor":"w"}"#)
    }

    func testAFilterChosenWhileAnotherLoadsShowsItsTitles() async throws {
        let model = try await makeModel { $0.query["type"] == "movie" }
        let movies = Task { await model.applyFilter(.movies) }
        try await handler.waitForRequest { Self.isCredits($0) }

        await model.applyFilter(.series)
        XCTAssertEqual(model.items.map(\.contentId), ["series-1"])

        await gate.open()
        await movies.value
        XCTAssertEqual(model.items.map(\.contentId), ["series-1"])
        XCTAssertFalse(model.isLoadingItems)
    }

    func testAPageLeftBeforeItsTitlesArrivedLoadsThemOnReturn() async throws {
        let model = try await makeModel { _ in true }
        let visit = Task { await model.loadInitial() }
        try await handler.waitForRequest { Self.isCredits($0) }
        try await waitUntil("the person") { model.person != nil }
        visit.cancel()
        await visit.value
        XCTAssertNil(model.error, "leaving the page is not a failure")
        XCTAssertTrue(model.items.isEmpty)

        await model.loadInitial()
        XCTAssertEqual(model.items.map(\.contentId), ["movie-1"])
    }

    /// Retry runs on after the viewer leaves, so its answer can come before or
    /// after that of the load their return started. The newer one counts.
    func testTheNewestPersonReadWinsWhicheverAnswersFirst() async throws {
        let cases: [(name: String, olderFirst: Bool, between: @MainActor (PersonDetailViewModel) async -> Void)] = [
            ("older first", true, { _ in }),
            ("newer first", false, { _ in }),
            // Neither of these reads the person again.
            ("another filter in between", true, { await $0.applyFilter(.movies) }),
            ("pulled to refresh in between", true, { await $0.reload() })
        ]
        for (name, olderFirst, between) in cases {
            let handler = StubURLProtocol.Handler()
            let older = StubURLProtocol.Gate(), newer = StubURLProtocol.Gate()
            for (name, gate) in [("Older", older), ("Newer", newer)] {
                handler.expect(StubURLProtocol.path(Self.personPath)) { _ in
                    await gate.wait()
                    return .json(#"{"id":"42","name":"\#(name)","bio":"b","birth_date":"1980-01-01","photo_url":"/p.jpg"}"#)
                }
            }
            handler.route(StubURLProtocol.any) { Self.page($0) }
            let model = PersonDetailViewModel(personId: "42", api: try await client(handler))
            let retry = Task { await model.reload() }
            try await waitUntil("the retry's read") { handler.requests.filter { $0.path == Self.personPath }.count == 1 }
            let visit = Task { await model.loadInitial() }
            try await waitUntil("the return's read") { handler.requests.filter { $0.path == Self.personPath }.count == 2 }

            await (olderFirst ? older : newer).open()
            await (olderFirst ? retry : visit).value
            await between(model)
            await (olderFirst ? newer : older).open()
            await (olderFirst ? visit : retry).value
            XCTAssertEqual(model.person?.name, "Newer", name)
            XCTAssertFalse(model.isLoadingPerson)
        }
    }
}

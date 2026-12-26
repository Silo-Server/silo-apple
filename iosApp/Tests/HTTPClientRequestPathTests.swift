import Foundation
import XCTest
@testable import Silo

/// `HTTPClient` asserts in DEBUG builds that every Silo server request is a
/// `/api/v2` operation or the retained health probe. These cases pin the
/// predicate behind that assertion.
final class HTTPClientRequestPathTests: XCTestCase {
    func testAcceptsV2OperationsAndTheHealthProbe() {
        for path in [
            "/api/v2/account/me",
            "api/v2/catalog/items/abc",
            "/api/v2",
            HTTPClient.refreshPath,
            ConnectionMonitor.healthPath,
            APIv2Probe.brandingConfigurationPath,
        ] {
            XCTAssertTrue(HTTPClient.isSiloServerPath(path), path)
        }
    }

    func testRejectsEveryOtherServerRoute() {
        for path in [
            "/api/v1/items/abc",
            "/api/v1/health/extra",
            "/api/v2x/items",
            "/api/v3/items",
            "/health",
            "/resource",
            "",
        ] {
            XCTAssertFalse(HTTPClient.isSiloServerPath(path), path)
        }
    }

    /// The route is checked before the server URL's base path is prepended,
    /// so a server mounted under a prefix still sends v2 requests.
    func testServerBasePathIsNotPartOfTheCheckedRoute() async throws {
        let stub = APIv2TestStub(fallback: .json(200, #"{"status":"ok"}"#))
        let _: HealthStatus = try await HTTPClient(session: stub.makeSession())
            .getUnauthenticated(serverURL: "https://example.test/silo", path: "/api/v2/system/info")
        XCTAssertEqual(stub.requestedPaths, ["/silo/api/v2/system/info"])
    }

    /// The server reads a bare "+" in a query as a space, so a search for
    /// "C++" or a filter on "Disney+" would match something else.
    func testPlusSignsInQueryValuesReachTheServer() async throws {
        let name = "HTTPClientRequestPathTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "plus-test")
        // An address saved by an old version can carry a query of its own,
        // which a request's query replaces.
        await tokens.setServerUrl("https://plus.example?q=old")
        let stub = APIv2TestStub()
        _ = try await HTTPClient(session: stub.makeSession(), tokenStore: tokens).requestData(
            method: "GET", path: "/api/v2/catalog",
            query: ["q": "C++ & a%2Bb"],
            repeatedQuery: [URLQueryItem(name: "key", value: "18+"), URLQueryItem(name: "key", value: "a b")]
        )
        XCTAssertEqual(
            stub.requests.first?.url?.query(percentEncoded: true),
            "q=C%2B%2B%20%26%20a%252Bb&key=18%2B&key=a%20b"
        )
    }
}

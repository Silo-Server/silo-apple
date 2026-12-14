#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncServerRouteTests: XCTestCase {
    private let first = Data(repeating: 1, count: 32)
    private let next = Data(repeating: 2, count: 32)
    private let time = "2026-12-14T01:00:00.000Z"
    private let base = "https://home.example/media"

    func testSavedHostCaseMatchesOnlyTheSameSyncRoute() throws {
        let account = try SyncAccount(server: ["server_id": "local", "addresses": [["url": base, "source": "reached"]]],
                                      account: ["account_id": "user", "added_at": time])
        XCTAssertTrue(account.contains("https://HOME.example:443/media"))
        XCTAssertFalse(account.contains("https://home.example/Media"))
        XCTAssertFalse(account.contains("http://home.example/media"))
        XCTAssertFalse(account.contains("https://home.example:444/media"))
    }

    func testHTTPUpgradeKeepsSignedOriginPortAndPath() throws {
        let route = try SyncTransport(serverAddress: "http://nas/media", pin: first, upgrade: true)
        XCTAssertEqual(route.origin, "http://nas")
        XCTAssertEqual(route.destination, "https://nas:80/media")
        let explicit = try SyncTransport(serverAddress: "http://nas:443/media", pin: first, upgrade: true)
        XCTAssertEqual(explicit.origin, "http://nas:443")
        XCTAssertEqual(explicit.destination, "https://nas:443/media")
        XCTAssertThrowsError(try SyncTransport("http://nas/media"))
        XCTAssertThrowsError(try SyncTransport(serverAddress: "http://nas/media", upgrade: true))
    }

    func testSessionAloneCannotPlantAPin() throws {
        let reported = SyncAddress(base, reached: false)
        let reply: SyncJSON = ["local_route": ["spki_sha256": first.base64EncodedString()]]
        XCTAssertNil(try SyncConnection.signedPin(reply, held: nil, address: reported, proof: .validated))
        XCTAssertFalse(SyncAddress.Proof.validated.permitsKey(at: reported))
        XCTAssertTrue(SyncAddress.Proof.matched.permitsKey(at: reported))
        let reached = SyncAddress(base, reached: true)
        XCTAssertEqual(try SyncConnection.signedPin(reply, held: nil, address: reached, proof: .first(first)), first)
        XCTAssertThrowsError(try SyncConnection.signedPin(reply, held: nil, address: reached, proof: .first(next)))
        XCTAssertThrowsError(try SyncConnection.signedPin(reply, held: next, address: reached, proof: .validated))
        XCTAssertFalse(SyncAddress.Proof.plain.permitsRotation(at: reached))
    }

    func testReportedRouteRequiresOldPinForRotationAndRetainsProvenance() throws {
        var server: SyncJSON = ["tls_pin": first.syncEncoded, "changed": ["tls_pin": time],
                                "addresses": [["url": base, "source": "reported", "seen_at": time]]]
        var patch: SyncJSON = ["at": time, "address": base, "rotating": first.syncEncoded,
                               "tls_pin": next.syncEncoded, "validated": true]
        XCTAssertThrowsError(try SyncConnection.apply(patch, to: &server))
        XCTAssertEqual(server["tls_pin"] as? String, first.syncEncoded)
        patch["matched"] = true
        patch["endpoints"] = [["url": "http://nas:8080/base", "kind": "local"],
                              ["url": "https://provider.example/base", "kind": "provider"]]
        try SyncConnection.apply(patch, to: &server)
        XCTAssertEqual(server["tls_pin"] as? String, next.syncEncoded)
        XCTAssertGreaterThan(server.stamp("tls_pin"), time)
        let addresses = try server.syncObjects("addresses").map(SyncAddress.init)
        XCTAssertTrue(addresses[0].pinned)
        XCTAssertTrue(addresses.allSatisfy { !$0.reached })
        XCTAssertEqual(addresses.map(\.kind), ["public", "local", "provider"])
    }

    func testFirstContactWritesReachedAndPinTogetherAndNeverDowngrades() throws {
        var server: SyncJSON = ["addresses": [SyncJSON]()]
        var patch: SyncJSON = ["at": time, "address": base, "reached": true]
        try SyncConnection.apply(patch, to: &server)
        XCTAssertEqual(try server.syncObjects("addresses")[0]["source"] as? String, "reported")
        patch["tls_pin"] = first.syncEncoded
        patch["matched"] = true
        try SyncConnection.apply(patch, to: &server)
        try SyncConnection.apply(["at": time, "address": base], to: &server)
        let address = try SyncAddress(server.syncObjects("addresses")[0])
        XCTAssertTrue(address.reached)
        XCTAssertTrue(address.pinned)
        XCTAssertEqual(server["tls_pin"] as? String, first.syncEncoded)
    }
}
#endif

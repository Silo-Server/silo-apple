#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncServerRouteTests: XCTestCase {
    private let first = Data(repeating: 1, count: 32)
    private let next = Data(repeating: 2, count: 32)
    private let time = "2026-12-14T01:00:00.000Z"
    private let base = "https://home.example/media"

    func testCredentialsRequireDeploymentProofOnAlternateRoutes() {
        let saved = SyncAddress(base, reached: true)
        let reported = SyncAddress("https://alt.example", reached: false)
        let plain = SyncAddress("http://nas", reached: true)
        XCTAssertTrue(SyncAddress.Proof.validated.permitsCredential(at: saved, saved: base))
        XCTAssertTrue(SyncAddress.Proof.matched.permitsCredential(at: reported, saved: base))
        XCTAssertFalse(SyncAddress.Proof.validated.permitsCredential(at: reported, saved: base))
        XCTAssertFalse(SyncAddress.Proof.first(first).permitsCredential(at: saved, saved: base))
        XCTAssertFalse(SyncAddress.Proof.plain.permitsCredential(at: plain, saved: base, allowSavedHTTP: true))
        XCTAssertFalse(SyncAddress.Proof.plain.permitsCredential(at: plain, saved: plain.url))
        XCTAssertTrue(SyncAddress.Proof.plain.permitsCredential(at: plain, saved: plain.url, allowSavedHTTP: true))
        for blocked in [SyncAddress(plain.url, reached: false), SyncAddress(plain.url, reached: true, pinned: true)] {
            XCTAssertFalse(SyncAddress.Proof.plain.permitsCredential(at: blocked, saved: plain.url, allowSavedHTTP: true))
        }
    }

    func testTVInvitationChecksTheUpgradedRouteWithoutThePhonesPin() async throws {
        let route = try SyncTransport(serverAddress: "http://media.example/silo", pin: first, reached: true, upgrade: true)
        let target = route.destination
        try await SyncTVOffer.checkTVTrust(target, serverID: "server", proof: .matched) { tv in
            XCTAssertEqual(tv.base, "https://media.example:80/silo")
            XCTAssertTrue(tv.avatarSession(for: try XCTUnwrap(URL(string: target))) === SyncTransport.session)
            return "server"
        }
        do {
            try await SyncTVOffer.checkTVTrust(target, serverID: "server", proof: .matched) { _ in
                throw URLError(.serverCertificateUntrusted)
            }
            XCTFail("A deployment key alone cannot authorize an inbox route")
        } catch let error as URLError { XCTAssertEqual(error.code, .serverCertificateUntrusted) }
        do {
            try await SyncTVOffer.checkTVTrust(target, serverID: "server", proof: .matched) { _ in "other" }
            XCTFail("The TV reached a different server")
        } catch { XCTAssertEqual(error as? SyncFailure, .identity) }
        try await SyncTVOffer.checkTVTrust(base, serverID: "server", proof: .validated) { _ in
            XCTFail("The session already verified this HTTPS route")
            return "server"
        }
    }

    func testProfileRouteSurvivesTokenRotationOnlyForTheSameLogin() {
        let local = Account(serverId: "server", origin: base, serverUserId: "user",
                            accessToken: "first", refreshToken: "refresh", epoch: UUID())
        var current = local
        current.accessToken = "rotated"
        XCTAssertTrue(SyncProfilesAPI.sameLogin(local, current))
        current.epoch = UUID()
        XCTAssertFalse(SyncProfilesAPI.sameLogin(local, current))
        current = local
        current.serverUserId = "other"
        XCTAssertFalse(SyncProfilesAPI.sameLogin(local, current))
        let moved = Account(localAccountId: local.localAccountId, serverId: local.serverId,
                            origin: "https://other.example", serverUserId: local.serverUserId,
                            accessToken: "first", refreshToken: "refresh", epoch: local.epoch)
        XCTAssertFalse(SyncProfilesAPI.sameLogin(local, moved))
    }

    func testDeparturePersistsTheLoginOriginAndOlderJobsNeedAPin() async throws {
        let account = try SyncAccount(server: ["server_id": "server", "addresses": [
            ["url": "https://alt.example", "source": "reached"], ["url": base, "source": "reached"]
        ]], account: ["account_id": "user", "added_at": time])
        let local = Account(serverId: "server", origin: base, serverUserId: "user",
                            accessToken: "first", refreshToken: "refresh", epoch: UUID())
        var work = SyncDeparture(account: account, epoch: local.epoch, bindings: [], keys: [], own: "", access: "first")
        let legacy = try JSONDecoder().decode(SyncDeparture.self, from: JSONEncoder().encode(work))
        XCTAssertNil(legacy.credentialOrigin)
        do {
            _ = try await legacy.account.connect(key: true, requirePin: true)
            XCTFail("Accepted an unknown origin without a pin")
        } catch { XCTAssertEqual(error as? SyncFailure, .unavailable) }
        work.captureCredentials(local)
        let restored = try JSONDecoder().decode(SyncDeparture.self, from: JSONEncoder().encode(work))
        XCTAssertEqual(restored.credentialOrigin, base)
        XCTAssertNotEqual(restored.credentialOrigin, restored.account.address)
    }

    @MainActor
    func testLegacyDepartureWithoutOriginOrPinRequiresManualCleanupAfterRestart() async throws {
        let member = try SyncAccount(server: ["server_id": "server", "addresses": [["url": base, "source": "reached"]]],
                                     account: ["account_id": "user", "added_at": time])
        let work = SyncDeparture(account: member, epoch: UUID(), bindings: ["binding"], keys: [], own: "",
                                 access: "session", refresh: "refresh", detached: true)
        var state = try SyncVault.fresh()
        state.departures = [work.id: work]
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        XCTAssertFalse(store.canReceiveDevice)
        try await store.settleDepartures()
        let restored = try JSONDecoder().decode(SyncVault.self, from: saved)
        let manual = try XCTUnwrap(restored.departures?[work.id])
        XCTAssertNil(manual.access)
        XCTAssertNil(manual.refresh)
        XCTAssertNil(manual.confirmedAt)
        XCTAssertNil(manual.logoutDone)
        XCTAssertEqual(manual.bindings, work.bindings)
        let restarted = SyncStore(vault: restored, persist: { _ in XCTFail("Already settled locally") })
        try await restarted.settleDepartures()
        XCTAssertTrue(restarted.needsServerCleanup(member))
        XCTAssertTrue(restarted.canReceiveDevice)
    }

    func testInvitationCodeRequiresValidatedTLSOrAnExistingPin() async throws {
        for proof: SyncAddress.Proof? in [nil, .plain, .first(first)] {
            XCTAssertThrowsError(try SyncSignIn.requireRedemptionTransport(proof))
        }
        try SyncSignIn.requireRedemptionTransport(.validated)
        try SyncSignIn.requireRedemptionTransport(.matched)
        let plain = try SyncTransport(serverAddress: "http://nas.invalid", reached: true)
        do {
            _ = try await SyncSignIn.request(plain, server: "server", purpose: "redeem", person: nil,
                                             device: SyncDeviceKey(), code: first.syncEncoded)
            XCTFail("Sent the redemption code over HTTP")
        } catch { XCTAssertEqual(error as? SyncFailure, .codeTrust) }
    }

    func testDiscoverySkipsAnUnauthenticatedEnrollmentTransport() async throws {
        let endpoint = SyncAddress("http://nas.invalid", reached: true)
        let transport = try SyncTransport(serverAddress: endpoint.url, reached: true)
        var patch = SyncJSON()
        try await SyncConnection.refresh(transport, server: "test", token: "test", held: nil, address: endpoint, patch: &patch)
        XCTAssertTrue(patch.isEmpty)
    }

    func testOnlyKnownStandaloneEpochsBypassVaultLoading() throws {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: index) }
        var state = try SyncVault.fresh()
        let bound = UUID(), standalone = UUID()
        state.sessionEpochs = ["test": bound]
        XCTAssertTrue(SyncVault.RouteIndex.mayRequireRoute(standalone, at: index))
        SyncVault.RouteIndex(state).write(to: index)
        XCTAssertTrue(SyncVault.RouteIndex.mayRequireRoute(bound, at: index))
        XCTAssertFalse(SyncVault.RouteIndex.mayRequireRoute(standalone, at: index))
        try Data("corrupt".utf8).write(to: index)
        XCTAssertTrue(SyncVault.RouteIndex.mayRequireRoute(standalone, at: index))
    }

    func testRenewalKeepsBindingsForTransportAndStorageFailures() {
        XCTAssertEqual(SyncRefresh.Renewal.failure(URLError(.timedOut)), .retry)
        XCTAssertEqual(SyncRefresh.Renewal.failure(SyncFailure.storage), .retry)
        XCTAssertEqual(SyncRefresh.Renewal.failure(SyncFailure.server(503)), .retry)
        XCTAssertEqual(SyncRefresh.Renewal.failure(SyncFailure.renewSignIn), .rejected)
        XCTAssertEqual(SyncRefresh.Renewal.failure(SyncSignIn.CapabilityError.passwordOnly), .ineligible)
    }

    func testDevelopmentIdentityAuthenticatesStreamingRequests() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["SILO_SYNC_DEV_E2E"] == "1" && env["SILO_SYNC_DEV_SERVER"] != nil)
        let url = try XCTUnwrap(env["SILO_SYNC_DEV_SERVER"])
        let endpoint = SyncAddress(url, reached: true)
        for _ in 0..<2 {
            let (route, id) = try await endpoint.connect(pin: nil, key: true)
            XCTAssertFalse(id.isEmpty)
            XCTAssertEqual(route.proof, .validated)
            let capability = try await route.request("GET", "/api/v2/auth/keys/capability")
            XCTAssertTrue(try capability.syncString("server_id") == id)
            XCTAssertEqual(route.proof, .validated)
        }
    }

    func testSyncResponseLimitAppliesBeforeSuccessAndErrorParsing() async throws {
        let stub = StubURLProtocol.Handler()
        let request = URLRequest(url: try XCTUnwrap(URL(string: base)))
        let session = stub.makeSession()
        defer { session.invalidateAndCancel() }
        for limit in [SyncTransport.responseLimit, SyncTransport.storeResponseLimit] {
            stub.expect(StubURLProtocol.path("/media")) { _ in .init(status: 200, body: Data(count: limit)) }
            let (data, _) = try await SyncTransport.receive(request, on: session, limit: limit)
            XCTAssertEqual(data.count, limit)
            for status in [200, 403] {
                stub.expect(StubURLProtocol.path("/media")) { _ in .init(status: status, body: Data(count: limit + 1)) }
                do {
                    _ = try await SyncTransport.receive(request, on: session, limit: limit)
                    XCTFail("Accepted an oversized response")
                } catch { XCTAssertEqual(error as? SyncFailure, .tooLarge) }
            }
        }
        var upload = request
        upload.httpMethod = "POST"
        let configuration = SyncTransport.configuration
        stub.install(into: configuration)
        stub.expect(StubURLProtocol.path("/media")) { _ in .json("{}") }
        let (result, _) = try await SyncTransport.upload(upload, payload: Data([1]), configuration: configuration)
        XCTAssertEqual(result, Data("{}".utf8))
        let limit = SyncTransport.storeResponseLimit
        for status in [200, 403] {
            stub.expect(StubURLProtocol.path("/media")) { _ in .init(status: status, body: Data(count: limit + 1)) }
            do {
                _ = try await SyncTransport.upload(upload, payload: Data([1]), configuration: configuration)
                XCTFail("Accepted an oversized upload response")
            } catch { XCTAssertEqual(error as? SyncFailure, .tooLarge) }
        }
    }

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

    func testDirectLocalLoginUpgradesReportedRouteWhileRestoredLoginKeepsProvenance() {
        let reported = SyncAddress(base, reached: false, pinned: false)
        let restoredEpoch = UUID()
        let directEpoch = UUID()
        let epochs = ["server/user": restoredEpoch]

        let direct = SyncAddress.enrollmentRoute(url: base, hasLink: false, localEpoch: directEpoch,
                                                 saved: reported, sessionEpochs: epochs)
        XCTAssertTrue(direct.reached)
        XCTAssertTrue(SyncAddress.Proof.validated.permitsKey(at: direct))

        let restored = SyncAddress.enrollmentRoute(url: base, hasLink: false, localEpoch: restoredEpoch,
                                                   saved: reported, sessionEpochs: epochs)
        XCTAssertFalse(restored.reached)
        XCTAssertFalse(SyncAddress.Proof.validated.permitsKey(at: restored))

        let linked = SyncAddress.enrollmentRoute(url: base, hasLink: true, localEpoch: nil,
                                                 saved: reported, sessionEpochs: epochs)
        XCTAssertTrue(linked.reached)

        let pinnedReported = SyncAddress(base, reached: false, pinned: true)
        let directPinned = SyncAddress.enrollmentRoute(url: base, hasLink: false, localEpoch: directEpoch,
                                                       saved: pinnedReported, sessionEpochs: epochs)
        XCTAssertTrue(directPinned.reached)
        XCTAssertTrue(directPinned.pinned)
    }
}
#endif

#if os(iOS) && DEBUG && targetEnvironment(simulator)
import XCTest
@testable import Silo

final class SyncActivationTests: XCTestCase {
    func testCreationRouteOnlyUsesKnownStorePaths() throws {
        XCTAssertEqual(try SyncTransport.creationPath([:]), "/v1/records")
        XCTAssertEqual(try SyncTransport.creationPath(["create_path": "/v1/records/create"]), "/v1/records/create")
        for bad in ["https://example.org/create", "//example.org", "/v1/other", "/v1/records/create?test"] {
            XCTAssertThrowsError(try SyncTransport.creationPath(["create_path": bad]))
        }
    }

    @MainActor
    func testActivationKeepsEditsSavedDuringOptionsOrCreation() async throws {
        for pause in ["/v1/records/options", "/v1/records"] {
            var saved: SyncVault?
            let store = SyncStore(vault: try .fresh(), persist: { saved = $0 })
            var requests = [String]()
            let record = try Data.syncRandom(16).syncEncoded
            let challenge = try Data.syncRandom().syncEncoded
            do {
                try await store.enable(at: SyncServices.selected.store, post: { _, path, body in
                    requests.append(path)
                    if path == pause {
                        try await store.edit(offline: true) { list, _ in
                            list["offline_edit"] = "saved"
                            return [:]
                        }
                    }
                    if path == "/v1/records/options" {
                        return ["record_id": record, "challenge": challenge]
                    }
                    let opener = try XCTUnwrap(body["opener"] as? SyncJSON)
                    let proof = try XCTUnwrap(opener["app_key"] as? SyncJSON)
                    let commitment = try proof.syncBytes("public_key", 32)
                    let input = Data("silo-sync-v2.opener.\(challenge).\(record)".utf8)
                    XCTAssertEqual(try opener.syncBytes("id"), commitment.syncHash.prefix(16))
                    XCTAssertTrue(try SyncSigningKey.verify(proof.syncBytes("sig"), for: input, commitment: commitment))
                    return ["record_id": record, "version": 1, "key_epoch": 1]
                })
                XCTFail("Activation must not replace a newer local list")
            } catch SyncFailure.changed {}
            XCTAssertEqual(requests.last, pause)
            XCTAssertFalse(store.enabled)
            XCTAssertEqual(try saved?.list.syncString("offline_edit"), "saved")
            XCTAssertEqual(store.vault?.listBytes, saved?.listBytes)
        }
    }

    /// Start with a locally enrolled account. Only the disposable encrypted
    /// record reaches the development store. No server login is needed.
    @MainActor
    func testEnableWithSavedAccount() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SILO_SYNC_DEV_E2E"] == "1")
        var state = try SyncVault.fresh()
        let device = try SyncDeviceKey()
        let person = try SyncSigningKey()
        let server = UUID().uuidString.lowercased()
        let account = UUID().uuidString.lowercased()
        let scope = server + "/" + account
        let fields: SyncJSON = [
            "account_id": account, "name": "Sample owner", "role": "admin",
            "person_key": person.seed.syncEncoded,
            "person_public_key": person.commitment.syncEncoded,
            "account_created_at": "2026-11-08T02:03:04.000000Z"
        ]
        let patch: SyncJSON = [
            "server_id": server, "name": "Example", "address": "https://media.example.org",
            "fields": fields, "kid": try device.point.syncHash.prefix(16).syncEncoded, "at": SyncPlatform.now,
            "tls_pin": try Data.syncRandom().syncEncoded, "reached": true, "matched": true,
            "endpoints": [["url": "http://192.0.2.1:8416", "kind": "local"]]
        ]
        state.pending[scope] = try patch.syncData
        state.keys[scope] = device
        state.sessionEpochs = [scope: UUID()]
        let local = SyncStore(vault: state, persist: { _ in })
        try await local.flushPending()
        let saved = try JSONEncoder().encode(XCTUnwrap(local.vault))
        let restored = try JSONDecoder().decode(SyncVault.self, from: saved)
        let store = SyncStore(vault: restored, persist: { _ in })
        XCTAssertEqual(store.accounts.map(\.id), [scope])
        XCTAssertFalse(store.enabled)

        try await store.enable(at: "https://syncstore.dev.siloserver.org")
        do {
            let review = try await store.readDeviceMatch()
            XCTAssertEqual(review.add.map(\.id), [scope])
            XCTAssertFalse(review.canRemove)
            XCTAssertEqual(store.accounts.map(\.id), [scope])
            XCTAssertTrue(store.accounts.first?.person == person.seed)
            let keys = try XCTUnwrap(store.devices.first).syncObjects("keys")
            XCTAssertEqual(try keys.first?.syncString("kid"), try patch.syncString("kid"))
        } catch {
            try await store.delete()
            throw error
        }
        try await store.delete()
    }
}
#endif

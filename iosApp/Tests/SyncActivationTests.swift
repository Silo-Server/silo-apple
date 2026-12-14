#if os(iOS) && DEBUG && targetEnvironment(simulator)
import CryptoKit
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

    /// Start with a locally enrolled account. Only the disposable encrypted
    /// record reaches the development store. No server login is needed.
    @MainActor
    func testEnableWithSavedAccount() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SILO_SYNC_DEV_E2E"] == "1")
        var state = try SyncVault.fresh()
        let device = try SyncDeviceKey()
        let person = P256.Signing.PrivateKey()
        let server = UUID().uuidString.lowercased()
        let account = UUID().uuidString.lowercased()
        let scope = server + "/" + account
        let fields: SyncJSON = [
            "account_id": account, "name": "Sample owner", "role": "admin",
            "person_key": person.rawRepresentation.syncEncoded,
            "person_public_key": person.publicKey.x963Representation.syncEncoded,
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
            try await store.refresh(force: true)
            XCTAssertEqual(store.accounts.map(\.id), [scope])
            XCTAssertTrue(store.accounts.first?.person == person.rawRepresentation)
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

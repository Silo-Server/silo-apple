#if !os(tvOS)
import CryptoKit
import XCTest
@testable import Silo

@MainActor
final class SyncDeviceRotationTests: XCTestCase {
    private func fixture() throws -> (SyncVault, SyncAccessEntry) {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: P256.KeyAgreement.PrivateKey().rawRepresentation,
            listKey: .syncRandom(), epoch: 1, version: 4)
        // The TV holds list material, so removing it requires a key rotation.
        let tv: SyncJSON = [
            "id": "tv", "kind": "tv", "added_at": SyncPlatform.now,
            "token_hash": try Data.syncRandom().syncEncoded,
            "past_reader_token_hashes": [try Data.syncRandom().syncEncoded]
        ]
        var list = try state.list
        list["devices"] = try [remote.device(state.id), tv]
        try state.adopt(list, remote: remote)
        return try (state, SyncAccessEntry(tv, accounts: [], app: false))
    }

    private func refresh(_ store: SyncStore, with rotated: SyncVault.Remote, sealed: String) async throws {
        let secret = try XCTUnwrap(store.vault).list.syncBytes("wrap_secret", 32)
        let copy = try rotated.deviceCopy(secret)
        let response: SyncJSON = [
            "version": 5, "record_id": rotated.record.syncEncoded, "key_epoch": 2,
            "device_wrapped": try copy.syncString("wrapped"), "sealed_list": sealed
        ]
        store.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return response
        }
        try await store.refresh(force: true, settle: false)
    }

    func testRefreshCanAdoptTheAcceptedTVRemovalBeforeItsReceipt() async throws {
        let (state, tv) = try fixture()
        var writes = 0
        let store = SyncStore(vault: state, persist: { _ in writes += 1 })
        var posts = 0
        try await store.performRekey(removing: tv) { rotated, body in
            posts += 1
            try await self.refresh(store, with: rotated, sealed: body.syncString("sealed_list"))
            var pending = try XCTUnwrap(store.vault)
            pending.requireKeyCheck("s/a", join: "join")
            try store.save(pending)
            return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
        }
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(writes, 2, "A matching receipt needs no second adoption")
        XCTAssertEqual(store.vault?.keyChecks?["s/a"], "join")
        XCTAssertEqual(store.vault?.remote?.version, 5)
        XCTAssertEqual(store.vault?.remote?.epoch, 2)
        XCTAssertFalse(store.devices.contains { $0.mergeText("id") == tv.id })
        XCTAssertEqual(store.pendingTVRemovals.map(\.id), [tv.id])
    }

    func testAnotherRotationAtTheSameVersionCannotConfirmTheRemoval() async throws {
        let (state, tv) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        do {
            try await store.performRekey(removing: tv) { rotated, _ in
                var competing = rotated
                competing.listKey = try .syncRandom()
                try await self.refresh(store, with: competing, sealed: competing.seal(state.list))
                return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
            }
            XCTFail("A different rotation cannot confirm this request")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.remote?.version, 5)
        XCTAssertEqual(store.vault?.remote?.epoch, 2)
        XCTAssertTrue(store.devices.contains { $0.mergeText("id") == tv.id })
        XCTAssertTrue(store.pendingTVRemovals.isEmpty)
    }
}
#endif

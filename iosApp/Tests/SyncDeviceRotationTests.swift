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

    private func postedList(_ body: SyncJSON, rotated: SyncVault.Remote) throws -> SyncJSON {
        let padded = try SyncCrypto.open(body.syncBytes("sealed_list"), key: rotated.listKey,
                                         aad: SyncCrypto.aad("list", rotated.record, rotated.epoch))
        return try SyncMerge.decode(SyncListCodec.unpad(padded))
    }

    private func refresh(_ store: SyncStore, with rotated: SyncVault.Remote, sealed: String, version: Int = 5) async throws {
        let secret = try XCTUnwrap(store.vault).list.syncBytes("wrap_secret", 32)
        let copy = try rotated.deviceCopy(secret)
        let response: SyncJSON = [
            "version": version, "record_id": rotated.record.syncEncoded, "key_epoch": rotated.epoch,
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

    func testLaterWriteKeepsRemovalAndRetriesOnlyStillListedSkippedOpeners() async throws {
        for retry in [false, true] {
            let (initial, tv) = try fixture()
            var state = initial
            var list = try state.list
            list["openers"] = ["retired", "survivor", "unrelated"].map { id in
                ["type": "passkey", "id": id, "added_at": SyncPlatform.now,
                 "public_key": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.syncEncoded]
            }
            try state.adopt(list, remote: state.remote)
            var queued = [[String]]()
            let store = SyncStore(vault: state, persist: {
                if let skipped = $0.skippedOpeners { queued.append(skipped) }
            })
            var versions = [Int]()
            try await store.performRekey(removing: tv) { rotated, body in
                versions.append(rotated.version)
                var later = try self.postedList(body, rotated: rotated)
                if versions.count == 1 {
                    try SyncDeviceRemoval.apply(to: &later, own: state.id, removing: nil,
                                                openers: ["passkey/retired"], now: SyncPlatform.now)
                    later["version"] = try later.syncNumber("version") + 1
                    later["future"] = "saved by another phone"
                    try await self.refresh(store, with: rotated, sealed: rotated.seal(later), version: 6)
                    var pending = try XCTUnwrap(store.vault)
                    pending.requireKeyCheck("s/a", join: "join")
                    try store.save(pending)
                    let skipped = (retry ? ["retired", "survivor"] : ["retired"]).map { ["type": "passkey", "id": $0] }
                    return ["version": 5, "key_epoch": 2, "skipped_openers": skipped]
                }
                XCTAssertTrue(retry)
                XCTAssertEqual(store.vault?.skippedOpeners, ["passkey/survivor"])
                XCTAssertEqual(later.mergeText("future"), "saved by another phone")
                return ["version": 7, "key_epoch": 3, "skipped_openers": [SyncJSON]()]
            }
            XCTAssertEqual(versions, retry ? [4, 6] : [4])
            XCTAssertEqual(queued.isEmpty, !retry)
            XCTAssertTrue(queued.allSatisfy { $0 == ["passkey/survivor"] })
            let result = try XCTUnwrap(store.vault)
            XCTAssertEqual(result.remote?.version, retry ? 7 : 6)
            XCTAssertEqual(result.remote?.epoch, retry ? 3 : 2)
            XCTAssertNil(result.skippedOpeners)
            XCTAssertEqual(result.keyChecks?["s/a"], "join")
            XCTAssertEqual(try result.list.mergeText("future"), "saved by another phone")
            let kept = try result.list.mergeRows("openers").map { $0.mergeText("id") }
            XCTAssertEqual(kept, retry ? ["unrelated"] : ["survivor", "unrelated"])
            XCTAssertEqual(store.pendingTVRemovals.map(\.id), [tv.id])
        }
    }

    func testLaterWriteStillRequiresTheRemovalTombstone() async throws {
        let (state, tv) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        do {
            try await store.performRekey(removing: tv) { rotated, body in
                var later = try self.postedList(body, rotated: rotated)
                var removed = later.mergeMap("removed")
                removed["devices"] = [SyncJSON]()
                later["removed"] = removed
                later["version"] = try later.syncNumber("version") + 1
                try await self.refresh(store, with: rotated, sealed: rotated.seal(later), version: 6)
                return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
            }
            XCTFail("Missing evidence cannot confirm a removal")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.remote?.version, 6)
        XCTAssertTrue(store.pendingTVRemovals.isEmpty)
    }

    func testAnotherRotationAtTheSameVersionCannotConfirmTheRemoval() async throws {
        let (state, tv) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        do {
            try await store.performRekey(removing: tv) { rotated, body in
                let removal = try self.postedList(body, rotated: rotated)
                var competing = rotated
                competing.listKey = try .syncRandom()
                try await self.refresh(store, with: competing, sealed: competing.seal(removal))
                return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
            }
            XCTFail("A different rotation cannot confirm this request")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.remote?.version, 5)
        XCTAssertEqual(store.vault?.remote?.epoch, 2)
        XCTAssertFalse(store.devices.contains { $0.mergeText("id") == tv.id })
        XCTAssertEqual(store.pendingTVRemovals.map(\.id), [tv.id])
    }
}
#endif

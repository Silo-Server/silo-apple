#if !os(tvOS)
import XCTest
@testable import Silo

/// A phone that opened the record with a transferred app-held key replaces it
/// with its own secret and opener, and drops the transferred opener in a rekey
/// (protocol/list.md, "App-held key").
@MainActor
final class SyncTransferRotationTests: XCTestCase {
    private struct Fixture {
        let store: SyncStore
        let remote: SyncVault.Remote
        let transferred: Data
        let pending: SyncAppKeyRotation
    }

    /// A device that has just attached through the transferred opener: it is in
    /// the list with its token, and the transferred opener belongs to the source phone.
    private func fixture(rotationRecord: Data? = nil) throws -> Fixture {
        var state = try SyncVault.fresh()
        let transferred = try Data.syncRandom()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16), token: .syncRandom(),
                                          wrappingKey: SyncKEMKey.generate().seed, listKey: .syncRandom(), epoch: 1, version: 3,
                                          appSecret: transferred)
        let source = try SyncCrypto.appKey(transferred)
        var list = try state.list
        list["devices"] = [try remote.device(state.id)]
        list["openers"] = [["type": "app-key", "id": source.kid, "device": "source-phone", "added_at": SyncPlatform.now,
                            "public_key": try SyncKEMKey.generate().publicKey.syncEncoded]]
        try state.adopt(list, remote: remote)
        let pending = SyncAppKeyRotation(record: rotationRecord ?? remote.record, store: remote.store,
                                         retired: source.kid, secret: try .syncRandom())
        state.appKeyRotation = pending
        let store = SyncStore(vault: state, persist: { _ in })
        // The store's copy is unchanged: a forced read answers with nothing new.
        store.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return [:]
        }
        return Fixture(store: store, remote: remote, transferred: transferred, pending: pending)
    }

    func testTransferredOpenerIsReplacedInOneRekey() async throws {
        let f = try fixture()
        let fresh = try SyncCrypto.appKey(f.pending.secret)
        var posted = [SyncJSON]()
        try await f.store.finishAppKeyRotation(challenge: { _ in "fresh-challenge" }, post: { rotated, body in
            posted.append(body)
            return ["version": rotated.version + 1, "key_epoch": rotated.epoch, "skipped_openers": [SyncJSON]()]
        })
        XCTAssertEqual(posted.count, 1)
        let body = try XCTUnwrap(posted.first)
        // The rekey carries only the new opener, with its proof for this record.
        let openers = try body.syncObjects("openers")
        XCTAssertEqual(openers.map { $0["id"] as? String }, [fresh.kid])
        let proof = try XCTUnwrap(openers.first?["app_key"] as? SyncJSON)
        XCTAssertEqual(proof["public_key"] as? String, fresh.commitment.syncEncoded)
        let input = Data("silo-sync-v2.opener.fresh-challenge.\(f.remote.record.syncEncoded)".utf8)
        XCTAssertTrue(SyncCrypto.verify(try proof.syncBytes("sig", SyncCrypto.signatureLength), of: input, by: fresh.commitment))
        XCTAssertEqual(try openers[0].syncBytes("box").count, SyncCrypto.boxLength)

        let state = try XCTUnwrap(f.store.vault)
        XCTAssertNil(state.appKeyRotation)
        XCTAssertEqual(state.remote?.appSecret, f.pending.secret)
        XCTAssertEqual(state.remote?.epoch, f.remote.epoch + 1)
        let list = try state.list
        let mine = try list.syncObjects("openers")
        XCTAssertEqual(mine.count, 1)
        XCTAssertEqual(mine.first?["id"] as? String, fresh.kid)
        XCTAssertEqual(mine.first?["device"] as? String, state.id)
        XCTAssertTrue(list.mergeMap("removed").mergeRows("openers").contains { $0.mergeText("id") == "app-key/" + f.pending.retired })
    }

    func testUnansweredRotationKeepsTheTransferredSecretAndResumes() async throws {
        let f = try fixture()
        do {
            try await f.store.finishAppKeyRotation(challenge: { _ in "c1" }, post: { _, _ in throw URLError(.timedOut) })
            XCTFail("an unanswered rekey is not confirmed")
        } catch {}
        // Nothing was forgotten: the plan, the transferred secret and the old opener remain.
        let state = try XCTUnwrap(f.store.vault)
        XCTAssertEqual(state.appKeyRotation, f.pending)
        XCTAssertEqual(state.remote?.appSecret, f.transferred)
        XCTAssertTrue(try state.list.syncObjects("openers").contains { $0["id"] as? String == f.pending.retired })
        XCTAssertTrue(f.store.hasRetryableSyncWork)

        // The rekey had landed: a later read shows the new opener and not the old
        // one. The rotation completes without a second rekey or a second device.
        let fresh = try SyncCrypto.appKey(f.pending.secret)
        var list = try state.list
        try SyncDeviceRemoval.apply(to: &list, own: state.id, removing: nil,
                                    openers: ["app-key/" + f.pending.retired], now: SyncPlatform.now)
        list["openers"] = [["type": "app-key", "id": fresh.kid, "device": state.id, "added_at": SyncPlatform.now,
                            "public_key": try SyncKEMKey.generate().publicKey.syncEncoded]]
        list["version"] = try list.syncNumber("version") + 1
        let devices = try list.syncObjects("devices").count
        var rotated = f.remote
        rotated.epoch += 1
        rotated.version += 1
        rotated.listKey = try .syncRandom()
        let wrap = try list.syncBytes("wrap_secret", 32)
        let response: SyncJSON = try ["record_id": rotated.record.syncEncoded, "version": rotated.version,
                                       "key_epoch": rotated.epoch, "device_wrapped": rotated.deviceCopy(wrap).syncString("wrapped"),
                                       "sealed_list": rotated.seal(list)]
        var reads = 0
        f.store.recordRequest = { _, method, headers, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertNil(headers["If-None-Match"])
            reads += 1
            return response
        }
        try await f.store.finishAppKeyRotation(challenge: { _ in
            XCTFail("no new opener proof once the rotation landed")
            return ""
        }, post: { _, _ in
            XCTFail("no second rekey once the rotation landed")
            return [:]
        })
        XCTAssertEqual(reads, 1)
        XCTAssertNil(f.store.vault?.appKeyRotation)
        XCTAssertEqual(f.store.vault?.remote?.appSecret, f.pending.secret)
        XCTAssertEqual(try f.store.vault?.list.syncObjects("devices").count, devices)
    }

    func testTransferWriteFailureRetainsPlanUntilRestartRepairsKeychain() async throws {
        let f = try fixture()
        var item = try SyncPlatformTransfer.Item(f.remote)
        do {
            try await f.store.finishAppKeyRotation(challenge: { _ in "challenge" }, post: { remote, _ in
                ["version": remote.version + 1, "key_epoch": remote.epoch, "skipped_openers": [SyncJSON]()]
            }, writeTransfer: { _ in throw SyncFailure.storage })
            XCTFail("A failed transfer write cannot finish the rotation")
        } catch SyncFailure.storage {}
        let interrupted = try XCTUnwrap(f.store.vault)
        XCTAssertEqual(interrupted.appKeyRotation, f.pending)
        XCTAssertEqual(SyncPlatformTransfer.status(in: interrupted, saved: item), .rotating)
        let restored = try SyncVault.decode(JSONEncoder().encode(interrupted))
        let restarted = SyncStore(vault: restored, persist: { state in
            if state.appKeyRotation == nil { XCTAssertEqual(item.secret, f.pending.secret) }
        })
        restarted.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return [:]
        }
        try await restarted.finishAppKeyRotation(challenge: { _ in
            XCTFail("The opener was already added")
            return ""
        }, post: { _, _ in
            XCTFail("Do not repeat the rekey")
            return [:]
        }, writeTransfer: { item = try SyncPlatformTransfer.Item($0) })
        let complete = try XCTUnwrap(restarted.vault)
        XCTAssertNil(complete.appKeyRotation)
        XCTAssertEqual(complete.remote?.appSecret, f.pending.secret)
        XCTAssertEqual(SyncPlatformTransfer.status(in: complete, saved: item), .ready)
        XCTAssertEqual(try SyncPlatformTransfer.status(in: complete, saved: SyncPlatformTransfer.Item(f.remote)), .needsWrite)
    }

    func testRetiredOrForeignTransferCannotBeRepublishedFromTheSourcePhone() throws {
        let f = try fixture()
        var state = try XCTUnwrap(f.store.vault)
        state.appKeyRotation = nil
        let saved = try SyncPlatformTransfer.Item(f.remote)
        XCTAssertEqual(SyncPlatformTransfer.status(in: state, saved: saved), .unavailable)
        var list = try state.list
        var openers = try list.syncObjects("openers")
        openers[0]["device"] = state.id
        list["openers"] = openers
        state.listBytes = try list.syncData
        XCTAssertEqual(SyncPlatformTransfer.status(in: state, saved: saved), .ready)
        var otherStore = f.remote
        otherStore.store = "https://other.example.org"
        XCTAssertEqual(try SyncPlatformTransfer.status(in: state, saved: SyncPlatformTransfer.Item(otherStore)), .needsWrite)
        let ref = "app-key/" + f.pending.retired
        state.skippedOpeners = [ref]
        XCTAssertEqual(SyncPlatformTransfer.status(in: state, saved: saved), .unavailable)
        state.skippedOpeners = nil
        try SyncDeviceRemoval.apply(to: &list, own: state.id, removing: nil, openers: [ref], now: SyncPlatform.now)
        try state.adopt(list, remote: f.remote)
        XCTAssertEqual(SyncPlatformTransfer.status(in: state, saved: saved), .unavailable)
        XCTAssertEqual(SyncPlatformTransfer.status(in: state, saved: nil), .unavailable)
    }

    func testAStaleOpenerAloneIsDroppedWithoutAddingAnother() async throws {
        let f = try fixture()
        // The new opener landed earlier, but the transferred one is still listed.
        var state = try XCTUnwrap(f.store.vault)
        let fresh = try SyncCrypto.appKey(f.pending.secret)
        var list = try state.list
        list["openers"] = try list.syncObjects("openers") + [["type": "app-key", "id": fresh.kid, "device": state.id,
            "added_at": SyncPlatform.now, "public_key": try SyncKEMKey.generate().publicKey.syncEncoded]]
        state.listBytes = try list.syncData
        try f.store.save(state)
        var posted = [SyncJSON]()
        try await f.store.finishAppKeyRotation(challenge: { _ in "c" }, post: { rotated, body in
            posted.append(body)
            return ["version": rotated.version + 1, "key_epoch": rotated.epoch, "skipped_openers": [SyncJSON]()]
        })
        let openers = try XCTUnwrap(posted.first).syncObjects("openers")
        XCTAssertEqual(openers.map { $0["id"] as? String }, [fresh.kid])
        XCTAssertNil(openers.first?["app_key"])
        XCTAssertNil(f.store.vault?.appKeyRotation)
    }

    func testARotationForAnotherRecordIsDroppedWithoutRequests() async throws {
        let f = try fixture(rotationRecord: try .syncRandom(16))
        try await f.store.finishAppKeyRotation(challenge: { _ in
            XCTFail("no request for another record")
            return ""
        }, post: { _, _ in
            XCTFail("no request for another record")
            return [:]
        })
        XCTAssertNil(f.store.vault?.appKeyRotation)
        XCTAssertEqual(f.store.vault?.remote?.appSecret, f.transferred)
    }

    func testThePlanSurvivesInTheVaultSnapshot() throws {
        let f = try fixture()
        let saved = try JSONEncoder().encode(try XCTUnwrap(f.store.vault))
        XCTAssertEqual(try SyncVault.decode(saved).appKeyRotation, f.pending)
    }
}
#endif

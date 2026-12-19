#if !os(tvOS)
import XCTest
@testable import Silo

/// A device registration whose PUT got no answer is kept in the vault and
/// settled by a forced read with its own provisional token.
@MainActor
final class SyncAttachRecoveryTests: XCTestCase {
    private struct Fixture {
        let store: SyncStore
        let pending: SyncPendingAttach
        let list: SyncJSON
    }

    /// A vault with no record yet, holding one unanswered registration.
    private func fixture(transfer: Bool = false) throws -> Fixture {
        var state = try SyncVault.fresh()
        let wrapSecret = try Data.syncRandom()
        let provisional = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16), token: .syncRandom(),
                                               wrappingKey: SyncKEMKey.generate().seed, listKey: .syncRandom(),
                                               epoch: 1, version: 4, appSecret: transfer ? .syncRandom() : nil)
        var list = try state.list
        list["wrap_secret"] = wrapSecret.syncEncoded
        list["devices"] = [try provisional.device(state.id)]
        list["version"] = try list.syncNumber("version") + 1
        let plan = transfer ? SyncAppKeyRotation(record: provisional.record, store: provisional.store,
                                                 retired: "transferred-kid", secret: try .syncRandom()) : nil
        let pending = SyncPendingAttach(attempt: UUID(), remote: provisional, deviceID: state.id, wrapSecret: wrapSecret,
                                        local: state.listBytes, transfer: plan)
        state.pendingAttach = pending
        return Fixture(store: SyncStore(vault: state, persist: { _ in }), pending: pending, list: list)
    }

    /// The record as the store answers the provisional token after the PUT landed.
    private func landed(_ f: Fixture, list: SyncJSON? = nil, wrapped: Bool = true) throws -> SyncJSON {
        let remote = f.pending.remote
        var response: SyncJSON = ["record_id": remote.record.syncEncoded, "version": remote.version + 1,
                                  "key_epoch": remote.epoch, "sealed_list": try remote.seal(list ?? f.list)]
        if wrapped {
            response["device_wrapped"] = try SyncCrypto.wrap(remote.listKey, for: remote.wrapping.publicKey, record: remote.record,
                                                              epoch: remote.epoch, secret: f.pending.wrapSecret).syncEncoded
        } else {
            response["device_wrapped"] = NSNull()
        }
        return response
    }

    func testAConfirmedRegistrationIsAdoptedOnceWithItsTransferPlan() async throws {
        let f = try fixture(transfer: true)
        XCTAssertFalse(f.store.canReceiveDevice)
        XCTAssertTrue(f.store.hasRetryableSyncWork)
        let response = try landed(f)
        let confirmed = try await f.store.resolvePendingAttach(read: { _ in response })
        XCTAssertTrue(confirmed)
        let state = try XCTUnwrap(f.store.vault)
        XCTAssertNil(state.pendingAttach)
        XCTAssertEqual(state.remote?.record, f.pending.remote.record)
        XCTAssertEqual(state.remote?.token, f.pending.remote.token)
        XCTAssertEqual(state.remote?.version, f.pending.remote.version + 1)
        XCTAssertEqual(state.id, f.pending.deviceID)
        // The rotation starts in the same save as the adoption.
        XCTAssertEqual(state.appKeyRotation, f.pending.transfer)
        XCTAssertEqual(try state.list.syncObjects("devices").count, 1)
        // Settled: a second call reads nothing.
        let again = try await f.store.resolvePendingAttach(read: { _ in
            XCTFail("no read once settled")
            return [:]
        })
        XCTAssertFalse(again)
    }

    func testRekeyBeforeInterruptedEnrollmentStillNeedsTokenPromotion() async throws {
        let f = try fixture()
        var state = try XCTUnwrap(f.store.vault)
        state.pendingAttach?.needsPromotion = true
        try f.store.save(state)
        var rotated = f.pending.remote
        var list = f.list
        _ = try rotated.rotate(&list)
        let copy = try rotated.deviceCopy(f.pending.wrapSecret)
        let snapshot: SyncJSON = try ["version": rotated.version + 1, "record_id": rotated.record.syncEncoded,
                                     "key_epoch": rotated.epoch, "device_wrapped": copy.syncString("wrapped"),
                                     "openers": [SyncJSON](), "sealed_list": rotated.seal(list)]
        var attempts = 0
        f.store.recordRequest = { remote, method, headers, body in
            XCTAssertEqual(method, "PUT")
            XCTAssertEqual(headers["If-Match"], #""5""#)
            let own = try XCTUnwrap(body?.syncObjects("add_devices").first)
            XCTAssertEqual(try own.syncString("token_hash"), remote.token.syncHash.syncEncoded)
            attempts += 1
            if attempts == 1 { throw SyncFailure.server(412) }
            return ["version": 6]
        }
        do {
            _ = try await f.store.resolvePendingAttach(read: { _ in snapshot })
            XCTFail("promotion was refused")
        } catch SyncFailure.server(412) {}
        XCTAssertNil(f.store.vault?.remote)
        XCTAssertNotNil(f.store.vault?.pendingAttach)
        let confirmed = try await f.store.resolvePendingAttach(read: { _ in snapshot })
        XCTAssertTrue(confirmed)
        XCTAssertEqual(f.store.vault?.remote?.version, 6)
        XCTAssertEqual(attempts, 2)
    }

    func testARegistrationTheStoreNeverTookIsCleared() async throws {
        for answer in ["no copy", "token refused", "device missing", "other wrap key"] {
            let f = try fixture(transfer: true)
            let read: @MainActor (SyncVault.Remote) async throws -> SyncJSON
            switch answer {
            case "no copy":
                let response = try landed(f, wrapped: false)
                read = { _ in response }
            case "token refused":
                read = { _ in throw SyncFailure.server(401) }
            case "device missing":
                var list = f.list
                list["devices"] = [SyncJSON]()
                let response = try landed(f, list: list)
                read = { _ in response }
            default:
                var list = f.list
                var device = try list.syncObjects("devices")[0]
                device["wrap_key"] = try SyncKEMKey.generate().publicKey.syncEncoded
                list["devices"] = [device]
                let response = try landed(f, list: list)
                read = { _ in response }
            }
            let confirmed = try await f.store.resolvePendingAttach(read: read)
            XCTAssertFalse(confirmed, answer)
            XCTAssertNil(f.store.vault?.pendingAttach, answer)
            XCTAssertNil(f.store.vault?.remote, answer)
            XCTAssertNil(f.store.vault?.appKeyRotation, answer)
            XCTAssertTrue(f.store.canReceiveDevice, answer)
        }
    }

    func testAnUnreachableStoreKeepsTheRegistrationAndBlocksNewEnrollment() async throws {
        let f = try fixture()
        do {
            _ = try await f.store.resolvePendingAttach(read: { _ in throw URLError(.notConnectedToInternet) })
            XCTFail("an unreachable store settles nothing")
        } catch {}
        XCTAssertEqual(f.store.vault?.pendingAttach, f.pending)
        XCTAssertFalse(f.store.canReceiveDevice)
        do {
            try await f.store.enable(at: SyncServices.selected.store)
            XCTFail("no new record while a registration is unresolved")
        } catch {}
        XCTAssertEqual(f.store.vault?.pendingAttach, f.pending)
    }

    func testLocalEditsMadeMeanwhileAreKeptAndPublished() async throws {
        let f = try fixture()
        var state = try XCTUnwrap(f.store.vault)
        var local = try state.list
        let now = SyncPlatform.now
        local["servers"] = [["server_id": "local-only", "name": "Local", "added_at": now, "sign_in": "password",
                             "addresses": [["url": "https://local.example.org", "source": "reached", "seen_at": now]],
                             "accounts": [SyncJSON]()] as SyncJSON]
        state.listBytes = try local.syncData
        try f.store.save(state)
        let response = try landed(f)
        let confirmed = try await f.store.resolvePendingAttach(read: { _ in response })
        XCTAssertTrue(confirmed)
        let adopted = try XCTUnwrap(f.store.vault)
        XCTAssertTrue(try adopted.list.syncObjects("servers").contains { $0["server_id"] as? String == "local-only" })
        XCTAssertNotNil(adopted.publication)
    }

    func testThePendingRegistrationSurvivesTheVaultSnapshot() throws {
        let f = try fixture(transfer: true)
        let saved = try JSONEncoder().encode(try XCTUnwrap(f.store.vault))
        XCTAssertEqual(try SyncVault.decode(saved).pendingAttach, f.pending)
    }
}
#endif

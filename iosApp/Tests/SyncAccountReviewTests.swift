#if !os(tvOS)
import CryptoKit
import XCTest
@testable import Silo

final class SyncAccountReviewTests: XCTestCase {
    func testCapacityAllowsRevocationButRejectsAnEditThatWouldPreventIt() throws {
        var list = try SyncVault.fresh().list
        let time = "2026-01-02T03:04:05.000Z"
        let ids = (0..<7000).map { (Data(count: 8) + Data.syncBE(UInt64($0))).syncEncoded }
        list["servers"] = [["server_id": "s", "accounts": [["account_id": "a", "retired_person_key_ids": ids]]]] as [SyncJSON]
        list["devices"] = [["id": "phone", "kind": "phone", "added_at": time]]
        list["padding"] = String(repeating: "a", count: 725_000)
        XCTAssertNoThrow(try SyncListCodec.pad(list.syncData))
        XCTAssertThrowsError(try SyncListCodec.admitted(list)) { XCTAssertEqual($0 as? SyncFailure, .tooLarge) }
        XCTAssertNoThrow(try SyncListCodec.admitted(list, revoking: true))
    }

    private func hosted() throws -> SyncVault {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: SyncKEMKey.generate().seed,
            listKey: .syncRandom(), epoch: 1, version: 1)
        var list = try state.list
        list["devices"] = [try remote.device(state.id)]
        try state.adopt(list, remote: remote)
        return state
    }

    private func response(_ state: SyncVault, list: SyncJSON, revoking: Bool = false) throws -> SyncJSON {
        let remote = try XCTUnwrap(state.remote)
        let wrap = try remote.deviceCopy(list.syncBytes("wrap_secret", 32))
        return try ["record_id": remote.record.syncEncoded, "key_epoch": 1, "version": 2,
                    "device_wrapped": wrap.syncString("wrapped"), "sealed_list": remote.seal(list, revoking: revoking)]
    }

    @MainActor
    func testOfflineRemovalSurvivesRestartAndConcurrentAccountAddition() async throws {
        var state = try hosted()
        var list = try state.list
        let time = "2026-01-02T03:04:05.000Z"
        var patch: SyncJSON = ["server_id": "s", "name": "Example", "address": "https://example.org",
                               "fields": ["account_id": "a"], "kid": "one", "at": time]
        try SyncStore.applyAccount(patch, list: &list, device: state.id)
        try state.adopt(list, remote: state.remote)
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, _, _, _ in throw URLError(.notConnectedToInternet) }
        try await store.removeFromSync(XCTUnwrap(store.accounts.first))
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.hasUnpublishedChanges)
        let restored = try JSONDecoder().decode(SyncVault.self, from: saved)
        let restarted = SyncStore(vault: restored, persist: { _ in })
        patch["fields"] = ["account_id": "b"]
        patch["kid"] = "two"
        try SyncStore.applyAccount(patch, list: &list, device: state.id)
        let answer = try response(state, list: list)
        var methods = [String]()
        restarted.recordRequest = { _, method, headers, _ in
            methods.append(method)
            if method == "GET" { return answer }
            XCTAssertEqual(headers["If-Match"], #""2""#)
            return ["version": 3]
        }
        try await restarted.refresh()
        XCTAssertEqual(methods, ["GET", "PUT"])
        XCTAssertEqual(restarted.accounts.map(\.account), ["b"])
        XCTAssertFalse(restarted.hasUnpublishedChanges)
    }

    @MainActor
    func testDeleteRequiresReviewedVersionAndDoesNotRepeatAnUncertainWrite() async throws {
        for refusal in [SyncFailure.server(412), .server(428), .server(503)] {
            let state = try hosted()
            let store = SyncStore(vault: state, persist: { _ in })
            let updated = try response(state, list: state.list)
            var methods = [String]()
            store.recordRequest = { _, method, headers, _ in
                methods.append(method)
                if method == "GET" { return updated }
                XCTAssertEqual(headers["If-Match"], #""1""#)
                throw refusal
            }
            do { try await store.delete(expectedVersion: 1); XCTFail("Deletion must be confirmed") }
            catch { XCTAssertEqual(error as? SyncFailure, refusal == .server(503) ? refusal : .changed) }
            do { try await store.delete(expectedVersion: 1); XCTFail("The old review expired") }
            catch SyncFailure.changed {}
            XCTAssertEqual(methods, ["DELETE", "GET"])
            XCTAssertEqual(store.vault?.remote?.version, 2)
            XCTAssertTrue(store.enabled)
        }
    }

    @MainActor
    func testDeleteResponseCannotDiscardConcurrentLocalWorkOrForgetKeys() async throws {
        var state = try hosted()
        state.keys["s/a"] = try SyncDeviceKey()
        let store = SyncStore(vault: state, persist: { _ in })
        var requests = [String]()
        store.recordRequest = { _, method, _, _ in
            requests.append(method)
            guard method == "DELETE" else { throw SyncFailure.server(404) }
            var latest = try XCTUnwrap(store.vault)
            latest.requireKeyCheck("s/a", join: "joined")
            try store.save(latest)
            return [:]
        }
        do { try await store.delete(stop: true, keepKeys: false); XCTFail("Stale completion") }
        catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.keyChecks?["s/a"], "joined")
        XCTAssertNotNil(store.vault?.keys["s/a"])
        XCTAssertEqual(store.vault?.uncertainDelete, 1)
        do { try await store.delete(); XCTFail("Must recheck first") }
        catch SyncFailure.server(404) {}
        XCTAssertEqual(requests, ["DELETE", "GET"])
    }

    @MainActor
    func testDeleteResponseCannotClearANewerKeyEpoch() async throws {
        let state = try hosted()
        let store = SyncStore(vault: state, persist: { _ in })
        let key = try Data.syncRandom()
        store.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "DELETE")
            var latest = try XCTUnwrap(store.vault)
            latest.remote?.epoch = 2
            latest.remote?.version = 2
            latest.remote?.listKey = key
            latest.uncertainDelete = nil
            try store.save(latest)
            return [:]
        }
        do { try await store.delete(); XCTFail("Stale completion") }
        catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.remote?.listKey, key)
        XCTAssertEqual(store.vault?.remote?.epoch, 2)
        XCTAssertNil(store.vault?.uncertainDelete)
    }

    @MainActor
    func testLostDeleteReplyAndMissingRecordNeverConfirmOrRepeatDeletion() async throws {
        var state = try hosted()
        state.keys["s/a"] = try SyncDeviceKey()
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        var methods = [String]()
        store.recordRequest = { _, method, _, _ in
            methods.append(method)
            if method == "DELETE" { throw URLError(.networkConnectionLost) }
            throw SyncFailure.server(404)
        }
        do { try await store.delete(stop: true, keepKeys: false, expectedVersion: 1); XCTFail("Missing response") }
        catch is URLError {}
        let restored = try JSONDecoder().decode(SyncVault.self, from: saved)
        XCTAssertNotNil(restored.keys["s/a"])
        XCTAssertEqual(restored.uncertainDelete, 1)
        let restarted = SyncStore(vault: restored, persist: { _ in })
        restarted.recordRequest = store.recordRequest
        do { try await restarted.delete(expectedVersion: 1); XCTFail("Missing record does not prove deletion") }
        catch SyncFailure.server(404) {}
        XCTAssertTrue(restarted.enabled)
        XCTAssertEqual(restarted.vault?.uncertainDelete, 1)

        // The separate, confirmed Turn Off Here action disengages only
        // this installation. It must not finish the unconfirmed stop.
        try restarted.turnOffHere()
        XCTAssertFalse(restarted.enabled)
        XCTAssertNil(restarted.vault?.uncertainDelete)
        XCTAssertNotNil(restarted.vault?.keys["s/a"])
        XCTAssertEqual(methods, ["DELETE", "GET", "GET"])
    }

    @MainActor
    func testDepartureStorageFailureSurvivesPendingWorkAndAnOfflineRefresh() async throws {
        var state = try hosted()
        let time = "2026-01-02T03:04:05.000Z"
        var jobs = [String: SyncDeparture]()
        for id in ["one", "two", "three"] {
            let account = try SyncAccount(server: ["server_id": "s", "addresses": [SyncJSON]()],
                                          account: ["account_id": id, "added_at": time])
            let job = SyncDeparture(account: account, epoch: UUID(), bindings: [], keys: [], own: "",
                                    detached: true, confirmedAt: time)
            jobs[job.id] = job
        }
        state.departures = jobs
        // Assign failures by attempt so dictionary iteration order is irrelevant.
        var attempts = 0
        let store = SyncStore(vault: state, persist: { _ in
            attempts += 1
            switch attempts {
            case 1: throw SyncFailure.changed
            case 2: throw SyncFailure.storage
            case 3: break
            default: throw SyncFailure.changed
            }
        })
        do {
            try await store.settleDepartures()
            XCTFail("Pending work masked the failed write")
        } catch SyncFailure.storage {}
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(store.pendingSignOuts.count, 2)
        try await store.settleDepartures()
        XCTAssertEqual(attempts, 5)
        XCTAssertEqual(store.pendingSignOuts.count, 2)

        let offline = SyncStore(vault: state, persist: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        offline.recordRequest = { _, _, _, _ in throw URLError(.notConnectedToInternet) }
        do {
            try await offline.reconcile()
            XCTFail("An offline refresh masked the failed write")
        } catch SyncFailure.storage {}
        XCTAssertEqual(offline.pendingSignOuts.count, 3)
    }

    @MainActor
    func testDeletionWaitsForConfirmedLogoutReceiptAfterRestart() async throws {
        var state = try hosted()
        let time = "2026-01-02T03:04:05.000Z"
        let member = try SyncAccount(server: ["server_id": "s", "addresses": [SyncJSON]()],
                                     account: ["account_id": "a", "added_at": time])
        let work = SyncDeparture(account: member, epoch: UUID(), bindings: [], keys: [], own: "",
                                 access: "session", detached: true, removedAt: time)
        var list = try state.list
        var removed = list.mergeMap("removed")
        removed["accounts"] = [["id": member.id, "at": time]]
        list["removed"] = removed
        try state.adopt(list, remote: state.remote)
        state.departures = [work.id: work]
        let confirmed = try XCTUnwrap(state.recordLogout(work).confirmedAt)
        let restored = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        let store = SyncStore(vault: restored, persist: { _ in })
        var methods = [String]()
        store.recordRequest = { _, method, _, _ in
            methods.append(method)
            throw URLError(.notConnectedToInternet)
        }
        // An offline receipt remains queued for a later settlement pass.
        try await store.settleDepartures()
        XCTAssertFalse(store.canTurnOffSync)
        do { try await store.delete(expectedVersion: 1); XCTFail("Receipt still pending") }
        catch SyncFailure.changed {}
        XCTAssertEqual(methods, ["PUT"])
        XCTAssertNil(store.vault?.uncertainDelete)
        XCTAssertEqual(store.vault?.departures?[work.id]?.confirmedAt, confirmed)

        store.recordRequest = { _, method, _, _ in
            methods.append(method)
            if method == "PUT" { return ["version": 2] }
            if method == "DELETE" { throw URLError(.networkConnectionLost) }
            throw SyncFailure.server(404)
        }
        try await store.settleDepartures()
        XCTAssertTrue(store.canTurnOffSync)
        do { try await store.delete(expectedVersion: 2); XCTFail("Missing deletion reply") }
        catch is URLError {}
        XCTAssertEqual(store.vault?.uncertainDelete, 2)
        try store.turnOffHere()
        XCTAssertFalse(store.enabled)
        XCTAssertEqual(methods, ["PUT", "PUT", "DELETE", "GET"])
    }

    @MainActor
    func testUncertainDeletionCannotDiscardUnpublishedAccountWork() throws {
        var state = try hosted()
        state.uncertainDelete = 1
        state.pending["s/a"] = Data("queued".utf8)
        let store = SyncStore(vault: state, persist: { _ in XCTFail("Must preserve pending work") })
        XCTAssertThrowsError(try store.turnOffHere()) { XCTAssertEqual($0 as? SyncFailure, .changed) }
        XCTAssertEqual(store.vault?.pending, state.pending)
        XCTAssertTrue(store.enabled)
    }

    @MainActor
    func testNewerRecordCannotReplaceCommittedListWithAnOlderList() async throws {
        var state = try hosted()
        var older = try state.list
        older["remote"] = "kept"
        let first = try response(state, list: older)
        var current = try state.list
        current["version"] = 3
        current["local"] = "kept"
        try state.adopt(current, remote: state.remote)
        var concurrent = try state.list
        concurrent["version"] = 5
        concurrent["concurrent"] = "kept"
        var winner = try response(state, list: concurrent)
        winner["version"] = 3
        var saved = [SyncVault]()
        let store = SyncStore(vault: state, persist: { saved.append($0) })
        var methods = [String]()
        store.recordRequest = { remote, method, headers, body in
            methods.append(method)
            if method == "GET" {
                if methods.count == 1 { return first }
                XCTAssertNil(headers["If-None-Match"])
                return winner
            }
            XCTAssertEqual(headers["If-Match"], methods.count == 2 ? #""2""# : #""3""#)
            let padded = try SyncCrypto.open(XCTUnwrap(body).syncBytes("sealed_list"), key: remote.listKey,
                                             aad: SyncCrypto.listAAD(remote.record, remote.epoch))
            let sent = try SyncMerge.decode(SyncListCodec.unpad(padded))
            XCTAssertEqual(try sent.syncData, saved.last?.listBytes)
            if methods.count == 2 { throw SyncFailure.server(412) }
            XCTAssertEqual(sent.mergeText("concurrent"), "kept")
            return ["version": 4]
        }
        try await store.refresh()
        XCTAssertEqual(methods, ["GET", "PUT", "GET", "PUT"])
        XCTAssertEqual(saved.map(\.publication), [.ordinary, .ordinary, nil])
        for snapshot in saved {
            let list = try snapshot.list
            XCTAssertGreaterThanOrEqual(try list.syncNumber("version"), 3)
            XCTAssertEqual(list.mergeText("local"), "kept")
            XCTAssertEqual(list.mergeText("remote"), "kept")
        }
        XCTAssertEqual(store.vault?.remote?.version, 4)
        XCTAssertFalse(store.hasUnpublishedChanges)
    }

    @MainActor
    func testDivergentListsAtTheSameVersionPreserveBothCopies() async throws {
        var state = try hosted()
        var incoming = try state.list
        incoming["remote"] = "kept"
        var local = try state.list
        local["local"] = "kept"
        try state.adopt(local, remote: state.remote)
        let answer = try response(state, list: incoming)
        var methods = [String]()
        let store = SyncStore(vault: state, persist: { _ in })
        store.recordRequest = { _, method, _, _ in
            methods.append(method)
            return method == "GET" ? answer : ["version": 3]
        }
        try await store.refresh()
        XCTAssertEqual(methods, ["GET", "PUT"])
        let merged = try XCTUnwrap(store.vault).list
        XCTAssertEqual(merged.mergeText("local"), "kept")
        XCTAssertEqual(merged.mergeText("remote"), "kept")
    }

    @MainActor
    func testStaleListDoesNotRestoreAuthorityOrResolveAnUncertainWrite() async throws {
        var state = try hosted()
        let older = try state.list
        var current = older
        current["version"] = 3
        try state.adopt(current, remote: state.remote)
        let remote = try XCTUnwrap(state.remote)
        for reason in ["token", "wrap", "removed", "epoch", "record", "delete", "recovery"] {
            var local = state
            var incoming = older
            var devices = try incoming.syncObjects("devices")
            switch reason {
            case "token": devices[0]["token_hash"] = try Data.syncRandom().syncEncoded
            case "wrap": devices[0]["wrap_key"] = try SyncKEMKey.generate().publicKey.syncEncoded
            case "removed":
                var removed = incoming.mergeMap("removed")
                removed["devices"] = [["id": state.id, "at": SyncPlatform.now]]
                incoming["removed"] = removed
            case "epoch": local.remote?.epoch = 2
            case "record": local.remote?.version = 3
            case "delete": local.uncertainDelete = 1
            case "recovery": local.pendingRecovery = .init(previous: nil, id: "new", record: remote.record, version: 1)
            default: XCTFail(reason)
            }
            incoming["devices"] = devices
            let reply = try response(state, list: incoming, revoking: reason == "removed")
            let store = SyncStore(vault: local, persist: { _ in XCTFail(reason) })
            store.recordRequest = { _, method, _, _ in
                XCTAssertEqual(method, "GET", reason)
                return reply
            }
            do { try await store.refresh(); XCTFail(reason) }
            catch SyncFailure.changed {}
            XCTAssertEqual(store.vault?.listBytes, local.listBytes, reason)
            XCTAssertEqual(store.vault?.remote?.version, local.remote?.version, reason)
            XCTAssertEqual(store.vault?.uncertainDelete, local.uncertainDelete, reason)
            XCTAssertEqual(store.vault?.pendingRecovery, local.pendingRecovery, reason)
        }
    }

    @MainActor
    func testStaleOpenerRemovalRequiresRekeyAfterRestartAndConflict() async throws {
        var state = try hosted()
        let id = try Data.syncRandom(16).syncEncoded
        var older = try state.list
        let opener: SyncJSON = ["type": "recovery", "id": id, "added_at": SyncPlatform.now,
                                "public_key": try SyncKEMKey.generate().publicKey.syncEncoded]
        older["openers"] = [opener]
        let first = try response(state, list: older)
        var current = older
        try SyncDeviceRemoval.apply(to: &current, own: state.id, removing: nil, openers: ["recovery/" + id], now: SyncPlatform.now)
        current["version"] = 3
        try state.adopt(current, remote: state.remote)
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return first
        }
        try await store.refresh(settle: false)
        let restored = try SyncVault.decode(saved)
        XCTAssertEqual(restored.publication, .rekey)
        let restarted = SyncStore(vault: restored, persist: { _ in })
        older["concurrent"] = "kept"
        var winner = try response(state, list: older)
        winner["version"] = 3
        var methods = [String]()
        restarted.recordRequest = { _, method, headers, _ in
            methods.append(method)
            guard method == "GET" else { XCTFail("PUT under the removed opener's key"); throw SyncFailure.changed }
            if methods.count == 1 {
                XCTAssertEqual(headers["If-None-Match"], #""2""#)
                return [:]
            }
            XCTAssertNil(headers["If-None-Match"])
            return winner
        }
        restarted.rekeyRequest = { rotated, body in
            methods.append("POST")
            XCTAssertEqual(rotated.headerForWrite["If-Match"], methods.count == 2 ? #""2""# : #""3""#)
            XCTAssertEqual(rotated.epoch, 2)
            XCTAssertTrue(try body.syncObjects("openers").isEmpty)
            let padded = try SyncCrypto.open(body.syncBytes("sealed_list"), key: rotated.listKey,
                                             aad: SyncCrypto.listAAD(rotated.record, rotated.epoch))
            let sent = try SyncMerge.decode(SyncListCodec.unpad(padded))
            XCTAssertEqual(sent.mergeMap("removed").mergeRows("openers").first?.mergeText("id"), "recovery/" + id)
            if methods.count == 2 { throw SyncFailure.server(412) }
            XCTAssertEqual(sent.mergeText("concurrent"), "kept")
            return ["version": 4, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
        }
        try await restarted.refresh()
        XCTAssertEqual(methods, ["GET", "POST", "GET", "POST"])
        XCTAssertEqual(restarted.vault?.remote?.epoch, 2)
        XCTAssertEqual(restarted.vault?.remote?.version, 4)
        XCTAssertFalse(restarted.hasUnpublishedChanges)
    }

    func testStaleTVRemovalRequiresRotationOnlyWhenItCouldHoldTheList() throws {
        for holdsKey in [false, true] {
            var state = try hosted()
            var incoming = try state.list
            var current = incoming
            var removed = current.mergeMap("removed")
            let row: SyncJSON = ["id": "tv", "kind": "tv", "at": SyncPlatform.now]
            removed["devices"] = [row]
            current["removed"] = removed
            current["version"] = 3
            if holdsKey {
                incoming["removed"] = removed
                let tv: SyncJSON = ["id": "tv", "kind": "tv", "added_at": SyncPlatform.now,
                                    "token_hash": try Data.syncRandom().syncEncoded]
                current["devices"] = try current.syncObjects("devices") + [tv]
            }
            try state.adopt(current, remote: state.remote)
            _ = try state.mergeForPublication(incoming)
            XCTAssertEqual(state.publication, holdsKey ? .rekey : .ordinary)
        }
    }

    @MainActor
    func testUnchangedReadStillUploadsAnOfflineChangeAfterRestart() async throws {
        var saved = Data()
        let store = SyncStore(vault: try hosted(), persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, _, _, _ in throw URLError(.timedOut) }
        try await store.edit(offline: true) { list, _ in list["future"] = "retained"; return [:] }
        let restarted = SyncStore(vault: try JSONDecoder().decode(SyncVault.self, from: saved), persist: { _ in })
        var methods = [String]()
        restarted.recordRequest = { _, method, headers, _ in
            methods.append(method)
            if method == "GET" {
                XCTAssertEqual(headers["If-None-Match"], #""1""#)
                return [:]
            }
            XCTAssertEqual(headers["If-Match"], #""1""#)
            return ["version": 2]
        }
        try await restarted.refresh()
        XCTAssertEqual(methods, ["GET", "PUT"])
        XCTAssertFalse(restarted.hasUnpublishedChanges)
        XCTAssertEqual(try restarted.vault?.list.mergeText("future"), "retained")
    }

    @MainActor
    func testMissedRemovalAndRejoinDetachesOnlyTheEarlierEpoch() throws {
        var state = try SyncVault.fresh()
        let old = "2026-01-02T03:04:05.000Z"
        var list = try state.list
        let entry: SyncJSON = ["account_id": "a", "added_at": old]
        let server: SyncJSON = ["server_id": "s", "added_at": old, "accounts": [entry], "addresses": [SyncJSON]()]
        list["servers"] = [server]
        try state.adopt(list, remote: nil)
        let account = try SyncAccount(server: server, account: entry)
        let epoch = UUID()
        state.keys[account.id] = try SyncDeviceKey()
        state.sessionEpochs = [account.id: epoch]
        try SyncStore.replaceMembership(account, in: &list, at: "2026-01-02T03:05:05.000Z")
        try state.adopt(list, remote: nil)
        XCTAssertNil(state.keys[account.id])
        XCTAssertNil(state.sessionEpochs?[account.id])
        XCTAssertEqual(state.departures?.values.first?.epoch, epoch)
        let freshEpoch = UUID()
        state.sessionEpochs?[account.id] = freshEpoch
        try state.adopt(list, remote: nil)
        XCTAssertEqual(state.sessionEpochs?[account.id], freshEpoch)
        XCTAssertEqual(state.departures?.values.first?.account.join, old)
    }

    @MainActor
    func testConfirmedPersonReplacementRetiresPriorKeyWithoutChangingJoin() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let original = try SyncSigningKey.generate()
        let replacement = try SyncSigningKey.generate()
        let time = "2026-01-02T03:04:05.000Z"
        let entry: SyncJSON = ["account_id": "a", "added_at": time, "uses_profiles": true,
            "person_key": original.seed.syncEncoded,
            "person_public_key": original.commitment.syncEncoded]
        let server: SyncJSON = ["server_id": "s", "added_at": time, "accounts": [entry], "addresses": [SyncJSON]()]
        list["servers"] = [server]
        try state.adopt(list, remote: nil)
        let account = try SyncAccount(server: server, account: entry)
        let fields = ["account_id": "a", "person_key": replacement.seed.syncEncoded,
                      "person_public_key": replacement.commitment.syncEncoded]
        let legacy: SyncJSON = ["server_id": "s", "address": "https://example.org", "prior": time,
            "at": "2026-01-02T03:05:05.000Z", "fields": fields, "kid": "new"]
        XCTAssertThrowsError(try SyncStore.verifiedReplacement(legacy, prior: account, held: "another-key"))
        var rejoined = legacy
        rejoined["prior"] = "2026-01-02T03:04:06.000Z"
        let held = replacement.kid
        XCTAssertThrowsError(try SyncStore.verifiedReplacement(rejoined, prior: account, held: held))
        let patch = try SyncStore.verifiedReplacement(legacy, prior: account, held: held)
        state.pending[account.id] = try patch.syncData
        state.pending["unrelated"] = Data()
        let store = SyncStore(vault: state, persist: { _ in })
        do { try await store.flushPending(); XCTFail("An unrelated corrupt patch must be reported") } catch {}
        XCTAssertNil(store.vault?.pending[account.id])
        XCTAssertEqual(store.accounts.first?.person, replacement.seed)
        XCTAssertEqual(store.accounts.first?.join, time)
        XCTAssertEqual(store.accounts.first?.consent, true)
        let row = try XCTUnwrap(store.servers.first?.mergeRows("accounts").first)
        XCTAssertEqual(row.mergeStrings("retired_person_key_ids"), [original.kid])
    }

    @MainActor
    func testServerCutoffKeepsActualDepartureAndIgnoresHistoryOnlyRows() async throws {
        let old = "2026-01-01T00:00:00.000Z"
        let left = "2026-01-02T00:00:00.000Z"
        let receipt = "2026-01-03T00:00:00.000Z"
        var state = try SyncVault.fresh()
        var list = try state.list
        let entry: SyncJSON = ["account_id": "b", "added_at": old]
        let server: SyncJSON = ["server_id": "s", "added_at": old, "accounts": [entry], "addresses": [SyncJSON]()]
        list["servers"] = [server]
        var marks = list.mergeMap("removed")
        let complete = ["id": "s/a", "at": left, "server_signout_at": receipt]
        let history = ["id": "s/c", "at": SyncMerge.earliest]
        marks["accounts"] = [complete, history]
        list["removed"] = marks
        try state.adopt(list, remote: nil)
        let store = SyncStore(vault: state, persist: { _ in })
        try await store.removeFromSync(store.accounts, server: "s")
        let direct = try XCTUnwrap(store.vault?.list)
        let floor = try XCTUnwrap(direct.mergeMap("removed").mergeRows("servers").first).syncString("at")
        var bare = direct
        var removed = bare.mergeMap("removed")
        removed["accounts"] = removed.mergeRows("accounts").filter { $0.mergeText("id") == "s/b" }
        bare["removed"] = removed
        for value in [direct, try SyncMerge.combine(local: list, remote: bare), try SyncMerge.combine(local: bare, remote: list)] {
            let rows = value.mergeMap("removed").mergeRows("accounts")
            let a = try XCTUnwrap(rows.first { $0.mergeText("id") == "s/a" })
            XCTAssertEqual(a.mergeText("at"), floor)
            XCTAssertEqual(a.departureTime, left)
            XCTAssertEqual(a.mergeText("server_signout_at"), receipt)
            XCTAssertEqual(rows.first { $0.mergeText("id") == "s/c" }?.departureTime, SyncMerge.earliest)
            var view = state
            try view.adopt(value, remote: nil)
            let pending = try SyncPage.pending(view)
            XCTAssertEqual(pending.compactMap { $0["account"] as? String }, ["b"])
            let again = SyncMerge.removal(a, ["id": "s/a", "at": "2099-01-01T00:00:00.000Z"], "accounts")
            XCTAssertNil(again["server_signout_at"])
            XCTAssertNil(again["departure_at"])
        }
        for invalid in [floor, "invalid", SyncMerge.earliest] {
            var malformed = direct
            removed["accounts"] = [["id": "s/a", "at": floor, "departure_at": invalid, "server_signout_at": receipt]]
            malformed["removed"] = removed
            XCTAssertThrowsError(try SyncMerge.normalize(malformed))
        }
    }

    @MainActor
    func testLegacyTVChecksEverySessionPageWithoutDeletingByDeviceID() async throws {
        let time = "2026-01-01T00:00:00.000Z"
        let account = try SyncAccount(server: ["server_id": "a", "addresses": [SyncJSON]()],
                                      account: ["account_id": "user", "added_at": time])
        let foreign = ["server_id": "b", "account_id": "user", "join_id": time,
                       "binding": Data(count: 32).syncEncoded]
        let owned = Data(repeating: 1, count: 32).syncEncoded
        for refs in [[SyncJSON](), [foreign as SyncJSON]] {
            var vault = try SyncVault.fresh()
            var list = try vault.list
            let member = ["account_id": "user", "added_at": time]
            let a: SyncJSON = ["server_id": "a", "addresses": [SyncJSON](), "accounts": [member]]
            let b: SyncJSON = ["server_id": "b", "addresses": [SyncJSON](), "accounts": [member]]
            list["servers"] = refs.isEmpty ? [a] : [a, b]
            let tv: SyncJSON = ["kind": "tv", "id": "screen", "servers": ["b"],
                                "tv_device_ids": ["legacy"], "tv_bindings": refs]
            list["devices"] = [tv]
            try vault.adopt(list, remote: nil)
            var accountRemoval = list
            try SyncStore.recordRemoval(account, in: &accountRemoval, at: time)
            try vault.adopt(accountRemoval, remote: nil)
            let reloaded = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(vault))
            let restored = try XCTUnwrap(reloaded.departures?.values.first)
            XCTAssertEqual(restored.legacyIDs, ["legacy"])
            XCTAssertTrue(restored.bindings.isEmpty)
            var requests = [String]()
            let done = try await SyncStore.checkPairing(bindings: restored.bindings, legacy: restored.legacyIDs) { method, path in
                requests.append(method + " " + path)
                if path.hasSuffix("?cursor=more") {
                    return ["items": [["id": UUID().uuidString, "device_id": "legacy"]]]
                }
                return ["items": [SyncJSON](), "page": ["next_cursor": "more", "has_more": true] as SyncJSON]
            }
            XCTAssertFalse(done)
            XCTAssertEqual(requests, ["GET /api/v2/auth/sessions", "GET /api/v2/auth/sessions?cursor=more"])
            var deviceVault = try SyncVault.fresh()
            try deviceVault.adopt(list, remote: nil)
            try SyncDeviceRemoval.apply(to: &list, own: deviceVault.id, removing: "screen",
                                        openers: [], now: time, cleanTV: true)
            try deviceVault.adopt(list, remote: nil)
            let restarted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(deviceVault))
            let store = SyncStore(vault: restarted, persist: { _ in })
            let removal = try XCTUnwrap(store.pendingTVRemovals.first)
            XCTAssertEqual(removal.servers["a"], ["a/legacy"])
            XCTAssertEqual(removal.deviceIDs, restored.legacyIDs)
            XCTAssertTrue(try removal.fingerprints(account).isEmpty)
            if !refs.isEmpty {
                let second = try SyncAccount(server: b, account: member)
                XCTAssertEqual(try removal.fingerprints(second), [Data(count: 32).syncEncoded])
            }
        }
        let ownedID = UUID().uuidString
        var deleted = [String]()
        let done = try await SyncStore.checkPairing(bindings: [owned], legacy: ["legacy"]) { method, path in
            if method == "DELETE" { deleted.append(path); return [:] }
            guard path.hasSuffix("/sessions") else { return ["items": [SyncJSON]()] }
            var sessions = [["id": UUID().uuidString, "device_id": "legacy"]]
            if deleted.isEmpty { sessions.append(["id": ownedID, "binding": owned]) }
            return ["items": sessions]
        }
        XCTAssertFalse(done)
        XCTAssertEqual(deleted, ["/api/v2/auth/sessions/" + ownedID])
        let unknown = try await SyncStore.checkPairing(bindings: [], legacy: []) { _, _ in ["items": [SyncJSON]()] }
        XCTAssertFalse(unknown)
    }

    func testReplayedSettlementRejectsNewerDevicePastAndPlayerReopenings() throws {
        let time = "2026-01-01T00:00:00.000Z"
        let a = ["account_id": "a", "added_at": time]
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](), "accounts": [a]]
        let account = try SyncAccount(server: server, account: a)
        let key = ["server_id": "s", "account_id": "a", "kid": "lost"]
        let past = ["server_id": "s", "account_id": "a", "kid": "past", "added_at": time]
        let grant = ["server_id": "s", "account_id": "a", "id": "app", "issued_at": time]
        var list = try SyncVault.fresh().list
        list["servers"] = [server]
        list["devices"] = [["id": "phone", "past_keys": [past]] as SyncJSON]
        var removed = list.mergeMap("removed")
        removed["devices"] = [["id": "old", "at": time, "keys": [key]] as SyncJSON]
        removed["apps"] = [["id": "app", "at": time, "revocations": [grant]] as SyncJSON]
        list["removed"] = removed
        let snapshot = try SyncDeviceWork(account, list: list)
        let reopened = "2026-01-02T00:00:00.000Z"
        removed["devices"] = [["id": "old", "at": time, "keys": [key], "reopened": ["lost": reopened]] as SyncJSON]
        var peerPast = past
        peerPast["reopened_at"] = reopened
        list["devices"] = [["id": "phone", "past_keys": [peerPast]] as SyncJSON]
        var peerGrant = grant
        peerGrant["reopened_at"] = reopened
        removed["apps"] = [["id": "app", "at": time, "revocations": [peerGrant]] as SyncJSON]
        list["removed"] = removed
        for kid in ["lost", "past", "app"] {
            XCTAssertThrowsError(try snapshot.updateMarks(in: &list, ids: [kid], done: true))
        }
        let latest = try SyncDeviceWork(account, list: list)
        XCTAssertTrue(latest.hasPending)
        XCTAssertTrue(try latest.updateMarks(in: &list, ids: ["lost", "past", "app"], done: true))
        XCTAssertFalse(try SyncDeviceWork(account, list: list).hasPending)
    }

    @MainActor
    func testDepartureRepeatsGrantCheckAfterPeerReopensDuringRead() async throws {
        var state = try SyncVault.fresh()
        let time = "2026-01-01T00:00:00.000Z"
        let a = ["account_id": "a", "added_at": time]
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](), "accounts": [a]]
        let account = try SyncAccount(server: server, account: a)
        var list = try state.list
        list["servers"] = [server]
        list["apps"] = [["id": "grant", "servers": ["s"], "account_id": "a", "added_at": time] as SyncJSON]
        try state.adopt(list, remote: nil)
        try SyncStore.recordRemoval(account, in: &list, at: time)
        try state.adopt(list, remote: nil)
        let work = try XCTUnwrap(state.departures?.values.first)
        let store = SyncStore(vault: state, persist: { _ in })
        do {
            _ = try await store.settleDepartingApps(work) { method, _ in
                XCTAssertEqual(method, "GET")
                var removed = list.mergeMap("removed")
                var apps = removed.mergeRows("apps")
                var jobs = apps[0].mergeRows("revocations")
                jobs[0]["reopened_at"] = "2026-01-02T00:00:00.000Z"
                apps[0]["revocations"] = jobs
                removed["apps"] = apps
                list["removed"] = removed
                try state.adopt(list, remote: nil)
                try store.save(state)
                return ["devices": [SyncJSON]()]
            }
            XCTFail("The previous read expired")
        } catch SyncFailure.changed {}
        let persisted = try XCTUnwrap(store.vault)
        XCTAssertEqual(try work.pendingApps(in: persisted.list), ["grant": time])
        let done = try await store.settleDepartingApps(work) { _, _ in ["devices": [SyncJSON]()] }
        XCTAssertTrue(done)
    }

    @MainActor
    func testPaginationDiscardsMatchesWhenDepartureAuthorityChanges() async throws {
        let account = try SyncAccount(server: ["server_id": "s", "addresses": [SyncJSON]()],
                                      account: ["account_id": "a"])
        let work = SyncDeparture(account: account, epoch: UUID(), bindings: ["pair"], keys: [], own: "", access: "old")
        var state = try SyncVault.fresh()
        state.departures = [work.id: work]
        let authority = try SyncPairingAuthority(state: state, account: account,
                                                 headers: ["Authorization": "Bearer old"], departure: work)
        var calls = [String]()
        do {
            _ = try await SyncStore.checkPairing(bindings: work.bindings, legacy: nil,
                                                 validate: { try authority.validate(state) }) { method, path in
                calls.append(method)
                if path.contains("?cursor=") {
                    state.departures?[work.id]?.access = "new"
                    return ["items": [SyncJSON]()]
                }
                return ["items": [["binding": "pair", "id": UUID().uuidString]], "page": ["next_cursor": "more"]]
            }
            XCTFail("A stale read cannot settle")
        } catch SyncFailure.changed {}
        XCTAssertEqual(calls, ["GET", "GET"])
    }

    @MainActor
    func testUnresolvedRevocationsBlockReplacementAndSerializeThroughReadback() async throws {
        var state = try SyncVault.fresh()
        let time = "2026-01-01T00:00:00.000Z"
        let entry = ["account_id": "a", "added_at": time]
        let server: SyncJSON = ["server_id": "s", "accounts": [entry], "addresses": [SyncJSON]()]
        let member = try SyncAccount(server: server, account: entry)
        var list = try state.list
        list["servers"] = [server]
        var removed = list.mergeMap("removed")
        let key = ["server_id": "s", "account_id": "a", "kid": "lost"]
        removed["devices"] = [["id": "old", "at": time, "keys": [key], "reopened": ["lost": time]] as SyncJSON]
        list["removed"] = removed
        try state.adopt(list, remote: nil)
        state.revocationChecks = [member.id: member.join]
        let store = SyncStore(vault: state, persist: { _ in })
        let row = ["id": UUID().uuidString, "kid": "lost", "kind": "device", "status": "active"]
        let live: SyncJSON = ["devices": [row]]
        let absent: SyncJSON = ["devices": [SyncJSON]()]
        var overlapped = false
        func conflictingRead() async throws {
            do {
                _ = try await store.readCheckedKeys(member) { _, _ in
                    overlapped = true
                    return live
                }
                XCTFail("Each caller needs a fresh read")
            } catch SyncFailure.changed {}
        }
        do {
            _ = try await store.readCheckedKeys(member) { method, _ in
                if method == "GET" { return live }
                XCTAssertEqual(method, "DELETE")
                throw SyncFailure.server(503)
            }
            XCTFail("A failed deletion cannot authorize replacement")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.listBytes, state.listBytes)
        XCTAssertEqual(store.vault?.revocationChecks, state.revocationChecks)
        var methods = [String]()
        do {
            _ = try await store.readCheckedKeys(member, settling: true) { method, _ in
                methods.append(method)
                try await conflictingRead()
                return live
            }
            XCTFail("The restored key is still active on readback")
        } catch SyncFailure.changed {}
        XCTAssertEqual(methods, ["GET", "DELETE", "GET"])
        XCTAssertTrue(store.hasRetryableRemovalWork)
        _ = try await store.readCheckedKeys(member, settling: true) { method, _ in
            XCTAssertEqual(method, "GET")
            try await conflictingRead()
            return absent
        }
        XCTAssertFalse(overlapped)
        XCTAssertFalse(store.hasRetryableRemovalWork)
        // After the prior write, a new observation can reopen the paid job.
        do {
            _ = try await store.readCheckedKeys(member) { method, _ in
                if method == "GET" { return live }
                throw SyncFailure.server(503)
            }
            XCTFail("The restored key must be checked again")
        } catch SyncFailure.changed {}
        XCTAssertTrue(store.hasRetryableRemovalWork)
        XCTAssertEqual(store.vault?.revocationChecks?[member.id], member.join)
        _ = try await store.readCheckedKeys(member) { _, _ in absent }
        XCTAssertTrue(store.hasRetryableRemovalWork)
    }

    @MainActor
    func testSettledHistoryStaysIdleUntilKeyReadOrLocalRecheck() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let time = "2026-01-01T00:00:00.000Z"
        let person = try SyncSigningKey.generate()
        let member = ["account_id": "a", "added_at": time, "person_key": person.seed.syncEncoded,
                      "person_public_key": person.commitment.syncEncoded]
        let server: SyncJSON = ["server_id": "s", "accounts": [member], "addresses": [SyncJSON]()]
        list["servers"] = [server]
        let account = try SyncAccount(server: server, account: member)
        var removed = list.mergeMap("removed")
        let key = ["server_id": "s", "account_id": "a", "kid": "lost"]
        let device: SyncJSON = ["id": "old", "at": time, "keys": [key], "settled": ["lost": time]]
        let grant = ["id": "player", "server_id": "s", "account_id": "a", "issued_at": time, "settled_at": time]
        removed["devices"] = [device]
        removed["apps"] = [["id": "player", "at": time, "revocations": [grant]] as SyncJSON]
        list["removed"] = removed
        try state.adopt(list, remote: nil)
        let work = try SyncDeviceWork(account, list: list)
        let store = SyncStore(vault: state, persist: { _ in })
        XCTAssertFalse(work.needsSettlement(in: state))
        XCTAssertFalse(store.hasRetryableRemovalWork)
        state.requireKeyCheck(account.id, join: account.join)
        XCTAssertTrue(work.needsSettlement(in: state))
        let restored: SyncJSON = ["devices": [["kid": "lost", "status": "pending"], ["kid": "player", "status": "active"],
                                                ["kid": "unrelated", "status": "active"]]]
        let live = try Set(work.liveRevocations(in: restored).map { try $0.syncString("kid") })
        XCTAssertEqual(live, ["lost", "player"])
        try store.rememberRevocations(work, pending: true)
        XCTAssertTrue(try work.updateMarks(in: &list, ids: live, done: false))
        XCTAssertTrue(try SyncDeviceWork(account, list: list).hasPending)
        // The store still holds the settled copy, as after a merge with a faster clock.
        let saved = try JSONEncoder().encode(XCTUnwrap(store.vault))
        let restart = try JSONDecoder().decode(SyncVault.self, from: saved)
        let retry = SyncStore(vault: restart, persist: { _ in })
        XCTAssertTrue(retry.hasRetryableRemovalWork)
        try retry.rememberRevocations(work, pending: false)
        XCTAssertFalse(retry.hasRetryableRemovalWork)
    }

    @MainActor
    func testConcurrentDepartureSharesSessionThroughRotationAndReleasesFailure() async throws {
        let store = SyncStore(vault: try SyncVault.fresh(), persist: { _ in })
        var runs = [String]()
        var release: CheckedContinuation<Void, Never>?
        let first = Task { @MainActor in
            try await SyncDepartureFlights.run(store: store, scope: "s/a/join/session") {
                runs.append("rotate")
                await withCheckedContinuation { release = $0 }
                throw SyncFailure.unavailable
            }
        }
        while release == nil { await Task.yield() }
        let duplicate = Task { @MainActor in
            try await SyncDepartureFlights.run(store: store, scope: "s/a/join/session") {
                runs.append("duplicate")
            }
        }
        try await SyncDepartureFlights.run(store: store, scope: "s/a/join/replacement") {
            runs.append("replacement")
        }
        release?.resume()
        for call in [first, duplicate] {
            do { try await call.value; XCTFail("Both callers must receive the failure") }
            catch SyncFailure.unavailable {}
        }
        try await SyncDepartureFlights.run(store: store, scope: "s/a/join/session") { runs.append("retry") }
        XCTAssertEqual(runs, ["rotate", "replacement", "retry"])
    }

    @MainActor
    func testOfflineDepartureRevokesLatePlayerBeforeAcceptingPeerSignout() async throws {
        var state = try hosted()
        let joined = "2026-01-01T00:00:00.000Z"
        let removed = "2026-01-02T00:00:00.000Z"
        let granted = SyncPlatform.now
        let a = ["account_id": "a", "added_at": joined]
        let b = ["account_id": "b", "added_at": joined]
        var server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](), "accounts": [a, b]]
        let account = try SyncAccount(server: server, account: a)
        var peer = try state.list
        peer["servers"] = [server]
        let other: SyncJSON = ["id": "other", "servers": ["s"], "account_id": "b", "added_at": joined]
        let legacy: SyncJSON = ["id": "legacy", "servers": ["s", "t"], "account_id": "a", "added_at": joined]
        peer["apps"] = [other, legacy]
        try state.adopt(peer, remote: state.remote)
        var offline = peer
        try SyncStore.recordRemoval(account, in: &offline, at: removed)
        state.publication = .removal
        try state.adopt(offline, remote: state.remote)
        let scope = try XCTUnwrap(state.departures?.keys.first)
        state.departures?[scope]?.sharedDone = true
        state.departures?[scope]?.confirmedAt = removed
        let previous = try XCTUnwrap(state.departures?[scope])
        let late: SyncJSON = ["id": "late", "servers": ["s"], "account_id": "a", "added_at": granted]
        peer["apps"] = [other, legacy, late]
        let incoming = try response(state, list: peer)
        let decoded = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        var saved = Data()
        let store = SyncStore(vault: decoded, persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, method, headers, _ in
            if method == "GET" { return incoming }
            XCTAssertEqual(method, "PUT")
            XCTAssertEqual(headers["If-Match"], #""2""#)
            return ["version": 3]
        }
        try await store.refresh()
        XCTAssertFalse(store.hasUnpublishedChanges)
        XCTAssertEqual(store.accounts.map(\.account), ["b"])
        let work = try XCTUnwrap(store.vault?.departures?[scope])
        XCTAssertFalse(work.sameWork(as: previous))
        XCTAssertNil(work.sharedDone)
        XCTAssertNil(work.confirmedAt)
        XCTAssertEqual(work.grants, ["late": granted])
        let early = try await store.settleDepartingApps(work) { method, _ in
            XCTAssertEqual(method, "GET")
            return ["devices": [SyncJSON]()]
        }
        XCTAssertFalse(early)

        var restarted = try JSONDecoder().decode(SyncVault.self, from: saved)
        func peerReceipt(_ list: SyncJSON) -> SyncJSON {
            var copy = list
            var history = copy.mergeMap("removed")
            var marks = history.mergeRows("accounts")
            marks[0]["server_signout_at"] = SyncPlatform.now
            history["accounts"] = marks
            copy["removed"] = history
            return copy
        }
        var returned = try peerReceipt(restarted.list)
        let newJoin = SyncDeviceWork.formatter.string(from: Date().addingTimeInterval(60))
        server["accounts"] = [["account_id": "a", "added_at": newJoin], b]
        returned["servers"] = [server]
        let fresh: SyncJSON = ["id": "fresh", "servers": ["s"], "account_id": "a", "added_at": newJoin]
        returned["apps"] = returned.mergeRows("apps") + [fresh]
        try restarted.adopt(returned, remote: restarted.remote)
        let pending = try XCTUnwrap(restarted.departures?[scope])
        XCTAssertEqual(try pending.pendingApps(in: restarted.list), ["late": granted])
        XCTAssertNil(try restarted.list.mergeMap("removed").mergeRows("accounts").first?["server_signout_at"])
        let retry = SyncStore(vault: restarted, persist: { _ in })
        retry.recordRequest = { remote, method, _, _ in
            if method == "GET" { return [:] }
            XCTAssertEqual(method, "PUT")
            return ["version": remote.version + 1]
        }
        XCTAssertTrue(retry.hasUnpublishedChanges)
        try await retry.refresh()
        XCTAssertFalse(retry.hasUnpublishedChanges)
        let id = UUID().uuidString
        var calls = [String]()
        let done = try await retry.settleDepartingApps(pending) { method, path in
            calls.append(method)
            if method == "DELETE" {
                XCTAssertEqual(path, "/api/v2/auth/keys/devices/" + id)
                return [:]
            }
            var keys = [["kid": "fresh", "id": UUID().uuidString, "kind": "app", "enrolled_by": "grant"]]
            if calls.count == 1 { keys.append(["kid": "late", "id": id, "kind": "app", "enrolled_by": "grant"]) }
            return ["devices": keys]
        }
        XCTAssertTrue(done)
        XCTAssertEqual(calls, ["GET", "DELETE", "GET"])
        var final = try XCTUnwrap(retry.vault)
        XCTAssertEqual(try final.list.mergeRows("apps").map { $0.mergeText("id") }.sorted(), ["fresh", "legacy", "other"])
        try final.adopt(peerReceipt(final.list), remote: final.remote)
        XCTAssertNil(final.departures?[scope])
    }

    @MainActor
    func testRotatedTVStillBlocksLegacyDepartureAfterRestart() async throws {
        let at = "2026-01-01T00:00:00.000Z"
        let member = ["account_id": "user", "added_at": at]
        let a: SyncJSON = ["server_id": "a", "addresses": [SyncJSON](), "accounts": [member]]
        let b: SyncJSON = ["server_id": "b", "addresses": [SyncJSON](), "accounts": [member]]
        let account = try SyncAccount(server: a, account: member)
        let binding = Data(count: 32).syncEncoded
        let ref = ["server_id": "b", "account_id": "user", "join_id": at, "binding": binding]
        for oldWriter in [false, true] {
            var state = try SyncVault.fresh()
            var list = try state.list
            list["servers"] = [a, b]
            let tv: SyncJSON = ["kind": "tv", "id": "screen", "token_hash": binding,
                                "tv_device_ids": ["legacy"], "tv_bindings": [ref]]
            list["devices"] = [tv]
            try state.adopt(list, remote: nil)
            try SyncDeviceRemoval.apply(to: &list, own: state.id, removing: "screen", openers: [], now: at)
            var removed = list.mergeMap("removed")
            var row = try XCTUnwrap(removed.mergeRows("devices").first)
            XCTAssertNil(row["kind"])
            XCTAssertEqual(row.mergeText("display_kind"), "tv")
            if oldWriter {
                row["display_kind"] = nil
                removed["devices"] = [row]
                list["removed"] = removed
            }
            try state.adopt(list, remote: nil)
            state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
            let pending = try XCTUnwrap(SyncStore(vault: state, persist: { _ in }).pendingTVRemovals.first)
            XCTAssertEqual(try pending.fingerprints(SyncAccount(server: b, account: member)), [binding])
            XCTAssertEqual(pending.servers["a"], ["a/legacy"])
            try SyncStore.recordRemoval(account, in: &list, at: at)
            try state.adopt(list, remote: nil)
            let restart = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
            let work = try XCTUnwrap(restart.departures?.values.first)
            XCTAssertEqual(work.legacyIDs, ["legacy"])
            XCTAssertTrue(work.bindings.isEmpty)
            let done = try await SyncStore.checkPairing(bindings: work.bindings, legacy: work.legacyIDs) { method, _ in
                XCTAssertEqual(method, "GET")
                return ["items": [["id": UUID().uuidString, "device_id": "legacy"]]]
            }
            XCTAssertFalse(done)
        }
    }

    @MainActor
    func testOfflineDepartureLearnsLaterTVAndKeyWithoutInheritingTheRejoin() throws {
        let joined = "2026-01-01T00:00:00.000Z"
        let removal = "2026-01-03T00:00:00.000Z"
        let rejoined = "2026-01-04T00:00:00.000Z"
        let oldBinding = Data(repeating: 1, count: 32).syncEncoded
        let newBinding = Data(repeating: 2, count: 32).syncEncoded
        let entry: SyncJSON = ["account_id": "a", "added_at": joined]
        let server: SyncJSON = ["server_id": "s", "added_at": joined, "accounts": [entry], "addresses": [SyncJSON]()]
        let account = try SyncAccount(server: server, account: entry)
        for hasEpoch in [true, false] {
            var state = try SyncVault.fresh()
            var original = try state.list
            original["servers"] = [server]
            try state.adopt(original, remote: nil)
            if hasEpoch { state.sessionEpochs = [account.id: UUID()] }
            var offline = original
            try SyncStore.recordRemoval(account, in: &offline, at: removal)
            state.publication = .removal
            try state.adopt(offline, remote: nil)
            let key = try XCTUnwrap(state.departures?.keys.first)
            state.departures?[key]?.sharedDone = true
            state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
            var later = original
            let refs = [["server_id": "s", "account_id": "a", "join_id": joined, "binding": oldBinding]]
            let inbox: SyncJSON = ["id": Data(count: 32).syncEncoded, "key": Data(count: 32).syncEncoded,
                                   "last_note": 0, "last_entry": 0, "used_fingerprints": [String](), "fingerprints": [String]()]
            var tv: SyncJSON = ["id": "tv", "kind": "tv", "inbox": inbox, "tv_bindings": refs]
            let peer: SyncJSON = ["id": "peer", "keys": [["server_id": "s", "account_id": "a",
                                                          "kid": "old-key", "added_at": joined]]]
            later["devices"] = [tv, peer]
            let merged = try SyncMerge.combine(local: state.list, remote: later)
            try state.adopt(merged, remote: nil)
            let work = try XCTUnwrap(state.departures?[key])
            XCTAssertEqual(work.bindings, [oldBinding])
            XCTAssertEqual(work.keys, ["old-key"])
            XCTAssertNil(work.sharedDone)
            XCTAssertEqual(work.epoch != nil, hasEpoch)
            let notices = try state.list.mergeMap("removed").mergeRows("accounts").first?.mergeRows("tv_notices")
            XCTAssertEqual(notices?.first?.mergeText("join_id"), joined)
            var next = try state.list
            var returned = server
            returned["accounts"] = [["account_id": "a", "added_at": rejoined]]
            next["servers"] = [returned]
            tv["tv_bindings"] = [["server_id": "s", "account_id": "a", "join_id": rejoined, "binding": newBinding]]
            let fresh: SyncJSON = ["id": "peer", "keys": [["server_id": "s", "account_id": "a",
                                                           "kid": "new-key", "added_at": rejoined]]]
            next["devices"] = [tv, fresh]
            try state.adopt(next, remote: nil)
            XCTAssertEqual(state.departures?[key]?.bindings, [oldBinding])
            XCTAssertEqual(state.departures?[key]?.keys, ["old-key"])
            XCTAssertNil(state.departures?[key]?.legacyIDs)
        }
    }

    func testScopedConfirmationDoesNotTransferToLaterRemoval() throws {
        let early = "2026-01-02T03:04:05.000Z"
        let late = "2026-01-02T03:05:05.000Z"
        let notice: SyncJSON = ["tv_id": "tv", "inbox_id": "box", "server_id": "s", "account_id": "a",
                                "issued_at": early, "join_id": early, "delivered_position": 4]
        var duplicate = notice
        duplicate["delivered_position"] = 7
        duplicate["settled_at"] = late
        let first: SyncJSON = ["id": "s/a", "at": early, "server_signout_at": late, "tv_notices": [notice]]
        let other: SyncJSON = ["id": "s/a", "at": early, "tv_notices": [duplicate]]
        for result in [SyncMerge.removal(first, other, "accounts"), SyncMerge.removal(other, first, "accounts")] {
            XCTAssertEqual(result.mergeText("server_signout_at"), late)
            let merged = try XCTUnwrap(result.mergeRows("tv_notices").first)
            XCTAssertEqual(merged["delivered_position"] as? Int, 4)
            XCTAssertEqual(merged.mergeText("settled_at"), late)
            let later = SyncMerge.removal(result, ["id": "s/a", "at": late], "accounts")
            XCTAssertNil(later["server_signout_at"])
        }
    }

    @MainActor
    func testPasswordOnlyAccountCreatesNoDeviceKeyOrGrant() throws {
        var state = try SyncVault.fresh().list
        let patch: SyncJSON = ["server_id": "s", "name": "Example", "address": "https://example.org",
                               "fields": ["account_id": "a", "role": "user"], "password": true,
                               "at": "2026-01-02T03:04:05.000Z"]
        try SyncStore.applyAccount(patch, list: &state, device: "phone")
        let servers = try state.syncObjects("servers")
        XCTAssertEqual(servers.first?.mergeText("sign_in"), "password")
        XCTAssertEqual(try SyncAccount.all(servers).map(\.account), ["a"])
        XCTAssertTrue(state.mergeRows("devices").isEmpty)
        let targets = try SyncGrantTarget.choices(servers)
        XCTAssertEqual(targets.count, 1)
        XCTAssertNil(targets.first?.key)
        XCTAssertNil(targets.first?.account)
    }

    func testPersonReplacementConsentIsScopedToTheObservedKeyLoginAndJoin() throws {
        let epoch = UUID()
        let review = SyncReplacement.Review(scope: "s/a", epoch: epoch, join: "first", serverKey: "held")
        XCTAssertNil(try SyncReplacement.decision("mine", proposed: "mine", scope: "s/a", epoch: epoch,
                                                   join: "first", confirmed: nil))
        XCTAssertEqual(try SyncReplacement.decision("held", proposed: "fresh", scope: "s/a", epoch: epoch,
                                                     join: "first", confirmed: review), review)
        for changed in [("new", "s/a", epoch, "first"), ("held", "s/b", epoch, "first"),
                        ("held", "s/a", UUID(), "first"), ("held", "s/a", epoch, "later")] {
            XCTAssertThrowsError(try SyncReplacement.decision(changed.0, proposed: "fresh", scope: changed.1,
                                                                epoch: changed.2, join: changed.3, confirmed: review)) {
                XCTAssertEqual($0 as? SyncFailure, .personKeyConflict)
            }
        }
    }

    func testAccountLabelSeparatesOnlyNonemptyNames() throws {
        let origin = "https://example.org"
        XCTAssertEqual(SyncAccount.label(username: nil, server: origin), origin)
        XCTAssertEqual(SyncAccount.label(username: " \n ", server: origin), origin)
        XCTAssertEqual(SyncAccount.label(username: "sam", server: origin), "sam · https://example.org")
        let row = try SyncAccount(server: ["server_id": "s", "name": "", "addresses": [SyncJSON]()],
                                  account: ["account_id": "a", "name": "sam", "added_at": "2026-01-02T03:04:05Z"])
        XCTAssertEqual(row.displayLabel, "sam · s")
    }

    func testReviewComparesMicrosecondsAndDistinguishesMissingTime() throws {
        let check = SyncAccountReview.Reason.check
        let saved = "2026-01-02T03:04:05.123000Z"
        XCTAssertNil(try check(saved, "2026-01-02T03:04:05.123Z", true))
        XCTAssertEqual(try check(saved, "2026-01-02T03:04:05.123001Z", false), .reused)
        XCTAssertEqual(try check(nil, saved, true), .uncertain)
        XCTAssertEqual(try check(saved, nil, true), .uncertain)
        XCTAssertNil(try check(nil, saved, false))
        XCTAssertThrowsError(try check(saved, "malformed", true))
    }

    @MainActor
    func testReplacementExcludesStaleProfileChoiceAndRetiresPersonKey() throws {
        let old = "2026-01-02T03:04:05.000Z"
        let now = "2026-01-02T03:05:05.000Z"
        let key = try SyncSigningKey.generate()
        let account: SyncJSON = [
            "account_id": "a", "added_at": old, "uses_profiles": true, "profile_selection": ["p"],
            "person_key": key.seed.syncEncoded, "person_public_key": key.commitment.syncEncoded
        ]
        let server: SyncJSON = ["server_id": "s", "added_at": old, "addresses": [SyncJSON](), "accounts": [account]]
        let prior = try SyncAccount(server: server, account: account)
        var stale = try SyncVault.fresh().list
        stale["servers"] = [server]
        var updated = stale
        let fresh = try SyncSigningKey.generate()
        let fields: SyncJSON = [
            "account_id": "a", "name": "New member", "person_key": fresh.seed.syncEncoded,
            "person_public_key": fresh.commitment.syncEncoded
        ]
        let patch: SyncJSON = [
            "server_id": "s", "address": "https://example.org", "at": now, "prior": old, "replace": true,
            "reviewed": try JSONEncoder().encode(prior).syncEncoded, "fields": fields, "kid": Data(count: 16).syncEncoded
        ]
        try SyncStore.applyAccount(patch, list: &updated, device: "test")
        try SyncStore.applyAccount(patch, list: &updated, device: "test")
        let merged = try SyncMerge.combine(local: updated, remote: stale)
        let row = try XCTUnwrap(merged.mergeRows("servers").first?.mergeRows("accounts").first)
        XCTAssertEqual(row["added_at"] as? String, now)
        XCTAssertNil(row["uses_profiles"])
        XCTAssertNil(row["profile_selection"])
        XCTAssertEqual(row["person_key"] as? String, fresh.seed.syncEncoded)
        XCTAssertEqual(row["name"] as? String, "New member")
        XCTAssertEqual(row.mergeStrings("retired_person_key_ids"), [key.kid])
        XCTAssertThrowsError(try SyncStore.replaceMembership(prior, in: &updated, at: now))

        var same = stale
        try SyncStore.refreshMembership(prior, in: &same, at: now)
        let retained = try XCTUnwrap(same.mergeRows("servers").first?.mergeRows("accounts").first)
        XCTAssertEqual(retained["added_at"] as? String, old)
        XCTAssertEqual(retained["uses_profiles"] as? Bool, true)
        XCTAssertEqual(retained.mergeStrings("profile_selection"), ["p"])
        XCTAssertNil(retained["person_key"])
        XCTAssertEqual(retained.mergeStrings("retired_person_key_ids"), row.mergeStrings("retired_person_key_ids"))
    }
}
#endif

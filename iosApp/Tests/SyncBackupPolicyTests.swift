#if !os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class SyncBackupPolicyTests: XCTestCase {
    private func fixture(methods: [String] = []) throws -> (SyncVault, [SyncJSON], [Data]) {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 4)
        var list = try state.list
        list["devices"] = try [remote.device(state.id)]
        var entries = [SyncJSON](), openers = [SyncJSON](), secrets = [Data]()
        for (index, type) in methods.enumerated() {
            let id = Data(repeating: UInt8(index + 1), count: 16).syncEncoded
            let secret = try Data.syncRandom()
            let (entry, opener) = try remote.makeOpener(type: type, id: id, secret: secret,
                wrapSecret: list.syncBytes("wrap_secret", 32), proof: [:])
            entries.append(entry)
            openers.append(opener)
            secrets.append(secret)
        }
        list["openers"] = entries
        try state.adopt(list, remote: remote)
        return (state, openers, secrets)
    }

    func testSettingsExplainsMissingRecoveryAndRoutesUnconfirmedChangesToTheKit() throws {
        var (state, _, _) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        func actions() -> [SyncRoute] {
            SyncOverview(store: store, saved: [], verifiedServer: { _ in nil }).actions.compactMap(\.route)
        }
        XCTAssertEqual(actions(), [.page(.recovery)])
        let remote = try XCTUnwrap(state.remote)
        state.pendingRecovery = .init(previous: nil, id: "draft", record: remote.record, version: remote.version)
        try store.save(state)
        XCTAssertEqual(actions(), [.kit])

        for method in ["passkey", "recovery"] {
            let (saved, _, _) = try fixture(methods: [method])
            try store.save(saved)
            XCTAssertTrue(actions().isEmpty)
        }
        try store.save(fixture(methods: ["passkey"]).0)
        store.passkeyApprovalIncomplete = true
        XCTAssertEqual(actions(), [.passkeys])
    }

    func testOnlyHereSignOutRequiresTheSameUnsyncedPersonalSessionAtConfirmation() throws {
        var (state, _, _) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        let login = Account(serverId: "home", origin: "https://home.example.org", serverUserId: "sam",
                            accessToken: "sample", refreshToken: nil, epoch: UUID())
        let request = AccountRemovalRequest(serverId: login.serverId, action: .signOut(localAccountId: login.id),
                                            title: "", message: nil, confirmTitle: "", cancelTitle: "")
        let review = SyncLocalSignOut(login: SyncLoginSelection(login), deployment: "main", request: request)
        XCTAssertTrue(review.matches(login, store: store, verifiedServer: "main"))
        XCTAssertFalse(review.matches(login, store: store, verifiedServer: "replacement"))
        var renewed = login
        renewed.epoch = UUID()
        XCTAssertFalse(review.matches(renewed, store: store, verifiedServer: "main"))
        var paired = login
        paired.tvOwner = TVAccountOwnership(pairing: "tv", server: "main", account: "sam", join: SyncPlatform.now)
        XCTAssertFalse(review.matches(paired, store: store, verifiedServer: "main"))
        state.pending["main/sam"] = Data()
        try store.save(state)
        XCTAssertFalse(review.matches(login, store: store, verifiedServer: "main"))
        state.pending = [:]
        var list = try state.list
        let row: SyncJSON = ["server_id": "main", "addresses": [["url": login.origin]],
                             "accounts": [["account_id": "sam", "added_at": SyncPlatform.now]]]
        list["servers"] = [row]
        state.listBytes = try list.syncData
        try store.save(state)
        XCTAssertFalse(review.matches(login, store: store, verifiedServer: "main"))
    }

    func testOpeningOnePasskeyInIsolationCannotVerifyAnotherOrEnrollADevice() throws {
        let (state, openers, secrets) = try fixture(methods: ["passkey", "passkey"])
        let store = SyncStore(vault: state, persist: { _ in XCTFail("Verification must never attach a device") })
        let remote = try XCTUnwrap(state.remote)
        let response: SyncJSON = try [
            "record_id": remote.record.syncEncoded, "version": remote.version, "key_epoch": remote.epoch,
            "sealed_list": remote.seal(state.list), "openers": openers
        ]
        let id = try openers[0].syncString("id")
        let entry = try XCTUnwrap(store.registeredPasskeys.first { $0.id == id })
        try store.verifyPasskeyCopy(entry, remote: remote, response: response, secret: secrets[0])
        XCTAssertThrowsError(try store.verifyPasskeyCopy(entry, remote: remote, response: response, secret: secrets[1]))
        var duplicate = response
        duplicate["openers"] = [openers[0], openers[0]]
        XCTAssertThrowsError(try store.verifyPasskeyCopy(entry, remote: remote, response: duplicate, secret: secrets[0]))
        XCTAssertEqual(store.vault?.listBytes, state.listBytes)
    }

    func testPrivateNameAndVerificationAreScopedToOneActiveOpener() throws {
        let (state, _, _) = try fixture(methods: ["passkey", "passkey"])
        let store = SyncStore(vault: state, persist: { _ in })
        let first = try XCTUnwrap(store.registeredPasskeys.first)
        let record = try XCTUnwrap(state.remote?.record)
        try store.renamePasskey(first, to: "Travel key")
        try store.rememberPasskey(id: first.id, record: record, securityKey: true, verified: true)
        let saved = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(XCTUnwrap(store.vault)))
        XCTAssertEqual(saved.listBytes, state.listBytes)
        XCTAssertEqual(saved.registeredPasskeys.filter(\.verified).map(\.name), ["Travel key"])
        XCTAssertFalse(saved.registeredPasskeys.last?.verified ?? true)
        var moved = saved
        moved.remote?.store = "https://elsewhere.example.org"
        XCTAssertFalse(moved.registeredPasskeys.contains(where: \.verified))
        XCTAssertFalse(moved.registeredPasskeys.contains { $0.name == "Travel key" })
        try store.turnOffHere()
        XCTAssertNil(store.vault?.passkeyNotes)
    }

    func testExitRequiresAStillVerifiedPasskeyWhenItIsTheOnlyBackup() throws {
        let (state, _, _) = try fixture(methods: ["passkey"])
        let store = SyncStore(vault: state, persist: { _ in })
        let key = try XCTUnwrap(store.registeredPasskeys.first)
        XCTAssertFalse(SyncExitAccess(store: store).canRecover)
        try store.rememberPasskey(id: key.id, record: XCTUnwrap(state.remote?.record), securityKey: true, verified: true)
        XCTAssertTrue(SyncExitAccess(store: store).canRecover)
        var failed = try XCTUnwrap(store.vault)
        failed.passkeyNotes?[key.id]?.verifiedAt = nil
        try store.save(failed)
        XCTAssertFalse(SyncExitAccess(store: store).canRecover)
        try store.save(fixture(methods: ["passkey", "recovery"]).0)
        XCTAssertTrue(SyncExitAccess(store: store).canRecover)
    }

    func testLostKitReplacementReceiptRequiresTheStoreCopy() async throws {
        var (state, openers, _) = try fixture(methods: ["recovery"])
        let remote = try XCTUnwrap(state.remote)
        let newID = try XCTUnwrap(SyncBackupReview(state)?.kitID)
        state.pendingRecovery = .init(previous: try Data.syncRandom(16).syncEncoded, id: newID,
                                      record: remote.record, version: remote.version - 1)
        let store = SyncStore(vault: state, persist: { _ in })
        var present = [SyncJSON]()
        store.recordRequest = { current, method, _, _ in
            XCTAssertEqual(method, "GET")
            let copy = try current.deviceCopy(state.list.syncBytes("wrap_secret", 32))
            return try ["record_id": current.record.syncEncoded, "version": current.version,
                        "key_epoch": current.epoch, "sealed_list": current.seal(state.list),
                        "device_wrapped": copy.syncString("wrapped"), "openers": present]
        }
        do {
            _ = try await store.checkKitChange()
            XCTFail("Confirmed a replacement with no store copy")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.pendingRecovery, state.pendingRecovery)
        present = openers
        let confirmed = try await store.checkKitChange()
        XCTAssertTrue(confirmed)
        XCTAssertNil(store.vault?.pendingRecovery)
    }

    func testARecoveryKitOrVerifiedIndependentKeyMustSurviveRemoval() throws {
        let (state, _, _) = try fixture(methods: ["passkey", "passkey"])
        let store = SyncStore(vault: state, persist: { _ in })
        let first = try XCTUnwrap(state.registeredPasskeys.first)
        let last = try XCTUnwrap(state.registeredPasskeys.last)
        XCTAssertFalse(try XCTUnwrap(SyncBackupReview(state)).canRemove(first))
        try store.rememberPasskey(id: last.id, record: XCTUnwrap(state.remote?.record), securityKey: false, verified: true)
        let confirmed = try XCTUnwrap(store.vault)
        let review = try XCTUnwrap(SyncBackupReview(confirmed))
        XCTAssertTrue(review.canRemove(first))
        XCTAssertFalse(review.canRemove(try XCTUnwrap(confirmed.registeredPasskeys.last)))

        let (withKit, _, _) = try fixture(methods: ["passkey", "recovery"])
        let key = try XCTUnwrap(withKit.registeredPasskeys.first)
        XCTAssertTrue(try XCTUnwrap(SyncBackupReview(withKit)).canRemove(key))
        var skipped = withKit
        skipped.skippedOpeners = ["recovery/" + (try XCTUnwrap(SyncBackupReview(withKit)?.kitID))]
        XCTAssertNil(SyncBackupReview(skipped))
    }

    func testRetiringOneCredentialPreservesTheVerifiedKeyAndKit() async throws {
        let (state, _, _) = try fixture(methods: ["passkey", "passkey", "recovery"])
        let store = SyncStore(vault: state, persist: { _ in })
        let first = try XCTUnwrap(state.registeredPasskeys.first)
        let spare = try XCTUnwrap(state.registeredPasskeys.last)
        try store.rememberPasskey(id: spare.id, record: XCTUnwrap(state.remote?.record), securityKey: true, verified: true)
        let review = try XCTUnwrap(store.vault.flatMap(SyncBackupReview.init))
        XCTAssertTrue(review.canRemove(first))
        try await store.performRekey(removing: nil, opener: "passkey/" + first.id, reviewed: review.requireCurrent) { remote, body in
            let sent = try Set(body.syncObjects("openers").map(SyncDeviceRemoval.openerID))
            XCTAssertEqual(sent, review.openerIDs.subtracting(["passkey/" + first.id]))
            return ["version": remote.version + 1, "key_epoch": remote.epoch, "skipped_openers": [SyncJSON]()]
        }
        XCTAssertEqual(store.registeredPasskeys.map(\.id), [spare.id])
        XCTAssertTrue(store.registeredPasskeys.first?.verified == true)
        XCTAssertEqual(store.recoveryID, review.kitID)
        XCTAssertNil(store.vault?.passkeyNotes?[first.id])
    }

    func testRetiredPasskeyStopsOpeningBeforeEveryServerCanConfirmCleanup() async throws {
        var (state, _, _) = try fixture(methods: ["passkey", "recovery"])
        var list = try state.list
        let credential = try XCTUnwrap(state.registeredPasskeys.first)
        let members: [SyncJSON] = try ["one", "two"].map { id in
            let person = try SyncSigningKey()
            return ["account_id": id, "added_at": SyncPlatform.now, "role": "admin",
                    "person_key": person.seed.syncEncoded, "person_public_key": person.commitment.syncEncoded]
        }
        list["servers"] = [["server_id": "s", "addresses": [SyncJSON](), "accounts": members] as SyncJSON]
        try state.adopt(list, remote: state.remote)
        let review = try XCTUnwrap(SyncBackupReview(state))
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        try await store.performRekey(removing: nil, opener: "passkey/" + credential.id, reviewed: review.requireCurrent) { next, body in
            XCTAssertNil(store.vault?.passkeyRetirements)
            XCTAssertEqual(try body.syncObjects("openers").map { $0.mergeText("type") }, ["recovery"])
            return ["version": next.version + 1, "key_epoch": next.epoch, "skipped_openers": [SyncJSON]()]
        }
        XCTAssertTrue(store.registeredPasskeys.isEmpty)
        XCTAssertEqual(store.pendingPasskeyRemovals.count, 2)
        try await store.settlePasskeyRetirements { member, writes in
            XCTAssertEqual(writes.count, 1)
            XCTAssertEqual(Set(writes[0].keys), ["tag", "person_key_id"])
            if member.account == "two" { throw URLError(.notConnectedToInternet) }
        }
        let restarted = try SyncStore(vault: JSONDecoder().decode(SyncVault.self, from: saved), persist: { _ in })
        XCTAssertEqual(restarted.pendingPasskeyRemovals.map(\.id), ["s/two"])
        XCTAssertTrue(restarted.canTurnOffSync)
        XCTAssertFalse(restarted.canDeleteSync)
        XCTAssertTrue(restarted.attention.contains { $0.id == "passkey/s/two" && $0.note != nil })
        var authorized = try XCTUnwrap(restarted.vault)
        authorized.sessionEpochs = ["s/two": UUID()]
        try restarted.save(authorized)
        XCTAssertFalse(restarted.canTurnOffSync)
        try await restarted.settlePasskeyRetirements { member, writes in
            XCTAssertEqual(member.id, "s/two")
            let expected = try SyncPasskeyApproval.Binding(member, credential: Data(syncEncoded: credential.id))
            XCTAssertEqual(writes.first?["tag"] as? String, expected.tag)
            var concurrent = try XCTUnwrap(restarted.vault)
            concurrent.pendingAdminCredential = "another-registration"
            try restarted.save(concurrent)
        }
        XCTAssertEqual(restarted.vault?.pendingAdminCredential, "another-registration")
        XCTAssertTrue(restarted.pendingPasskeyRemovals.isEmpty)
        XCTAssertTrue(restarted.canDeleteSync)
        XCTAssertTrue(restarted.canTurnOffSync)
        // A lost rekey reply is recovered from the next authenticated read.
        try state.adopt(XCTUnwrap(restarted.vault).list, remote: restarted.vault?.remote)
        XCTAssertEqual(state.passkeyRetirements?.count, 2)
        var rejoined = try state.list
        var next = members
        next[0]["added_at"] = "2099-01-01T00:00:00.000Z"
        rejoined["servers"] = [["server_id": "s", "addresses": [SyncJSON](), "accounts": next] as SyncJSON]
        try state.reconcilePasskeyApprovals(in: rejoined, remote: state.remote)
        XCTAssertEqual(state.passkeyRetirements?.map(\.accountID), ["s/two"])
    }

    func testConcurrentRetirementOfTheOnlyFallbackStopsARekeyRetry() async throws {
        let (state, _, _) = try fixture(methods: ["passkey", "recovery"])
        let review = try XCTUnwrap(SyncBackupReview(state))
        let passkey = try XCTUnwrap(review.keys.first)
        let store = SyncStore(vault: state, persist: { _ in })
        var latest = try state.list
        let kit = try XCTUnwrap(review.kitID)
        try SyncDeviceRemoval.apply(to: &latest, own: state.id, removing: nil,
                                    openers: ["recovery/" + kit], now: SyncPlatform.now)
        latest["version"] = 2
        store.recordRequest = { remote, method, _, _ in
            XCTAssertEqual(method, "GET")
            let copy = try remote.deviceCopy(latest.syncBytes("wrap_secret", 32))
            return try ["record_id": remote.record.syncEncoded, "version": remote.version + 1,
                        "key_epoch": remote.epoch, "sealed_list": remote.seal(latest),
                        "device_wrapped": copy.syncString("wrapped")]
        }
        var writes = 0
        do {
            try await store.performRekey(removing: nil, opener: "passkey/" + passkey.id, reviewed: review.requireCurrent) { _, _ in
                writes += 1
                throw SyncFailure.server(412)
            }
            XCTFail("An expired review must not authorize another attempt")
        } catch SyncFailure.changed {}
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(store.registeredPasskeys, [passkey])
        XCTAssertFalse(store.hasRecovery)
    }

    func testBackupNamedInTheListButMissingFromTheStoreCannotAuthorizeRemoval() async throws {
        let (state, openers, _) = try fixture(methods: ["passkey", "recovery"])
        let review = try XCTUnwrap(SyncBackupReview(state))
        let kit = try XCTUnwrap(review.kitID)
        let store = SyncStore(vault: state, persist: { _ in })
        var present = [openers[0]]
        store.recordRequest = { remote, method, headers, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertNil(headers["If-None-Match"])
            let copy = try remote.deviceCopy(state.list.syncBytes("wrap_secret", 32))
            return try ["record_id": remote.record.syncEncoded, "version": remote.version,
                        "key_epoch": remote.epoch, "sealed_list": remote.seal(state.list),
                        "device_wrapped": copy.syncString("wrapped"), "openers": present]
        }
        do {
            try await store.refresh(requiringOpeners: ["recovery/" + kit])
            XCTFail("The service omitted the only recovery kit")
        } catch SyncFailure.changed {}
        XCTAssertTrue(store.hasPasskey)
        present = openers
        try await store.refresh(requiringOpeners: ["recovery/" + kit])
    }

    func testDuplicateAndFullRecordDoNotConsumeAnotherMethod() throws {
        let (state, _, _) = try fixture(methods: ["passkey"])
        let store = SyncStore(vault: state, persist: { _ in XCTFail("No write expected") })
        let remote = try XCTUnwrap(state.remote)
        let first = try XCTUnwrap(state.registeredPasskeys.first)
        XCTAssertThrowsError(try store.validatePasskeyRegistration(id: first.id, remote: remote, in: state)) {
            guard case SyncPasskeyIssue.duplicate = $0 else { return XCTFail("Wrong duplicate result") }
        }
        var full = state
        var list = try full.list
        list["openers"] = try list.syncObjects("openers") + (1...15).map { ["type": "app-key", "id": "local-\($0)"] }
        full.listBytes = try list.syncData
        XCTAssertThrowsError(try store.validatePasskeyRegistration(id: "another", remote: remote, in: full)) {
            guard case SyncPasskeyIssue.capacity = $0 else { return XCTFail("Wrong capacity result") }
        }
    }

    func testDeferredRecoveryCoalescesTheDeadlineAndSecondDeviceAndStopsOnSave() throws {
        let (state, _, _) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        let now = Date(timeIntervalSince1970: 500)
        try store.dismissBackupReminder(now: now)
        var reminder = try XCTUnwrap(store.vault?.backupReminder)
        let later = now.addingTimeInterval(3 * 86_400)
        XCTAssertFalse(reminder.isDue(now: later.addingTimeInterval(-1), personalDevices: 1))
        XCTAssertTrue(reminder.isDue(now: now, personalDevices: 2))
        XCTAssertTrue(reminder.isDue(now: later, personalDevices: 1))
        reminder.acknowledge(now: later, personalDevices: 2)
        XCTAssertFalse(reminder.isDue(now: later.addingTimeInterval(100), personalDevices: 3))
        var latest = try XCTUnwrap(store.vault)
        var list = try latest.list
        let remote = try XCTUnwrap(latest.remote)
        let (kit, _) = try remote.makeOpener(type: "recovery", id: Data.syncRandom(16).syncEncoded,
                                              secret: .syncRandom(), wrapSecret: list.syncBytes("wrap_secret", 32), proof: [:])
        list["openers"] = [kit]
        try latest.adopt(list, remote: remote)
        XCTAssertNil(latest.backupReminder)
    }

    func testKitPrintoutCanRecoverTheFullCustomServiceAddress() throws {
        let (state, _, _) = try fixture()
        let store = SyncStore(vault: state, persist: { _ in })
        let kit = try store.prepareRecovery(password: "example")
        XCTAssertEqual(SyncKitPDF.customService(kit.item), state.remote?.store)
        XCTAssertNil(SyncKitPDF.customService(kit.item.components(separatedBy: ".").prefix(3).joined(separator: ".")))
    }
}
#endif

#if !os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class SyncEnrollmentTests: XCTestCase {
    private let scope = "s/a"
    private let origin = "https://example.org"
    private let epoch = UUID()

    private func login(_ token: String, slot: String = "slot") -> Account {
        Account(localAccountId: slot, serverId: ServerRegistry.serverId(for: origin), origin: origin,
                serverUserId: "a", accessToken: "synthetic", refreshToken: token, epoch: epoch)
    }

    private func accepted(_ snapshot: SyncVault) throws -> SyncEnrollment {
        let device = try SyncDeviceKey()
        let patch: SyncJSON = ["server_id": "s", "address": origin, "name": "Example",
                               "fields": ["account_id": "a"], "at": "2026-01-02T03:04:05.000Z",
                               "kid": try device.point.syncHash.prefix(16).syncEncoded]
        return try SyncEnrollment(patch: patch.syncData, device: device, deviceID: snapshot.id,
            record: snapshot.remote?.record, serverID: ServerRegistry.serverId(for: origin), slot: "slot",
            epoch: epoch, credentialCommit: Data("committed".utf8).syncHash, installed: true, forgetPrior: false)
    }

    func testFailedCredentialWriteStaysLocalThroughRestartUntilMatchingCommit() async throws {
        let snapshot = try SyncVault.fresh()
        var bytes = Data()
        let store = SyncStore(vault: snapshot, persist: { bytes = try JSONEncoder().encode($0) })
        let work = try accepted(snapshot)
        let staged = try store.stageEnrollment(work, scope: scope, snapshot: snapshot)
        XCTAssertFalse(try store.promoteEnrollment(staged, scope: scope, saved: [login("previous")]))
        let restored = try JSONDecoder().decode(SyncVault.self, from: bytes)
        let restarted = SyncStore(vault: restored, persist: { _ in })
        var replacement = login("committed")
        replacement.epoch = UUID()
        try await restarted.flushPending { [self.login("previous"), self.login("committed", slot: "other"), replacement] }
        XCTAssertEqual(restarted.vault?.listBytes, snapshot.listBytes)
        XCTAssertEqual(restarted.vault?.pending[scope], staged)
        XCTAssertNil(restarted.vault?.keys[scope])
        XCTAssertNil(restarted.vault?.sessionEpochs?[scope])

        try await restarted.flushPending { [self.login("committed")] }
        XCTAssertEqual(restarted.accounts.map(\.id), [scope])
        XCTAssertEqual(restarted.vault?.sessionEpochs?[scope], epoch)
        XCTAssertEqual(try restarted.vault?.keys[scope]?.point, try work.device.point)
        XCTAssertTrue(restarted.vault?.pending.isEmpty == true)
    }

    func testEnrollmentReceiptSurvivesFailedPromotionRestartAndTokenRotation() async throws {
        let name = "SyncEnrollmentTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: defaults)
        _ = try accounts.commitMigration([], pendingLegacyCleanup: [])
        let server = ServerRegistry.serverId(for: origin)
        defer { _ = try? accounts.removeServer(server) }
        func signIn(_ token: String) throws -> Account {
            try accounts.saveSignIn(serverId: server, origin: origin, serverUserId: "a", username: "Sam",
                                    accessToken: "access", refreshToken: token, replacingOtherAccounts: false).account
        }
        let previous = try signIn("previous")
        let snapshot = try SyncVault.fresh()
        let accepted = try accepted(snapshot)
        let work = SyncEnrollment(patch: accepted.patch, device: accepted.device, deviceID: snapshot.id,
                                  record: nil, serverID: server, slot: previous.localAccountId, epoch: previous.epoch,
                                  credentialCommit: accepted.credentialCommit, installed: true, forgetPrior: false)
        var saved = Data()
        let store = SyncStore(vault: snapshot, credentialStore: accounts, persist: { state in
            if state.keys[self.scope] != nil { throw SyncFailure.storage }
            saved = try JSONEncoder().encode(state)
        })
        let staged = try store.stageEnrollment(work, scope: scope, snapshot: snapshot)
        let installed = try Account.$installingEnrollment.withValue(work.credentialCommit) {
            try accounts.rotateTokens(expected: previous.credentials, onServer: server,
                                      accessToken: "enrolled", refreshToken: "committed")
        }
        XCTAssertThrowsError(try store.promoteEnrollment(staged, scope: scope, saved: [installed])) {
            XCTAssertEqual($0 as? SyncFailure, .storage)
        }
        _ = try accounts.rotateTokens(expected: installed.credentials, onServer: server,
                                      accessToken: "renewed", refreshToken: "rotated")
        let reopened = AccountStore(keychain: keychain, defaults: defaults)
        let restarted = SyncStore(vault: try JSONDecoder().decode(SyncVault.self, from: saved),
                                  credentialStore: reopened, persist: { _ in })
        try await restarted.flushPending { try reopened.accounts() }
        XCTAssertEqual(restarted.vault?.sessionEpochs?[scope], previous.epoch)
        XCTAssertEqual(try restarted.vault?.keys[scope]?.point, try work.device.point)
        XCTAssertTrue(restarted.vault?.pending.isEmpty == true)
        let fresh = try Account.$installingEnrollment.withValue(work.credentialCommit) { try signIn("committed") }
        XCTAssertEqual(fresh.enrollmentReceipt, work.credentialCommit)
        XCTAssertFalse(try store.promoteEnrollment(staged, scope: scope, saved: [fresh]))
        XCTAssertNil(try signIn("other").enrollmentReceipt)
    }

    func testPromotionAndFlushRejectAnAccountReplacedAfterTheSnapshot() async throws {
        let name = "SyncEnrollmentTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let accounts = AccountStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                    defaults: SharedDefaults(suite: suite, standard: suite))
        _ = try accounts.commitMigration([], pendingLegacyCleanup: [])
        let server = ServerRegistry.serverId(for: origin)
        defer { _ = try? accounts.removeServer(server) }
        func signIn(_ token: String) throws -> Account {
            try accounts.saveSignIn(serverId: server, origin: origin, serverUserId: "a", username: "Sam",
                                    accessToken: "access", refreshToken: token, replacingOtherAccounts: false).account
        }
        let snapshot = try SyncVault.fresh()
        let accepted = try accepted(snapshot)
        let captured = try signIn("committed")
        let work = SyncEnrollment(patch: accepted.patch, device: accepted.device, deviceID: snapshot.id,
                                  record: nil, serverID: server, slot: captured.localAccountId, epoch: captured.epoch,
                                  credentialCommit: accepted.credentialCommit, installed: true, forgetPrior: false)
        var saves = 0
        let store = SyncStore(vault: snapshot, credentialStore: accounts, persist: { _ in saves += 1 })
        let staged = try store.stageEnrollment(work, scope: scope, snapshot: snapshot)
        let next = try signIn("replacement")
        XCTAssertEqual(next.localAccountId, captured.localAccountId)
        XCTAssertNotEqual(next.epoch, captured.epoch)
        XCTAssertThrowsError(try store.promoteEnrollment(staged, scope: scope, saved: [captured])) {
            XCTAssertEqual($0 as? SyncFailure, .changed)
        }
        do {
            try await store.flushPending { [captured] }
            XCTFail("A superseded login activated the staged device")
        } catch SyncFailure.changed {}
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(store.vault?.pending[scope], staged)
        XCTAssertNil(store.vault?.keys[scope])
        XCTAssertNil(store.vault?.sessionEpochs?[scope])
    }

    func testSetupOmitsAnUncommittedEnrollmentOnlyWhenCreationSucceeds() async throws {
        let snapshot = try SyncVault.fresh()
        var bytes = Data()
        let store = SyncStore(vault: snapshot, persist: { bytes = try JSONEncoder().encode($0) })
        let staged = try store.stageEnrollment(accepted(snapshot), scope: scope, snapshot: snapshot)
        let restored = try JSONDecoder().decode(SyncVault.self, from: bytes)
        let restarted = SyncStore(vault: restored, persist: { bytes = try JSONEncoder().encode($0) })
        let base = SyncServices.selected.store
        do {
            try await restarted.enable(at: base, savedAccounts: { [] }) { _, _, _ in throw URLError(.timedOut) }
            XCTFail("A failed setup must retain the local stage")
        } catch is URLError {}
        XCTAssertEqual(restarted.vault?.pending[scope], staged)
        XCTAssertEqual(try JSONDecoder().decode(SyncVault.self, from: bytes).pending[scope], staged)

        let record = try Data.syncRandom(16).syncEncoded
        try await restarted.enable(at: base, savedAccounts: { [] }) { _, path, _ in
            if path == "/v1/records/options" {
                return ["record_id": record, "challenge": try Data.syncRandom().syncEncoded]
            }
            return ["record_id": record, "version": 1, "key_epoch": 1]
        }
        let enabled = try JSONDecoder().decode(SyncVault.self, from: bytes)
        let reopened = SyncStore(vault: enabled, persist: { _ in })
        XCTAssertTrue(reopened.enabled)
        XCTAssertFalse(reopened.hasUnpublishedChanges)
        try await reopened.flushPending { [self.login("committed")] }
        XCTAssertTrue(reopened.accounts.isEmpty)
        XCTAssertNil(reopened.vault?.keys[scope])
        try reopened.turnOffHere()
        XCTAssertFalse(reopened.enabled)
    }

    func testSetupRequiresReviewIfALoginWasInstalledBeforeRestart() async throws {
        let state = try SyncVault.fresh()
        let store = SyncStore(vault: state, persist: { _ in })
        _ = try store.stageEnrollment(accepted(state), scope: scope, snapshot: state)
        do {
            try await store.enable(at: SyncServices.selected.store, savedAccounts: { [self.login("committed")] }) { _, _, _ in
                XCTFail("A recovered account needs a new setup review")
                throw SyncFailure.identity
            }
            XCTFail("The reviewed list changed")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.accounts.map(\.id), [scope])
        XCTAssertFalse(store.enabled)
        XCTAssertFalse(store.hasUnpublishedChanges)
    }

    func testEnrollmentPreservesRefreshWorkBeforeAndAfterCredentialWrite() async throws {
        let snapshot = try SyncVault.fresh()
        let store = SyncStore(vault: snapshot, persist: { _ in })
        var updated = snapshot
        updated.requireKeyCheck("s/b", join: "first")
        try store.save(updated)
        let staged = try store.stageEnrollment(accepted(snapshot), scope: scope, snapshot: snapshot)
        XCTAssertEqual(store.vault?.keyChecks?["s/b"], "first")
        updated = try XCTUnwrap(store.vault)
        updated.requireKeyCheck("s/b", join: "second")
        try store.save(updated)
        XCTAssertTrue(try store.promoteEnrollment(staged, scope: scope, saved: [login("committed")]))
        XCTAssertEqual(store.vault?.keyChecks?["s/b"], "second")
        XCTAssertEqual(store.vault?.sessionEpochs?[scope], epoch)
        XCTAssertThrowsError(try store.stageEnrollment(accepted(snapshot), scope: scope, snapshot: snapshot))
        XCTAssertThrowsError(try store.promoteEnrollment(staged, scope: scope, saved: [login("committed")]))
    }

    func testChangedMembershipCannotAcquireTheStagedLogin() throws {
        let snapshot = try SyncVault.fresh()
        let store = SyncStore(vault: snapshot, persist: { _ in })
        let work = try accepted(snapshot)
        let staged = try store.stageEnrollment(work, scope: scope, snapshot: snapshot)
        var current = try XCTUnwrap(store.vault)
        var list = try current.list
        var anotherJoin = try work.patch.syncObject
        anotherJoin["at"] = "2026-01-03T03:04:05.000Z"
        try SyncStore.applyAccount(anotherJoin, list: &list, device: "peer")
        current.listBytes = try list.syncData
        try store.save(current)
        XCTAssertThrowsError(try store.promoteEnrollment(staged, scope: scope, saved: [login("committed")]))
        XCTAssertNil(store.vault?.sessionEpochs?[scope])
        XCTAssertNil(store.vault?.keys[scope])
    }
}
#endif

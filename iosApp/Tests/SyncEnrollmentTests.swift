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

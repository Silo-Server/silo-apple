#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncEnrollmentPlanTests: XCTestCase {
    private func server(_ id: String, name: String?, deployment: String? = nil) -> ServerEntry {
        ServerEntry(id: id, url: "https://\(id).example.org:8443", fetchedName: name, lastUsedAt: Date(),
                    verifiedServerId: deployment)
    }

    private func login(_ name: String, on server: ServerEntry) -> Account {
        Account(serverId: server.id, origin: server.url, serverUserId: name, username: name,
                accessToken: "synthetic", refreshToken: nil, epoch: UUID())
    }

    func testServerCodeCanOpenTheCommittedLoginOnAnotherVerifiedAddress() throws {
        let home = server("home", name: "Studio", deployment: "one")
        let away = server("away", name: "Studio", deployment: "one")
        let committed = login("Sam", on: home)
        let receipt = try ServerCodeReceipt(committed, server: "one", user: "Sam", address: away.url,
                                            name: "Studio") { _ in home.verifiedServerId }
        XCTAssertTrue(receipt.matches(committed, server: "one"))
        XCTAssertFalse(receipt.matches(committed, server: "two"))
        var replaced = committed
        replaced.epoch = UUID()
        XCTAssertFalse(receipt.matches(replaced, server: "one"))
        var unrelated = login("Sam", on: home)
        unrelated.epoch = committed.epoch
        XCTAssertFalse(receipt.matches(unrelated, server: "one"))
        XCTAssertThrowsError(try ServerCodeReceipt(committed, server: "one", user: "Sam", address: away.url,
                                                   name: "Studio") { _ in "two" })
    }

    @MainActor func testActiveLoginWinsAliasAndVerifiedServersGroupUsersInStableOrder() throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        let home = server("home", name: "Studio", deployment: "one")
        let alias = server("away", name: "Studio", deployment: "one")
        let other = server("alpha", name: nil)
        let active = login("Zed", on: home)
        let accounts = [login("Zed", on: alias), login("Zed", on: other), login("Bea", on: home),
                        active, login("Ana", on: home)]
        let plan = SyncEnrollmentPlan(accounts: accounts, servers: [home, other, alias], activeID: active.id, store: store)
        XCTAssertEqual(plan.groups.map(\.displayName), ["Studio", "alpha.example.org:8443"])
        XCTAssertEqual(plan.groups.first?.host, "home.example.org:8443")
        XCTAssertNil(plan.groups.last?.host)
        XCTAssertEqual(plan.groups.first?.rows.map(\.username), ["Zed", "Ana", "Bea"])
        XCTAssertEqual(plan.selected.first?.id, active.id)
        XCTAssertEqual(plan.selected.count, 3)
        XCTAssertEqual(plan.groups.last?.rows.first?.status, .needsAttention)
        XCTAssertFalse(plan.groups.last?.rows.first?.eligible ?? true)
        let shuffled = SyncEnrollmentPlan(accounts: accounts.reversed(), servers: [alias, home, other],
                                          activeID: active.id, store: store)
        XCTAssertEqual(plan.rows.map(\.id), shuffled.rows.map(\.id))
    }

    @MainActor func testExpiredPairedAndIncompleteAccountsRemainVisibleAndDisabled() throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        let entry = server("studio", name: "Studio")
        var expired = login("Old", on: entry)
        expired.needsSignIn = true
        var paired = login("Shared", on: entry)
        paired.tvOwner = .init(pairing: "tv", server: "one", account: "Shared", join: "join")
        var incomplete = login("Unknown", on: entry)
        incomplete.serverUserId = nil
        let plan = SyncEnrollmentPlan(accounts: [expired, paired, incomplete], servers: [entry], activeID: nil, store: store)
        XCTAssertEqual(plan.rows.map(\.status), [.needsSignIn, .paired, .needsAttention])
        XCTAssertEqual(plan.eligibleCount, 0)
        XCTAssertTrue(plan.selected.isEmpty)
    }

    @MainActor func testMembershipUsesVerifiedDeploymentAndCurrentJoinForAttention() throws {
        let home = server("home", name: "Studio", deployment: "one")
        let remote = server("away", name: "Studio", deployment: "one")
        let account = login("Sam", on: remote)
        var vault = try SyncVault.fresh()
        var list = try vault.list
        list["servers"] = [["server_id": "one", "addresses": [["url": home.url]],
                            "accounts": [["account_id": "Sam", "added_at": "new"]]] as SyncJSON]
        vault.listBytes = try list.syncData
        vault.keyChecks = ["one/Sam": "old"]
        vault.sessionEpochs = ["one/Sam": try XCTUnwrap(account.epoch)]
        let store = SyncStore(vault: vault, persist: { _ in })
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: "one"), .synced)
        var renewed = account
        renewed.epoch = UUID()
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: renewed, in: store, verifiedServer: "one"), .needsAttention)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: nil), .notSynced)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: login("Sam", on: home), in: store,
                                                            verifiedServer: "other"), .notSynced)
        vault.keyChecks = ["one/Sam": "new"]
        try store.save(vault)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: "one"), .needsAttention)
        XCTAssertTrue(SyncEnrollmentPlan(accounts: [account], servers: [remote], activeID: account.id,
                                         store: store).selected.isEmpty)
        XCTAssertEqual(SyncEnrollmentPlan(accounts: [account], servers: [remote], activeID: account.id,
                                          store: store, reviewingLogin: true).selected.map(\.id), [account.id])
        vault.keyChecks = nil
        vault.unverified = ["one/Sam": "new"]
        try store.save(vault)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: "one"), .needsAttention)
        vault.unverified = nil
        vault.restoration = ["one/Sam": .init(join: "new", status: .manual)]
        try store.save(vault)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: "one"), .needsAttention)
    }

    @MainActor func testEnrollmentDoesNotOverrideAnOutstandingServerDecision() throws {
        let home = server("home", name: "Home", deployment: "one")
        let account = login("Sam", on: home)
        var vault = try SyncVault.fresh()
        var list = try vault.list
        list["servers"] = [["server_id": "one", "addresses": [["url": home.url]],
                            "accounts": [["account_id": "Sam", "added_at": "current"]]] as SyncJSON]
        vault.listBytes = try list.syncData
        let store = SyncStore(vault: vault, persist: { _ in })
        for status in [SyncRestoreResult.Status.approval, .denied] {
            vault.restoration = ["one/Sam": .init(join: "current", status: status)]
            try store.save(vault)
            let choices = SyncEnrollmentPlan(accounts: [account], servers: [home], activeID: account.id,
                                             store: store, reviewingLogin: true)
            XCTAssertTrue(choices.selected.isEmpty)
            XCTAssertEqual(choices.rows.first?.status, .needsAttention)
        }
        vault.restoration = nil
        vault.publication = .ordinary
        try store.save(vault)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: account, in: store, verifiedServer: "one"), .publishing)
    }

    @MainActor func testLaunchWaitsForHomeAndYieldsToOtherPresentations() {
        let router = AppRouter()
        XCTAssertFalse(router.canPresentSyncOffer)
        router.authState = .authenticated
        XCTAssertTrue(router.canPresentSyncOffer)
        router.watchPartySheetWillPresent()
        XCTAssertFalse(router.canPresentSyncOffer)
        router.watchPartySheetDidDismiss()
        router.isReceivingCompanionSetup = true
        XCTAssertFalse(router.canPresentSyncOffer)
        router.isReceivingCompanionSetup = false
        XCTAssertTrue(router.canPresentSyncOffer)
    }

    func testLaunchOfferRequiresAllConditionsAndKnownAdult() {
        XCTAssertEqual(SyncLaunchOffer.offered, "silo.sync.launchOffer.v2")
        XCTAssertNotEqual(SyncLaunchOffer.offered, SyncFirstWatch.offered)
        for child in [true, false, nil] as [Bool?] {
            for bits in 0..<16 {
                let offer = SyncLaunchOffer.shouldOffer(offered: bits & 1 != 0, enabled: bits & 2 != 0,
                                                        canCreate: bits & 4 != 0, child: child, eligibleCount: bits & 8)
                XCTAssertEqual(offer, child == false && bits == 12)
            }
        }
    }

    @MainActor func testOnlyEmptyLoadedVaultCanSkipAuthenticationAndPasskeyMustBeReceivable() throws {
        var vault = try SyncVault.fresh()
        let store = SyncStore(persist: { _ in })
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
        try store.save(vault)
        XCTAssertTrue(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
        XCTAssertTrue(SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store))
        vault.pending = ["pending": Data()]
        try store.save(vault)
        XCTAssertTrue(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store))
        vault.pending = [:]
        var list = try vault.list
        list["servers"] = [["server_id": "local"]]
        vault.listBytes = try list.syncData
        try store.save(vault)
        XCTAssertTrue(store.canReceiveDevice)
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store))
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
        vault = try .fresh()
        vault.remote = .init(store: "https://example.org", record: Data(), token: Data(), wrappingKey: Data(),
                             listKey: Data(), epoch: 1, version: 1)
        try store.save(vault)
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store))
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
    }

    @MainActor func testFreshJoinAndSettingsBypassDeviceUnlockUntilVaultHasData() throws {
        var vault = try SyncVault.fresh()
        let store = SyncStore(persist: { _ in })
        try store.save(vault)

        XCTAssertTrue(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .join, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
        XCTAssertTrue(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .settings, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
        XCTAssertTrue(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .options, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
        XCTAssertFalse(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .join, pathEmpty: true, isRelayLink: true, hasResume: false, hasSelection: false, store: store
        ))
        XCTAssertFalse(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .accounts, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))

        var list = try vault.list
        list["servers"] = [["server_id": "local"]]
        vault.listBytes = try list.syncData
        try store.save(vault)
        // Join displays no Sync vault data, so it still skips Sync unlock while Sync is off.
        XCTAssertTrue(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .join, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
        XCTAssertFalse(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .settings, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
        vault.remote = .init(store: "https://example.org", record: Data(), token: Data(), wrappingKey: Data(),
                             listKey: Data(), epoch: 1, version: 1)
        try store.save(vault)
        XCTAssertFalse(SyncAuthPolicy.canBypassSettingsUnlock(
            root: .join, pathEmpty: true, isRelayLink: false, hasResume: false, hasSelection: false, store: store
        ))
    }

    @MainActor func testAccountReviewPresenterOwnershipSurvivesChildDismissalRace() throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        let parent = UUID()
        let child = UUID()
        XCTAssertFalse(store.canReviewAccount)
        store.setAccountReviewPresenter(parent, active: true)
        XCTAssertTrue(store.canReviewAccount)
        // Child opens, parent becomes inactive, then on dismiss parent reactivates BEFORE child's onDisappear fires.
        store.setAccountReviewPresenter(child, active: true)
        store.setAccountReviewPresenter(parent, active: false)
        XCTAssertTrue(store.canReviewAccount)
        store.setAccountReviewPresenter(parent, active: true)
        store.setAccountReviewPresenter(child, active: false)
        XCTAssertTrue(store.canReviewAccount)
        store.setAccountReviewPresenter(parent, active: false)
        XCTAssertFalse(store.canReviewAccount)
    }

    func testServiceMismatchUsesDedicatedErrorSeparatelyFromIdentity() {
        XCTAssertEqual(SyncSettings.error(.serviceMismatch).key, LocalizedStringResource.siloSyncServiceMismatch.key)
        XCTAssertEqual(SyncSettings.error(.identity).key, LocalizedStringResource.siloSyncIdentityError.key)
    }
}
#endif

#if !os(tvOS)
extension SyncEnrollmentPlanTests {
    private func previousSnapshot(key: Data, epoch: UUID, empty: Bool = false) throws -> Data {
        // The old Keychain value and unprefixed AES-GCM file shared this AAD.
        // Encode the old shape independently of the current vault's Codable model.
        let date = "2026-12-05T00:00:00.000Z"
        let oldSecret = Data(repeating: 5, count: 32)
        var list = try SyncVault.fresh().list
        list["wrap_secret"] = oldSecret.syncEncoded
        var state: SyncJSON = ["id": oldSecret.prefix(16).syncEncoded, "keys": SyncJSON(), "pending": SyncJSON()]
        if !empty {
            let person: SyncJSON = ["account_id": "Sam", "name": "Sam", "added_at": date, "uses_profiles": true,
                                    "person_key": oldSecret.syncEncoded, "person_public_key": Data(count: 65).syncEncoded]
            let removed = ["account_id": "Old", "added_at": date]
            let address = ["url": "https://home.example.org:8443", "source": "reached"]
            list["servers"] = [["server_id": "one", "name": "Home", "addresses": [address], "added_at": date,
                                "accounts": [person, removed], "tls_pin": Data(count: 32).syncEncoded] as SyncJSON]
            var marks = list.mergeMap("removed")
            marks["accounts"] = [["id": "one/Old", "at": date]]
            list["removed"] = marks
            list["profiles"] = ["version": 3, "items": [["sync_id": "family", "name": "Private"]]] as SyncJSON
            list["devices"] = [["id": "old-tv", "kind": "tv"]]
            list["openers"] = [["id": "old-passkey", "type": "passkey"]]
            list["apps"] = [["id": "old-app"]]
            state["remote"] = ["record": oldSecret.prefix(16).base64EncodedString(), "token": oldSecret.base64EncodedString()]
            state["keys"] = ["one/Sam": ["software": oldSecret.base64EncodedString()]]
            state["pending"] = ["one/Sam": oldSecret.base64EncodedString()]
            state["sessionEpochs"] = ["one/Sam": epoch.uuidString]
            state["tvNotes"] = ["old-tv": oldSecret.base64EncodedString()]
        }
        state["listBytes"] = try list.syncData.base64EncodedString()
        return try SyncCrypto.seal(state.syncData, key: key, aad: Data("org.siloserver.silo.sync.local.v1".utf8))
    }

    private func temporarySnapshot() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("list")
    }

    @MainActor func testUpgradePreservesOnlyPreviouslySelectedPersonalLoginsForReview() throws {
        let key = try Data.syncRandom(), epoch = UUID(), path = try temporarySnapshot()
        let bytes = try previousSnapshot(key: key, epoch: epoch)
        try bytes.write(to: path)
        let index = path.appendingPathExtension("routes")
        let state = try SyncVault.load(at: path, key: key)
        XCTAssertEqual(try Data(contentsOf: path.appendingPathExtension("v1")), bytes)
        let current = try Data(contentsOf: path)
        XCTAssertEqual(try SyncVault.openSnapshot(current, key: key).id, state.id)
        XCTAssertNotEqual(state.id, Data(repeating: 5, count: 16).syncEncoded)
        XCTAssertNotEqual(try state.list.syncBytes("wrap_secret"), Data(repeating: 5, count: 32))
        XCTAssertNil(state.remote)
        XCTAssertTrue(state.keys.isEmpty && state.pending.isEmpty)
        XCTAssertNil(state.sessionEpochs)
        XCTAssertNil(state.tvNotes)
        XCTAssertFalse(SyncVault.RouteIndex.mayRequireRoute(epoch, at: index))
        for field in ["servers", "devices", "apps", "openers"] { XCTAssertTrue(try state.list.syncObjects(field).isEmpty) }
        XCTAssertTrue(try state.list.mergeMap("profiles").syncObjects("items").isEmpty)
        let again = try SyncVault.load(at: path, key: key)
        XCTAssertEqual(try Data(contentsOf: path), current)
        XCTAssertEqual(again.previousLogins?.map(\.id), ["one/Sam"])
        XCTAssertEqual(again.previousLogins?.first?.address, "https://home.example.org:8443")
        let store = SyncStore(vault: again, persist: { _ in })
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store))
        XCTAssertFalse(SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store))
        XCTAssertTrue(store.canReceiveDevice)
        XCTAssertFalse(store.hasLocalData, "Nothing from the old list can be merged into another record")
        let home = server("home", name: "Home", deployment: "one")
        let other = server("other", name: "Home", deployment: "two")
        let sam = login("Sam", on: home)
        let model = SyncEnrollmentCoordinator(entry: .existingAccounts, store: store)
        try model.prepare(accounts: [sam, login("Old", on: home), login("Sam", on: other)],
                          servers: [home, other], activeID: nil)
        XCTAssertEqual(model.trackedRows.map(\.id), [sam.id])
        XCTAssertFalse(model.entry.startsImmediately)
        XCTAssertEqual(model.step, .choosing)
        XCTAssertTrue(store.accounts.isEmpty)
        let manual = try XCTUnwrap(model.plan?.rows.first { $0.verifiedServer == "two" })
        model.select(manual.id, included: true)
        XCTAssertEqual(model.totalRows, 2)
    }

    @MainActor func testUpgradeRetriesAfterBackupAndLeavesEmptySetupFresh() throws {
        let key = try Data.syncRandom(), path = try temporarySnapshot()
        let bytes = try previousSnapshot(key: key, epoch: UUID(), empty: true)
        try bytes.write(to: path)
        try bytes.write(to: path.appendingPathExtension("v1"))
        let state = try SyncVault.load(at: path, key: key)
        XCTAssertNil(state.previousLogins)
        XCTAssertTrue(SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: SyncStore(vault: state, persist: { _ in })))
        XCTAssertEqual(try SyncVault.load(at: path, key: key).id, state.id)
    }

    @MainActor func testUpgradeRequiresRenewalBeforeCreatingFreshRecordAndSurvivesRestart() async throws {
        let key = try Data.syncRandom(), path = try temporarySnapshot()
        try previousSnapshot(key: key, epoch: UUID()).write(to: path)
        let initial = try SyncVault.load(at: path, key: key)
        let home = server("home", name: "Home", deployment: "one")
        var sam = login("Sam", on: home)
        var saved = Data()
        let store = SyncStore(vault: initial, persist: { saved = try $0.snapshot(key: key) })
        let review = SyncEnrollmentCoordinator(entry: .existingAccounts, store: store, enrollAccount: { _, _, _ in
            throw SyncFailure.server(401)
        })
        try review.prepare(accounts: [sam], servers: [home], activeID: sam.id)
        await review.enroll()
        XCTAssertEqual(review.memberships[sam.id], .requiresRenewal)
        XCTAssertFalse(store.enabled)
        let renewal = try XCTUnwrap(review.resume(for: XCTUnwrap(review.trackedRows.first)))
        XCTAssertNil(renewal.renewed(with: sam))
        sam.epoch = UUID()
        let next = try XCTUnwrap(renewal.renewed(with: sam))
        let resumed = SyncStore(vault: try SyncVault.openSnapshot(saved, key: key),
                                persist: { saved = try $0.snapshot(key: key) })
        let record = try Data.syncRandom(16)
        let person = try SyncSigningKey()
        var uploaded = Data()
        let model = SyncEnrollmentCoordinator(entry: .resume(next), store: resumed, enrollAccount: { row, _, _ in
            var state = try XCTUnwrap(resumed.vault)
            var list = try state.list
            let fields = ["account_id": "Sam", "person_key": person.seed.syncEncoded,
                          "person_public_key": person.commitment.syncEncoded]
            let device = try SyncDeviceKey()
            let patch: SyncJSON = ["server_id": "one", "address": row.origin, "name": "Home",
                                   "fields": fields, "at": SyncPlatform.now, "kid": try device.point.syncHash.prefix(16).syncEncoded]
            try SyncStore.applyAccount(patch, list: &list, device: state.id)
            state.keys["one/Sam"] = device
            state.sessionEpochs = ["one/Sam": try XCTUnwrap(row.selection.epoch)]
            try state.adopt(list, remote: nil)
            try resumed.save(state)
            // A restart after enrolling the last saved login but before
            // activation must not select another user on the same server.
            let interrupted = SyncStore(vault: try SyncVault.openSnapshot(saved, key: key), persist: { _ in })
            let retry = SyncEnrollmentCoordinator(entry: .existingAccounts, store: interrupted)
            try retry.prepare(accounts: [self.login("Other", on: home)], servers: [home], activeID: nil)
            XCTAssertTrue(retry.trackedRows.isEmpty)
            XCTAssertTrue(retry.canSubmit)
            return "one/Sam"
        }, enableSync: { base in
            try await resumed.enable(at: base) { _, route, body in
                if route == "/v1/records/options" {
                    return ["record_id": record.syncEncoded, "challenge": try Data.syncRandom().syncEncoded]
                }
                uploaded = try body.syncBytes("sealed_list")
                return ["record_id": record.syncEncoded, "version": 1, "key_epoch": 1]
            }
        })
        try model.prepare(accounts: [sam], servers: [home], activeID: sam.id)
        await model.enroll()
        XCTAssertEqual(model.step, .backup)
        let result = try SyncVault.openSnapshot(saved, key: key)
        let remote = try XCTUnwrap(result.remote)
        XCTAssertEqual(remote.record, record)
        XCTAssertNil(result.previousLogins)
        XCTAssertEqual(result.sessionEpochs?["one/Sam"], sam.epoch)
        let bytes = try SyncCrypto.open(uploaded, key: remote.listKey, aad: SyncCrypto.aad("list", record, 1))
        let list = try SyncMerge.decode(SyncListCodec.unpad(bytes))
        let members = try SyncAccount.all(list.syncObjects("servers"))
        XCTAssertEqual(members.map(\.id), ["one/Sam"])
        XCTAssertEqual(members.first?.person, person.seed)
        XCTAssertNil(members.first?.consent)
        XCTAssertEqual(try list.syncObjects("openers").map { $0.mergeText("type") }, ["app-key"])
        XCTAssertEqual(try list.syncObjects("devices").map { $0.mergeText("id") }, [initial.id])
    }

    @MainActor func testUpgradeNeverReplacesUnreadableDataOrAnUnrelatedBackup() throws {
        let key = try Data.syncRandom(), path = try temporarySnapshot()
        let archive = path.appendingPathExtension("v1")
        let bytes = try previousSnapshot(key: key, epoch: UUID())
        var corrupt = bytes
        corrupt[0] ^= 1
        var current = try SyncVault.fresh().snapshot(key: key)
        current[current.count - 1] ^= 1
        let malformed = try SyncCrypto.seal(Data("{}".utf8), key: key, aad: Data("org.siloserver.silo.sync.local.v1".utf8))
        for (data, attemptedKey) in [(bytes, try Data.syncRandom()), (corrupt, key), (malformed, key), (current, key)] {
            try data.write(to: path)
            XCTAssertThrowsError(try SyncVault.load(at: path, key: attemptedKey))
            XCTAssertEqual(try Data(contentsOf: path), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        }
        try bytes.write(to: path)
        try corrupt.write(to: archive)
        XCTAssertThrowsError(try SyncVault.load(at: path, key: key))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertEqual(try Data(contentsOf: archive), corrupt)
    }
}
#endif

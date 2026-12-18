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

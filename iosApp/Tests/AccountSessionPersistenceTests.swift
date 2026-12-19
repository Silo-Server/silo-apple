import Foundation
import Observation
import Security
import XCTest
@testable import Silo

final class AccountSessionPersistenceTests: XCTestCase {
    private func harness() async throws -> (TokenStore, SharedKeychain, SharedDefaults, AccountStore) {
        let name = "AccountSessionPersistenceTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: defaults)
        let store = TokenStore(keychain: keychain, defaults: defaults, accounts: accounts)
        await store.switchActiveServer(serverId: "server")
        await store.setServerUrl("https://session.example")
        return (store, keychain, defaults, accounts)
    }
    private func installPairing(_ store: TokenStore, revision: UUID? = nil) async throws -> TokenStore.PairingInstallation {
        try await store.installPairing(serverID: "tv", origin: "https://tv.example", accessToken: "paired",
                                       refreshToken: "paired-refresh", accountID: "viewer", username: nil,
                                       replacingOtherAccounts: false, expectedRevision: revision ?? store.selectionRevision)
    }

    #if !os(tvOS)
    func testDeviceMatchCommitsOnlyReviewedInactiveAccountsTogether() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let selected = try await store.installAccountSession(accessToken: "current", refreshToken: "refresh", accountID: "a").account
        for id in ["b", "c"] {
            try await store.saveSyncSession(serverID: selected.serverId, origin: selected.origin, accessToken: "temporary",
                refreshToken: "temporary-refresh", accountID: id, username: nil, expectedRevision: store.selectionRevision)
        }
        let saved = try accounts.accounts()
        let remove = Set(saved.map(\.id)).subtracting([selected.id])
        XCTAssertEqual(remove.count, 2)
        try await store.saveSyncSession(serverID: selected.serverId, origin: selected.origin, accessToken: "renewed",
            refreshToken: "renewed-refresh", accountID: "c", username: nil, expectedRevision: store.selectionRevision)
        do {
            _ = try await store.signOutForSyncMatch(remove, snapshot: saved, keeping: selected)
            XCTFail("Removed a replacement session")
        } catch AccountStoreError.credentialsChanged {}
        let fresh = try accounts.accounts()
        XCTAssertEqual(fresh.count, 3)
        do {
            _ = try await store.signOutForSyncMatch([selected.id], snapshot: fresh, keeping: selected)
            XCTFail("Signed out the active account")
        } catch AccountStoreError.credentialsChanged {}
        let removed = try await store.signOutForSyncMatch(remove, snapshot: fresh, keeping: selected)
        XCTAssertEqual(Set(removed.map(\.id)), remove)
        XCTAssertEqual(try accounts.accounts().map(\.id), [selected.id])
        XCTAssertEqual(accounts.selection()?.localAccountId, selected.id)
    }

    @MainActor
    func testReviewedCleanupSurvivesRestartAndRetriesOnlyUnfinishedAccounts() async throws {
        let (tokens, keychain, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let kept = try await tokens.installAccountSession(accessToken: "current", refreshToken: "refresh", accountID: "a").account
        for user in ["b", "c"] {
            try await tokens.saveSyncSession(serverID: kept.serverId, origin: kept.origin, accessToken: "temporary",
                refreshToken: "temporary-refresh", accountID: user, username: nil, expectedRevision: tokens.selectionRevision)
        }
        let snapshot = try accounts.accounts()
        let extras = Set(snapshot.map(\.id)).subtracting([kept.id])
        let legacy = try XCTUnwrap(snapshot.first { $0.serverUserId == "b" })
        var index = try XCTUnwrap(accounts.loadIndex())
        index.legacyDataOwners[kept.serverId] = legacy.id
        try accounts.saveIndex(index)
        _ = try await tokens.signOutForSyncMatch(extras, snapshot: snapshot, keeping: kept)
        let reopened = AccountStore(keychain: keychain, defaults: defaults)
        var attempts = Set<String>()
        do {
            try await AccountSessions.resumeMatchCleanup(store: reopened) { item in
                attempts.insert(item.entry.localAccountId)
                XCTAssertEqual(item.ownedLegacyData, item.userID == "b")
                if item.userID == "b" { throw SyncFailure.diagnosticsCleanup }
            }
            XCTFail("Cleanup failure was not reported")
        } catch SyncFailure.diagnosticsCleanup {}
        XCTAssertEqual(attempts, extras)
        let again = AccountStore(keychain: keychain, defaults: defaults)
        XCTAssertEqual(try again.loadIndex()?.pendingMatchCleanup?.map(\.userID), ["b"])
        try await AccountSessions.resumeMatchCleanup(store: again) { item in
            XCTAssertEqual(item.entry.localAccountId, legacy.id)
        }
        XCTAssertNil(try accounts.loadIndex()?.pendingMatchCleanup)
        XCTAssertEqual(try accounts.accounts().map(\.id), [kept.id])
    }

    func testPersonalIntroductionsKeepPlayingAccountAndItsProfileSelected() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server"); _ = try? accounts.removeServer("other") }
        let current = try await store.installAccountSession(accessToken: "current", refreshToken: "refresh", accountID: "a")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("proof")
        let revision = store.selectionRevision
        for (server, origin) in [("server", "https://session.example"), ("other", "https://other.example")] {
            let saved = try await store.saveSyncSession(serverID: server, origin: origin, accessToken: "added",
                refreshToken: "added-refresh", accountID: "b", username: nil, expectedRevision: revision)
            do {
                try await store.saveSyncSession(serverID: server, origin: origin, accessToken: "late",
                    refreshToken: "late-refresh", accountID: "b", username: nil, expectedRevision: revision,
                    allowRefreshingLogin: false)
                XCTFail("A restore replaced a login saved during the request")
            } catch AccountStoreError.credentialsChanged {}
            XCTAssertEqual(try accounts.account(saved.id, onServer: server)?.epoch, saved.epoch)
            XCTAssertEqual(try accounts.account(saved.id, onServer: server)?.accessToken, "added")
            XCTAssertEqual(accounts.selection()?.localAccountId, current.account.id)
            XCTAssertEqual(store.selectionRevision, revision)
            XCTAssertTrue(try accounts.accounts(onServer: server).contains { $0.serverUserId == "b" && $0.isSignedIn })
        }
        do {
            try await store.saveSyncSession(serverID: "server", origin: current.account.origin, accessToken: "replacement",
                refreshToken: "replacement-refresh", accountID: "a", username: nil, expectedRevision: revision)
            XCTFail("Overwrote a playing account")
        } catch AccountStoreError.credentialsChanged {}
        let auth = await store.captureOrdinaryRequestAuth()
        XCTAssertEqual(auth?.profileId, "profile")
        XCTAssertEqual(auth?.profileToken, "proof")
        XCTAssertEqual(auth?.accessToken, "current")
    }
    #endif

    func testConditionalPairingRefusalPublishesNoSelectors() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server"); _ = try? accounts.removeServer("tv") }
        let stale = store.selectionRevision
        let login = try await store.installAccountSession(accessToken: "manual", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("proof")
        let revision = store.selectionRevision
        do {
            _ = try await installPairing(store, revision: stale)
            XCTFail("A newer sign-in superseded this pairing")
        } catch AccountStoreError.credentialsChanged {}
        do {
            let approved = TVPairingWriteExpectation(replacementEpoch: UUID())
            _ = try await TVPairingWriteExpectation.$approved.withValue(approved) { try await installPairing(store) }
            XCTFail("The approved login no longer exists")
        } catch AccountStoreError.credentialsChanged {}
        XCTAssertEqual(store.selectionRevision, revision)
        XCTAssertEqual(accounts.selection()?.localAccountId, login.account.localAccountId)
        XCTAssertTrue(try accounts.accounts(onServer: "tv").isEmpty)
        let route = await store.getServerUrl()
        let server = await store.getActiveServerId()
        let proof = await store.getProfileToken()
        XCTAssertEqual(route, "https://session.example")
        XCTAssertEqual(server, "server")
        XCTAssertEqual(proof, "proof")
    }

    func testPairingRollbackRestoresOnlyItsOwnSelection() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server"); _ = try? accounts.removeServer("tv") }
        let earlier = try await store.installAccountSession(accessToken: "initial", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("proof")
        let first = try await installPairing(store)
        let restored = await store.rollbackPairing(first)
        XCTAssertTrue(restored)
        XCTAssertTrue(try accounts.accounts(onServer: "tv").isEmpty)
        XCTAssertEqual(accounts.selection()?.localAccountId, earlier.account.localAccountId)
        let profile = await store.getProfileId()
        let proof = await store.getProfileToken()
        XCTAssertEqual(profile, "profile")
        XCTAssertEqual(proof, "proof")

        let second = try await installPairing(store)
        let manual = try await store.installAccountSession(accessToken: "manual", refreshToken: "new", accountID: "viewer")
        let rejected = await store.rollbackPairing(second)
        XCTAssertFalse(rejected)
        let current = await store.getAccessToken()
        XCTAssertEqual(current, "manual")
        XCTAssertEqual(try accounts.account(manual.account.localAccountId, onServer: "tv")?.epoch, manual.account.epoch)
        let route = await store.getServerUrl()
        XCTAssertEqual(route, "https://tv.example")
    }

    func testPairingRollbackAfterSwitchLeavesNewServerAndProofSelected() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("manual"); _ = try? accounts.removeServer("tv") }
        let attempt = try await installPairing(store)
        await store.setServerUrl("https://manual.example")
        await store.switchActiveServer(serverId: "manual")
        let login = try await store.installAccountSession(accessToken: "manual", refreshToken: "new", accountID: "viewer")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("manual-proof")
        let revision = store.selectionRevision
        let restored = await store.rollbackPairing(attempt)
        XCTAssertTrue(restored)
        XCTAssertTrue(try accounts.accounts(onServer: "tv").isEmpty)
        XCTAssertEqual(store.selectionRevision, revision)
        XCTAssertEqual(accounts.selection()?.localAccountId, login.account.localAccountId)
        let route = await store.getServerUrl()
        let proof = await store.getProfileToken()
        XCTAssertEqual(route, "https://manual.example")
        XCTAssertEqual(proof, "manual-proof")
    }

    func testInterruptedSignInCannotReopenThePreviousProfileAtLaunch() async throws {
        let (initial, keys, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let original = try await initial.installAccountSession(accessToken: "old", refreshToken: "old-refresh",
                                                              accountID: "12").account
        let epoch = try XCTUnwrap(original.epoch?.uuidString)
        await initial.setProfileId("protected")
        _ = await initial.setProfileToken("old-proof")
        let remembered = RememberedProfile(profileID: "protected", requiredPINAtSelection: true, accountEpoch: epoch)
        let launch = ProfileLaunchState(behavior: .automatic, rememberedByAccountID: [original.id: remembered])
        defaults.set(try JSONEncoder().encode(launch), forKey: SharedStorage.profileLaunchStateKey)
        XCTAssertEqual(launch.resolution(forAccount: original.id, accountEpoch: epoch, hasStoredProfileToken: true),
                       .restore(remembered))

        // Stop at the durable record write. No TokenStore publication or
        // AuthService cleanup runs in the interrupted process.
        let replacement = try accounts.saveSignIn(serverId: original.serverId, origin: original.origin,
            serverUserId: "12", username: nil, accessToken: "new", refreshToken: "new-refresh",
            replacingOtherAccounts: false, clearSelectedProfile: true).account
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertNotEqual(replacement.epoch, original.epoch)
        XCTAssertNil(try accounts.checkedProfileToken(for: original.id, onServer: original.serverId))
        XCTAssertNil(defaults.string(forKey: SharedStorage.profileIdKey))

        // Also exercise an older defaults snapshot surviving a Keychain commit.
        defaults.set("protected", forKey: SharedStorage.profileIdKey)
        let fresh = await restarted(keys, defaults)
        let capture = await fresh.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(capture)
        XCTAssertEqual(auth.accessToken, "new")
        XCTAssertNil(auth.profileId)
        XCTAssertNil(auth.profileToken)
        let activeEpoch = await fresh.getOrCreateAccountEpoch()
        let resolution = ProfileLaunchState.load(from: defaults).resolution(forAccount: original.id,
            accountEpoch: activeEpoch, hasStoredProfileToken: auth.profileToken != nil)
        XCTAssertEqual(resolution, .needsSelection)
        XCTAssertEqual(RestoredSessionAuthResolver.localState(hasServer: true, hasAccessToken: auth.accessToken != nil,
                                                             hasProfile: auth.profileId != nil), .needsProfile)
    }

    private final class RefusingSelectionDefaults: UserDefaults, @unchecked Sendable {
        override func set(_ value: Any?, forKey key: String) {
            if key == SharedStorage.activeAccountKey, data(forKey: key) != nil { return }
            super.set(value, forKey: key)
        }
    }

    func testRefusedSelectionRestoresPreviousViewerAcrossRestart() async throws {
        let name = "RefusedSelection.\(UUID().uuidString)"
        let suite = try XCTUnwrap(RefusingSelectionDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let keys = SharedKeychain(service: name, accessGroup: nil)
        let accounts = AccountStore(keychain: keys, defaults: defaults)
        defer { _ = try? accounts.removeServer("server") }
        let store = await restarted(keys, defaults)
        await store.setServerUrl("https://session.example")
        let original = try await store.installAccountSession(accessToken: "original", refreshToken: "refresh",
                                                              accountID: "12").account
        await store.setProfileId("profile")
        _ = await store.setProfileToken("proof")
        for explicit in [false, true] {
            let expected = await store.captureAccountInstallationExpectation()
            do {
                if explicit {
                    try await store.installAccountSessionForServer(serverID: "server", origin: original.origin,
                        accessToken: "rejected", refreshToken: "new-refresh", accountID: "34", expected: expected)
                } else {
                    try await store.installAccountSession(accessToken: "rejected", refreshToken: "new-refresh",
                        accountID: "34", replacingOtherAccounts: false, expectedAccount: expected.account)
                }
                XCTFail("Sign-in succeeded without selecting the new viewer")
            } catch AccountStoreError.writeFailed {}
            XCTAssertEqual(accounts.selection()?.localAccountId, original.id)
            XCTAssertEqual(try accounts.accounts(onServer: "server").map(\.credentials), [original.credentials])
            let reopened = await restarted(keys, defaults)
            for session in [store, reopened] {
                let auth = await session.captureOrdinaryRequestAuth()
                XCTAssertEqual(auth?.accessToken, "original")
                XCTAssertEqual(auth?.profileId, "profile")
                XCTAssertEqual(auth?.profileToken, "proof")
            }
        }
    }

    func testRefreshingInactiveServerDoesNotClearActiveProfile() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server"); _ = try? accounts.removeServer("other") }
        try await store.installAccountSession(accessToken: "current", refreshToken: "current-refresh", accountID: "12")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("active-proof")
        let other = try accounts.saveSignIn(serverId: "other", origin: "https://other.example", serverUserId: "34",
            username: nil, accessToken: "old", refreshToken: "old-refresh", replacingOtherAccounts: false).account
        XCTAssertTrue(accounts.setProfileToken("other-proof", for: other.id, onServer: "other"))
        let expected = await store.captureAccountInstallationExpectation()
        try await store.installAccountSessionForServer(serverID: "other", origin: other.origin, accessToken: "new",
                                                      refreshToken: "new-refresh", accountID: "34", expected: expected)
        XCTAssertNil(try accounts.checkedProfileToken(for: other.id, onServer: "other"))
        let capture = await store.captureOrdinaryRequestAuth()
        XCTAssertEqual(capture?.profileId, "profile")
        XCTAssertEqual(capture?.profileToken, "active-proof")
    }

    func testFailedInstallationAndPairingRollbackPreserveBlockedServer() async throws {
        let (initial, keys, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let previous = try await initial.installAccountSession(accessToken: "original", refreshToken: "refresh",
                                                               accountID: "12").account
        let store = TokenStore(keychain: keys, defaults: defaults, accounts: accounts, clearInstalledProof: { storage, proposed in
            proposed.accessToken != "rejected" && storage.setProfileToken(nil, for: proposed.id, onServer: proposed.serverId)
        })
        await store.switchActiveServer(serverId: "server")
        // A failed restore leaves the saved row present but unavailable to requests.
        let restored = await store.restoreAccountSession(.unreadable, for: "server")
        XCTAssertFalse(restored)
        func assertBlocked() async throws {
            let access = await store.getAccessToken()
            let request = await store.captureOrdinaryRequestAuth()
            XCTAssertNil(access)
            XCTAssertNil(request?.accessToken)
            XCTAssertEqual(try accounts.account(previous.id, onServer: "server")?.credentials, previous.credentials)
        }
        try await assertBlocked()
        do {
            try await store.installAccountSession(accessToken: "rejected", refreshToken: "new", accountID: "12")
            XCTFail("Expected proof deletion to fail")
        } catch AccountStoreError.writeFailed {}
        try await assertBlocked()
        let pairing = try await store.installPairing(serverID: "server", origin: previous.origin, accessToken: "paired",
            refreshToken: "new", accountID: "12", username: nil, replacingOtherAccounts: false,
            expectedRevision: store.selectionRevision)
        let paired = await store.getAccessToken()
        XCTAssertEqual(paired, "paired")
        let rolledBack = await store.rollbackPairing(pairing)
        XCTAssertTrue(rolledBack)
        try await assertBlocked()
        try await store.installAccountSession(accessToken: "accepted", refreshToken: "new", accountID: "12")
        let current = await store.captureOrdinaryRequestAuth()
        XCTAssertEqual(current?.accessToken, "accepted")
    }

    func testFailedProfileProofDeletionRestoresSignInBeforePublication() async throws {
        let (initial, keys, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let login = try await initial.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        await initial.setProfileId("profile")
        _ = await initial.setProfileToken("proof")
        let store = TokenStore(keychain: keys, defaults: defaults, accounts: accounts, clearInstalledProof: { storage, proposed in
            // Deletion runs while the old epoch is still the only durable login.
            let saved = try? storage.account(proposed.id, onServer: proposed.serverId)
            XCTAssertEqual(saved?.credentials, login.account.credentials)
            XCTAssertTrue(storage.setProfileToken(nil, for: proposed.id, onServer: proposed.serverId))
            return false
        })
        await store.switchActiveServer(serverId: "server")
        for explicit in [false, true] {
            let expected = await store.captureAccountInstallationExpectation()
            do {
                if explicit {
                    try await store.installAccountSessionForServer(serverID: "server", origin: "https://session.example",
                        accessToken: "rejected", refreshToken: "rejected-refresh", accountID: "12", expected: expected)
                } else {
                    try await store.installAccountSession(accessToken: "rejected", refreshToken: "rejected-refresh",
                                                          accountID: "12", expectedAccount: expected.account)
                }
                XCTFail("A stale proof survived sign-in")
            } catch AccountStoreError.writeFailed {}
            XCTAssertEqual(try accounts.account(login.account.id, onServer: "server")?.credentials, login.account.credentials)
            XCTAssertEqual(accounts.selection()?.localAccountId, login.account.id)
            let access = await store.getAccessToken()
            let profile = await store.getProfileId()
            let proof = await store.getProfileToken()
            XCTAssertEqual(access, "original")
            XCTAssertEqual(profile, "profile")
            XCTAssertEqual(proof, "proof")
        }
        let reopened = await restarted(keys, defaults)
        let proof = await reopened.getProfileToken()
        let access = await reopened.getAccessToken()
        XCTAssertEqual(proof, "proof")
        XCTAssertEqual(access, "original")
    }

    @MainActor
    func testPairingRegistryObserversCanReadCommittedAccountOnAnotherThread() async throws {
        let h = try await lifecycleHarness()
        let accounts = h.accounts
        defer { _ = try? accounts.removeServer("server"); _ = try? accounts.removeServer("tv") }
        XCTAssertNotNil(h.registry.addOrUpdate(ServerEntry(id: "tv", url: "https://tv.example",
                                                          fetchedName: "TV", lastUsedAt: Date())))
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let pairing = try await installPairing(h.store)
        let observed = expectation(description: "Both registry properties notify outside the credential lock")
        observed.expectedFulfillmentCount = 2
        let check: @Sendable () -> Void = {
            // A same-thread read can re-enter NSRecursiveLock and conceal
            // this inversion. A second thread must finish before we return.
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { read.signal() }
                do {
                    let current = try accounts.activeAccount(onServer: "tv")
                    XCTAssertEqual(current?.epoch, pairing.result.account.epoch)
                } catch { XCTFail("Failed to read committed account") }
            }
            XCTAssertEqual(read.wait(timeout: .now() + 3), .success)
            observed.fulfill()
        }
        withObservationTracking { _ = h.registry.entries } onChange: { check() }
        withObservationTracking { _ = h.registry.activeServerId } onChange: { check() }
        let committed = await h.registry.commitSwitchTo(serverId: "tv", holding: lease, installation: pairing)
        await h.http.endIdentityTransition(lease)
        XCTAssertTrue(committed)
        await fulfillment(of: [observed], timeout: 2)
        XCTAssertEqual(h.registry.activeServerId, "tv")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.activeServerIdKey), "tv")
    }

    @MainActor
    func testPairingRegistryCommitRejectsLoginDuringCacheClear() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("tv"); _ = try? h.accounts.removeServer("server") }
        let previous = try XCTUnwrap(h.registry.addOrUpdate(ServerEntry(id: "tv", url: "https://tv.example",
            fetchedName: "TV", lastUsedAt: Date())))
        var candidate = previous
        candidate.fetchedName = "Pairing name"
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let pairing = try await installPairing(h.store)
        let published = await h.registry.commitSwitchTo(serverId: "tv", holding: lease, installation: pairing,
                                                        saving: (candidate, previous)) {
            XCTAssertEqual(h.registry.entry(with: "tv"), previous)
            await h.store.setServerUrl("https://session.example")
            await h.store.switchActiveServer(serverId: "server")
            do {
                try await h.store.installAccountSession(accessToken: "manual", refreshToken: "manual-refresh", accountID: "12")
            } catch { XCTFail("Failed to install intervening login") }
            await h.store.setProfileId("new-profile")
            _ = await h.store.setProfileToken("new-proof")
        }
        XCTAssertFalse(published)
        let restored = await h.store.rollbackPairing(pairing)
        await h.http.endIdentityTransition(lease)
        XCTAssertTrue(restored)
        XCTAssertEqual(h.registry.entry(with: "tv"), previous)
        XCTAssertEqual(h.registry.activeServerId, "server")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.activeServerIdKey), "server")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.serverUrlKey), "https://session.example")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.profileIdKey), "new-profile")
        let current = await h.store.getAccessToken()
        let proof = await h.store.getProfileToken()
        XCTAssertEqual(current, "manual")
        XCTAssertEqual(proof, "new-proof")
        let reopened = ServerRegistry(defaults: h.defaults, keychain: h.keys, accounts: h.accounts,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults), tokenStore: h.store, httpClient: h.http)
        XCTAssertEqual(reopened.entry(with: "tv"), previous)
    }

    @MainActor
    func testPairingRegistryCommitRequiresTheExactSelectionRevision() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("tv"); _ = try? h.accounts.removeServer("server") }
        let candidate = ServerEntry(id: "tv", url: "https://tv.example", fetchedName: "TV", lastUsedAt: Date())
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let stale = try await installPairing(h.store)
        let refused = await h.registry.commitSwitchTo(serverId: "tv", holding: lease, installation: stale,
                                                      saving: (candidate, nil)) {
            XCTAssertNil(h.registry.entry(with: "tv"))
            await h.store.setProfileId("intervening")
            await h.store.setProfileId(nil)
        }
        XCTAssertFalse(refused)
        XCTAssertNil(h.registry.entry(with: "tv"))
        let reopened = ServerRegistry(defaults: h.defaults, keychain: h.keys, accounts: h.accounts,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults), tokenStore: h.store, httpClient: h.http)
        XCTAssertNil(reopened.entry(with: "tv"))
        XCTAssertEqual(h.registry.activeServerId, "server")
        let fresh = try await installPairing(h.store)
        let committed = await h.registry.commitSwitchTo(serverId: "tv", holding: lease, installation: fresh,
                                                        saving: (candidate, nil))
        await h.http.endIdentityTransition(lease)
        XCTAssertTrue(committed)
        XCTAssertEqual(h.registry.entry(with: "tv")?.fetchedName, "TV")
        XCTAssertEqual(h.registry.activeServerId, "tv")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.activeServerIdKey), "tv")
        XCTAssertEqual(h.store.selectionRevision, fresh.revision)
    }

    @MainActor
    func testPairingRegistryPreservesALaterServerUpdate() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("tv"); _ = try? h.accounts.removeServer("server") }
        let previous = try XCTUnwrap(h.registry.addOrUpdate(ServerEntry(id: "tv", url: "https://tv.example",
            fetchedName: "Original", lastUsedAt: Date())))
        var candidate = previous
        candidate.fetchedName = "Pairing name"
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let pairing = try await installPairing(h.store)
        let published = await h.registry.commitSwitchTo(serverId: "tv", holding: lease, installation: pairing,
                                                        saving: (candidate, previous)) {
            XCTAssertTrue(h.registry.updateFetchedName(for: "tv", fetchedName: "Later name"))
        }
        let restored = await h.store.rollbackPairing(pairing)
        await h.http.endIdentityTransition(lease)
        XCTAssertFalse(published)
        XCTAssertTrue(restored)
        XCTAssertEqual(h.registry.activeServerId, "server")
        XCTAssertEqual(h.registry.entry(with: "tv")?.fetchedName, "Later name")
    }

    func testPairingApprovalCannotReplaceANewerManualSignIn() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        func install(_ token: String) async throws -> Account {
            try await store.installAccountSession(accessToken: token, refreshToken: "refresh-" + token,
                                                  accountID: "viewer", replacingOtherAccounts: false).account
        }
        let first = try await install("first")
        let approved = TVPairingWriteExpectation(replacementEpoch: try XCTUnwrap(first.epoch))
        let manual = try await install("manual")
        _ = await store.setProfileToken("manual-proof")
        for stale in [approved, TVPairingWriteExpectation(replacementEpoch: nil)] {
            do {
                _ = try await TVPairingWriteExpectation.$approved.withValue(stale) { try await install("late") }
                XCTFail("A stale pairing replaced the new login")
            } catch AccountStoreError.credentialsChanged {}
            let current = try accounts.account(manual.localAccountId, onServer: "server")
            XCTAssertEqual(current?.credentials, manual.credentials)
            let access = await store.getAccessToken()
            let proof = await store.getProfileToken()
            XCTAssertEqual(access, "manual")
            XCTAssertEqual(proof, "manual-proof")
        }
        let current = TVPairingWriteExpectation(replacementEpoch: try XCTUnwrap(manual.epoch))
        let replacement = try await TVPairingWriteExpectation.$approved.withValue(current) {
            try await install("approved")
        }
        XCTAssertEqual(replacement.localAccountId, manual.localAccountId)
        XCTAssertNotEqual(replacement.epoch, manual.epoch)
    }

    func testServerMergePreservesVerifiedPairingOwnerThroughExpiry() async throws {
        let (_, keys, defaults, accounts) = try await harness()
        _ = try accounts.commitMigration([], pendingLegacyCleanup: [])
        defer { _ = try? accounts.removeServer("survivor") }
        let owner = TVAccountOwnership(pairing: "pair", server: "deployment", account: "a", join: "2026-12-01T00:00:00.000Z")
        func save(_ id: String) throws -> Account {
            try accounts.saveSignIn(serverId: "server", origin: "https://session.example", serverUserId: id,
                                    username: id, accessToken: "synthetic", refreshToken: nil,
                                    replacingOtherAccounts: false).account
        }
        let paired = try TVAccountOwnership.$installing.withValue(owner) { try save("a") }
        let manual = try save("b")
        let merge = try accounts.planServerMerge(dropping: "server", into: "survivor")
        try accounts.commitServerMerge(merge, origin: "https://survivor.example")
        accounts.finishServerMergeCleanup()
        let restored = AccountStore(keychain: keys, defaults: defaults)
        let moved = try XCTUnwrap(restored.account(paired.id, onServer: "survivor"))
        XCTAssertEqual(moved.epoch, paired.epoch)
        XCTAssertEqual(moved.tvOwner, owner)
        XCTAssertNil(try restored.account(manual.id, onServer: "survivor")?.tvOwner)
        try restored.markNeedsSignIn(expected: moved.credentials, onServer: "survivor")
        let expired = try XCTUnwrap(restored.account(paired.id, onServer: "survivor"))
        let renewal = try XCTUnwrap(AccountSignInRequest.renewal(SavedAccountSummary(expired)).pairedRenewal)
        XCTAssertEqual(renewal.serverId, "survivor")
        XCTAssertEqual(renewal.owner.server, "deployment")
    }

    func testPairedChoiceInvalidatedDuringSwitchCannotCommitAfterward() async throws {
        let (store, _, _, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        let attempt = PairedProfileAttempt()
        try await store.installAccountSession(accessToken: "synthetic", refreshToken: "refresh", accountID: "12")
        let identity = await store.refreshAccountIdentity()
        let target = try XCTUnwrap(identity)
        attempt.invalidate()
        let stale = await store.activateProfile(profileID: "child", profileToken: "old-proof", expectedAccount: target,
                                                requiringNoOpenProfile: true, pairedAttempt: attempt)
        XCTAssertFalse(stale)
        let current = await store.getProfileId()
        XCTAssertNil(current)
        let account = try XCTUnwrap(target.localAccountId)
        XCTAssertNil(try accounts.checkedProfileToken(for: account, onServer: "server"))
        let fresh = await store.activateProfile(profileID: "child", profileToken: "new-proof", expectedAccount: target,
                                                requiringNoOpenProfile: true, pairedAttempt: PairedProfileAttempt())
        XCTAssertTrue(fresh)
        XCTAssertEqual(try accounts.checkedProfileToken(for: account, onServer: "server"), "new-proof")
    }

    @MainActor
    func testRefusedPairingCommitRestoresSelectedViewerAndBothProofs() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("server") }
        let previous = try XCTUnwrap(h.registry.entry(with: "server"))
        let viewerA = try XCTUnwrap(h.accounts.selection())
        let viewerB = try h.accounts.saveSignIn(serverId: "server", origin: previous.url, serverUserId: "34",
            username: nil, accessToken: "saved", refreshToken: "saved-refresh", replacingOtherAccounts: false).account
        XCTAssertTrue(h.accounts.setProfileToken("saved-proof", for: viewerB.id, onServer: "server"))
        var candidate = previous
        candidate.fetchedName = "Pairing name"
        var refusedName: String?
        let registry = ServerRegistry(defaults: h.defaults, keychain: h.keys, accounts: h.accounts,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults), persistenceOverride: { entries, _ in
                refusedName = entries.first { $0.id == "server" }?.fetchedName
                return false
            },
            tokenStore: h.store, httpClient: h.http)
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let attempt = try await h.store.installPairing(serverID: "server", origin: previous.url, accessToken: "paired",
            refreshToken: "paired-refresh", accountID: "34", username: nil, replacingOtherAccounts: false,
            expectedRevision: h.store.selectionRevision)
        XCTAssertEqual(h.accounts.selection()?.localAccountId, viewerB.id)
        let committed = await registry.commitSwitchTo(serverId: "server", holding: lease, installation: attempt,
                                                       saving: (candidate, previous))
        let restored = await h.store.rollbackPairing(attempt)
        await h.http.endIdentityTransition(lease)
        XCTAssertFalse(committed)
        XCTAssertTrue(restored)
        XCTAssertEqual(refusedName, "Pairing name")
        XCTAssertEqual(registry.entry(with: "server"), previous)
        XCTAssertEqual(h.accounts.selection(), viewerA)
        XCTAssertEqual(try h.accounts.account(viewerB.id, onServer: "server")?.credentials, viewerB.credentials)
        XCTAssertEqual(h.accounts.profileToken(for: viewerB.id, onServer: "server"), "saved-proof")
        let reopened = await restarted(h.keys, h.defaults)
        for store in [h.store, reopened] {
            let auth = await store.captureOrdinaryRequestAuth()
            XCTAssertEqual(auth?.accessToken, "original")
            XCTAssertEqual(auth?.profileId, "profile")
            XCTAssertEqual(auth?.profileToken, "proof")
        }
    }

    private func restarted(_ keychain: SharedKeychain, _ defaults: SharedDefaults) async -> TokenStore {
        let store = TokenStore(keychain: keychain, defaults: defaults)
        await store.switchActiveServer(serverId: "server")
        return store
    }
    @MainActor
    private func lifecycleHarness(
        purgeDiagnostics: @escaping @Sendable (String) async -> Bool = { _ in true },
        unregisterPush: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> (
        store: TokenStore, keys: SharedKeychain, defaults: SharedDefaults,
        accounts: AccountStore, registry: ServerRegistry, auth: AuthService, http: HTTPClient, stub: APIv2TestStub
    ) {
        let (store, keys, defaults, accounts) = try await harness()
        defaults.set(true, forKey: ServerRegistry.migratedKey)
        let preferences = ProfileLaunchPreferences(defaults: defaults)
        let stub = APIv2TestStub()
        stub.reply(204, "")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: store)
        let registry = ServerRegistry(defaults: defaults, keychain: keys, accounts: accounts,
            launchPreferences: preferences, tokenStore: store, httpClient: http, unregisterPush: unregisterPush)
        XCTAssertNotNil(registry.addOrUpdate(ServerEntry(id: "server", url: "https://session.example",
            fetchedName: "Test Server", lastUsedAt: Date())))
        let switched = await registry.switchTo(serverId: "server")
        XCTAssertTrue(switched)
        let auth = AuthService(serverRegistry: registry, launchPreferences: preferences,
            httpClient: http, tokenStore: store, defaults: defaults, accounts: accounts,
            purgeDiagnostics: purgeDiagnostics, unregisterPush: unregisterPush)
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("proof")
        let epoch = await store.getOrCreateAccountEpoch()
        let account = await store.refreshAccountIdentity()?.localAccountId
        preferences.remember(profileID: "profile", requiresPIN: true,
            accountEpoch: try XCTUnwrap(epoch), forAccount: try XCTUnwrap(account))
        return (store, keys, defaults, accounts, registry, auth, http, stub)
    }

    /// Records each request to turn a server's pushes off with the access
    /// token the device still held at the time.
    private final class PushOffProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        var store: TokenStore?

        var calls: [String] { lock.withLock { recorded } }

        func record(_ serverID: String) async {
            let token = await store?.getAccessToken()
            lock.withLock { recorded.append("\(serverID):\(token ?? "none")") }
        }
    }

    /// A server can only be told to stop pushing while this device can still
    /// authenticate to it, so sign-out and removal ask before clearing.
    @MainActor
    func testSignOutAndRemovalTurnPushOffBeforeClearingCredentials() async throws {
        for removesServer in [false, true] {
            let probe = PushOffProbe()
            let h = try await lifecycleHarness(unregisterPush: { await probe.record($0) })
            probe.store = h.store

            if removesServer {
                let removed = await h.registry.remove(serverId: "server")
                XCTAssertTrue(removed)
            } else {
                let outcome = await h.auth.signOutWithOutcome()
                XCTAssertEqual(outcome, .completed)
            }

            XCTAssertEqual(probe.calls, ["server:original"])
            let remaining = await h.store.getAccessToken()
            XCTAssertNil(remaining)
        }
    }

    /// Removing a server turns its pushes off first. When the removal then
    /// fails, the server stays saved and signed in, so its pushes are turned
    /// back on rather than left off for good.
    @MainActor
    func testFailedRemovalOfAnInactiveServerTurnsItsPushesBackOn() async throws {
        let (store, keys, defaults, _) = try await harness()
        defaults.set(true, forKey: ServerRegistry.migratedKey)
        let pushes = PushCalls()
        var allowsPersistence = true
        let registry = ServerRegistry(defaults: defaults, keychain: keys,
            launchPreferences: ProfileLaunchPreferences(defaults: defaults),
            persistenceOverride: { _, _ in allowsPersistence }, tokenStore: store,
            httpClient: HTTPClient(session: APIv2TestStub().makeSession(), tokenStore: store),
            unregisterPush: { pushes.record("off \($0)") }, restorePush: { pushes.record("on \($0)") })
        XCTAssertNotNil(registry.addOrUpdate(ServerEntry(id: "server", url: "https://session.example",
            fetchedName: nil, lastUsedAt: Date())))
        XCTAssertNotNil(registry.addOrUpdate(ServerEntry(id: "other", url: "https://other.example",
            fetchedName: nil, lastUsedAt: Date())))
        allowsPersistence = false

        let removed = await registry.remove(serverId: "other")

        XCTAssertFalse(removed)
        XCTAssertNotNil(registry.entry(with: "other"))
        XCTAssertEqual(pushes.calls, ["off other", "on other"])
    }

    private final class PushCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        var calls: [String] { lock.withLock { recorded } }
        func record(_ call: String) { lock.withLock { recorded.append(call) } }
    }

    @MainActor
    func testSignOutReportsDiagnosticsFailureWithoutKeepingCredentials() async throws {
        let h = try await lifecycleHarness(purgeDiagnostics: { _ in false })
        let outcome = await h.auth.signOutWithOutcome()
        XCTAssertEqual(outcome, .diagnosticsCleanupFailed)
        XCTAssertFalse(h.auth.isLoggedIn)
        XCTAssertNotNil(h.registry.activeServer)
        let restored = await restarted(h.keys, h.defaults).getAccessToken()
        XCTAssertNil(restored)
        try await h.store.installAccountSession(accessToken: "replacement", refreshToken: "new-refresh", accountID: "12")
        XCTAssertTrue(h.auth.isLoggedIn)
    }

    @MainActor
    func testSignOutCompletesBeforeServerRepliesAndStaysSignedOutAfterRestart() async throws {
        let h = try await lifecycleHarness()
        h.stub.hold()
        defer { h.stub.release() }
        let completed = expectation(description: "Local sign-out does not wait for the server")
        let operation = Task {
            let result = await h.auth.signOutWithOutcome()
            completed.fulfill()
            return result
        }
        await fulfillment(of: [completed], timeout: 2)
        let result = await operation.value
        XCTAssertEqual(result, .completed)
        XCTAssertNotNil(h.registry.activeServer)
        XCTAssertFalse(h.auth.isLoggedIn)
        XCTAssertNil(h.defaults.string(forKey: SharedStorage.profileIdKey))
        XCTAssertTrue(ProfileLaunchPreferences(defaults: h.defaults).state.rememberedByAccountID.isEmpty)
        let restored = await restarted(h.keys, h.defaults).getAccessToken()
        XCTAssertNil(restored)
        await h.stub.waitUntilHeld()
        XCTAssertEqual(h.stub.requestedPaths, ["/api/v2/auth/logout"])
        XCTAssertEqual(h.stub.requests.first?.header("Authorization"), "Bearer original")
        // v2 logout refuses the profile header; the outgoing profile and its
        // proof stay off the revocation.
        XCTAssertNil(h.stub.requests.first?.header("X-Profile-Id"))
        XCTAssertNil(h.stub.requests.first?.header("X-Profile-Token"))
    }

    @MainActor
    func testLateUnauthorizedLogoutCannotRefreshOrClearNewLogin() async throws {
        let h = try await lifecycleHarness()
        let capture = await h.store.captureOrdinaryRequestAuth()
        let outgoing = try XCTUnwrap(capture)
        h.stub.reply(401, "{}")
        h.stub.hold()
        defer { h.stub.release() }
        let revoke = Task { await h.http.revokeSession(outgoing) }
        await h.stub.waitUntilHeld()
        _ = await h.store.clearTokens()
        let expected = await h.store.refreshAccountIdentity()
        try await h.auth.installSession(accessToken: "replacement", refreshToken: "replacement-refresh",
            accountID: "1", expectedAccount: XCTUnwrap(expected))
        h.stub.release()
        await revoke.value
        let access = await h.store.getAccessToken()
        XCTAssertEqual(access, "replacement")
        XCTAssertTrue(h.auth.isLoggedIn)
        XCTAssertEqual(h.stub.requestedPaths, ["/api/v2/auth/logout"])
    }

    @MainActor
    func testRemovingLastServerSurvivesRestartAndReaddingRequiresLogin() async throws {
        let h = try await lifecycleHarness()
        let removed = await h.registry.remove(serverId: "server")
        XCTAssertTrue(removed)
        XCTAssertTrue(h.registry.entries.isEmpty)
        XCTAssertNil(h.registry.activeServerId)
        XCTAssertNil(h.defaults.string(forKey: SharedStorage.serverUrlKey))
        XCTAssertNil(h.defaults.string(forKey: SharedStorage.profileIdKey))
        let restored = ServerRegistry(defaults: h.defaults, keychain: h.keys,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults),
            tokenStore: h.store, httpClient: h.http)
        XCTAssertTrue(restored.entries.isEmpty)
        XCTAssertNil(restored.activeServerId)
        XCTAssertNotNil(restored.addOrUpdate(ServerEntry(id: "server", url: "https://session.example",
            fetchedName: nil, lastUsedAt: Date())))
        let switched = await restored.switchTo(serverId: "server")
        XCTAssertTrue(switched)
        let access = await h.store.getAccessToken()
        XCTAssertNil(access)
        let account = await h.store.refreshAccountIdentity()
        try await h.auth.installSession(accessToken: "new-login", refreshToken: "new-refresh",
            accountID: "1", expectedAccount: XCTUnwrap(account))
        let relaunched = await restarted(h.keys, h.defaults).getAccessToken()
        XCTAssertEqual(relaunched, "new-login")
    }

    @MainActor
    func testRemovingActiveServerPreservesFallbackAccount() async throws {
        let h = try await lifecycleHarness()
        XCTAssertNotNil(h.registry.addOrUpdate(ServerEntry(id: "fallback", url: "https://fallback.example",
            fetchedName: nil, lastUsedAt: .distantPast)))
        let before = await h.store.captureAccountInstallationExpectation()
        try await h.store.installAccountSessionForServer(serverID: "fallback", origin: "https://fallback.example",
            accessToken: "fallback-access", refreshToken: "fallback-refresh", accountID: "34", expected: before)
        let removed = await h.registry.remove(serverId: "server")
        XCTAssertTrue(removed)
        XCTAssertEqual(h.registry.activeServerId, "fallback")
        XCTAssertEqual(h.defaults.string(forKey: SharedStorage.serverUrlKey), "https://fallback.example")
        let access = await h.store.getAccessToken()
        XCTAssertEqual(access, "fallback-access")
        let oldAccess = await h.store.getAccessToken(for: "server")
        XCTAssertNil(oldAccess)
        XCTAssertTrue(h.auth.isLoggedIn)
    }

    func testDelayedLoginInstallRejectsSameAccountReloginInsideActor() async throws {
        let (store, _, _, _) = try await harness()
        try await store.installAccountSession(accessToken: "first", refreshToken: "first-refresh", accountID: "12")
        let captured = await store.refreshAccountIdentity()
        let expected = try XCTUnwrap(captured)
        try await store.installAccountSession(accessToken: "new-login", refreshToken: "new-refresh", accountID: "12")
        do {
            try await store.installAccountSession(accessToken: "delayed", refreshToken: "delayed-refresh", accountID: "12", expectedAccount: expected)
            XCTFail("Delayed installer replaced newer login")
        } catch HTTPError.requestIdentityChanged {}
        let current = await store.getAccessToken()
        XCTAssertEqual(current, "new-login")
    }

    func testReceiverExpectationFencesSwitchAwayAndBackAndConsumesSuccess() async throws {
        let (store, _, _, accounts) = try await harness()
        let expected = await store.captureAccountInstallationExpectation()
        await store.switchActiveServer(serverId: "other")
        await store.switchActiveServer(serverId: "server")
        do {
            try await store.installAccountSessionForServer(serverID: "candidate", origin: "https://candidate.example",
                accessToken: "delayed", refreshToken: "delayed-refresh", accountID: "12", expected: expected)
            XCTFail("Changed owner accepted")
        } catch HTTPError.requestIdentityChanged {}
        let fresh = await store.captureAccountInstallationExpectation()
        try await store.installAccountSessionForServer(serverID: "candidate", origin: "https://candidate.example",
            accessToken: "new", refreshToken: "new-refresh", accountID: "12", expected: fresh)
        let active = await store.getActiveServerId()
        XCTAssertEqual(active, "server", "Persisting an explicit candidate does not retarget active credentials")
        do {
            try await store.installAccountSessionForServer(serverID: "candidate", origin: "https://candidate.example",
                accessToken: "duplicate", refreshToken: "duplicate-refresh", accountID: "12", expected: fresh)
            XCTFail("Successful installation must consume its expectation")
        } catch HTTPError.requestIdentityChanged {}
        let value = try XCTUnwrap(accounts.accounts(onServer: "candidate").first)
        XCTAssertEqual(value.accessToken, "new")
    }

    func testTemporaryHandoffCannotReplaceNewerLogin() async throws {
        let (store, _, _, _) = try await harness()
        let expected = await store.captureAccountInstallationExpectation()
        try await store.installAccountSession(accessToken: "new-login", refreshToken: "new-refresh", accountID: "12")
        let scope = TemporaryAuthScope(serverId: "candidate", serverURL: "https://candidate.example",
            accessToken: "temporary", refreshToken: "temporary-refresh", profileId: "profile",
            profileToken: "proof", controllerDeviceId: "controller", expiresAt: Date().addingTimeInterval(600))
        let installed = await store.beginTemporaryScope(scope, expected: expected)
        XCTAssertNil(installed)
        let current = await store.getAccessToken()
        XCTAssertEqual(current, "new-login")
    }

    func testReceiverInitialSetupAndExistingProfileProofBoundary() async throws {
        let (store, keys, defaults, _) = try await harness()
        try await store.installAccountSession(accessToken: "old", refreshToken: "old-refresh", accountID: "12")
        await store.setProfileId("old-profile")
        _ = await store.setProfileToken("old-proof")
        let expected = await store.captureAccountInstallationExpectation()
        try await store.installAccountSessionForServer(serverID: "server", origin: "https://session.example",
            accessToken: "new", refreshToken: "new-refresh", accountID: "13", expected: expected)
        let proof = await store.getProfileToken()
        XCTAssertNil(proof)
        let fresh = TokenStore(keychain: keys, defaults: defaults)
        let blankExpected = await fresh.captureAccountInstallationExpectation()
        XCTAssertNil(blankExpected.account)
        try await fresh.installAccountSessionForServer(serverID: "candidate", origin: "https://candidate.example",
            accessToken: "setup", refreshToken: "setup-refresh", accountID: "14", expected: blankExpected)
        await fresh.setServerUrl("https://candidate.example")
        await fresh.switchActiveServer(serverId: "candidate")
        let access = await fresh.getAccessToken()
        XCTAssertEqual(access, "setup")
    }

    @MainActor
    func testSignOutAfterLocalCleanupRejectsReplacementEvenWhenInactive() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("server") }
        let original = try XCTUnwrap(h.accounts.accounts(onServer: "server").first)
        try await h.store.installAccountSession(accessToken: "next", refreshToken: "new", accountID: "12")
        let active = await h.auth.signOut(expecting: original)
        XCTAssertEqual(active.outcome, .refused)

        await h.store.switchActiveServer(serverId: "other")
        let inactive = await h.store.signOutInactiveAccount(original)
        XCTAssertFalse(inactive.durable)
        let saved = try XCTUnwrap(h.accounts.account(original.localAccountId, onServer: "server"))
        XCTAssertEqual(saved.accessToken, "next")
        let current = await h.store.signOutInactiveAccount(saved)
        XCTAssertTrue(current.durable)
    }

    func testDelayedSignOutCannotRemoveANewerLoginToTheSameAccount() async throws {
        let (store, keys, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
        try await store.installAccountSession(accessToken: "first", refreshToken: "old", accountID: "12")
        let previous = await store.refreshAccountIdentity()
        XCTAssertNotNil(previous)
        try await store.installAccountSession(accessToken: "next", refreshToken: "new", accountID: "12")
        let result = await store.signOutActiveAccount(ifCurrent: previous)
        XCTAssertNil(result)
        let restored = await restarted(keys, defaults)
        let token = await restored.getAccessToken()
        XCTAssertEqual(token, "next")
    }

    /// Seed the stored JSON directly, without a secondary pairing index or a completed enrollment.
    private func pairedRecord() async throws -> (SharedKeychain, SharedDefaults, String, String) {
        let (store, keys, defaults, accounts) = try await harness()
        addTeardownBlock {
            _ = try? accounts.removeServer("server")
            let shared = keys.withAudience(AccountStore.audience)
            _ = shared.delete(SharedStorage.accountIndexAccount)
            _ = shared.delete(SharedStorage.accountIndexBackupAccount)
        }
        try await store.installAccountSession(accessToken: "one", refreshToken: "original", accountID: "12")
        let id = try XCTUnwrap(accounts.accounts(onServer: "server").first?.localAccountId)
        let key = SharedStorage.accountRecordAccount(serverID: "server", localAccountID: id)
        let shared = keys.withAudience(AccountStore.audience)
        let raw = try XCTUnwrap(shared.getChecked(key))
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        record["tvOwner"] = ["pairing": "pair", "server": "remote", "account": "12", "join": "join"]
        // SHA256 of the original refresh token.
        record["enrollmentReceipt"] = "BoLF8gdvCZw0z90VqeBjhJ7UN6SWd+b8xbQZjHZXW+U="
        let data = try JSONSerialization.data(withJSONObject: record)
        XCTAssertTrue(shared.set(String(decoding: data, as: UTF8.self), for: key))
        return (keys, defaults, id, key)
    }

    func testPairingAndEnrollmentSurviveRotationAndProfileWriteAcrossRestart() async throws {
        let (keys, defaults, id, _) = try await pairedRecord()
        let accounts = AccountStore(keychain: keys, defaults: defaults)
        let original = try XCTUnwrap(accounts.account(id, onServer: "server"))
        _ = try accounts.rotateTokens(expected: original.credentials, onServer: "server",
            accessToken: "two", refreshToken: "rotated")
        try accounts.updateCachedProfiles([], maxProfiles: 2, for: id, onServer: "server")

        let restarted = AccountStore(keychain: keys, defaults: defaults)
        let saved = try XCTUnwrap(restarted.account(id, onServer: "server"))
        XCTAssertEqual(saved.refreshToken, "rotated")
        XCTAssertEqual(saved.maxProfiles, 2)
        XCTAssertEqual(saved.tvOwner, TVAccountOwnership(pairing: "pair", server: "remote", account: "12", join: "join"))
        XCTAssertEqual(saved.enrollmentReceipt, Data(base64Encoded: "BoLF8gdvCZw0z90VqeBjhJ7UN6SWd+b8xbQZjHZXW+U="))

        try restarted.markNeedsSignIn(expected: saved.credentials, onServer: "server")
        let expired = try XCTUnwrap(restarted.account(id, onServer: "server"))
        XCTAssertEqual(expired.tvOwner, saved.tvOwner)
        XCTAssertNil(expired.enrollmentReceipt)
    }

    func testManualReplacementDiscardsPairingAndEnrollment() async throws {
        let (keys, defaults, id, _) = try await pairedRecord()
        let accounts = AccountStore(keychain: keys, defaults: defaults)
        _ = try accounts.saveSignIn(serverId: "server", origin: "https://session.example",
            serverUserId: "12", username: nil, accessToken: "manual", refreshToken: "new",
            replacingOtherAccounts: false)
        let restarted = AccountStore(keychain: keys, defaults: defaults)
        let saved = try XCTUnwrap(restarted.account(id, onServer: "server"))
        XCTAssertEqual(saved.accessToken, "manual")
        XCTAssertNil(saved.tvOwner)
        XCTAssertNil(saved.enrollmentReceipt)
    }

    func testSignOutRemovesPairedRecord() async throws {
        let (keys, defaults, id, key) = try await pairedRecord()
        let accounts = AccountStore(keychain: keys, defaults: defaults)
        try accounts.signOut(id, onServer: "server")
        XCTAssertNil(try keys.withAudience(AccountStore.audience).getChecked(key))
    }

    /// The profile limit read with a profile list is kept with the account,
    /// so the profile menu knows it after a restart, before any list is
    /// read again.
    func testProfileLimitIsSavedWithTheCachedProfileList() async throws {
        let (store, keys, defaults, _) = try await harness()
        try await store.installAccountSession(accessToken: "one", refreshToken: "refresh-one", accountID: "12")
        let identityValue = await store.refreshAccountIdentity()
        let identity = try XCTUnwrap(identityValue)
        let only = AccountProfile(
            id: "p-owner", name: "Owner", avatarEmoji: nil, avatarImageUrl: nil, hasPin: false, isChild: false
        )

        let saved = await store.updateCachedProfiles([only], maxProfiles: 1, expected: identity)
        XCTAssertTrue(saved)
        let unchanged = await store.updateCachedProfiles([only], maxProfiles: 1, expected: identity)
        XCTAssertFalse(unchanged)

        let afterRestart = try XCTUnwrap(
            AccountStore(keychain: keys, defaults: defaults).accounts(onServer: "server").first
        )
        XCTAssertEqual(afterRestart.cachedProfiles, [only])
        XCTAssertEqual(afterRestart.maxProfiles, 1)

        // A later list that omits the limit means it is unknown again.
        let cleared = await store.updateCachedProfiles([only], maxProfiles: nil, expected: identity)
        XCTAssertTrue(cleared)
        XCTAssertNil(try AccountStore(keychain: keys, defaults: defaults).accounts(onServer: "server").first?.maxProfiles)
    }

    func testInstallRestartReloginAndOriginBinding() async throws {
        let (store, keys, defaults, _) = try await harness()
        try await store.installAccountSession(accessToken: "one", refreshToken: "refresh-one", accountID: "12")
        let first = await store.getOrCreateAccountEpoch()
        let next = await restarted(keys, defaults)
        let restored = await next.getAccessToken()
        XCTAssertEqual(restored, "one")
        let restoredEpoch = await next.getOrCreateAccountEpoch()
        XCTAssertEqual(restoredEpoch, first)
        try await next.installAccountSession(accessToken: "two", refreshToken: "refresh-two", accountID: "12")
        let second = await next.getOrCreateAccountEpoch()
        XCTAssertNotEqual(first, second)
        await next.setServerUrl("https://different.example")
        let foreign = await next.getAccessToken()
        XCTAssertNil(foreign)
    }
    func testAccountReadCannotBindItsResultToAReplacementLogin() async throws {
        let (store, _, _, _) = try await harness()
        await store.saveTokens(accessToken: "original", refreshToken: "original-refresh")
        let stub = StubURLProtocol.Handler()
        stub.expect(StubURLProtocol.method("GET", path: "/api/v2/account/me")) { _ in
            _ = await store.clearTokens()
            await store.saveTokens(accessToken: "replacement", refreshToken: "replacement-refresh")
            return .json(#"{"id":"12","username":"Original","email":"","role":"user","permissions":[],"download_allowed":true}"#)
        }
        stub.route(StubURLProtocol.method("GET", path: "/api/v2/account/me")) { _ in
            .json(#"{"id":"34","username":"Replacement","email":"","role":"user","permissions":[],"download_allowed":true}"#)
        }
        let client = APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: store),
                                 tokenStore: store, isUpdateRequired: { false })

        _ = try? await client.currentUser()
        let durable = await store.captureDurableAccountAuth()
        XCTAssertNil(durable, "The replacement login has not verified its account ID")

        _ = try await client.currentUser()
        let verified = await store.captureDurableAccountAuth()
        XCTAssertEqual(verified?.accountID, "34")
    }

    func testRefreshPreservesEpochAndStaleRefreshCannotReplaceRelogin() async throws {
        let (store, _, _, _) = try await harness()
        try await store.installAccountSession(accessToken: "one", refreshToken: "refresh-one", accountID: "12")
        let capturedValue = await store.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(capturedValue)
        let epoch = await store.getOrCreateAccountEpoch()
        let captured = CapturedRefreshCredential(account: auth.account, refreshToken: "refresh-one", owner: auth.credentialOwner)
        let saved = await store.saveRefreshedTokens("two", "refresh-two", replacing: captured)
        XCTAssertTrue(saved)
        let after = await store.getOrCreateAccountEpoch()
        XCTAssertEqual(epoch, after)
        try await store.installAccountSession(accessToken: "new-login", refreshToken: "new-refresh", accountID: "12")
        let stale = await store.saveRefreshedTokens("old-response", "old-refresh", replacing: captured)
        XCTAssertFalse(stale)
        let current = await store.getAccessToken()
        XCTAssertEqual(current, "new-login")
    }
    #if !os(tvOS)
    func testSyncDepartureDetachesOnlyItsOriginalLogin() async throws {
        let (tokens, _, _, accounts) = try await harness()
        let saved = try await tokens.installAccountSession(accessToken: "a", refreshToken: "ar", accountID: "12").account
        let event = try await tokens.detachForSync(saved)
        XCTAssertEqual(event?.disposition, .persistentSessionCleared)
        let detached = try XCTUnwrap(accounts.account(saved.id, onServer: saved.serverId))
        XCTAssertNil(detached.accessToken)
        XCTAssertNil(detached.refreshToken)
        XCTAssertTrue(detached.needsSignIn)
        try await tokens.installAccountSession(accessToken: "b", refreshToken: "br", accountID: "12")
        do { _ = try await tokens.detachForSync(saved); XCTFail("Old removal cannot detach a later login") }
        catch SyncFailure.changed {}
        let current = await tokens.getAccessToken()
        XCTAssertEqual(current, "b")
    }

    @MainActor
    func testSavedSyncEnrollmentFollowsRotationButRefusesReplacementLogin() async throws {
        let (store, _, _, accounts) = try await harness()
        let origin = "https://second.example"
        let server = ServerRegistry.serverId(for: origin)
        let selected = try accounts.saveSignIn(serverId: server, origin: origin, serverUserId: "12",
            username: "sam", accessToken: "old", refreshToken: "old-refresh", replacingOtherAccounts: false).account
        try await store.installAccountSession(accessToken: "active", refreshToken: "active-refresh",
                                              accountID: "12", username: "sam")
        let expired = "h." + Data(#"{"exp":1}"#.utf8).syncEncoded + ".s"
        _ = try accounts.rotateTokens(expected: selected.credentials, onServer: server,
                                      accessToken: expired, refreshToken: "rotated")
        let stub = APIv2TestStub()
        stub.reply(200, #"{"access_token":"fresh","refresh_token":"fresh-refresh","expires_in":3600}"#)
        let http = HTTPClient(session: stub.makeSession(), tokenStore: store)
        let current = try await SyncStore.enrollmentAccount(selected, accounts: accounts, http: http)
        XCTAssertEqual(stub.requests.first?.url?.host, "second.example")
        XCTAssertEqual(current.accessToken, "fresh")
        XCTAssertEqual(current.epoch, selected.epoch)
        let committed = await store.saveInactiveServerRefresh(accessToken: "enrolled", refreshToken: "enrolled-refresh",
                                                               replacing: current, for: server)
        XCTAssertTrue(committed)
        let active = await store.getAccessToken()
        XCTAssertEqual(active, "active")
        _ = try accounts.saveSignIn(serverId: server, origin: origin, serverUserId: "12",
            username: "sam", accessToken: "new", refreshToken: "new-refresh", replacingOtherAccounts: false)
        do {
            _ = try await SyncStore.enrollmentAccount(selected, accounts: accounts, http: http)
            XCTFail("A later login must not inherit the selection")
        } catch SyncFailure.changed {}
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/auth/refresh"])
    }
    #endif

    @MainActor
    func testLoginInstallsIntoItsInjectedStore() async throws {
        let (store, _, defaults, _) = try await harness()
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("old-profile")
        _ = await store.setProfileToken("old-proof")
        let stub = APIv2TestStub()
        stub.reply(200, Self.tokenPair)
        let http = HTTPClient(session: stub.makeSession(), tokenStore: store)
        let auth = AuthService(launchPreferences: ProfileLaunchPreferences(defaults: defaults),
            apiV2Client: APIv2Client(http: http, tokenStore: store, isUpdateRequired: { false }),
            httpClient: http, tokenStore: store)
        try await auth.login(username: "new", password: "password")
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/auth/login"])
        XCTAssertEqual(stub.requests.first?.url?.host, "session.example")
        let access = await store.getAccessToken()
        let proof = await store.getProfileToken()
        let profile = await store.getProfileId()
        XCTAssertEqual(access, "replacement")
        XCTAssertNil(proof)
        XCTAssertNil(profile)
        // The session is bound to the account the token pair names, so
        // durable account work can capture it right after sign-in.
        let durable = await store.captureDurableAccountAuth()
        XCTAssertEqual(durable?.accountID, "34")
    }

    /// Wrong credentials are the answer, not a session failure: the previous
    /// session and profile stay, and the 401 never starts a refresh.
    @MainActor
    func testRejectedLoginKeepsPreviousSessionWithoutRefresh() async throws {
        let (store, _, defaults, _) = try await harness()
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("profile")
        let stub = APIv2TestStub()
        stub.reply(401, #"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_token","title":"Invalid token","status":401,"detail":"Invalid username or password."}"#)
        let http = HTTPClient(session: stub.makeSession(), tokenStore: store)
        let auth = AuthService(launchPreferences: ProfileLaunchPreferences(defaults: defaults),
            apiV2Client: APIv2Client(http: http, tokenStore: store, isUpdateRequired: { false }),
            httpClient: http, tokenStore: store)
        do {
            try await auth.login(username: "new", password: "wrong")
            XCTFail("A rejected login installed a session")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 401)
        }
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/auth/login"])
        let access = await store.getAccessToken()
        let profile = await store.getProfileId()
        XCTAssertEqual(access, "original")
        XCTAssertEqual(profile, "profile")
        let durable = await store.captureDurableAccountAuth()
        XCTAssertEqual(durable?.accountID, "12")
    }

    private static let tokenPair = #"{"access_token":"replacement","refresh_token":"new-refresh","expires_in":3600,"user":{"id":"34","username":"new","email":"new@example.test","role":"user","permissions":[],"download_allowed":true}}"#

    func testDelayedProfileReadRequiresOriginalSelectionProofAndLogin() async throws {
        let (store, _, defaults, accounts) = try await harness()
        let preferences = ProfileLaunchPreferences(defaults: defaults)
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        let local = try XCTUnwrap(accounts.accounts().first)
        let epoch = try XCTUnwrap(local.epoch)
        let prior = RememberedProfile(profileID: "one", requiredPINAtSelection: true, accountEpoch: epoch.uuidString)
        XCTAssertTrue(preferences.remember(profileID: "one", requiresPIN: true, accountEpoch: epoch.uuidString, forAccount: local.id))
        _ = await store.setProfileToken("old")
        await store.switchActiveServer(serverId: "other")
        await store.setServerUrl("https://other.example")
        try await store.installAccountSession(accessToken: "other", refreshToken: "other-refresh", accountID: "56")
        let revision = store.selectionRevision
        await store.setProfileId("new")
        await store.setProfileId(nil)
        XCTAssertNotEqual(revision, store.selectionRevision)
        func clear(_ version: UUID, _ proof: String) async {
            await store.forgetInvalidProfile(prior, account: local.id, server: local.serverId, epoch: epoch,
                                             proof: proof, revision: version, preferences: preferences)
        }
        func saved() throws -> String? { try accounts.checkedProfileToken(for: local.id, onServer: local.serverId) }
        await clear(revision, "old")
        XCTAssertEqual(try saved(), "old")
        XCTAssertTrue(accounts.setProfileToken("new", for: local.id, onServer: local.serverId))
        await clear(store.selectionRevision, "old")
        XCTAssertEqual(try saved(), "new")
        XCTAssertEqual(preferences.rememberedProfile(forAccount: local.id), prior)
        XCTAssertTrue(preferences.remember(profileID: "two", requiresPIN: true, accountEpoch: epoch.uuidString, forAccount: local.id))
        await clear(store.selectionRevision, "new")
        XCTAssertEqual(try saved(), "new")
        XCTAssertFalse(try accounts.clearProfileToken(for: local.id, onServer: local.serverId, epoch: UUID(), matching: "new"))
        XCTAssertTrue(preferences.remember(profileID: "one", requiresPIN: true, accountEpoch: epoch.uuidString, forAccount: local.id))
        await clear(store.selectionRevision, "new")
        XCTAssertNil(try saved())
        XCTAssertNil(preferences.rememberedProfile(forAccount: local.id))
    }

    func testProfileRecoveryPreservesNewerPersistedProof() async throws {
        let (store, _, _, accounts) = try await harness()
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        await store.setProfileId("profile")
        _ = await store.setProfileToken("old")
        let snapshot = await store.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(snapshot)
        let generation = await store.profileSelectionGeneration(matchingIdentityOf: auth)
        let id = try XCTUnwrap(auth.account.localAccountId)
        XCTAssertTrue(accounts.setProfileToken("replacement", for: id, onServer: auth.account.serverId))
        let cleared = await store.deactivateProfile(expectedAccount: auth.account, expectedProfileID: "profile",
                                                    expectedProfileSelection: try XCTUnwrap(generation))
        XCTAssertFalse(cleared)
        XCTAssertEqual(try accounts.checkedProfileToken(for: id, onServer: auth.account.serverId), "replacement")
    }

    func testRollbackRestoresInactiveTargetsProfileProof() async throws {
        for sameServer in [false, true] {
            let (store, keys, defaults, _) = try await harness()
            try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
            _ = await store.setProfileToken("target-proof")
            if !sameServer {
                // A profile proof belongs to an account, so the other server
                // needs one of its own.
                await store.switchActiveServer(serverId: "other")
                await store.setServerUrl("https://other.example")
                try await store.installAccountSession(accessToken: "other", refreshToken: "other-refresh", accountID: "56")
                _ = await store.setProfileToken("active-proof")
            }
            let snapshot = await store.accountSessionSnapshot(for: "server")
            await store.switchActiveServer(serverId: "server")
            await store.setServerUrl("https://session.example")
            _ = await store.setProfileToken(nil)
            try await store.installAccountSession(accessToken: "replacement", refreshToken: "new-refresh", accountID: "34")
            let restored = await store.restoreAccountSession(snapshot, for: "server")
            XCTAssertTrue(restored)
            let proof = await store.getProfileToken()
            XCTAssertEqual(proof, "target-proof")
            let relaunched = await restarted(keys, defaults)
            let durableProof = await relaunched.getProfileToken()
            XCTAssertEqual(durableProof, "target-proof")
            if !sameServer {
                await store.switchActiveServer(serverId: "other")
                await store.setServerUrl("https://other.example")
                let activeProof = await store.getProfileToken()
                XCTAssertEqual(activeProof, "active-proof")
            }
        }
    }

    func testSessionSnapshotRestoresEachSlotStateExactly() async throws {
        let (store, keys, defaults, accounts) = try await harness()

        // A saved session comes back as it was, and survives a relaunch.
        try await store.installAccountSession(accessToken: "one", refreshToken: "refresh-one", accountID: "12")
        let session = await store.accountSessionSnapshot(for: "server")
        guard case .saved(let value, _) = session else { return XCTFail("expected a session snapshot") }
        XCTAssertEqual(value.accounts.map(\.accessToken), ["one"])
        try await store.installAccountSession(accessToken: "two", refreshToken: "refresh-two", accountID: "34")
        let restored = await store.restoreAccountSession(session, for: "server")
        XCTAssertTrue(restored)
        let active = await store.getAccessToken()
        XCTAssertEqual(active, "one")
        let relaunched = await restarted(keys, defaults).getAccessToken()
        XCTAssertEqual(relaunched, "one")

        // A signed-out server is signed out again rather than left with the
        // replacement credentials.
        _ = await store.clearTokens()
        let signedOut = await store.accountSessionSnapshot(for: "server")
        guard case .saved(let empty, _) = signedOut else { return XCTFail("expected a signed-out snapshot") }
        XCTAssertTrue(empty.accounts.isEmpty)
        try await store.installAccountSession(accessToken: "three", refreshToken: "refresh-three", accountID: "56")
        let tombstoned = await store.restoreAccountSession(signedOut, for: "server")
        XCTAssertTrue(tombstoned)
        XCTAssertTrue(try accounts.accounts(onServer: "server").isEmpty, "expected the server signed out")
        let afterTombstone = await store.getAccessToken()
        XCTAssertNil(afterTombstone)
    }

    func testTemporaryCredentialsCannotReplaceDurableBinding() async throws {
        let (store, _, _, accounts) = try await harness()
        try await store.installAccountSession(accessToken: "owner", refreshToken: "owner-refresh", accountID: "12")
        let before = try accounts.accounts(onServer: "server")
        XCTAssertEqual(before.count, 1)
        await store.beginTemporaryScope(TemporaryAuthScope(serverId: "server", serverURL: "https://session.example",
            accessToken: "temporary", refreshToken: "temporary-refresh", profileId: "guest", profileToken: "proof",
            controllerDeviceId: "controller", expiresAt: Date().addingTimeInterval(60)))
        let saved = await store.saveTokens(accessToken: "temporary-two", refreshToken: "temporary-two-refresh")
        XCTAssertTrue(saved)
        do {
            try await store.installAccountSession(accessToken: "wrong", refreshToken: "wrong-refresh", accountID: "99")
            XCTFail("Persistent install succeeded while a temporary scope owned request authentication")
        } catch AccountStoreError.invalidIdentity {}
        let after = try accounts.accounts(onServer: "server")
        XCTAssertEqual(before, after)
        let epoch = await store.getOrCreateAccountEpoch()
        XCTAssertNil(epoch)
    }

    func testDurableCaptureRequiresVerifiedBindingAndKeepsRuntimeScope() async throws {
        let (store, _, _, _) = try await harness()
        let saved = await store.saveTokens(accessToken: "unverified", refreshToken: "refresh")
        XCTAssertTrue(saved)
        let unverified = await store.captureDurableAccountAuth()
        XCTAssertNil(unverified)
        await store.setProfileId("profile-one")
        let beforeValue = await store.captureOrdinaryRequestAuth()
        let before = try XCTUnwrap(beforeValue)
        try await store.bindVerifiedAccount("12", expected: before)
        let boundValue = await store.captureDurableAccountAuth()
        let bound = try XCTUnwrap(boundValue)
        XCTAssertEqual(bound.accountID, "12")
        XCTAssertEqual(bound.request.profileId, "profile-one")
        await store.setProfileId("profile-two")
        let changedValue = await store.captureDurableAccountAuth()
        let changed = try XCTUnwrap(changedValue)
        XCTAssertEqual(changed.accountEpoch, bound.accountEpoch)
        XCTAssertEqual(changed.request.profileId, "profile-two")
    }

}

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
        purgeDiagnostics: @escaping @Sendable (String, String?) async -> Bool = { _, _ in true },
        unregisterPush: @escaping @Sendable (String) async -> Void = { _ in },
        restorePush: @escaping @Sendable (String) async -> Void = { _ in }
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
            launchPreferences: preferences, tokenStore: store, httpClient: http,
            unregisterPush: unregisterPush, restorePush: restorePush)
        XCTAssertNotNil(registry.addOrUpdate(ServerEntry(id: "server", url: "https://session.example",
            fetchedName: "Test Server", lastUsedAt: Date())))
        let switched = await registry.switchTo(serverId: "server")
        XCTAssertTrue(switched)
        let auth = AuthService(serverRegistry: registry, launchPreferences: preferences,
            httpClient: http, tokenStore: store, defaults: defaults, accounts: accounts,
            purgeDiagnostics: purgeDiagnostics, unregisterPush: unregisterPush, restorePush: restorePush)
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

    #if DEBUG
    @MainActor
    func testRemovalRefusedAfterPushWaitStopsBeforeDirectTeardownAndTransition() async throws {
        let pushes = PushCalls()
        let h = try await lifecycleHarness(
            unregisterPush: { pushes.record("off \($0)") }, restorePush: { pushes.record("on \($0)") })
        defer { _ = try? h.accounts.removeServer("server") }
        // The push callback makes the server ineligible. Check Direct
        // separately, since a late refusal could still avoid the HTTP lease.
        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        let refused = expectation(description: "Removal declined before taking the identity lease")
        let removal = Task {
            let removed = await DirectConnections.$signOutBeganForTesting.withValue({ serverID in
                XCTFail("Refused removal began Direct teardown for \(serverID)")
            }) {
                await h.registry.remove(serverId: "server", onlyIf: { pushes.calls.isEmpty })
            }
            refused.fulfill()
            return removed
        }
        await fulfillment(of: [refused], timeout: 2)
        await h.http.endIdentityTransition(lease)
        let removed = await removal.value
        XCTAssertFalse(removed)
        XCTAssertEqual(pushes.calls, ["off server", "on server"])
        XCTAssertEqual(h.registry.activeServerId, "server")
        let token = await h.store.getAccessToken()
        XCTAssertEqual(token, "original")
    }
    #endif

    @MainActor
    func testSignOutRefusesSameAccountReplacementDuringPushWaitBeforeTransition() async throws {
        let release = StubURLProtocol.Gate()
        let pushes = PushCalls()
        let h = try await lifecycleHarness(
            unregisterPush: { _ in await release.wait() }, restorePush: { pushes.record($0) })
        defer { _ = try? h.accounts.removeServer("server") }
        let original = await h.store.refreshAccountIdentity()
        let refused = expectation(description: "Stale sign-out declined before taking the identity lease")
        let signOut = Task {
            let result = await h.auth.signOutWithOutcome()
            refused.fulfill()
            return result
        }
        defer { signOut.cancel() }
        await expectEventually("Sign-out is waiting for push retirement") { await release.waiterCount == 1 }
        let replacement = try await h.auth.installSession(accessToken: "next", refreshToken: "new",
            accountID: "12", expectedAccount: XCTUnwrap(original))
        XCTAssertEqual(replacement.account.localAccountId, original?.localAccountId)
        XCTAssertNotEqual(h.store.ownerSnapshot.credentialGenerationID, original?.credentialGenerationID)

        let acquired = await h.http.beginIdentityTransition()
        let lease = try XCTUnwrap(acquired)
        await release.open()
        await fulfillment(of: [refused], timeout: 2)
        await h.http.endIdentityTransition(lease)
        let result = await signOut.value
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(pushes.calls, ["server"])
        let token = await h.store.getAccessToken()
        XCTAssertEqual(token, "next")
        XCTAssertTrue(h.stub.requestedPaths.isEmpty)
    }

    @MainActor
    func testSignOutReportsDiagnosticsFailureWithoutKeepingCredentials() async throws {
        let h = try await lifecycleHarness(purgeDiagnostics: { _, _ in false })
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

    #if os(iOS) || os(tvOS)
    @MainActor
    func testALiveChannelEndsAsTheLoginThatOpenedItAfterAServerSwitch() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("other"); _ = try? h.accounts.removeServer("server") }
        XCTAssertNotNil(h.registry.addOrUpdate(ServerEntry(id: "other", url: "https://other.example",
                                                          fetchedName: "Other", lastUsedAt: Date())))
        let capabilities = try APIv2FixtureTestSupport.mutatedBody(
            named: "playback_capability_available", bundleClass: Self.self
        ) {
            $0["features"] = ($0["features"] as? [String] ?? []) + [PlaybackProtocolV3.headerAuthenticatedMediaFeature]
        }
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, String(decoding: capabilities, as: UTF8.self))
        h.stub.reply(path: "/api/v2/tv/channels/one/session", 200,
                     #"{"id":"s","channel_id":"one","state":"starting","heartbeat_interval_seconds":15,"timeshift_window_seconds":0}"#)
        // The other server is too old for any request of this app.
        let service = try await LiveTVStreamService.connect(APIv2Client(
            http: h.http, tokenStore: h.store, isUpdateRequired: { await h.store.getActiveServerId() == "other" }))
        let session = try await service.start("one", nil, "attempt")

        // The switch cuts the first short, and the second comes after it.
        h.stub.hold(path: "/api/v2/tv/sessions/s")
        defer { h.stub.release() }
        let stop = Task { try await service.stop(session.id) }
        await h.stub.waitUntilHeld()
        let switched = await h.registry.switchTo(serverId: "other")
        XCTAssertTrue(switched)
        try await stop.value
        try await service.stop("late")

        let stops = h.stub.requests.filter { $0.method == "DELETE" }
        XCTAssertEqual(stops.map(\.path), ["s", "s", "late"].map { "/api/v2/tv/sessions/" + $0 })
        for request in stops {
            XCTAssertEqual(request.url?.host, "session.example")
            XCTAssertEqual(request.header("Authorization"), "Bearer original")
            XCTAssertEqual(request.header("X-Profile-Id"), "profile")
            XCTAssertEqual(request.header("X-Profile-Token"), "proof")
        }
    }
    #endif

    @MainActor
    func testAPlaybackStopEndsAsTheLoginThatStartedItAfterAServerSwitch() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("other"); _ = try? h.accounts.removeServer("server") }
        XCTAssertNotNil(h.registry.addOrUpdate(ServerEntry(id: "other", url: "https://other.example",
                                                          fetchedName: "Other", lastUsedAt: Date())))
        // The other server is too old for any request of this app.
        let api = APIv2Client(http: h.http, tokenStore: h.store,
                              isUpdateRequired: { await h.store.getActiveServerId() == "other" })
        let captured = await h.store.captureOrdinaryRequestAuth()
        let authority = PlaybackV2SessionAuthority(owner: try XCTUnwrap(captured), installationID: "installation")
        try await rotateAccessToken(to: "newest", in: h.store)
        let sample = try PlaybackSequencedSample(sequence: 9, position: 61, isPaused: true)
        let session = "22222222-2222-4222-8222-222222222222", late = "33333333-3333-4333-8333-333333333333"

        // The switch cuts the first short, and the second comes after it.
        h.stub.hold(path: "/api/v2/playback/\(session)")
        defer { h.stub.release() }
        let stop = Task { try await authority.stop(session, finalSample: sample, api: api) }
        await h.stub.waitUntilHeld()
        let switched = await h.registry.switchTo(serverId: "other")
        XCTAssertTrue(switched)
        _ = await stop.result
        try? await authority.stop(late, finalSample: sample, api: api)

        let stops = h.stub.requests.filter { $0.method == "DELETE" }
        XCTAssertEqual(stops.map(\.path), [session, session, late].map { "/api/v2/playback/" + $0 })
        var ids: [String?] = []
        for request in stops {
            XCTAssertEqual(request.url?.host, "session.example")
            XCTAssertEqual(request.header("Authorization"), "Bearer newest")
            XCTAssertEqual(request.header("X-Profile-Id"), "profile")
            XCTAssertEqual(request.header("X-Profile-Token"), "proof")
            XCTAssertEqual(request.header("Content-Type"), "application/json")
            let body = try APIv2FixtureTestSupport.jsonObject(XCTUnwrap(request.body))
            XCTAssertEqual(body["installation_id"] as? String, "installation")
            XCTAssertEqual(body["position"] as? Double, 61)
            ids.append(body["stop_id"] as? String)
        }
        XCTAssertEqual(ids.first, ids.dropFirst().first, "One stop, sent again")
    }

    private func rotateAccessToken(to token: String, in store: TokenStore) async throws {
        let captured = await store.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(captured)
        let rotated = await store.saveRefreshedTokens(token, "refresh-two", replacing: CapturedRefreshCredential(
            account: auth.account, refreshToken: "refresh", owner: auth.credentialOwner
        ))
        XCTAssertTrue(rotated)
    }

    @MainActor
    func testAStopThatStartsAfterASwitchCarriesTheTokenOfTheLastProgressAnswer() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("other"); _ = try? h.accounts.removeServer("server") }
        XCTAssertNotNil(h.registry.addOrUpdate(ServerEntry(id: "other", url: "https://other.example",
                                                          fetchedName: "Other", lastUsedAt: Date())))
        let api = APIv2Client(http: h.http, tokenStore: h.store, isUpdateRequired: { false })
        let captured = await h.store.captureOrdinaryRequestAuth()
        let authority = PlaybackV2SessionAuthority(owner: try XCTUnwrap(captured), installationID: "installation")
        let session = "22222222-2222-4222-8222-222222222222"
        // The player keeps the authority it started with, not a new one.
        let kept = authority
        try await rotateAccessToken(to: "newest", in: h.store)
        h.stub.reply(path: "/api/v2/playback/\(session)/progress", 200, String(
            decoding: try APIv2FixtureTestSupport.data(named: "playback_progress_applied", bundleClass: Self.self), as: UTF8.self))
        try await authority.reportProgress(
            PlaybackSequencedSample(sequence: 1, position: 60, isPaused: false), for: session, api: api)

        let switched = await h.registry.switchTo(serverId: "other")
        XCTAssertTrue(switched)
        let last = try PlaybackSequencedSample(sequence: 2, position: 61, isPaused: true)
        try await kept.stop(session, finalSample: last, api: api)

        let stop = try XCTUnwrap(h.stub.requests.last)
        XCTAssertEqual(stop.method, "DELETE")
        XCTAssertEqual(stop.url?.host, "session.example")
        XCTAssertEqual(stop.header("Authorization"), "Bearer newest")

        // The caller learns that it was refused, and can log that.
        h.stub.reply(401, #"{"detail":"newest"}"#)
        do {
            try await kept.stop(session, finalSample: last, api: api)
            XCTFail("The refusal is reported")
        } catch {
            XCTAssertEqual(MediaLogRedactor.sanitize(error), "http_error(status: 401)")
        }
    }

    @MainActor
    func testAPlaybackStopIsAnsweredThoughItsCallerWasCancelled() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("server") }
        let api = APIv2Client(http: h.http, tokenStore: h.store, isUpdateRequired: { false })
        let captured = await h.store.captureOrdinaryRequestAuth()
        let authority = PlaybackV2SessionAuthority(owner: try XCTUnwrap(captured), installationID: "installation")
        let session = "22222222-2222-4222-8222-222222222222", path = "/api/v2/playback/\(session)"
        h.stub.reply(path: path, 200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)
        // Back cancels the load while the session before it is being stopped.
        h.stub.hold(path: path)
        defer { h.stub.release() }
        let load = Task { try await authority.stop(session, finalSample: nil, api: api) }
        await h.stub.waitUntilHeld()
        load.cancel()
        try await Task.sleep(for: .milliseconds(100))
        h.stub.release()

        let answer = await load.result
        XCTAssertNoThrow(try answer.get())
        XCTAssertEqual(h.stub.requests.filter { $0.method == "DELETE" }.count, 1)
        // One that starts after Back goes out as well.
        let late = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await authority.stop(session, finalSample: nil, api: api)
        }
        let lateAnswer = await late.result
        XCTAssertNoThrow(try lateAnswer.get())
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

    func testFailedInstallationPreservesBlockedServer() async throws {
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

    func testDelayedLoginInstallRejectsSameAccountReloginInsideActor() async throws {
        let (store, keys, defaults, accounts) = try await harness()
        defer { _ = try? accounts.removeServer("server") }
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
        let reopened = await restarted(keys, defaults)
        let persisted = await reopened.getAccessToken()
        XCTAssertEqual(persisted, "new-login")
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

    /// The server already revoked the session, so the requests a sign-out
    /// sends first are refused, and so is their refresh.
    @MainActor
    func testSignOutCompletesWhenTheServerRefusesTheLoginMeanwhile() async throws {
        let client = LockedClient()
        let h = try await lifecycleHarness(unregisterPush: { _ in
            _ = try? await client.value?.requestData(method: "GET", path: "/api/v2/account/me")
        })
        client.value = h.http
        defer { _ = try? h.accounts.removeServer("server") }
        let original = try XCTUnwrap(h.accounts.accounts(onServer: "server").first)
        let other = try h.accounts.saveSignIn(
            serverId: "server", origin: "https://session.example", serverUserId: "34", username: "other",
            accessToken: "other", refreshToken: "other-refresh", replacingOtherAccounts: false).account
        h.stub.reply(401, "{}")

        let result = await h.auth.signOut(expecting: original)

        XCTAssertTrue(h.stub.requestedPaths.contains(HTTPClient.refreshPath))
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.localAccountId, original.localAccountId)
        XCTAssertEqual(try h.accounts.accounts(onServer: "server"), [other])
        let access = await h.store.getAccessToken()
        XCTAssertNil(access, "The other account isn't opened by itself")
    }

    #if os(iOS) || os(tvOS)
    /// Crash-report choices and saved reports belong to an account, not to
    /// its server: signing out erases the signed-out account's and no other's.
    @MainActor
    func testSignOutErasesOnlyTheSignedOutAccountsDiagnostics() async throws {
        try await checkSignOutDiagnostics(sibling: .intact)
    }

    @MainActor
    func testSignOutPreservesDiagnosticsForMissingSiblingRecord() async throws {
        try await checkSignOutDiagnostics(sibling: .missing)
    }

    @MainActor
    func testSignOutPreservesDiagnosticsForCorruptSiblingRecord() async throws {
        try await checkSignOutDiagnostics(sibling: .corrupt)
    }

    @MainActor
    func testLastSignOutAlsoErasesUnclaimedServerDiagnostics() async throws {
        try await checkSignOutDiagnostics(sibling: .absent)
    }

    @MainActor
    func testUnidentifiedSignOutCannotPurgeOtherAccountsDiagnostics() async throws {
        let h = try await lifecycleHarness(purgeDiagnostics: { _, _ in
            XCTFail("No diagnostics binding can safely be erased")
            return true
        })
        defer { _ = try? h.accounts.removeServer("server") }
        _ = try await h.store.installAccountSession(accessToken: "legacy", refreshToken: "refresh",
            accountID: nil, replacingOtherAccounts: false)

        let outcome = await h.auth.signOutWithOutcome()

        XCTAssertEqual(outcome, .diagnosticsCleanupFailed)
        XCTAssertEqual(try h.accounts.accounts(onServer: "server").compactMap(\.serverUserId), ["12"])
    }

    private enum SiblingRecord { case intact, missing, corrupt, absent }

    @MainActor
    private func checkSignOutDiagnostics(sibling: SiblingRecord) async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("server") }
        if sibling != .absent {
            let other = try h.accounts.saveSignIn(
                serverId: "server", origin: "https://session.example", serverUserId: "34", username: "other",
                accessToken: "other", refreshToken: "other-refresh", replacingOtherAccounts: false).account
            let key = SharedStorage.accountRecordAccount(serverID: "server", localAccountID: other.localAccountId)
            let shared = h.keys.withAudience(AccountStore.audience)
            if sibling == .missing { XCTAssertTrue(shared.delete(key)) }
            if sibling == .corrupt { XCTAssertTrue(shared.set("{", for: key)) }
        }
        // The app's own purge, which the harness replaces.
        let auth = AuthService(serverRegistry: h.registry,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults),
            httpClient: h.http, tokenStore: h.store, defaults: h.defaults, accounts: h.accounts,
            unregisterPush: { _ in }, restorePush: { _ in })
        let consent = DiagnosticsConsentStore.shared
        let pending = PendingReportStore.shared
        func bindings(of user: String) -> [DiagnosticsBinding] {
            [.hosted(serverRegistryID: "server", accountUserID: user),
             DiagnosticsBinding(serverInstanceID: "server", accountUserID: user)]
        }
        let all = bindings(of: "12") + bindings(of: "34")
        defer {
            for binding in all { pending.purge(binding: binding) }
            for id in Set(all.map(\.serverInstanceID)) { consent.remove(serverInstanceID: id) }
        }
        for binding in all {
            consent.setMode(.never, for: binding, noticeVersion: 1, purgeImmediately: false)
            try pending.save(manualReport(for: binding))
        }

        let outcome = await auth.signOutWithOutcome()

        XCTAssertEqual(outcome, .completed)
        for binding in bindings(of: "12") {
            XCTAssertTrue(pending.listReports(for: binding).isEmpty)
            XCTAssertEqual(consent.resolvedRecord(for: binding, currentNoticeVersion: 1).mode, .ask)
        }
        for binding in bindings(of: "34") {
            let mode = consent.resolvedRecord(for: binding, currentNoticeVersion: 1).mode
            XCTAssertEqual(pending.listReports(for: binding).count, sibling == .absent ? 0 : 1)
            XCTAssertEqual(mode, sibling == .absent ? .ask : .never)
        }
    }

    private func manualReport(for binding: DiagnosticsBinding) -> PendingReportCapture {
        let context = DiagnosticsCaptureContext(
            binding: binding, profileID: nil, consentMode: .manual, noticeVersion: 1,
            appVersion: "1", appBuild: "1", platform: .ios, osVersion: "26.0")
        let device = DeviceSnapshotBuilder.live.build(provenance: .preFailure)
        let now = Date()
        return PendingReportCapture(
            binding: binding, profileID: nil, type: .manual, fingerprint: UUID().uuidString, capturedAt: now,
            manifest: context.makeManifestDraft(
                type: .manual, capturedAt: now, crash: nil,
                deviceSummary: DeviceSnapshotBuilder.live.deviceSummary(from: device), playbackSessionIDs: []),
            deviceSnapshot: device, artifacts: [])
    }
    #endif

    /// The refusal can also land while the account's local data is deleted.
    @MainActor
    func testSignOutCompletesForALoginRefusedDuringLocalCleanup() async throws {
        let h = try await lifecycleHarness()
        defer { _ = try? h.accounts.removeServer("server") }
        let original = try XCTUnwrap(h.accounts.accounts(onServer: "server").first)
        h.stub.reply(401, "{}")
        _ = try? await h.http.requestData(method: "GET", path: "/api/v2/account/me")
        let loaded = await h.store.loadedAccountId(onServer: "server")
        XCTAssertNil(loaded)

        let result = await h.store.signOutInactiveAccount(original)

        XCTAssertTrue(result.durable)
        XCTAssertTrue(try h.accounts.accounts(onServer: "server").isEmpty)
    }

    private final class LockedClient: @unchecked Sendable {
        private let lock = NSLock()
        private var client: HTTPClient?
        var value: HTTPClient? {
            get { lock.withLock { client } }
            set { lock.withLock { client = newValue } }
        }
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

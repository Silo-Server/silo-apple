#if !os(tvOS)
import CoreImage
import CryptoKit
import XCTest
@testable import Silo

final class SyncSetupTests: XCTestCase {
    func testWatchOfferRespectsPriorDismissalAndRequiresKnownAdult() {
        XCTAssertEqual(SyncFirstWatch.offered, "silo.sync.offered")
        XCTAssertEqual(SyncFirstWatch.watched, "silo.sync.finishedPlayback")
        XCTAssertTrue(SyncFirstWatch.shouldOffer(watched: true, offered: false, enabled: false, child: false))
        XCTAssertFalse(SyncFirstWatch.shouldOffer(watched: true, offered: true, enabled: false, child: false))
        XCTAssertFalse(SyncFirstWatch.shouldOffer(watched: true, offered: false, enabled: true, child: false))
        XCTAssertFalse(SyncFirstWatch.shouldOffer(watched: true, offered: false, enabled: false, child: true))
        XCTAssertFalse(SyncFirstWatch.shouldOffer(watched: true, offered: false, enabled: false, child: nil))
        XCTAssertFalse(SyncFirstWatch.shouldOffer(watched: false, offered: false, enabled: false, child: false))
    }

    func testResumeRequiresFreshSignInForTheSamePersonalLogin() {
        var login = Account(serverId: "local", origin: "https://example.org", serverUserId: "one",
                            accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let selection = SyncLoginSelection(login)
        XCTAssertTrue(selection.matches(login))
        XCTAssertFalse(selection.acceptsRenewal(login))
        login.epoch = UUID()
        XCTAssertFalse(selection.matches(login))
        XCTAssertTrue(selection.acceptsRenewal(login))
        login.serverUserId = "other"
        XCTAssertFalse(selection.acceptsRenewal(login))
        login.serverUserId = "one"
        login.tvOwner = TVAccountOwnership(pairing: "tv", server: "s", account: "one", join: "j")
        XCTAssertFalse(selection.acceptsRenewal(login))
    }

    func testRenewalRetainsOnlyUnfinishedChoicesWithCurrentIdentities() throws {
        let b = Account(serverId: "server", origin: "https://example.org", serverUserId: "b",
                        accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        var c = Account(serverId: "server", origin: b.origin, serverUserId: "c",
                        accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let a = try SyncAccount(server: ["server_id": "s", "addresses": [["url": b.origin]]],
                                account: ["account_id": "a", "added_at": "earlier"])
        let request = SyncEnrollmentResume(login: SyncLoginSelection(b), remaining: [SyncLoginSelection(c)],
                                           profiles: [a.id: a.join])
        var expired = b
        expired.needsSignIn = true
        expired.epoch = nil
        expired.accessToken = nil
        XCTAssertTrue(request.login.canBeginRenewal(expired))
        XCTAssertNil(request.renewed(with: expired))
        XCTAssertNil(request.renewed(with: b))
        XCTAssertNil(request.renewed(with: c))
        var renewed = b
        renewed.epoch = UUID()
        let resume = try XCTUnwrap(request.renewed(with: renewed))
        XCTAssertEqual(resume.choices(in: [c, renewed]), [b.id, c.id])
        c.epoch = UUID()
        XCTAssertEqual(resume.choices(in: [c, renewed]), [b.id])
        XCTAssertEqual(resume.pendingProfiles(in: [a]).map(\.id), [a.id])
        let replacement = try SyncAccount(server: ["server_id": "s", "addresses": [["url": b.origin]]],
                                          account: ["account_id": "a", "added_at": "later"])
        XCTAssertTrue(resume.pendingProfiles(in: [replacement]).isEmpty)
    }

    func testDeniedEnrollmentNamesLoginWithoutOfferingForbiddenRenewal() {
        let login = Account(serverId: "server", origin: "https://example.org", serverUserId: "b",
                            username: "Sam", accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let denial = SyncEnrollmentFailure(login, error: SyncFailure.server(403))
        XCTAssertEqual(denial.label, "Sam · https://example.org")
        XCTAssertNil(denial.renewal)
        let expired = SyncEnrollmentFailure(login, error: SyncFailure.renewSignIn)
        XCTAssertEqual(expired.renewal, SyncLoginSelection(login))
    }

    func testJoinReviewKeepsReturnedIdentityThroughProfileDecisionAndRejectsRejoin() throws {
        let server: SyncJSON = ["server_id": "s", "name": "Studio", "addresses": [["url": "https://example.org"]]]
        var row: SyncJSON = ["account_id": "a", "name": "Sam", "added_at": "first"]
        let joined = try SyncAccount(server: server, account: row)
        let review = SyncJoinReview(joined)
        XCTAssertEqual(review.current(in: [joined])?.displayLabel, "Sam · Studio")
        row["uses_profiles"] = false
        let declined = try SyncAccount(server: server, account: row)
        XCTAssertEqual(review.current(in: [declined])?.consent, false)
        row["added_at"] = "replacement"
        let replacement = try SyncAccount(server: server, account: row)
        XCTAssertNil(review.current(in: [replacement]))
        XCTAssertNil(review.current(in: []))
    }

    @MainActor
    func testBusyStoreDefersOneUnlockActionAndCancelsDismissedAction() async throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        var starts = 0
        store.busy = true
        let pending = Task { await store.runWhenIdle { starts += 1 } }
        let dismissed = Task { await store.runWhenIdle { starts += 100 } }
        await Task.yield()
        XCTAssertEqual(starts, 0)
        dismissed.cancel()
        store.busy = false
        await dismissed.value
        await pending.value
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(store.busy)
    }

    @MainActor
    func testAccountsCannotAutoRestoreFromHomeOrSwitchDuringPlayback() {
        let router = AppRouter()
        router.authState = .authenticated
        XCTAssertFalse(router.canResumeSyncSetup)
        router.presentPlayer(contentId: "synthetic")
        XCTAssertFalse(router.canOpenSyncAccount)
    }

    @MainActor
    func testLocalTransferRestartsAndPicksFirstConnectedAccountInListOrder() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let person = try SyncSigningKey.generate()
        let logins = ["a", "b"].map { id in
            Account(serverId: id, origin: "https://\(id).example.org", serverUserId: id,
                    accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        }
        list["servers"] = logins.map { login -> SyncJSON in
            let account: SyncJSON = ["account_id": login.serverId, "person_key": person.seed.syncEncoded,
                                     "person_public_key": person.commitment.syncEncoded]
            return ["server_id": login.serverId, "accounts": [account], "addresses": [["url": login.origin]]]
        }
        try state.adopt(list, remote: nil)
        try state.queueIntroductions()
        let restored = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        let store = SyncStore(vault: restored, persist: { _ in })
        XCTAssertFalse(store.enabled)
        XCTAssertTrue(store.hasAutomaticRestoration)
        XCTAssertEqual(store.restoringAccounts.map(\.id), ["a/a", "b/b"])
        XCTAssertTrue(store.connectedRestorations.isEmpty)
        state.sessionEpochs = ["a/a": try XCTUnwrap(logins[0].epoch), "b/b": try XCTUnwrap(logins[1].epoch)]
        state.restoration?["a/a"] = .init(join: SyncMerge.earliest, status: .connected)
        try store.save(state)
        XCTAssertTrue(store.connectedRestorations.isEmpty, "B still has an introduction in flight")
        state.restoration?["b/b"] = .init(join: SyncMerge.earliest, status: .connected)
        try store.save(state)
        let first = store.firstRestoredLogin(store.connectedRestorations, saved: Array(logins.reversed())) { $0.serverId }
        XCTAssertEqual(first?.id, logins[0].id)
        state.restoration?["a/a"] = .init(join: SyncMerge.earliest, status: .offline)
        try store.save(state)
        let fallback = store.firstRestoredLogin(store.connectedRestorations, saved: logins) { $0.serverId }
        XCTAssertEqual(fallback?.id, logins[1].id)
    }

    @MainActor
    func testRestoreSkipsMissingSessionAndRejectsDifferentServerOrReplacedLogin() throws {
        var state = try hosted()
        let epoch = UUID()
        var list = try state.list
        let address = "https://example.org"
        let rows: [SyncJSON] = [["account_id": "offline"], ["account_id": "ready"]]
        list["servers"] = [["server_id": "studio", "accounts": rows, "addresses": [["url": address]]] as SyncJSON]
        try state.adopt(list, remote: state.remote)
        state.sessionEpochs = ["studio/ready": epoch]
        let store = SyncStore(vault: state, persist: { _ in })
        var login = Account(serverId: "local", origin: address, serverUserId: "ready",
                            accessToken: "synthetic", refreshToken: nil, epoch: epoch)
        let restored = store.accounts.compactMap { store.restoredLogin($0, saved: [login]) { _ in "studio" } }
        XCTAssertEqual(restored.map(\.id), [login.id])
        let ready = try XCTUnwrap(store.accounts.first { $0.account == "ready" })
        XCTAssertNil(store.restoredLogin(ready, saved: [login]) { _ in "other" })
        login.epoch = UUID()
        XCTAssertNil(store.restoredLogin(ready, saved: [login]) { _ in "studio" })
        login.epoch = epoch
        login.tvOwner = TVAccountOwnership(pairing: "tv", server: "studio", account: "ready", join: ready.join)
        XCTAssertNil(store.restoredLogin(ready, saved: [login]) { _ in "studio" })
    }

    private func hosted() throws -> SyncVault {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: SyncKEMKey.generate().seed,
            listKey: .syncRandom(), epoch: 1, version: 4, appSecret: .syncRandom())
        var list = try state.list
        list["devices"] = [try remote.device(state.id)]
        try state.adopt(list, remote: remote)
        return state
    }

    @MainActor func testReaderSettlementSkipsActivePublicationAndLeavesInterruptedDraft() async throws {
        let store = SyncStore(vault: try hosted(), persist: { _ in })
        let owner = try SyncLANOwner(tvID: "tv", name: "TV", platform: "tv")
        var creates = 0
        do {
            _ = try await owner.open(in: store) { _, hash in
                creates += 1
                try await store.settleTVReaders()
                let draft = try XCTUnwrap(store.vault?.tvPendingReaders?[owner.id]).syncObject
                XCTAssertEqual(draft["hash"] as? String, hash)
                throw CancellationError()
            }
            XCTFail("Interrupted publication succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(creates, 1)
        XCTAssertTrue(store.openingTVReaders.isEmpty)
        XCTAssertNotNil(store.vault?.tvPendingReaders?[owner.id])
    }

    func testManualAppCodePreservesLongAddressWithoutCreatingAJoinLink() throws {
        let base = "https://media.example.org/" + String(repeating: "a", count: 210)
        let code = try Data.syncRandom().syncEncoded
        let entered = try SyncJoin(server: base + "/", appCode: " " + code + "\n")
        XCTAssertEqual(entered.address, base)
        XCTAssertEqual(entered.code, code)
        XCTAssertThrowsError(try SyncJoin(server: "https://user@example.org", appCode: code))
        XCTAssertThrowsError(try SyncJoin(server: base, appCode: code + "="))
    }

    func testTransferredOpenerSignsForItsRecordChallengeAndProvisionalDevice() throws {
        let remote = try XCTUnwrap(hosted().remote)
        let original = try SyncPlatformTransfer.Item(remote)
        let saved = try SyncPlatformTransfer.Item(original.text)
        XCTAssertTrue(saved == original)
        XCTAssertEqual(saved.text.components(separatedBy: ".").count, 4)
        let tokenHash = try Data.syncRandom().syncHash.syncEncoded
        let challenge = try Data.syncRandom().syncEncoded
        let proof = try saved.proof(challenge: challenge, tokenHash: tokenHash)
        let key = try SyncCrypto.appKey(saved.secret)
        let message = Data("silo-sync-v2.open.\(challenge).\(remote.record.syncEncoded).\(tokenHash)".utf8)
        let signature = try proof.syncBytes("sig", SyncCrypto.signatureLength)
        XCTAssertTrue(SyncCrypto.verify(signature, of: message, by: key.commitment))
        XCTAssertFalse(SyncCrypto.verify(signature, of: message + Data([1]), by: key.commitment))
        XCTAssertEqual(try proof.syncString("kid"), key.kid)
        XCTAssertThrowsError(try SyncPlatformTransfer.Item("silo-recovery-v1." + saved.text))
        XCTAssertThrowsError(try SyncPlatformTransfer.Item(saved.text + ".suffix"))
        var official = remote
        official.store = SyncPlatform.hosted
        XCTAssertEqual(try SyncPlatformTransfer.Item(official).text.components(separatedBy: ".").count, 3)
    }

    @MainActor
    func testIncompleteRestorationSurvivesRestartAndNeverMovesToALaterJoin() throws {
        var state = try hosted()
        let person = try SyncSigningKey.generate()
        var list = try state.list
        let time = "2026-01-02T03:04:05.000Z"
        let rows: [SyncJSON] = [
            ["account_id": "a", "added_at": time, "person_key": person.seed.syncEncoded,
             "person_public_key": person.commitment.syncEncoded],
            ["account_id": "b", "added_at": time],
            ["account_id": "c", "added_at": time]
        ]
        list["servers"] = [["server_id": "s", "name": "Example", "accounts": rows,
                            "addresses": [["url": "https://example.org"]]] as SyncJSON]
        state.sessionEpochs = ["s/c": UUID()]
        try state.adopt(list, remote: state.remote)
        try state.queueIntroductions()
        XCTAssertEqual(state.restoration?["s/a"]?.status, .pending)
        XCTAssertEqual(state.restoration?["s/b"]?.status, .manual)
        XCTAssertNil(state.restoration?["s/c"])
        state.restoration?["s/a"] = .init(join: time, status: .approval)
        var restarted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(restarted.restoration?["s/a"]?.status, .approval)
        var first = rows[0]
        first["added_at"] = "2026-01-02T03:04:06.000Z"
        var server = try XCTUnwrap(list.syncObjects("servers").first)
        server["accounts"] = [first, rows[1], rows[2]]
        list["servers"] = [server]
        try restarted.adopt(list, remote: restarted.remote)
        let store = SyncStore(vault: restarted, persist: { _ in })
        XCTAssertEqual(store.restoringAccounts.map(\.id), ["s/b"])
        let same = Account(serverId: "local", origin: "https://example.org", serverUserId: "a",
                           username: "Sam", accessToken: "sample", refreshToken: nil, epoch: UUID())
        var separate = same
        separate.serverUserId = "another"
        XCTAssertEqual(store.availableLogins([same, separate]).map(\.serverUserId), ["another"])
    }

    @MainActor
    func testProviderRestorationOnlyAcceptsANewSessionForTheRequestedMembership() throws {
        var state = try hosted()
        let time = "2026-01-02T03:04:05.000Z"
        let origin = "https://media.example.org"
        var list = try state.list
        list["servers"] = [["server_id": "s", "name": "Example", "addresses": [["url": origin]],
                           "accounts": [["account_id": "a", "added_at": time]]] as SyncJSON]
        try state.adopt(list, remote: state.remote)
        state.restoration = ["s/a": .init(join: time, status: .provider)]
        let local = Account(serverId: "local", origin: origin, serverUserId: "a", username: "Sam",
                            accessToken: "sample", refreshToken: nil, epoch: UUID())
        let store = SyncStore(vault: state, persist: { _ in })
        let account = try XCTUnwrap(store.accounts.first)
        var renewed = local
        renewed.epoch = UUID()
        var other = renewed
        other.serverUserId = "b"
        for (login, server) in [(local, "s"), (other, "s"), (renewed, "other")] {
            try store.beginRestoreSignIn(account, address: origin, saved: [local])
            try store.reconcileRestoreSignIns([login]) { _ in server }
            XCTAssertEqual(store.vault?.restoration?["s/a"]?.status, .provider)
            XCTAssertNil(store.vault?.sessionEpochs?["s/a"])
            // A cancelled attempt cannot silently adopt a later manual login.
            try store.reconcileRestoreSignIns([renewed]) { _ in "s" }
            XCTAssertEqual(store.vault?.restoration?["s/a"]?.status, .provider)
        }
        try store.beginRestoreSignIn(account, address: origin, saved: [local])
        var restarted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(XCTUnwrap(store.vault)))
        let restored = SyncStore(vault: restarted, persist: { _ in })
        try restored.reconcileRestoreSignIns([renewed]) { _ in "s" }
        XCTAssertEqual(restored.vault?.restoration?["s/a"]?.status, .connected)
        XCTAssertEqual(restored.vault?.sessionEpochs?["s/a"], renewed.epoch)
        var server = try XCTUnwrap(list.syncObjects("servers").first)
        server["accounts"] = [["account_id": "a", "added_at": "2026-01-02T03:04:06.000Z"]]
        list["servers"] = [server]
        try restarted.adopt(list, remote: restarted.remote)
        let rejoined = SyncStore(vault: restarted, persist: { _ in })
        try rejoined.reconcileRestoreSignIns([renewed]) { _ in "s" }
        XCTAssertNil(rejoined.vault?.sessionEpochs?["s/a"])
    }

    #if os(iOS)
    @MainActor
    func testTabletUpdateStartsPendingRetriesAndHandlesRemovalWithoutAnotherForeground() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        var slot = try SyncTVSlot(id: "tablet", store: "https://sync.example.org", inbox: .syncRandom(),
                                  key: .syncRandom(), token: .syncRandom(), sessions: [], secrets: [:])
        try slot.refill()
        let fingerprint = try XCTUnwrap(slot.secrets.keys.first)
        let encoded = try JSONEncoder().encode([slot]).syncEncoded
        XCTAssertTrue(keychain.set(encoded, for: storage))
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = Date()
        let scope: SyncJSON = ["serverId": "s", "accountId": "a", "joinId": format.string(from: now),
                               "issuedAt": format.string(from: now)]
        var offer = scope
        offer["type"] = "addServer"
        offer["serverName"] = "Home"
        offer["deviceCode"] = "synthetic"
        offer["expiresAt"] = format.string(from: now.addingTimeInterval(600))
        offer["fingerprint"] = fingerprint
        offer["endpoints"] = [["url": "https://media.example.org"]]
        var removal = scope
        removal["type"] = "removeServer"
        let frame = SyncFrame(key: slot.key, salt: slot.inbox, label: "entry", inbox: true)
        var reads = 0
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, method, _, _, _ in
            guard method == "GET" else { return [:] }
            reads += 1
            if reads == 1 { return ["entries": [SyncJSON]()] }
            if reads == 3 { throw URLError(.notConnectedToInternet) }
            let number = reads == 2 ? 1 : 2
            let sealed = try frame.seal(number == 1 ? offer : removal, number: number)
            return ["entries": [["position": number, "entry": sealed.syncEncoded] as SyncJSON]]
        })
        await inboxes.refresh()
        XCTAssertTrue(inboxes.canUpdateTablet)
        XCTAssertFalse(inboxes.hasPendingWork)
        await inboxes.retryPending { _ in XCTFail("Idle tablet scheduled a read"); throw CancellationError() }
        XCTAssertEqual(reads, 1)
        // Opening Settings or tapping Update checks idle readers.
        await inboxes.refresh()
        XCTAssertEqual(inboxes.slots.first?.offers.map(\.id), [fingerprint])
        XCTAssertTrue(inboxes.hasPendingWork)
        var waits = 0
        await inboxes.retryPending { _ in
            waits += 1
            if waits == 2 {
                XCTAssertTrue(inboxes.failed)
                XCTAssertTrue(inboxes.hasPendingWork)
            }
            if waits > 2 { XCTFail("Unexpected idle retry"); throw CancellationError() }
        }
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(reads, 4)
        XCTAssertFalse(inboxes.failed)
        XCTAssertFalse(inboxes.hasPendingWork)
        XCTAssertTrue(inboxes.canUpdateTablet)
        XCTAssertTrue(inboxes.slots.first?.offers.isEmpty == true)
        XCTAssertEqual(inboxes.slots.first?.removed.first?.account, "a")
    }
    #endif

    @MainActor
    func testPasskeyOriginSurvivesLostRegistrationReplyAndCleanupBeforeRefresh() async throws {
        var state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        let id = try Data.syncRandom(20).syncEncoded
        // An unrelated retirement triggers pruning, even before the new
        // passkey has appeared on this device's copy of the list.
        state.passkeyRetirements = [.init(server: "missing", account: "a", serverJoin: SyncPlatform.now,
                                          join: SyncPlatform.now, commitment: Data(count: 32).syncEncoded,
                                          credential: "other")]
        var saved = Data()
        var accepted: SyncJSON?
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, method, headers, body in
            XCTAssertEqual(method, "PUT")
            XCTAssertEqual(headers["If-Match"], #""4""#)
            let staged = try SyncVault.decode(saved)
            XCTAssertEqual(staged.localPasskeys, [id])
            XCTAssertTrue(try staged.list.syncObjects("openers").isEmpty)
            let wrapped = try remote.deviceCopy(state.list.syncBytes("wrap_secret", 32))
            accepted = try ["record_id": remote.record.syncEncoded, "key_epoch": 1, "version": 5,
                            "device_wrapped": wrapped.syncString("wrapped"), "sealed_list": XCTUnwrap(body).syncString("sealed_list")]
            throw URLError(.networkConnectionLost)
        }
        do {
            try await store.installPasskey(id, secret: .syncRandom(), proof: [:], for: remote)
            XCTFail("Expected a lost response")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        let restarted = SyncStore(vault: try SyncVault.decode(saved), persist: { _ in })
        try await restarted.settlePasskeyRetirements()
        XCTAssertEqual(restarted.vault?.localPasskeys, [id])
        restarted.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return try XCTUnwrap(accepted)
        }
        try await restarted.refresh(settle: false)
        XCTAssertTrue(restarted.hasPasskey)
        XCTAssertEqual(restarted.vault?.localPasskeys, [id])
    }

    @MainActor
    func testDefinitivePasskeyRefusalDoesNotLeaveProvenance() async throws {
        let state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        let store = SyncStore(vault: state, persist: { _ in })
        store.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "PUT")
            throw SyncFailure.server(422)
        }
        do {
            try await store.installPasskey(Data.syncRandom(20).syncEncoded, secret: .syncRandom(), proof: [:], for: remote)
            XCTFail("Registration must report the refusal")
        } catch SyncFailure.server(422) {}
        XCTAssertNil(store.vault?.localPasskeys)
        XCTAssertFalse(store.hasPasskey)
    }

    @MainActor
    func testRegistrationRequiresDurableProvenanceOnTheOriginalRecord() async throws {
        let state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        let store = SyncStore(vault: state, persist: { _ in throw SyncFailure.storage })
        store.recordRequest = { _, _, _, _ in XCTFail("No registration is safe yet"); return [:] }
        let id = try Data.syncRandom(20).syncEncoded
        do {
            try await store.installPasskey(id, secret: .syncRandom(), proof: [:], for: remote)
            XCTFail("Missing local save")
        } catch SyncFailure.storage {}
        let other = try XCTUnwrap(hosted().remote)
        do {
            try await store.installPasskey(id, secret: .syncRandom(), proof: [:], for: other)
            XCTFail("The registration belonged to another record")
        } catch SyncFailure.changed {}
        XCTAssertNil(store.vault?.localPasskeys)
    }

    @MainActor
    func testRecoveryCannotOverlapAnOfflinePublication() async throws {
        var state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        state.pendingRecovery = .init(previous: nil, id: "new", record: remote.record, version: remote.version)
        let store = SyncStore(vault: state, persist: { _ in XCTFail("Pending recovery must remain unchanged") })
        store.recordRequest = { _, _, _, _ in XCTFail("Unexpected write"); return [:] }
        do {
            try await store.edit(offline: true) { _, _ in XCTFail("The edit must wait"); return [:] }
            XCTFail("The edit was accepted")
        } catch SyncFailure.changed {}
        XCTAssertEqual(store.vault?.pendingRecovery, state.pendingRecovery)
        state.pendingRecovery = nil
        state.publication = .ordinary
        let offline = SyncStore(vault: state, persist: { _ in XCTFail("Unpublished edit must remain unchanged") })
        offline.recordRequest = store.recordRequest
        let draft = try offline.prepareRecovery(password: "")
        do {
            try await offline.changeKit(draft, password: "", replacing: nil)
            XCTFail("An unpublished edit must settle first")
        } catch SyncFailure.changed {}
        XCTAssertNil(offline.vault?.pendingRecovery)
        XCTAssertEqual(offline.vault?.publication, .ordinary)
    }

    @MainActor
    func testRecoveryProbeKeepsEarlierOfflineEditsAndUsesTheAcceptedOpener() async throws {
        var state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        let id = try Data.syncRandom(16).syncEncoded
        var accepted = try state.list
        let secret = try accepted.syncBytes("wrap_secret", 32)
        let opener = try remote.makeOpener(type: "recovery", id: id, secret: .syncRandom(), wrapSecret: secret, proof: [:])
        accepted["openers"] = [opener.0]
        accepted["version"] = 2
        let response: SyncJSON = try ["record_id": remote.record.syncEncoded, "version": 5, "key_epoch": 1,
                                       "device_wrapped": remote.deviceCopy(secret).syncString("wrapped"),
                                       "sealed_list": remote.seal(accepted)]
        var offline = try state.list
        offline["local"] = "kept"
        offline["version"] = 2
        try state.adopt(offline, remote: remote)
        state.publication = .ordinary
        state.pendingRecovery = .init(previous: nil, id: id, record: remote.record, version: remote.version)
        let store = SyncStore(vault: state, persist: { saved in
            XCTAssertEqual(try saved.list.mergeText("local"), "kept")
        })
        var methods = [String]()
        store.recordRequest = { _, method, headers, body in
            methods.append(method)
            if method == "GET" { return response }
            XCTAssertEqual(headers["If-Match"], #""5""#)
            XCTAssertNil(body?["add_openers"])
            let padded = try SyncCrypto.open(XCTUnwrap(body).syncBytes("sealed_list"), key: remote.listKey,
                                             aad: SyncCrypto.listAAD(remote.record, remote.epoch))
            let sent = try SyncMerge.decode(SyncListCodec.unpad(padded))
            XCTAssertEqual(sent.mergeText("local"), "kept")
            XCTAssertEqual(sent.mergeRows("openers").first?.mergeText("id"), id)
            return ["version": 6]
        }
        let confirmed = try await store.checkKitChange()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(methods, ["GET", "PUT"])
        XCTAssertNil(store.vault?.pendingRecovery)
        XCTAssertNil(store.vault?.publication)
    }

    @MainActor
    func testLostRecoveryResponseIsCheckedAgainstTheAcceptedIDAfterRestart() async throws {
        let state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        let draft = try store.prepareRecovery(password: "")
        var accepted: SyncJSON?
        store.recordRequest = { _, method, headers, body in
            XCTAssertEqual(method, "PUT")
            XCTAssertEqual(headers["If-Match"], #""4""#)
            let wrapped = try remote.deviceCopy(state.list.syncBytes("wrap_secret", 32))
            accepted = try ["record_id": remote.record.syncEncoded, "key_epoch": 1, "version": 5,
                            "device_wrapped": wrapped.syncString("wrapped"), "sealed_list": XCTUnwrap(body).syncString("sealed_list")]
            throw URLError(.networkConnectionLost)
        }
        do {
            try await store.changeKit(draft, password: "", replacing: nil)
            XCTFail("Expected a lost response")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        let recovered = try JSONDecoder().decode(SyncVault.self, from: saved)
        let id = try XCTUnwrap(recovered.pendingRecovery?.id)
        let restored = SyncStore(vault: recovered, persist: { _ in })
        restored.recordRequest = { _, method, _, _ in
            XCTAssertEqual(method, "GET")
            return try XCTUnwrap(accepted)
        }
        let confirmed = try await restored.checkKitChange()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(restored.recoveryID, id)
        XCTAssertNil(restored.vault?.pendingRecovery)
    }

    @MainActor
    func testUnsentReplacementKeepsPriorKitAfterClosingTheWriteWindow() async throws {
        var state = try hosted()
        let remote = try XCTUnwrap(state.remote)
        var list = try state.list
        let old = try Data.syncRandom(16).syncEncoded
        let oldOpener = try remote.makeOpener(type: "recovery", id: old, secret: .syncRandom(),
                                               wrapSecret: list.syncBytes("wrap_secret", 32), proof: [:])
        list["openers"] = [oldOpener.0]
        try state.adopt(list, remote: remote)
        state.pendingRecovery = .init(previous: old, id: try Data.syncRandom(16).syncEncoded,
                                      record: remote.record, version: remote.version)
        let store = SyncStore(vault: state, persist: { _ in })
        var requests = [String]()
        store.recordRequest = { _, method, headers, body in
            requests.append(method)
            if method == "GET" { return [:] }
            XCTAssertEqual(headers["If-Match"], #""4""#)
            XCTAssertNil(body?["add_openers"])
            return ["version": 5]
        }
        let changed = try await store.checkKitChange()
        XCTAssertFalse(changed)
        XCTAssertEqual(requests, ["GET", "PUT"])
        XCTAssertNil(store.vault?.pendingRecovery)
        XCTAssertEqual(store.recoveryID, old)
        XCTAssertEqual(store.vault?.remote?.version, 5)
    }

    @MainActor
    func testPrintableKitHasOnePageWithTheSameScannableRecoveryItem() throws {
        let store = try SyncStore(vault: hosted(), persist: { _ in })
        let password = "Test password kept separately"
        let draft = try store.prepareRecovery(password: password)
        XCTAssertFalse(draft.item.contains(password))
        let pdf = try SyncKitPDF(item: draft.item)
        let provider = try XCTUnwrap(CGDataProvider(data: pdf.data as CFData))
        let document = try XCTUnwrap(CGPDFDocument(provider))
        XCTAssertEqual(document.numberOfPages, 1)
        let page = try XCTUnwrap(document.page(at: 1))
        let image = try XCTUnwrap(CGContext(data: nil, width: 1190, height: 1684, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        image.scaleBy(x: 2, y: 2)
        image.setFillColor(gray: 1, alpha: 1)
        image.fill(page.getBoxRect(.mediaBox))
        image.drawPDFPage(page)
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                               options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let codes = detector.features(in: CIImage(cgImage: try XCTUnwrap(image.makeImage())))
        let code = try XCTUnwrap(codes.first as? CIQRCodeFeature)
        XCTAssertTrue(code.messageString == draft.item)
    }

    @MainActor
    func testStoppingSyncRequiresTheReviewedVersionAndTurnOffKeepsLocalKeys() async throws {
        var state = try hosted()
        state.keys["sample"] = try SyncDeviceKey()
        let store = SyncStore(vault: state, persist: { _ in })
        store.recordRequest = { _, method, _, _ in XCTAssertEqual(method, "GET"); return [:] }
        do {
            try await store.stop(reviews: [:], confirmed: [], keepKeys: false, expectedVersion: 3)
            XCTFail("A stale confirmation must not delete the list")
        } catch SyncFailure.changed {}
        try store.turnOffHere()
        XCTAssertFalse(store.enabled)
        XCTAssertNotNil(store.vault?.keys["sample"])
    }
}
#endif

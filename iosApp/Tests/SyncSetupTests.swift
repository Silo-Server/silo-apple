#if !os(tvOS)
import CoreImage
import CryptoKit
import Observation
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

    func testRenewalKeepsOnlyTheChosenLoginOnItsOriginalDeploymentAndRecord() throws {
        let original = Account(serverId: "server", origin: "https://example.org", serverUserId: "b",
                               accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let other = Account(serverId: "server", origin: original.origin, serverUserId: "c",
                            accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let request = SyncEnrollmentResume(login: SyncLoginSelection(original), deployment: "verified",
                                           record: Data([1]), base: "https://sync.example.org", enabledHere: true)
        var expired = original
        expired.needsSignIn = true
        expired.epoch = nil
        expired.accessToken = nil
        XCTAssertTrue(request.login.canBeginRenewal(expired))
        XCTAssertNil(request.renewed(with: expired))
        XCTAssertNil(request.renewed(with: original))
        XCTAssertNil(request.renewed(with: other))
        var renewed = original
        renewed.epoch = UUID()
        let resume = try XCTUnwrap(request.renewed(with: renewed))
        XCTAssertEqual(resume.login, SyncLoginSelection(renewed))
        XCTAssertEqual(resume.record, request.record)
        XCTAssertEqual(resume.deployment, request.deployment)
        XCTAssertEqual(resume.base, request.base)
        XCTAssertTrue(resume.enabledHere)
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
        let person = try SyncSigningKey()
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
        XCTAssertEqual(store.restoringAccounts.map(\.id), ["a/a", "b/b"])
        XCTAssertTrue(store.connectedRestorations.isEmpty)
        state.sessionEpochs = ["a/a": try XCTUnwrap(logins[0].epoch), "b/b": try XCTUnwrap(logins[1].epoch)]
        state.restoration?["a/a"] = .init(join: SyncMerge.earliest, status: .connected)
        try store.save(state)
        XCTAssertEqual(store.connectedRestorations.map(\.id), ["a/a"])
        XCTAssertEqual(store.firstRestoredLogin(store.connectedRestorations, saved: logins) { $0.serverId }?.id,
                       logins[0].id, "Another server is still connecting")
        XCTAssertEqual(store.vault?.restoration?["b/b"]?.status, .pending)
        state.restoration?["b/b"] = .init(join: SyncMerge.earliest, status: .connected)
        try store.save(state)
        let first = store.firstRestoredLogin(store.connectedRestorations, saved: Array(logins.reversed())) { $0.serverId }
        XCTAssertEqual(first?.id, logins[0].id)
        state.restoration?["a/a"] = .init(join: SyncMerge.earliest, status: .offline)
        try store.save(state)
        let fallback = store.firstRestoredLogin(store.connectedRestorations, saved: logins) { $0.serverId }
        XCTAssertEqual(fallback?.id, logins[1].id)
        try store.reconcileRestoreSignIns([logins[0]]) { $0.serverId }
        XCTAssertTrue(store.connectedRestorations.isEmpty, "The only ready login was removed")
    }

    @MainActor
    func testDirectLoginCanApprovePendingDeviceButCannotMarkItReady() throws {
        var state = try hosted()
        var list = try state.list
        let url = "https://cabin.example.org"
        list["servers"] = [["server_id": "s", "accounts": [["account_id": "admin"]],
                            "addresses": [["url": url]]] as SyncJSON]
        try state.adopt(list, remote: state.remote)
        state.restoration = ["s/admin": .init(join: SyncMerge.earliest, status: .approval)]
        state.keys["s/admin"] = try SyncDeviceKey()
        let store = SyncStore(vault: state, persist: { _ in })
        let member = try XCTUnwrap(store.accounts.first)
        let direct = Account(serverId: "cabin", origin: url, serverUserId: "admin", accessToken: "test",
                             refreshToken: nil, epoch: UUID())
        try store.beginRestoreSignIn(member, address: url, saved: [])
        try store.reconcileRestoreSignIns([direct]) { _ in "s" }
        XCTAssertEqual(store.restoreStatus(for: member), .approval)
        XCTAssertEqual(store.vault?.sessionEpochs?[member.id], direct.epoch)
        XCTAssertTrue(store.connectedRestorations.isEmpty)
        XCTAssertTrue(try XCTUnwrap(store.restoreStatus(for: member)).canRetry)
        XCTAssertFalse(SyncRestoreResult.status(for: SyncFailure.approvalDenied).canRetry)
        XCTAssertFalse(SyncRestoreResult.status(for: SyncFailure.serverKeyChanged).canRetry)
    }

    @MainActor
    func testImportOnlyPromptsForAffectedLoginsAndComparesTheirSession() throws {
        let url = "https://home.example.org"
        let member = try SyncAccount(server: ["server_id": "home", "name": "Home", "addresses": [["url": url]]],
                                    account: ["account_id": "sam"])
        var local = Account(serverId: "a", origin: url, serverUserId: "jamie", username: "Jamie",
                            accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let separate = Account(serverId: "b", origin: "https://away.example.org", serverUserId: "sam",
                               accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        func review(_ saved: [Account]) -> SyncImportReview? {
            SyncImportReview(members: [member], offline: [], hasLocalData: false, saved: saved) { _ in nil }
        }
        XCTAssertNil(review([separate]))
        let initial = try XCTUnwrap(review([separate, local]))
        XCTAssertEqual(initial.local.map(\.username), ["Jamie"])
        XCTAssertEqual(initial.incoming.map(\.username), ["sam"])
        XCTAssertFalse(initial.combinesLists)
        local.epoch = UUID()
        XCTAssertNotEqual(initial, review([separate, local]))
    }

    @MainActor
    func testUnattendedImportCannotPublishLocalAccounts() async throws {
        var state = try SyncVault.fresh()
        var local = try state.list
        local["servers"] = [["server_id": "home", "accounts": [["account_id": "family"]],
                             "addresses": [["url": "https://home.example.org"]]] as SyncJSON]
        try state.adopt(local, remote: nil)
        let store = SyncStore(vault: state, persist: { _ in XCTFail("No local changes before review") })
        let remote = try SyncVault.fresh().list
        do {
            _ = try await store.reviewedImport(local: local, remote: remote)
            XCTFail("A merge requires the person's review")
        } catch SyncFailure.changed {}
        XCTAssertNil(store.vault?.remote)
        XCTAssertEqual(store.accounts.map(\.id), ["home/family"])

        let prompt = SyncImportPrompt()
        let shown = expectation(description: "The device presents the local list for review")
        withObservationTracking {
            _ = prompt.review
        } onChange: {
            shown.fulfill()
        }
        let review = Task {
            try await SyncImportPrompt.$current.withValue(prompt) {
                try await store.reviewedImport(local: local, remote: remote)
            }
        }
        await fulfillment(of: [shown], timeout: 3)
        XCTAssertEqual(prompt.review?.local.map(\.username), ["family"])
        review.cancel()
        do {
            _ = try await review.value
            XCTFail("A dismissed review must not publish changes")
        } catch is CancellationError {}
        XCTAssertNil(prompt.review)
        XCTAssertNil(store.vault?.remote)
    }

    @MainActor
    func testRestoreQueuedBehindAnotherOperationExpiresWithTheDevice() async throws {
        var state = try hosted()
        var list = try state.list
        list["servers"] = [["server_id": "home", "accounts": [["account_id": "me"]],
                            "addresses": [["url": "https://home.example.org"]]] as SyncJSON]
        try state.adopt(list, remote: state.remote)
        state.restoration = ["home/me": .init(join: SyncMerge.earliest, status: .pending)]
        let store = SyncStore(vault: state, persist: { _ in })
        store.busy = true
        store.resumeIntroductions()
        let queued = try XCTUnwrap(store.activeRestore)
        // A replaced record can contain an identical membership. The old
        // queue must not sign in to it with the previous device's approval.
        state.id = try Data.syncRandom(16).syncEncoded
        try store.save(state)
        XCTAssertTrue(queued.isCancelled)
        store.busy = false
        await queued.value
        XCTAssertNil(store.activeRestore)
        XCTAssertEqual(store.vault?.restoration?["home/me"]?.status, .pending)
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
            token: .syncRandom(), wrappingKey: .syncRandom(64),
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

    func testServerCodeAcceptsTheWebCopyAndReviewsTheExactDestination() throws {
        let raw = Data(repeating: 5, count: 32).syncEncoded
        let base = "https://home.example.org:9443/media"
        let setup = ServerCodeSource.setup("")
        let manual = try setup.read(" " + raw + "\n", address: "home.example.org:9443/media/")
        XCTAssertEqual(manual.address, base)
        XCTAssertEqual(manual.code, raw)
        let link = "silo://join#v1." + Data(base.utf8).syncEncoded + "." + raw
        XCTAssertEqual(try setup.read(link, address: ""), manual)
        XCTAssertThrowsError(try setup.read(raw, address: ""))
        XCTAssertThrowsError(try setup.read("short", address: base))
        XCTAssertThrowsError(try setup.read(raw, address: base + "?redirect=other"))
        XCTAssertThrowsError(try setup.read(SyncRelay.prefix + "test", address: base)) {
            XCTAssertEqual($0 as? SyncFailure, .accessCodeInSignIn)
        }
        let fixed = ServerCodeSource(address: base, server: "home")
        XCTAssertEqual(try fixed.read(raw, address: base), manual)
        let other = "silo://join#v1." + Data("https://other.example.org".utf8).syncEncoded + "." + raw
        XCTAssertThrowsError(try fixed.read(other, address: base)) {
            XCTAssertEqual($0 as? SyncFailure, .codeServerMismatch)
        }
    }

    @MainActor
    func testServerCodeOpensOnlyItsOwnLocalSessionWhileThePersonKeyNeedsReview() throws {
        var vault = try SyncVault.fresh()
        var list = try vault.list
        let address = "https://home.example.org"
        let row: SyncJSON = ["server_id": "home", "sign_in": "key", "addresses": [["url": address]],
                             "accounts": [["account_id": "sam", "added_at": "first"]]]
        list["servers"] = [row]
        vault.listBytes = try list.syncData
        let epoch = UUID()
        vault.sessionEpochs = ["home/sam": epoch]
        vault.requireKeyCheck("home/sam", join: "first")
        let store = SyncStore(vault: vault, persist: { _ in XCTFail("A receipt must not change Sync authority") })
        let member = try XCTUnwrap(store.accounts.first)
        var local = Account(serverId: "local", origin: address, serverUserId: "sam", accessToken: "sample",
                            refreshToken: nil, epoch: epoch)
        let receipt = try ServerCodeReceipt(local, server: "home", user: "sam", address: address, name: nil) { _ in "home" }
        XCTAssertTrue(receipt.matches(local, server: "home"))
        XCTAssertFalse(receipt.matches(local, server: "replacement"))
        XCTAssertNil(store.restoredLogin(member, saved: [local]) { _ in "home" })
        local.epoch = UUID()
        XCTAssertFalse(receipt.matches(local, server: "home"))
        XCTAssertThrowsError(try ServerCodeReceipt(local, server: "home", user: "other", address: address, name: nil) { _ in "home" })
        local.epoch = epoch
        local.tvOwner = TVAccountOwnership(pairing: "tv", server: "home", account: "sam", join: "first")
        XCTAssertFalse(receipt.matches(local, server: "home"))
        XCTAssertThrowsError(try ServerCodeReceipt(local, server: "home", user: "sam", address: address, name: nil) { _ in "home" })
    }

    func testOnlyAppCodeRedemptionDistinguishesAnExpiredCodeFromAKeyRetry() throws {
        let redeem = "/api/v2/auth/app-codes/redeem"
        func failure(_ status: Int, _ type: String, _ field: String, on path: String) throws -> SyncFailure {
            let problem: SyncJSON = ["type": "/problems/" + type, "title": "Test", "status": status, "detail": "",
                                     "errors": [["location": "body.message.payload", "code": field, "detail": ""]]]
            return SyncTransport.serverFailure(path: path, status: status, bytes: try problem.syncData)
        }
        XCTAssertEqual(try failure(404, "app_code_invalid", "", on: redeem), .codeInvalid)
        XCTAssertEqual(try failure(409, "capability_disabled", "", on: redeem), .codeUnavailable)
        XCTAssertEqual(try failure(409, "conflict", "duplicate", on: redeem), .codeNameTaken)
        XCTAssertEqual(try failure(409, "conflict", "key_enrolled", on: redeem), .codeKeyConflict)
        XCTAssertEqual(try failure(409, "conflict", "other", on: redeem), .server(409))
        XCTAssertEqual(try failure(409, "conflict", "key_enrolled", on: "/api/v2/auth/keys/enroll"), .server(409))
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
        let key = try SyncCrypto.appKey(saved.secret).commitment
        let message = Data("silo-sync-v2.open.\(challenge).\(remote.record.syncEncoded).\(tokenHash)".utf8)
        let signature = try proof.syncBytes("sig", 3732)
        XCTAssertTrue(SyncSigningKey.verify(signature, for: message, commitment: key))
        XCTAssertFalse(SyncSigningKey.verify(signature, for: message + Data([1]), commitment: key))
        XCTAssertEqual(try proof.syncString("kid"), key.syncHash.prefix(16).syncEncoded)
        XCTAssertThrowsError(try SyncPlatformTransfer.Item("silo-recovery-v1." + saved.text))
        XCTAssertThrowsError(try SyncPlatformTransfer.Item(saved.text + ".suffix"))
        var official = remote
        official.store = SyncPlatform.hosted
        XCTAssertEqual(try SyncPlatformTransfer.Item(official).text.components(separatedBy: ".").count, 3)
    }

    @MainActor
    func testIncompleteRestorationSurvivesRestartAndNeverMovesToALaterJoin() throws {
        var state = try hosted()
        let person = try SyncSigningKey()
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
        let renewed = try XCTUnwrap(store.accounts.first { $0.id == "s/a" })
        XCTAssertNil(store.restoreStatus(for: renewed), "A new membership must not inherit the earlier pending request")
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
    func testRecoveryDraftCannotMoveBetweenServicesOrDeviceRegistrations() async throws {
        let previous = try hosted()
        let old = try XCTUnwrap(previous.remote)
        for serviceChanged in [false, true] {
            let store = SyncStore(vault: previous, persist: { _ in })
            let draft = try store.prepareRecovery(password: "")
            store.recordRequest = { _, _, _, _ in XCTFail("A different registration cannot accept the kit"); return [:] }
            var next = previous
            next.remote = try SyncVault.Remote(store: serviceChanged ? "https://other.example.org" : old.store,
                record: old.record, token: serviceChanged ? old.token : .syncRandom(), wrappingKey: old.wrappingKey,
                listKey: old.listKey, epoch: old.epoch, version: old.version, appSecret: old.appSecret)
            try store.save(next)
            do {
                try await store.changeKit(draft, password: "", replacing: nil)
                XCTFail("Accepted a kit for a different registration")
            } catch SyncFailure.changed {}
            XCTAssertNil(store.vault?.pendingRecovery)
            XCTAssertNil(store.recoveryCode)
        }
    }

    @MainActor
    func testUnsentKitFailureAndCancellationLeaveNoWorkAfterRestart() async throws {
        let state = try hosted()
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        store.recordRequest = { _, _, _, _ in XCTFail("Unexpected write"); return [:] }
        let draft = try store.prepareRecovery(password: "")
        do {
            try await store.changeKit(draft, password: "changed", replacing: nil)
            XCTFail("Accepted a different protection mode")
        } catch SyncFailure.changed {}
        XCTAssertNil(try JSONDecoder().decode(SyncVault.self, from: saved).pendingRecovery)
        let attempt = Task { @MainActor in
            try await store.changeKit(draft, password: "", replacing: nil)
        }
        attempt.cancel()
        do {
            try await attempt.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertNil(try JSONDecoder().decode(SyncVault.self, from: saved).pendingRecovery)
        XCTAssertNil(store.recoveryCode)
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
                            "device_wrapped": wrapped.syncString("wrapped"), "sealed_list": XCTUnwrap(body).syncString("sealed_list"),
                            "openers": XCTUnwrap(body).syncObjects("add_openers")]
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

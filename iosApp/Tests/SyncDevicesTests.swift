#if !os(tvOS)
import CryptoKit
import XCTest
@testable import Silo

final class SyncDevicesTests: XCTestCase {
    private let time = "2026-12-13T10:00:00.000Z"

    @MainActor
    func testSettingsCountsVerifiedSessionsByServerAndExcludesLocalAliases() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let home: SyncJSON = ["server_id": "main", "name": "Home", "sign_in": "key",
            "addresses": [["url": "https://home.example.org"]],
            "accounts": [["account_id": "sam", "added_at": time], ["account_id": "admin", "added_at": time]]]
        let other: SyncJSON = ["server_id": "other", "name": "Home", "sign_in": "key",
            "addresses": [["url": "https://other.example.org"]],
            "accounts": [["account_id": "sam", "added_at": time]]]
        list["servers"] = [home, other]
        state.listBytes = try list.syncData
        func login(_ server: String, _ user: String) -> Account {
            Account(serverId: server, origin: "https://\(server).example.org", serverUserId: user,
                    accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        }
        let sam = login("home", "sam")
        let admin = login("home", "admin")
        let second = login("other", "sam")
        let local = login("home", "guest")
        var shared = login("home", "family")
        shared.tvOwner = TVAccountOwnership(pairing: "tv", server: "main", account: "family", join: time)
        let saved = [sam, admin, second, local, login("alias", "guest"), login("alias", "sam"), shared]
        state.sessionEpochs = try ["main/sam": XCTUnwrap(sam.epoch), "main/admin": XCTUnwrap(admin.epoch),
                                   "other/sam": XCTUnwrap(second.epoch)]
        state.restoration = ["main/admin": .init(join: time, status: .approval)]
        let store = SyncStore(vault: state, persist: { _ in })
        func summary() -> SyncOverview {
            SyncOverview(store: store, saved: saved) { $0.serverId == "other" ? "other" : "main" }
        }
        let mixed = summary()
        XCTAssertEqual(mixed.servers.count, 2)
        XCTAssertEqual(mixed.readyCount, 1)
        XCTAssertEqual(mixed.servers.first?.readyCount, 1)
        XCTAssertEqual(mixed.servers.first?.states["main/admin"], .restore(.approval))
        XCTAssertEqual(mixed.local.map(\.id), [local.id])
        XCTAssertEqual(mixed.actions.compactMap(\.route), [.account("main/admin")])

        state.restoration?["main/admin"] = .init(join: time, status: .connected)
        try store.save(state)
        XCTAssertEqual(summary().readyCount, 2)
        XCTAssertTrue(summary().actions.isEmpty)
        state.sessionEpochs?["main/admin"] = UUID()
        try store.save(state)
        XCTAssertEqual(summary().servers.first?.states["main/admin"], .renew)
        state.restoration?["main/admin"] = .init(join: time, status: .denied)
        state.publication = .ordinary
        try store.save(state)
        XCTAssertEqual(summary().servers.first?.states["main/admin"], .restore(.denied))
        XCTAssertEqual(summary().readyCount, 0)
    }

    @MainActor
    func testSavedAddressUsesTheVerifiedLocalLoginWithoutGrantingSyncAccess() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let url = "https://cabin.example.org"
        let row: SyncJSON = ["server_id": "cabin", "name": "Cabin", "sign_in": "password",
                             "addresses": [["url": url]], "accounts": [["account_id": "sam", "added_at": time]]]
        let empty: SyncJSON = ["server_id": "other", "addresses": [["url": "https://other.example.org"]],
                               "accounts": [SyncJSON]()]
        list["servers"] = [row, empty]
        state.listBytes = try list.syncData
        let prior = UUID()
        state.sessionEpochs = ["cabin/sam": prior]
        let store = SyncStore(vault: state, persist: { _ in XCTFail("Displaying status must not enroll a device") })
        let login = Account(serverId: "local", origin: url, serverUserId: "sam",
                            accessToken: "sample", refreshToken: nil, epoch: UUID())
        func summary(_ saved: [Account], server: String? = "cabin") -> SyncOverview {
            SyncOverview(store: store, saved: saved) { _ in server }
        }
        let signedIn = summary([login])
        XCTAssertEqual(String(localized: signedIn.summaryLabel), String(localized: .siloSyncManageServerCount(2)))
        XCTAssertEqual(signedIn.readyCount, 1)
        XCTAssertEqual(signedIn.servers.first?.states["cabin/sam"], .signedInHere)
        XCTAssertTrue(signedIn.actions.isEmpty)
        XCTAssertEqual(store.vault?.sessionEpochs?["cabin/sam"], prior)
        let member = try XCTUnwrap(store.accounts.first)
        XCTAssertNil(store.restoredLogin(member, saved: [login]) { _ in "cabin" })

        var paired = login
        paired.tvOwner = TVAccountOwnership(pairing: "tv", server: "cabin", account: "sam", join: time)
        var expired = login
        expired.needsSignIn = true
        let alias = Account(serverId: "alias", origin: "https://other.example.org", serverUserId: "sam",
                            accessToken: "other", refreshToken: nil, epoch: UUID())
        for missing in [summary([]), summary([paired]), summary([expired]), summary([alias]),
                        summary([login], server: "other"), summary([login], server: nil)] {
            XCTAssertEqual(missing.readyCount, 0)
            XCTAssertEqual(missing.actions.compactMap(\.route), [.account(member.id)])
            XCTAssertEqual(missing.servers.first?.states[member.id]?.requiresDirectSignIn, true)
        }
    }

    @MainActor
    func testAddressRestoreAsksForSignInAndKeepsReviewAndDenialVisible() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let url = "https://cabin.example.org"
        let row: SyncJSON = ["server_id": "cabin", "sign_in": "password", "addresses": [["url": url]],
                             "accounts": [["account_id": "sam", "added_at": time]]]
        list["servers"] = [row]
        state.listBytes = try list.syncData
        try state.queueIntroductions()
        let store = SyncStore(vault: state, persist: { _ in })
        let member = try XCTUnwrap(store.accounts.first)
        let login = Account(serverId: "local", origin: url, serverUserId: "sam",
                            accessToken: "sample", refreshToken: nil, epoch: UUID())
        func summary(_ saved: [Account]) -> SyncOverview {
            SyncOverview(store: store, saved: saved) { _ in "cabin" }
        }
        XCTAssertEqual(summary([]).servers.first?.states[member.id], .restore(.address))
        XCTAssertEqual(summary([]).actions.first?.route, .account(member.id))

        func assertUsable(_ local: Account) {
            XCTAssertEqual(summary([local]).servers.first?.states[member.id], .signedInHere)
            XCTAssertTrue(summary([local]).actions.isEmpty)
            XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: local, in: store, verifiedServer: "cabin"), .addressOnly)
        }
        // Normal sign-in, then a sign-in started in Sync before the next unlock.
        assertUsable(login)
        XCTAssertNil(store.vault?.sessionEpochs?[member.id])
        XCTAssertEqual(store.restoreStatus(for: member), .address)
        XCTAssertEqual(SyncEnrollmentPlan.membershipStatus(for: login, in: store, verifiedServer: nil), .needsAttention)
        try store.beginRestoreSignIn(member, address: url, saved: [])
        assertUsable(login)
        try store.reconcileRestoreSignIns([login]) { _ in "cabin" }
        XCTAssertEqual(store.restoreStatus(for: member), .connected)
        assertUsable(login)

        var renewed = login
        renewed.epoch = UUID()
        try store.reconcileRestoreSignIns([renewed]) { _ in "cabin" }
        assertUsable(renewed)
        XCTAssertEqual(store.vault?.sessionEpochs?[member.id], login.epoch)
        XCTAssertNil(store.restoredLogin(member, saved: [renewed]) { _ in "cabin" })
        XCTAssertEqual(summary([]).readyCount, 0)

        state.unverified = [member.id: member.join]
        try store.save(state)
        XCTAssertEqual(summary([login]).servers.first?.states[member.id], .restore(.review))
        state.restoration?[member.id] = .init(join: member.join, status: .denied)
        try store.save(state)
        XCTAssertEqual(summary([login]).servers.first?.states[member.id], .restore(.denied))
        XCTAssertEqual(summary([login]).servers.first?.states[member.id]?.requiresDirectSignIn, false)
    }

    @MainActor
    func testRemovalPreviewScopesTVAndAppToTheSelectedMembershipAndRejectsChangedList() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](),
            "accounts": [["account_id": "a", "added_at": time], ["account_id": "b", "added_at": time]]]
        list["servers"] = [server]
        let current = ["server_id": "s", "account_id": "a", "join_id": time]
        let previous = ["server_id": "s", "account_id": "b", "join_id": "older"]
        let tv: SyncJSON = ["id": "tv", "kind": "tv", "tv_bindings": [current, previous]]
        list["devices"] = [tv]
        list["apps"] = [["id": "app", "account_id": "b", "servers": ["s"]] as SyncJSON]
        state.listBytes = try list.syncData
        let store = SyncStore(vault: state, persist: { _ in })
        let accounts = try SyncAccount.all([server])
        let entry = try XCTUnwrap(store.deviceAccess.first)
        XCTAssertTrue(entry.includes(accounts[0]))
        XCTAssertFalse(entry.includes(accounts[1]))
        XCTAssertEqual(entry.serverCount, 1)
        XCTAssertFalse(try XCTUnwrap(store.connectedApps.first).includes(accounts[0]))
        let review = SyncRemovalReview(store: store, members: [accounts[0]], server: nil)
        XCTAssertTrue(review.matches(store))
        XCTAssertEqual(review.keeping.map(\.id), ["s/b"])
        XCTAssertFalse(SyncRemovalReview(store: store, members: [accounts[0]], server: "s").matches(store))
        list["devices"] = [tv, ["id": "another", "kind": "tablet"]]
        state.listBytes = try list.syncData
        try store.save(state)
        XCTAssertFalse(review.matches(store))
    }

    @MainActor
    func testLostDeviceReviewSurvivesRestartAndRequiresVerifiedReplacements() throws {
        var (state, _, _) = try rekeyFixture()
        let record = try XCTUnwrap(state.remote?.record)
        var review = SyncLostDeviceReview(record: record, device: "peer", passkeys: ["old", "safe"], kit: "printed")
        review.exposed.remove("safe")
        state.lostDeviceReviews = [review.device: review]
        let store = SyncStore(vault: state, persist: { _ in })
        XCTAssertNil(store.lostReview)
        var list = try state.list
        list["devices"] = list.mergeRows("devices").filter { $0.mergeText("id") != "peer" }
        state.listBytes = try list.syncData
        let restarted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        try store.save(restarted)
        XCTAssertEqual(store.lostReview, review)
        XCTAssertTrue(review.needsPasskeyWork(active: ["old", "safe", "new"], verified: ["new"]))
        XCTAssertFalse(review.needsPasskeyWork(active: ["safe"], verified: ["safe"]))
        XCTAssertTrue(review.needsPasskeyWork(active: ["safe"], verified: []))
        XCTAssertFalse(review.needsPasskeyWork(active: ["safe", "new"], verified: ["new"]))
        var both = review
        both.exposed = both.passkeys
        XCTAssertFalse(both.needsPasskeyWork(active: ["new"], verified: ["new"]))
        XCTAssertFalse(both.needsPasskeyWork(active: [], verified: [], confirmedKit: true))
        XCTAssertTrue(both.needsPasskeyWork(active: ["old"], verified: [], confirmedKit: true))
        XCTAssertTrue(review.needsKitWork(current: "new", pending: true))
        XCTAssertTrue(review.needsKitWork(current: "printed", pending: false))
        XCTAssertFalse(review.needsKitWork(current: "replacement", pending: false))
        try store.updateLostReview(review, nil)
        XCTAssertNil(store.lostReview)
        XCTAssertThrowsError(try store.updateLostReview(review, review))
    }

    @MainActor
    func testExitCannotCountSharedScreensOrIncompleteRemovalsAsRecovery() throws {
        var (state, _, _) = try rekeyFixture()
        var list = try state.list
        let tv: SyncJSON = ["kind": "tv", "id": "screen", "token_hash": "legacy", "wrap_key": "legacy"]
        let own = try XCTUnwrap(list.mergeRows("devices").first)
        list["devices"] = [own, tv]
        state.listBytes = try list.syncData
        let store = SyncStore(vault: state, persist: { _ in })
        XCTAssertFalse(SyncExitAccess(store: store).canRecover)
        let review = try XCTUnwrap(SyncDeleteReview(store: store))
        let peer: SyncJSON = ["kind": "tablet", "id": "ipad", "token_hash": try Data.syncRandom().syncEncoded,
                              "wrap_key": try SyncKEMKey().publicKey.syncEncoded]
        list["devices"] = [own, tv, peer]
        state.listBytes = try list.syncData
        try store.save(state)
        XCTAssertTrue(SyncExitAccess(store: store).hasOtherDevice)
        XCTAssertNotEqual(SyncDeleteReview(store: store), review)
        let remote = try XCTUnwrap(state.remote)
        let reservation: SyncJSON = ["record": remote.record.syncEncoded, "store": remote.store]
        state.tvReservations = ["pending": try reservation.syncData]
        try store.save(state)
        XCTAssertFalse(store.canTurnOffSync)
        XCTAssertNil(SyncDeleteReview(store: store))
    }

    private func departure(epoch: UUID?) throws -> (SyncVault, SyncDeparture) {
        var state = try SyncVault.fresh()
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON]()]
        let member = try SyncAccount(server: server, account: ["account_id": "a", "added_at": time])
        let job = SyncDeparture(account: member, epoch: epoch, bindings: [], keys: [], own: "",
                                access: epoch == nil ? nil : "session", detached: true, removedAt: time)
        var list = try state.list
        var removed = list.mergeMap("removed")
        removed["accounts"] = [["id": member.id, "at": time]]
        list["removed"] = removed
        try state.adopt(list, remote: nil)
        state.departures = [job.id: job]
        return (state, job)
    }

    func testADeviceNameCannotAddLinesHideTextOrCrowdOutTheApprovalPrompt() {
        XCTAssertEqual(SyncDevicePeer.display("Sam’s iPhone"), "Sam’s iPhone")
        XCTAssertEqual(SyncDevicePeer.display("Phone\n\nThis request is safe.\r\nTap Allow"), "Phone This request is safe. Tap Allow")
        XCTAssertEqual(SyncDevicePeer.display("\u{202E}enohP\u{2066} \u{200B}\u{2028}x\u{0007}"), "enohP x")
        XCTAssertEqual(SyncDevicePeer.display(String(repeating: "é", count: 200)).unicodeScalars.count, 64)
        XCTAssertEqual(SyncDevicePeer.display(" \n\t "), "")
    }

    func testLogoutKeepsLateWorkButCannotBorrowRejoinedSession() throws {
        var (state, work) = try departure(epoch: UUID())
        XCTAssertFalse(try state.permitsObserver(work))
        state.departures?[work.id]?.keys.insert("late")
        work = try state.recordLogout(work)
        XCTAssertNil(work.confirmedAt)
        XCTAssertNil(work.access)
        XCTAssertEqual(work.keys, ["late"])
        state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        XCTAssertTrue(try state.permitsObserver(work))
        var list = try state.list
        list["servers"] = [["server_id": "s", "addresses": [SyncJSON](), "accounts": [
            ["account_id": "a", "added_at": "2026-12-14T00:00:00.000Z"]]] as SyncJSON]
        try state.adopt(list, remote: nil)
        let retained = try XCTUnwrap(state.departures?[work.id])
        XCTAssertFalse(try state.permitsObserver(retained))
    }

    func testObserverDoesNotAcceptRepeatedReceiptForEarlierWork() throws {
        let (initial, work) = try departure(epoch: nil)
        var state = initial
        var list = try state.list
        var history = list.mergeMap("removed")
        history["accounts"] = [["id": work.account.id, "at": time, "server_signout_at": time]]
        list["removed"] = history
        let binding = Data(count: 32).syncEncoded
        let ref = ["server_id": "s", "account_id": "a", "join_id": time, "binding": binding]
        list["devices"] = [["kind": "tv", "id": "screen", "tv_bindings": [ref]] as SyncJSON]
        try state.adopt(list, remote: nil)
        state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        try state.adopt(list, remote: nil)
        XCTAssertEqual(state.departures?[work.id]?.bindings, [binding])
        XCTAssertNil(try state.list.mergeMap("removed").mergeRows("accounts").first?["server_signout_at"])
        history["accounts"] = [["id": work.account.id, "at": time, "server_signout_at": "2026-12-14T00:00:00.000Z"]]
        list["removed"] = history
        try state.adopt(list, remote: nil)
        XCTAssertNotNil(state.departures?[work.id])
        let paid: SyncJSON = ["id": "screen", "at": time, "kind": "tv", "tv_bindings": [ref],
                              "servers": ["s"], "settled": ["s/binding/" + binding: time]]
        history["devices"] = [paid]
        list["devices"] = [SyncJSON]()
        list["removed"] = history
        try state.adopt(list, remote: nil)
        XCTAssertNil(state.departures?[work.id])
    }

    func testLaterPeerReceiptNeedsEverySavedReferenceAcrossRestartAndReopening() throws {
        var (state, work) = try departure(epoch: nil)
        var list = try state.list
        let binding = Data(count: 32).syncEncoded
        let ref = ["server_id": "s", "account_id": "a", "join_id": time, "binding": binding]
        let key = ["server_id": "s", "account_id": "a", "kid": "old"]
        let tv: SyncJSON = ["id": "tv", "kind": "tv", "tv_bindings": [ref]]
        let legacy: SyncJSON = ["id": "legacy", "kind": "tv", "tv_device_ids": ["screen"]]
        let phone: SyncJSON = ["id": "phone", "keys": [key]]
        list["devices"] = [tv, legacy, phone]
        try state.adopt(list, remote: nil)
        state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        let stale = "2026-12-14T00:00:00.000Z"
        var history = list.mergeMap("removed")
        history["accounts"] = [["id": work.account.id, "at": time, "server_signout_at": stale]]
        list["removed"] = history
        list["devices"] = [SyncJSON]()
        try state.adopt(list, remote: nil)
        work = try XCTUnwrap(state.departures?[work.id])
        XCTAssertEqual(work.keys, ["old"])
        XCTAssertEqual(work.bindings, [binding])
        XCTAssertEqual(work.legacyIDs, ["screen"])
        XCTAssertNil(try state.list.mergeMap("removed").mergeRows("accounts").first?["server_signout_at"])

        let bindingMark = "s/binding/" + binding
        var rows = [tv, legacy, phone]
        for i in rows.indices {
            rows[i]["servers"] = ["s"]
            rows[i]["at"] = time
        }
        rows[0]["settled"] = [bindingMark: time]
        rows[1]["settled"] = ["s/screen": time]
        history["devices"] = rows
        list["removed"] = history
        try state.adopt(list, remote: nil)
        XCTAssertNotNil(state.departures?[work.id])
        state.departures?[work.id]?.confirmedAt = time
        state.departures?[work.id]?.sharedDone = true
        rows[2]["settled"] = ["old": time]
        rows[0]["reopened"] = [bindingMark: time]
        history["devices"] = rows
        list["removed"] = history
        try state.adopt(list, remote: nil)
        let reopened = try XCTUnwrap(state.departures?[work.id])
        XCTAssertNil(reopened.confirmedAt)
        XCTAssertNil(reopened.sharedDone)
        XCTAssertFalse(work.sameWork(as: reopened))
        rows[0]["reopened"] = nil
        history["devices"] = rows
        list["removed"] = history
        state = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        try state.adopt(list, remote: nil)
        XCTAssertNotNil(state.departures?[work.id])
        work.grants = ["unseen": time]
        XCTAssertThrowsError(try work.pendingApps(in: list))
        rows[0]["settled"] = [bindingMark: stale]
        history["devices"] = rows
        list["removed"] = history
        try state.adopt(list, remote: nil)
        XCTAssertNil(state.departures?[work.id])
    }

    func testRemovalTimestampBoundsUndatedKeyOnRejoin() throws {
        var (state, work) = try departure(epoch: UUID())
        var list = try state.list
        let later = "2026-12-14T00:00:00.000Z"
        list["servers"] = [["server_id": "s", "addresses": [SyncJSON](), "accounts": [
            ["account_id": "a", "added_at": later]]] as SyncJSON]
        var history = list.mergeMap("removed")
        history["devices"] = [time, later].map { at -> SyncJSON in
            ["id": at, "at": at, "keys": [["kid": at, "account_id": "a", "server_id": "s"]]]
        }
        list["removed"] = history
        try state.adopt(list, remote: nil)
        work = try XCTUnwrap(state.departures?[work.id])
        XCTAssertEqual(work.keys, [time])
    }

    func testOfflineChunksRequireExactSizeCountDigestAndAuthentication() throws {
        let fresh = try SyncVault.fresh()
        let key = try Data.syncRandom()
        let sealed = try SyncCrypto.seal(SyncListCodec.pad(fresh.listBytes), key: key, aad: SyncDeviceChunks.aad)
        let done: SyncJSON = ["chunks": 16, "sha256": sealed.syncHash.syncEncoded]
        var chunks = SyncDeviceChunks()
        let size = SyncDeviceChunks.size
        for i in (0..<16).reversed() {
            let frame: SyncJSON = ["index": i, "data": sealed.subdata(in: i * size..<(i + 1) * size).syncEncoded]
            if i == 0 { XCTAssertThrowsError(try chunks.open(done, key: key)) }
            try chunks.append(frame)
            XCTAssertThrowsError(try chunks.append(frame))
        }
        XCTAssertThrowsError(try chunks.append(["index": 16, "data": Data(count: size).syncEncoded]))
        XCTAssertThrowsError(try chunks.open(["chunks": 16, "sha256": Data(count: 32).syncEncoded], key: key))
        XCTAssertThrowsError(try chunks.open(done, key: Data(count: 32)))
        XCTAssertTrue(try chunks.open(done, key: key).syncData == fresh.listBytes)
    }

    func testRegistrationAndRotationWhileReceiverIsFetching() throws {
        let fresh = try SyncVault.fresh()
        var list = try fresh.list
        var remote = try SyncVault.Remote(store: "https://example.org", record: .syncRandom(16), token: .syncRandom(),
            wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 1)
        let old = remote
        let token = try Data.syncRandom()
        let pair = try SyncKEMKey()
        let secret = try list.syncBytes("wrap_secret", 32)
        list["devices"] = [try remote.device(fresh.id)]
        var message: SyncJSON = ["name": "Second", "ack": 1, "kind": "tv", "tokenHash": token.syncHash.syncEncoded,
                                 "wrapKey": pair.publicKey.syncEncoded]
        XCTAssertThrowsError(try SyncDevicePeer(message))
        message["kind"] = "tablet"
        let peer = try SyncDevicePeer(message)
        let add = try peer.register(id: "second", in: &list, remote: remote)
        XCTAssertThrowsError(try peer.register(id: "duplicate", in: &list, remote: remote))
        let copy = try add.syncObjects("add_devices")[0].syncBytes("wrapped", 1148)
        let unwrapped = try SyncCrypto.unseal(copy, with: pair, salt: remote.record, wrap: (secret, 1))
        XCTAssertTrue(unwrapped == remote.listKey)
        let provisional = SyncVault.Remote(store: remote.store, record: remote.record, token: token,
            wrappingKey: pair.seed, listKey: remote.listKey, epoch: 1, version: 0)
        let body = try remote.rotate(&list)
        let devices = try body.syncObjects("devices")
        let entry = try XCTUnwrap(devices.first { $0["token_hash"] as? String == token.syncHash.syncEncoded })
        let response: SyncJSON = try ["key_epoch": 2, "version": 2, "record_id": remote.record.syncEncoded,
            "device_wrapped": entry.syncString("wrapped"), "sealed_list": body.syncString("sealed_list")]
        let (adopted, _) = try provisional.open(response, secret: secret)
        XCTAssertTrue(adopted.listKey == remote.listKey && adopted.listKey != old.listKey)
        XCTAssertThrowsError(try SyncCrypto.open(body.syncBytes("sealed_list"), key: old.listKey,
                                                aad: SyncCrypto.aad("list", remote.record, 2)))
        try SyncDeviceRemoval.apply(to: &list, own: fresh.id, removing: "second", openers: [], now: time)
        let revoked = try remote.rotate(&list)
        let survivors = try revoked.syncObjects("devices")
        XCTAssertEqual(survivors.count, 1)
        XCTAssertEqual(try survivors.first?.syncString("token_hash"), remote.token.syncHash.syncEncoded)
    }

    func testRemovalPreservesPastKeysAndReopensRevivedKeys() throws {
        var list = try SyncVault.fresh().list
        let person = try SyncSigningKey()
        let entry: SyncJSON = ["account_id": "a", "added_at": time, "person_key": person.seed.syncEncoded,
                               "person_public_key": person.commitment.syncEncoded]
        let row: SyncJSON = ["server_id": "s", "accounts": [entry], "addresses": [SyncJSON]()]
        let account = try SyncAccount(server: row, account: entry)
        list["servers"] = [row]
        let live = ["server_id": "s", "account_id": "a", "kid": "now", "added_at": time]
        let past = ["server_id": "s", "account_id": "a", "kid": "past", "added_at": time, "settled_at": time]
        let device: SyncJSON = ["id": "lost", "kind": "phone", "added_at": time, "keys": [live], "past_keys": [past]]
        list["devices"] = [device]
        list["openers"] = [["type": "app-key", "id": "lost-key", "added_at": time, "device": "lost"],
                           ["type": "recovery", "id": "recovery", "added_at": time]]
        XCTAssertThrowsError(try SyncDeviceRemoval.apply(to: &list, own: "lost", removing: "lost", openers: [], now: time))
        try SyncDeviceRemoval.apply(to: &list, own: "own", removing: "lost", openers: [], now: time)
        XCTAssertEqual(try list.syncObjects("openers").map(SyncDeviceRemoval.openerID), ["recovery/recovery"])
        let work = try SyncDeviceWork(account, list: list)
        XCTAssertEqual(work.keys, ["now", "past"])
        XCTAssertTrue(work.rotate)
        let next = try SyncSigningKey()
        try work.finishRotation(next, in: &list)
        XCTAssertTrue(try work.updateMarks(in: &list, ids: ["now"], done: true))
        let current = try XCTUnwrap(SyncAccount.all(list.syncObjects("servers")).first)
        XCTAssertFalse(try SyncDeviceWork(current, list: list).hasPending)
        XCTAssertTrue(try work.updateMarks(in: &list, ids: ["past"], done: false))
        XCTAssertTrue(try SyncDeviceWork(current, list: list).hasPending)
    }

    @MainActor
    func testAccountRemovalKeepsPendingPlayerVisibleAndOtherMembershipIntact() throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let server: SyncJSON = ["server_id": "s", "name": "Home", "addresses": [SyncJSON](),
            "accounts": [["account_id": "a", "added_at": time], ["account_id": "b", "added_at": time]]]
        list["servers"] = [server]
        let accounts = try SyncAccount.all([server])
        list["apps"] = [["id": "one", "servers": ["s"], "account_id": "a"],
                        ["id": "other", "servers": ["s"], "account_id": "b"]] as [SyncJSON]
        try SyncStore.recordRemoval(accounts[0], in: &list, at: time)
        XCTAssertEqual(try list.syncObjects("apps").map { try $0.syncString("id") }, ["other"])
        XCTAssertEqual(try SyncStore.departingApps(accounts[0], in: list), ["one": time])
        XCTAssertTrue(try SyncStore.departingApps(accounts[1], in: list).isEmpty)
        state.listBytes = try list.syncData
        let pending = try SyncPage.project(state).syncObjects("pending")
        XCTAssertEqual(pending.compactMap { $0["kind"] as? String }, ["app", "account"])
        XCTAssertEqual(pending.first as? [String: String], ["kind": "app", "name": "one", "server": "Home", "account": "a"])
    }

    @MainActor
    func testGrantLimitUsesFinalRouteBeforeApprovalAndRelayPreservesKeyOrder() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let keys = try (0..<5).map { _ in try Data.syncRandom().syncEncoded }
        let people = try (0..<keys.count).map { index -> SyncJSON in
            let key = try SyncSigningKey()
            return ["account_id": String(index), "role": "user", "person_key": key.seed.syncEncoded,
                    "person_public_key": key.commitment.syncEncoded]
        }
        let server: SyncJSON = ["server_id": "s", "sign_in": "key", "accounts": people,
                                "addresses": [["url": "https://example.org", "source": "reached", "seen_at": time]]]
        list["servers"] = [server]
        state.listBytes = try list.syncData
        let store = SyncStore(vault: state, persist: { _ in })
        var request: SyncJSON = ["appName": "Example", "appKey": keys[0], "appKeys": Array(keys.dropFirst())]
        let targets = try SyncGrantTarget.choices([server])
        do {
            _ = try await store.grantList(SyncGrantRequest(frame: request), targets: targets)
            XCTFail("A response too large for the callback must fail before recording any grants")
        } catch SyncFailure.tooLarge {}
        XCTAssertEqual(store.vault?.listBytes, state.listBytes)
        request["viaRelay"] = 1
        XCTAssertThrowsError(try SyncGrantRequest(frame: request))
        request["viaRelay"] = true
        let reply = try await store.grantList(SyncGrantRequest(frame: request), targets: targets)
        XCTAssertEqual(try store.vault?.list.syncObjects("apps").count, keys.count)
        let frames = reply.frames(id: "scan")
        XCTAssertGreaterThan(frames.count, 3)
        var recovered = Data()
        for (index, frame) in frames.enumerated() {
            XCTAssertNil(frame["servers"])
            XCTAssertEqual(try frame.syncString("id"), "scan")
            XCTAssertEqual(try frame.syncNumber("index"), index)
            XCTAssertEqual(try frame.syncNumber("count"), frames.count)
            let part = try frame.syncBytes("data")
            if index + 1 < frames.count { XCTAssertEqual(part.count, 8_192) }
            recovered.append(part)
        }
        XCTAssertEqual(recovered, reply.document)
        let rows = try recovered.syncObject.syncObjects("servers")
        XCTAssertEqual(rows.count, keys.count)
        for (index, row) in rows.enumerated() {
            let grant = try XCTUnwrap(row["grant"] as? SyncJSON)
            let payload = try grant.syncBytes("payload").syncObject
            XCTAssertEqual(try payload.syncString("account_id"), String(index))
            XCTAssertEqual(try payload.syncString("app_key"), keys[index])
        }
    }

    func testGrantReplyBudgetsUseSerializedBytes() throws {
        func reply(_ size: Int, relay: Bool) throws -> SyncGrantReply {
            let base = try SyncGrantReply([["name": "é"]], viaRelay: relay).document.count
            return try SyncGrantReply([["name": "é" + String(repeating: "x", count: size - base)]], viaRelay: relay)
        }
        let single = try reply(8_192, relay: true).frames()
        XCTAssertEqual(single.count, 1)
        XCTAssertNil(single[0]["id"])
        XCTAssertNotNil(single[0]["servers"])
        XCTAssertEqual(try reply(8_193, relay: true).frames().last?.syncBytes("data").count, 1)
        XCTAssertEqual(try reply(24_576, relay: false).document.syncEncoded.count, 32_768)
        XCTAssertThrowsError(try reply(24_577, relay: false))
        XCTAssertEqual(try reply(23 * 8_192, relay: true).frames().count, 23)
        XCTAssertThrowsError(try reply(23 * 8_192 + 1, relay: true))
    }

    @MainActor
    func testRejectedCallbackLeavesApprovalAvailableForDisconnectAndFreshRequest() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let person = try SyncSigningKey()
        let account: SyncJSON = ["account_id": "one", "role": "user", "added_at": time,
                                 "person_key": person.seed.syncEncoded,
                                 "person_public_key": person.commitment.syncEncoded]
        let server: SyncJSON = ["server_id": "s", "sign_in": "key", "accounts": [account],
                                "addresses": [["url": "https://example.org", "source": "reached", "seen_at": time]]]
        list["servers"] = [server]
        state.listBytes = try list.syncData
        let store = SyncStore(vault: state, persist: { _ in })
        let targets = try SyncGrantTarget.choices([server])
        func player() throws -> SyncGrantRequest {
            let payload: SyncJSON = ["name": "Example", "return": "example://player",
                                     "key": try Data.syncRandom().syncEncoded]
            return try SyncGrantRequest(SyncServices.defaults.page + "/allow#v1." + payload.syncData.syncEncoded,
                                        services: .defaults)
        }
        let request = try player()
        var opened = false
        do {
            try await store.grant(request, targets: targets) { url in
                opened = true
                XCTAssertTrue(url.fragment?.hasPrefix("grants=") == true)
                return false
            }
            XCTFail("The player declined the callback")
        } catch SyncFailure.unavailable {}
        XCTAssertTrue(opened)
        let app = try XCTUnwrap(store.connectedApps.first)
        XCTAssertEqual(app.id, request.keys[0].syncHash.prefix(16).syncEncoded)
        try await store.edit(revoking: true, offline: true) { list, _ in
            try app.disconnect(in: &list, now: SyncPlatform.now)
            return [:]
        }
        XCTAssertTrue(store.connectedApps.isEmpty)
        let current = try XCTUnwrap(store.vault)
        XCTAssertNotNil(try SyncDeviceWork(XCTUnwrap(store.accounts.first), list: current.list).grants[app.id])
        do {
            try await store.grant(request, targets: targets) { _ in XCTFail("Key reused"); return true }
            XCTFail("A revoked key requires replacement")
        } catch SyncFailure.changed {}
        try await store.grant(player(), targets: targets) { _ in true }
        XCTAssertEqual(store.connectedApps.count, 1)
        XCTAssertNotEqual(store.connectedApps.first?.id, app.id)
    }

    @MainActor
    func testUnansweredGrantDeliveryRepeatsOneSealedFrameAndOneApproval() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let person = try SyncSigningKey()
        let account: SyncJSON = ["account_id": "one", "role": "user", "added_at": time,
                                 "person_key": person.seed.syncEncoded,
                                 "person_public_key": person.commitment.syncEncoded]
        let server: SyncJSON = ["server_id": "s", "sign_in": "key", "accounts": [account],
                                "addresses": [["url": "https://example.org", "source": "reached", "seen_at": time]]]
        list["servers"] = [server]
        state.listBytes = try list.syncData
        var writes = 0
        let store = SyncStore(vault: state, persist: { _ in writes += 1 })
        let targets = try SyncGrantTarget.choices([server])
        func player() throws -> SyncGrantRequest {
            try SyncGrantRequest(frame: ["appName": "Example", "appKey": Data.syncRandom().syncEncoded])
        }
        let request = try player()
        let grants = try await store.grantList(request, targets: targets)
        let id = try Data.syncRandom(16)
        let key = try Data.syncRandom(32)
        let relay = try SyncRelay(scanned: SyncRelay.prefix + id.syncEncoded + "." + key.syncEncoded + ".")
        var attempts = [String]()
        try await relay.send("grants", XCTUnwrap(grants.frames().first)) { frame in
            attempts.append(frame)
            if attempts.count == 1 { throw URLError(.networkConnectionLost) }
            if attempts.count == 2 { throw URLError(.timedOut) }
        }
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(Set(attempts).count, 1)
        let codec = SyncFrame(key: key, salt: id, label: "s2r")
        let (sequence, delivered) = try codec.open(Data(syncEncoded: XCTUnwrap(attempts.first)))
        XCTAssertEqual(sequence, 1)
        XCTAssertTrue(try delivered.syncObjects("servers").first?.syncData == grants.servers.first?.syncData)
        XCTAssertEqual(writes, 1)

        // An expired conversation cannot authorize replay through a new channel.
        var ended = 0
        do {
            try await relay.send("done", [:]) { _ in
                ended += 1
                throw SyncFailure.server(410)
            }
            XCTFail("Expected a closed session")
        } catch SyncFailure.server(410) {}
        XCTAssertEqual(ended, 1)
        do {
            _ = try await store.grantList(request, targets: targets)
            XCTFail("A recorded key cannot receive a second grant")
        } catch SyncFailure.changed {}
        XCTAssertEqual(writes, 1)
        _ = try await store.grantList(player(), targets: targets)
        XCTAssertEqual(writes, 2)
    }

    func testDisconnectTargetsOnlyTheSelectedInstallationAndAccount() throws {
        var list = try SyncVault.fresh().list
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](),
            "accounts": [["account_id": "a", "added_at": time], ["account_id": "b", "added_at": time]]]
        list["servers"] = [server]
        let accounts = try SyncAccount.all([server])
        let app: SyncJSON = ["id": "one", "servers": ["s"], "account_id": "a", "added_at": time]
        list["apps"] = [app, ["id": "other", "servers": ["s"], "account_id": "a"]]
        let target = try SyncAccessEntry(app, accounts: accounts, app: true)
        // Another phone records the removal with its clock behind the signer.
        try target.disconnect(in: &list, now: "2026-12-13T09:59:30.000Z")
        let issued = try XCTUnwrap(SyncDeviceWork(accounts[0], list: list).grants["one"])
        let cutoff = try XCTUnwrap(SyncDeviceWork.formatter.date(from: time)).addingTimeInterval(360)
        XCTAssertFalse(SyncDeviceWork.confirmsAbsence(issued: issued, readStarted: cutoff.addingTimeInterval(-1)))
        XCTAssertTrue(SyncDeviceWork.confirmsAbsence(issued: issued, readStarted: cutoff))
        XCTAssertEqual(try list.syncObjects("apps").first?.syncString("id"), "other")
        XCTAssertEqual(try SyncDeviceWork(accounts[0], list: list).grants, ["one": time])
        XCTAssertTrue(try SyncDeviceWork(accounts[1], list: list).grants.isEmpty)
    }

    @MainActor
    func testTVRemovalStopsWhenConflictAddsBinding() async throws {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: .syncRandom(64),
            listKey: .syncRandom(), epoch: 1, version: 4)
        var list = try state.list
        let own = try remote.device(state.id)
        var tv: SyncJSON = ["id": "tv", "kind": "tv", "added_at": time]
        list["devices"] = [own, tv]
        try state.adopt(list, remote: remote)
        let target = try SyncAccessEntry(tv, accounts: [], app: false)
        let store = SyncStore(vault: state, persist: { _ in })
        tv["tv_bindings"] = [["server_id": "s", "account_id": "b", "join_id": time,
                              "binding": try Data.syncRandom(32).syncEncoded]]
        list["devices"] = [own, tv]
        list["version"] = try list.syncNumber("version") + 1
        let wrapped = try remote.deviceCopy(list.syncBytes("wrap_secret", 32))
        let changed: SyncJSON = try ["record_id": remote.record.syncEncoded, "key_epoch": 1, "version": 5,
                                     "device_wrapped": wrapped.syncString("wrapped"), "sealed_list": remote.seal(list)]
        var requests = [String]()
        store.recordRequest = { _, method, _, _ in
            requests.append(method)
            if method == "PUT" { throw SyncFailure.server(412) }
            return requests.count == 1 ? [:] : changed
        }
        do {
            try await store.removeTV(target)
            XCTFail("The new binding needs confirmation")
        } catch SyncFailure.changed {}
        XCTAssertEqual(requests, ["GET", "PUT", "GET"])
        XCTAssertEqual(store.vault?.remote?.version, 5)
        let retained = try XCTUnwrap(store.devices.first { $0["id"] as? String == "tv" })
        XCTAssertTrue(try retained.syncData == tv.syncData)
    }

    @MainActor
    private func rekeyFixture() throws -> (SyncVault, SyncAccessEntry, SyncAccount) {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: .syncRandom(64),
            listKey: .syncRandom(), epoch: 1, version: 4)
        let member: SyncJSON = ["account_id": "a", "added_at": time]
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](), "accounts": [member]]
        let account = try SyncAccount(server: server, account: member)
        let peer: SyncJSON = ["id": "peer", "kind": "phone", "added_at": time]
        var list = try state.list
        list["servers"] = [server]
        list["devices"] = try [remote.device(state.id), peer]
        try state.adopt(list, remote: remote)
        return try (state, SyncAccessEntry(peer, accounts: [account], app: false), account)
    }

    @MainActor
    func testAcceptedRekeyRetainsConcurrentKeyCheckAndOfflineTVBinding() async throws {
        for pairing in [false, true] {
            let (state, target, account) = try rekeyFixture()
            var saved: SyncVault?
            let store = SyncStore(vault: state, persist: { saved = $0 })
            let owner = try SyncLANOwner(tvID: "living-room", name: "TV", platform: "tv")
            let binding = try Data.syncRandom(32).syncEncoded
            store.recordRequest = { _, method, _, _ in
                XCTAssertEqual(method, "PUT")
                throw SyncFailure.server(503)
            }
            var acceptedKey = Data()
            try await store.performRekey(removing: target) { rotated, _ in
                acceptedKey = rotated.listKey
                var latest = try XCTUnwrap(store.vault)
                latest.requireKeyCheck(account.id, join: account.join)
                try store.save(latest)
                if pairing {
                    try await owner.record(in: store, account: account, binding: binding)
                }
                return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
            }
            let durable = try XCTUnwrap(saved)
            XCTAssertEqual(durable.keyChecks?[account.id], account.join)
            XCTAssertTrue(durable.remote?.listKey == acceptedKey)
            XCTAssertEqual(durable.remote?.epoch, 2)
            XCTAssertEqual(durable.remote?.version, 5)
            let list = try durable.list
            XCTAssertFalse(list.mergeRows("devices").contains { $0.mergeText("id") == target.id })
            XCTAssertTrue(list.mergeMap("removed").mergeRows("devices").contains { $0.mergeText("id") == target.id })
            guard pairing else {
                XCTAssertNil(durable.publication)
                continue
            }
            XCTAssertEqual(durable.publication, .ordinary)
            let restarted = SyncStore(vault: durable, persist: { _ in })
            var requests = [String]()
            restarted.recordRequest = { remote, method, headers, body in
                requests.append(method)
                if method == "GET" { return [:] }
                XCTAssertEqual(headers["If-Match"], "\"5\"")
                let sealed = try XCTUnwrap(body).syncBytes("sealed_list")
                let padded = try SyncCrypto.open(sealed, key: acceptedKey, aad: SyncCrypto.aad("list", remote.record, 2))
                let sent = try SyncMerge.decode(SyncListCodec.unpad(padded))
                let row = try XCTUnwrap(sent.mergeRows("devices").first { $0.mergeText("id") == owner.id })
                XCTAssertTrue(row.mergeRows("tv_bindings").first?.mergeText("binding") == binding)
                XCTAssertTrue(sent.mergeMap("removed").mergeRows("devices").contains { $0.mergeText("id") == target.id })
                return ["version": 6]
            }
            try await restarted.refresh()
            XCTAssertEqual(requests, ["GET", "PUT"])
            XCTAssertNil(restarted.vault?.publication)
            XCTAssertEqual(restarted.vault?.remote?.version, 6)
        }
    }

    @MainActor
    func testLateRekeyCannotReplaceAnotherRecord() async throws {
        let (state, target, _) = try rekeyFixture()
        let store = SyncStore(vault: state, persist: { _ in })
        let (replacement, _, _) = try rekeyFixture()
        do {
            try await store.performRekey(removing: target) { _, _ in
                try store.save(replacement)
                return ["version": 5, "key_epoch": 2, "skipped_openers": [SyncJSON]()]
            }
            XCTFail("A rekey receipt belongs to the original record")
        } catch SyncFailure.changed {}
        XCTAssertTrue(store.vault?.remote?.record == replacement.remote?.record)
        XCTAssertEqual(store.vault?.remote?.version, 4)
    }

    @MainActor
    func testRekeyRequiresConfirmedMembershipAndAccountScope() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let row: SyncJSON = ["id": "peer", "kind": "tablet", "name": "Replacement"]
        list["devices"] = try list.syncObjects("devices") + [row]
        try state.adopt(list, remote: nil)
        let store = SyncStore(vault: state, persist: { _ in })
        var previous = row
        previous["name"] = "Original"
        let account = try SyncAccount(server: ["server_id": "s", "addresses": [SyncJSON]()],
                                      account: ["account_id": "a", "added_at": time])
        for target in try [SyncAccessEntry(previous, accounts: [], app: false),
                           SyncAccessEntry(row, accounts: [account], app: false)] {
            do {
                try await store.rekey(removing: target)
                XCTFail("Changed membership or scope needs confirmation")
            } catch SyncFailure.changed {}
            XCTAssertEqual(store.vault?.listBytes, state.listBytes)
        }
        try await store.rekey(removing: SyncAccessEntry(row, accounts: [], app: false))
        XCTAssertFalse(store.devices.contains { $0["id"] as? String == "peer" })
    }

    func testTVRemovalKeepsCurrentAndPastInboxesAndMatchesOnlyTheBoundSession() throws {
        var list = try SyncVault.fresh().list
        let binding = Data(repeating: 11, count: 32).syncEncoded
        let current = Data(repeating: 22, count: 32).syncEncoded
        let past = Data(repeating: 33, count: 32).syncEncoded
        let ref = ["server_id": "s", "account_id": "a", "join_id": time, "binding": binding]
        let tv: SyncJSON = ["id": "paired", "kind": "tv", "tv_device_ids": ["reported-id"], "added_at": time,
                            "servers": ["s"], "tv_bindings": [ref], "inbox": ["reader_token_hash": current],
                            "past_reader_token_hashes": [past]]
        list["devices"] = [tv]
        try SyncDeviceRemoval.apply(to: &list, own: "own", removing: "paired", openers: [], now: time, cleanTV: true)
        let removed = try XCTUnwrap(list["removed"] as? SyncJSON)
        let record = try XCTUnwrap(removed.syncObjects("devices").first)
        let work = try SyncTVRemoval(record, current: ["s"])
        XCTAssertEqual(Set(work.hashes), [current, past])
        XCTAssertEqual(work.servers["s"], ["s/reported-id", "s/binding/" + binding])
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON]()]
        let account = try SyncAccount(server: server, account: ["account_id": "a", "added_at": time])
        let other = try SyncAccount(server: server, account: ["account_id": "b", "added_at": time])
        XCTAssertTrue(try work.fingerprints(other).isEmpty)
        let owned = UUID().uuidString
        let sessions: [SyncJSON] = [["id": owned, "binding": binding],
                                    ["id": UUID().uuidString, "device_id": "reported-id"],
                                    ["id": UUID().uuidString, "device_id": "reported-id", "binding": past]]
        XCTAssertEqual(try SyncTVRemoval.matchingIDs(sessions, bindings: work.fingerprints(account)), [owned])
        var unsafe = tv
        unsafe["wrap_key"] = "present"
        list["devices"] = [unsafe]
        XCTAssertThrowsError(try SyncDeviceRemoval.apply(to: &list, own: "own", removing: "paired",
                                                         openers: [], now: time, cleanTV: true))
    }

    @MainActor
    func testPageRenameRejectsCaseCollisionsBeforeSavingAndAllowsRepair() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let items: [SyncJSON] = [
            ["sync_id": "first", "name": "Alice", "added_at": time],
            ["sync_id": "second", "name": "alice", "added_at": time],
            ["sync_id": "third", "name": " Bob ", "added_at": time]
        ]
        list["profiles"] = ["version": 7, "items": items] as SyncJSON
        try state.adopt(list, remote: nil)
        var writes = 0
        let store = SyncStore(vault: state, persist: { _ in writes += 1 })
        func rename(_ id: String, _ name: String) -> SyncJSON {
            ["kind": "renameProfile", "syncId": id, "name": name]
        }

        for request in [rename("third", " ALICE "), rename("second", "BOB")] {
            XCTAssertThrowsError(try store.describePageChange(request))
            do {
                try await store.applyPageChange(request)
                XCTFail("A conflicting name must be rejected before saving")
            } catch SyncFailure.malformed {}
        }
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(store.vault?.listBytes, state.listBytes)

        // Repair one preexisting collision, then change only that profile's casing.
        try await store.applyPageChange(rename("second", "Sam"))
        try await store.applyPageChange(rename("second", " SAM "))
        let limit = String(repeating: "🐱", count: 64)
        try await store.applyPageChange(rename("third", " " + limit + " "))
        let profiles = try XCTUnwrap(store.vault?.list["profiles"] as? SyncJSON)
        XCTAssertEqual(try profiles.syncObjects("items").map(\.profileName), ["Alice", "SAM", limit])
        XCTAssertEqual(try profiles.syncNumber("version"), 10)
    }

    @MainActor
    func testPageChangesUseLocalNamesAndLimitProfileFields() async throws {
        var state = try SyncVault.fresh()
        var list = try state.list
        let server: SyncJSON = ["server_id": "s", "name": "Local server", "addresses": [SyncJSON](),
                                "accounts": [["account_id": "a", "name": "Local name", "added_at": time]]]
        list["servers"] = [server]
        let profile: SyncJSON = ["sync_id": "shared", "name": "Original", "added_at": time, "is_child": true]
        let other: SyncJSON = ["sync_id": "other", "name": "Taken", "added_at": time]
        list["profiles"] = ["version": 7, "items": [profile, other]] as SyncJSON
        list["devices"] = [["id": state.id, "name": "Current", "kind": "phone"]]
        try state.adopt(list, remote: nil)
        let store = SyncStore(vault: state, persist: { _ in })
        let (_, text) = try store.describePageChange(["kind": "removeAccount", "serverId": "s",
                                                      "accountId": "a", "name": "Browser name"])
        XCTAssertTrue(text.contains("Local server") && text.contains("Local name"))
        XCTAssertFalse(text.contains("Browser name"))
        let denied: [SyncJSON] = [
            ["kind": "removeDevice", "deviceId": state.id],
            ["kind": "removeAccount", "serverId": "s", "accountId": "missing"],
            ["kind": "setProfilePicture", "syncId": "shared", "picture": "sha256:abc"],
            ["kind": "setProfilePicture", "syncId": "shared", "picture": "preset:avatar-1"],
            ["kind": "setProfilePicture", "syncId": "shared", "picture": "preset:farm-unknown"],
            ["kind": "renameProfile", "syncId": "shared", "name": "Taken"],
            ["kind": "renameProfile", "syncId": "shared", "name": String(repeating: "A", count: 65)],
            ["kind": "setProfilePIN", "syncId": "shared"]
        ]
        for change in denied { XCTAssertThrowsError(try store.describePageChange(change)) }
        for preset in ProfileAvatarCatalog.legacyCategories.flatMap(\.presets) {
            let change = ["kind": "setProfilePicture", "syncId": "shared", "picture": preset.ref]
            XCTAssertNoThrow(try store.describePageChange(change))
        }
        XCTAssertTrue(store.vault?.listBytes == state.listBytes)
        try await store.applyPageChange(["kind": "renameProfile", "syncId": "shared", "name": "New",
                                         "is_child": false])
        try await store.applyPageChange(["kind": "setProfilePicture", "syncId": "shared", "picture": "preset:farm-cat"])
        let profiles = try XCTUnwrap(store.vault?.list["profiles"] as? SyncJSON)
        let first = try XCTUnwrap(profiles.syncObjects("items").first)
        XCTAssertEqual(try profiles.syncNumber("version"), 9)
        XCTAssertEqual(first.profileName, "New")
        XCTAssertEqual(first["is_child"] as? Bool, true)
        XCTAssertEqual(first["picture"] as? String, "preset:farm-cat")
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testDisposableDevelopmentRelayWithAndWithoutStore() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SILO_SYNC_DEV_E2E"] == "1")
        for hosted in [false, true] {
            let sender = try SyncStore(vault: .fresh(), persist: { _ in })
            let receiver = try SyncStore(vault: .fresh(), persist: { _ in })
            let base = "https://syncstore.dev.siloserver.org"
            if hosted { try await sender.enable(at: base) }
            do {
                try await sender.edit { list, _ in list["synthetic"] = "transfer"; return [:] }
                let relay = try SyncRelay()
                let code = try await relay.start(directly: false)
                let accepting = Task { try await receiver.receiveDevice(on: relay, base: base) {} }
                defer { accepting.cancel() }
                let offer = try await SyncDeviceOffer.connect(code)
                try await offer.send(from: sender)
                let failures = try await accepting.value
                XCTAssertTrue(failures.isEmpty)
                XCTAssertEqual(try receiver.vault?.list.syncString("synthetic"), "transfer")
                if hosted {
                    let id = try XCTUnwrap(receiver.vault?.id)
                    let row = try XCTUnwrap(sender.devices.first { $0["id"] as? String == id })
                    try await sender.rekey(removing: SyncAccessEntry(row, accounts: sender.accounts, app: false))
                    do {
                        try await receiver.refresh(force: true)
                        XCTFail("Removed device still had access")
                    } catch SyncFailure.server(404) {}
                    try await sender.refresh(force: true)
                }
            } catch {
                if hosted { try await sender.delete() }
                throw error
            }
            if hosted { try await sender.delete() }
        }
    }
    #endif
}
#endif

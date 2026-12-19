import Observation
import XCTest
@testable import Silo

@MainActor
private final class TVTranscriptChannel: PairingChannel {
    var sent = [PairingMessage]()
    func send(_ message: PairingMessage) async throws { sent.append(message) }
    func queue(_ message: PairingMessage) async { sent.append(message) }
    func close() async {}
    func closeGracefully(goodbye: PairingMessage) async { sent.append(goodbye) }
}

final class SyncTVReliabilityTests: XCTestCase {
    private let issued = "2026-11-24T03:50:00.123Z"
    private let expiry = "2026-11-25T03:50:00.123Z"

    private func slot(_ id: String = "pair") throws -> SyncTVSlot {
        var slot = SyncTVSlot(id: id, store: "https://inbox.example", inbox: try .syncRandom(),
                              key: try .syncRandom(), token: try .syncRandom(), sessions: [], secrets: [:])
        try slot.refill()
        return slot
    }

    private func offer(_ fingerprint: String, account: String) -> SyncJSON {
        ["type": "addServer", "serverId": "deployment", "accountId": account, "joinId": issued, "issuedAt": issued,
         "expiresAt": expiry, "fingerprint": fingerprint, "serverName": "Home", "deviceCode": "synthetic",
         "endpoints": [["url": "https://second.example", "kind": "public"]]]
    }

    @MainActor
    func testSharedDiscoveryTranscript() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "pairing-found", withExtension: "json"))
        let frames = try JSONDecoder().decode([PairingMessage].self, from: Data(contentsOf: url))
        let output = TVTranscriptChannel()
        let peer = SyncLANFound(output)
        let sender = SyncLANFound(output)
        for (index, message) in frames.enumerated() {
            let fromPhone = [1, 2, 5, 7].contains(index)
            let reader = fromPhone ? peer : sender
            let writer = fromPhone ? sender : peer
            let payload: PairingMessage
            if case let .found(header, body) = message {
                payload = body
                if let account = header.accountId, let join = header.joinId {
                    writer.scope(account: account, join: join, storeURL: header.storeURL)
                }
                if let binding = header.binding { writer.bind(binding) }
            } else { payload = message }
            try await writer.send(payload)
            XCTAssertEqual(output.sent.last, message)
            XCTAssertEqual(try reader.accept(message), payload)
            if index > 0 { XCTAssertNil(try reader.accept(message)) }
        }
        XCTAssertEqual(output.sent.count, 9)
    }

    @MainActor
    func testRelayIgnoresUnauthenticatedAndStaleFramesButRejectsSequenceGap() async throws {
        // silo-sync vectors/v2/pairing-frames.json, “a sender drops a frame with seq 0”.
        let key = "PpIAOMGEmbNuds62KWVKjAWmq3X46-Ps95gIyYP4Oxw"
        let id = "OheCrSGXshurMXhW9ZLo9Q"
        let stale = "AAAAAAAAAACbAih522DW1JMUw_pRmUTZ7v8m-2WOjlvIzIupIBNZSO8gkLgp2lEZVJY6OJ0l9xBig1CA155O4v3cjX0liNzK59EQerRfLyoRRLK89G2tVGECtXmHXWqQsqn29y-FJYS8JYiTDGzguC6_CKLXJAkgzALzp-0PwnvHWy2FqkE9Pg"
        let codec = try SyncFrame(key: Data(syncEncoded: key), salt: Data(syncEncoded: id), label: "r2s")
        let body: SyncJSON = ["type": "hello", "v": 2, "ack": 0]
        let frames = try [stale, Data(count: 9).syncEncoded, codec.seal(body, number: 1).syncEncoded,
                          codec.seal(body, number: 3).syncEncoded]
        let relay = try SyncRelay(scanned: SyncRelay.prefix + id + "." + key + ".") { _, headers in
            guard headers["Pair-After"] == "0" else { throw SyncFailure.pairExpired }
            return ["frames": frames.enumerated().map { ["position": $0.offset + 1, "frame": $0.element] as SyncJSON }]
        }
        _ = try await relay.next("hello")
        XCTAssertEqual(relay.received, 1)
        do {
            _ = try await relay.next()
            XCTFail("The relay skipped the second frame")
        } catch SyncFailure.malformed {}
        XCTAssertEqual(relay.received, 1)
    }

    func testAmbiguousOffersRetireWithoutHidingTheNextInvitation() throws {
        var reader = try slot()
        let keys = Array(reader.secrets.keys)
        let frame = SyncFrame(key: reader.key, salt: reader.inbox, label: "entry", inbox: true)
        let routes = [["https://first.example", "https://second.example"],
                      ["http://first.example", "https://second.example"], ["http://first.example"], ["https://second.example"]]
        let entries: [SyncJSON] = try routes.enumerated().map { index, urls in
            var message = offer(keys[index], account: "a")
            message["endpoints"] = urls.map { ["url": $0, "kind": "public"] }
            return ["position": index + 1, "entry": try frame.seal(message, number: index + 1).syncEncoded]
        }
        try reader.consume(entries, now: SyncTVSlot.parseTime(issued))
        XCTAssertEqual(reader.declined, Array(keys.prefix(3)))
        XCTAssertEqual(reader.through, 3)
        XCTAssertEqual(reader.offers.map(\.id), [keys[3]])
        XCTAssertTrue(try XCTUnwrap(reader.offers.first).isSingleHTTPSRoute)
    }

    func testOfferRefreshProtectsSameBatchAndRejectsDamagedFrames() throws {
        var reader = try slot()
        let hashes = Array(reader.secrets.keys)
        let frame = SyncFrame(key: reader.key, salt: reader.inbox, label: "entry", inbox: true)
        let refresh: SyncJSON = ["type": "refreshFingerprints", "issuedAt": issued, "expiresAt": expiry,
                                 "fingerprints": Array(hashes.prefix(3))]
        let notice: SyncJSON = ["type": "removeServer", "serverId": "deployment", "accountId": "b",
                                "joinId": issued, "issuedAt": issued]
        let rows = [refresh, offer(hashes[0], account: "a"), offer(hashes[1], account: "b"), notice]
        var entries: [SyncJSON] = [["position": 1, "entry": Data(repeating: 255, count: 2040).syncEncoded]]
        for (index, row) in rows.enumerated() {
            entries.append(["position": index + 2, "entry": try frame.seal(row, number: index + 1).syncEncoded])
        }
        try reader.consume(entries, now: SyncTVSlot.parseTime(issued))
        XCTAssertEqual(reader.highest, 4)
        XCTAssertEqual(reader.after, 5)
        XCTAssertEqual(reader.offers.map(\.id), [hashes[0]])
        XCTAssertEqual(reader.offers.first?.endpoint, "https://second.example")
        XCTAssertEqual(reader.offers.first?.label, "Home · a")
        XCTAssertNotNil(reader.secrets[hashes[0]])
        XCTAssertNil(reader.secrets[hashes[1]])
        XCTAssertNil(reader.secrets[hashes[2]])
        XCTAssertTrue(reader.hasPendingWork)
    }

    func testIndependentDeclineAndReplacementRetireOneSecret() throws {
        var reader = try slot()
        let now = try SyncTVSlot.parseTime(issued)
        let hashes = Array(reader.secrets.keys)
        for (index, user) in ["a", "b", "b"].enumerated() {
            reader.after = index + 1
            try reader.process(offer(hashes[index], account: user), now: now)
        }
        XCTAssertEqual(reader.offers.map(\.id), [hashes[0], hashes[2]])
        XCTAssertEqual(reader.through, 0)
        reader.retire(try XCTUnwrap(reader.offers.last), declinedByViewer: true)
        try reader.refill()
        let saved = try JSONDecoder().decode(SyncTVSlot.self, from: JSONEncoder().encode(reader))
        XCTAssertEqual(saved.through, 0)
        XCTAssertEqual(saved.declined, [hashes[1], hashes[2]])
        XCTAssertEqual(saved.secrets.count, 16)
        XCTAssertNil(saved.secrets[hashes[1]])
        XCTAssertNil(saved.secrets[hashes[2]])
        XCTAssertEqual(saved.offers.map(\.id), [hashes[0]])
        XCTAssertLessThanOrEqual(try saved.noteBody.syncData.count, 1983)
    }

    func testRefreshAtRetirementLimitPreservesDelayedInvitation() throws {
        var reader = try slot()
        let now = try SyncTVSlot.parseTime(issued)
        let delayed = try Data.syncRandom()
        let fingerprint = delayed.syncHash.syncEncoded
        reader.retired = [fingerprint: .init(secret: delayed, until: now.addingTimeInterval(60))]
        for _ in 1..<64 {
            let secret = try Data.syncRandom()
            reader.retired?[secret.syncHash.syncEncoded] = .init(secret: secret, until: now.addingTimeInterval(120))
        }
        let active = try XCTUnwrap(reader.secrets.keys.first)
        let refresh: SyncJSON = ["type": "refreshFingerprints", "issuedAt": issued, "expiresAt": expiry,
                                 "fingerprints": [active]]
        let frame = SyncFrame(key: reader.key, salt: reader.inbox, label: "entry", inbox: true)
        try reader.consume([["position": 1, "entry": frame.seal(refresh, number: 1).syncEncoded]], now: now)
        XCTAssertNotNil(reader.secrets[active])
        XCTAssertEqual(reader.retired?.count, 64)
        let invite = offer(fingerprint, account: "a")
        try reader.consume([["position": 2, "entry": frame.seal(invite, number: 2).syncEncoded]], now: now)
        XCTAssertEqual(reader.offers.map(\.id), [fingerprint])
        XCTAssertEqual(reader.retired?[fingerprint]?.secret, delayed)
    }

    func testReaderClosureRetainsLogoutAcrossRestart() throws {
        var retired = try slot("a")
        let other = try slot("b")
        let epoch = UUID()
        retired.logouts = [.init(origin: "https://server.example", token: "synthetic", epoch: epoch)]
        retired.closeReader()
        let saved = try JSONDecoder().decode([SyncTVSlot].self, from: JSONEncoder().encode([retired, other]))
        XCTAssertTrue(saved[0].hasPendingWork)
        XCTAssertEqual(saved[0].logouts?.first?.epoch, epoch)
        XCTAssertTrue(saved[0].key.isEmpty && saved[0].token.isEmpty && saved[0].secrets.isEmpty)
        XCTAssertEqual(saved[1].secrets, other.secrets)
        XCTAssertEqual(saved[1].token, other.token)
    }

    @MainActor
    func testRenewalRejectsLegacyDiscoveryAndAnUnrelatedQRMemberBeforeConsent() async {
        let owner = TVAccountOwnership(pairing: "old", server: "deployment", account: "a", join: issued)
        let push = PairingMessage.pushServer(serverURL: "https://server.example", serverName: "Home",
                                             serverIdentity: owner.server)
        for sealed in [false, true] {
            let receiver = ReceiverPairingCoordinator()
            receiver.requiredServer = owner.server
            receiver.renewal = TVPairingRenewal(serverId: "server", localAccountId: "local", owner: owner)
            let channel = TVTranscriptChannel()
            let input = AsyncThrowingStream<PairingMessage, Error>.makeStream()
            let wrong = SyncLANHeader(seq: 2, ack: 1, accountId: "other", joinId: issued)
            input.continuation.yield(sealed ? .found(wrong, push) : push)
            input.continuation.finish()
            await receiver.run(session: channel, stream: input.stream, sealed: sealed)
            let cancel = PairingMessage.cancel(reason: "protocol_error")
            XCTAssertEqual(channel.sent.last, sealed ? .found(.init(seq: 2, ack: 2), cancel) : cancel)
            XCTAssertTrue(receiver.committedAccounts.isEmpty)
        }
    }

    func testExpiredPairedLoginRequiresFreshBindingAndManualSignInIsIndependent() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let keychain = SharedKeychain(service: suite, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: SharedDefaults(suite: defaults, standard: defaults))
        defer { _ = try? accounts.removeServer("server") }
        let owner = TVAccountOwnership(pairing: "pair", server: "deployment", account: "a", join: issued)
        func save(_ association: TVAccountOwnership?) throws -> Account {
            try TVAccountOwnership.$installing.withValue(association) {
                try accounts.saveSignIn(serverId: "server", origin: "https://server.example", serverUserId: "a",
                                        username: "Sam", accessToken: "synthetic", refreshToken: nil,
                                        replacingOtherAccounts: false).account
            }
        }
        let first = try save(owner)
        try accounts.markNeedsSignIn(expected: first.credentials, onServer: "server")
        let expired = try XCTUnwrap(accounts.account(first.localAccountId, onServer: "server"))
        XCTAssertEqual(expired.tvOwner, owner)
        let request = AccountSignInRequest.renewal(SavedAccountSummary(expired))
        let renewal = try XCTUnwrap(request.pairedRenewal)
        XCTAssertTrue(renewal.accepts(server: "deployment", header: .init(seq: 2, ack: 1, accountId: "a", joinId: issued)))
        XCTAssertFalse(renewal.accepts(server: "deployment", header: nil))
        XCTAssertFalse(renewal.accepts(server: "other", header: .init(seq: 2, ack: 1, accountId: "a", joinId: issued)))
        XCTAssertFalse(renewal.accepts(server: "deployment", header: .init(seq: 2, ack: 1, accountId: "b", joinId: issued)))
        XCTAssertFalse(renewal.accepts(server: "deployment", header: .init(seq: 2, ack: 1, accountId: "a", joinId: expiry)))
        let fresh = TVAccountOwnership(pairing: "fresh", server: "deployment", account: "a", join: issued)
        let renewed = try TVPairingRenewal.$replacing.withValue(renewal) {
            XCTAssertThrowsError(try save(nil))
            XCTAssertThrowsError(try save(owner))
            return try save(fresh)
        }
        XCTAssertEqual(renewed.tvOwner, fresh)
        XCTAssertNotEqual(renewed.epoch, first.epoch)
        let manual = try save(nil)
        XCTAssertNil(manual.tvOwner)
        XCTAssertNil(AccountSignInRequest.renewal(SavedAccountSummary(manual)).pairedRenewal)
        XCTAssertThrowsError(try TVPairingRenewal.$replacing.withValue(renewal) { try save(fresh) })
        XCTAssertEqual(try accounts.account(first.localAccountId, onServer: "server")?.epoch, manual.epoch)
    }

    #if !os(tvOS)
    @MainActor func testPersonalRetryTracksOnlyActionableJobsForCurrentRecord() async throws {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://store.example", record: .syncRandom(16), token: .syncRandom(),
                                          wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 1)
        state.remote = remote
        let store = SyncStore(vault: state, persist: { _ in })
        XCTAssertTrue(store.shouldReadOnOpen)
        store.recordRequest = { _, _, _, _ in [:] }
        try await store.refresh(settle: false)
        XCTAssertFalse(store.shouldReadOnOpen)
        XCTAssertFalse(store.hasRetryableSyncWork)
        let draft: SyncJSON = ["store": remote.store, "record": remote.record.syncEncoded]
        state.tvPendingReaders = ["reader": try draft.syncData]
        try store.save(state)
        XCTAssertTrue(store.hasRetryableSyncWork)
        state.tvPendingReaders = nil
        state.tvReservations = ["approval": try draft.syncData]
        try store.save(state)
        XCTAssertTrue(store.hasRetryableSyncWork)
        let stale: SyncJSON = ["store": remote.store, "record": "other"]
        state.tvReservations = ["approval": try stale.syncData]
        try store.save(state)
        XCTAssertFalse(store.hasRetryableSyncWork)
        let body = try offer("synthetic", account: "a").syncData
        state.tvOffers = ["offer": SyncTVOffer(tv: "tv", inboxID: "mail", server: "deployment", account: "a",
            address: "https://second.example", approval: "approval", expiry: Date().addingTimeInterval(600), body: body)]
        try store.save(state)
        XCTAssertTrue(store.hasRetryableSyncWork)
        state.tvOffers?["offer"]?.delivered = true
        try store.save(state)
        XCTAssertFalse(store.hasRetryableSyncWork)
    }

    @MainActor func testStoredAndSealedRouteMismatchWithdrawsBeforeDiscardingTheJob() async throws {
        let reader = try slot("tv")
        let codec = SyncFrame(key: reader.key, salt: reader.inbox, label: "entry", inbox: true)
        let approval = UUID().uuidString
        let valid = offer(try XCTUnwrap(reader.secrets.keys.first), account: "a")
        var stale = valid
        stale["endpoints"] = [["url": "https://other.example", "kind": "public"]]
        let original = try codec.seal(valid, number: 7)
        XCTAssertEqual(try SyncTVOffer.replayNumber(original, codec: codec, message: valid), 7)
        let old = try codec.seal(stale, number: 8)
        var state = try SyncVault.fresh()
        state.remote = try SyncVault.Remote(store: "https://store.example", record: .syncRandom(16), token: .syncRandom(),
                                            wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 1)
        var list = try state.list
        let server: SyncJSON = ["server_id": "deployment", "addresses": [["url": "https://second.example"]],
                                "accounts": [["account_id": "a", "added_at": issued]]]
        let inbox: SyncJSON = ["id": reader.inbox.syncEncoded, "key": reader.key.syncEncoded, "last_entry": 1]
        list["servers"] = [server]
        list["devices"] = [["kind": "tv", "id": reader.id, "inbox": inbox] as SyncJSON]
        state.listBytes = try list.syncData
        for delivered in [false, true] {
            let body = try (delivered ? stale : valid).syncData
            let job = SyncTVOffer(tv: reader.id, inboxID: reader.inbox.syncEncoded, server: "deployment", account: "a",
                                  address: "https://second.example", approval: approval, expiry: Date().addingTimeInterval(600),
                                  body: body, delivered: delivered)
            state.tvOffers = [approval: job]
            state.tvSealedEntries = delivered ? nil : [approval: old]
            let store = SyncStore(vault: state, persist: { _ in })
            XCTAssertTrue(store.hasRetryableSyncWork)
            do {
                try await store.deliverOffer(approval, offer: job) { _, _ in throw SyncFailure.unavailable }
                XCTFail("Failed withdrawal discarded the pending approval")
            } catch SyncFailure.unavailable {}
            XCTAssertEqual(store.vault?.tvOffers?[approval], job)
            XCTAssertEqual(store.vault?.tvSealedEntries?[approval], state.tvSealedEntries?[approval])
            var revoked = false
            try await store.deliverOffer(approval, offer: job) { account, id in
                XCTAssertEqual(account.account, "a")
                XCTAssertEqual(id, approval)
                revoked = true
            }
            XCTAssertTrue(revoked)
            XCTAssertNil(store.vault?.tvOffers?[approval])
            XCTAssertNil(store.vault?.tvSealedEntries?[approval])
        }
    }

    @MainActor func testOfferUsesAuthenticatedDestinationAndDeclineMatchesOneOffer() throws {
        let hashes = Array(try slot().secrets.keys)
        var entry = offer(hashes[0], account: "a")
        let routes = [["url": "https://first.example", "kind": "public"],
                      ["url": "https://second.example/silo", "kind": "local"]]
        let account = try SyncAccount(server: ["server_id": "deployment", "addresses": routes], account: ["account_id": "a"])
        let authenticated = try SyncTransport("https://second.example/silo")
        let endpoint = try SyncTVOffer.endpoint(for: authenticated, account: account)
        XCTAssertEqual(endpoint, routes[1])
        let legacy = try SyncTransport(serverAddress: "http://media.example", reached: true)
        XCTAssertThrowsError(try SyncTVOffer.endpoint(for: legacy, account: account))
        let upgrade = try SyncTransport(serverAddress: legacy.base, pin: .syncRandom(), reached: true, upgrade: true)
        XCTAssertEqual(try SyncTVOffer.endpoint(for: upgrade, account: account)["url"], "https://media.example:80")
        entry["endpoints"] = routes
        XCTAssertThrowsError(try SyncStore.fitTVOffer(entry))
        entry["endpoints"] = [endpoint]
        let data = try SyncStore.fitTVOffer(entry)
        XCTAssertEqual(try SyncTVSlot.offerRoute(data.syncObject), authenticated.destination)
        entry["serverName"] = String(repeating: "x", count: 2_000)
        XCTAssertThrowsError(try SyncStore.fitTVOffer(entry))
        let job = SyncTVOffer(tv: "tv", inboxID: "mail", server: "deployment", account: "a", address: authenticated.destination,
                              approval: "approval", expiry: Date(), body: data, delivered: true, position: 2)
        XCTAssertTrue(job.matchesApproval)
        let status: SyncJSON = ["waiting": 2, "acknowledged_through": 1]
        XCTAssertFalse(job.handled(status: status, declines: [hashes[1]], fingerprint: hashes[0]))
        XCTAssertTrue(job.handled(status: status, declines: [hashes[0]], fingerprint: hashes[0]))
        XCTAssertTrue(job.handled(status: ["waiting": 1, "acknowledged_through": 2], declines: [], fingerprint: hashes[0]))
    }
    #endif
}

#if os(iOS) || os(tvOS)
extension SyncTVReliabilityTests {
    private func readerWithOffer(expiringIn seconds: TimeInterval, id: String = "pair") throws -> SyncTVSlot {
        var reader = try slot(id)
        let fingerprint = try XCTUnwrap(reader.secrets.keys.first)
        let scope = try SyncTVSlot.Scope(offer(fingerprint, account: "a"))
        reader.after = 1
        reader.offers = [.init(scope: scope, position: 1, name: "Home", endpoint: "https://media.example",
                               code: "synthetic", fingerprint: fingerprint, expiry: Date().addingTimeInterval(seconds),
                               validatedSingleRoute: true)]
        return reader
    }

    @MainActor func testAcceptAndDeclineWaitForForegroundRead() async throws {
        try await decideDuringRefresh(accept: true)
        try await decideDuringRefresh(accept: false)
    }

    @MainActor func testQueuedDecisionRespectsWithdrawalAndFailedRevalidation() async throws {
        try await decideDuringRefresh(accept: true, withdrawn: true)
        try await decideDuringRefresh(accept: false, failRecheck: true)
    }

    @MainActor private func decideDuringRefresh(accept: Bool, withdrawn: Bool = false, failRecheck: Bool = false) async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        defer { _ = keychain.delete("silo.sync.tv.inboxes") }
        let reader = try readerWithOffer(expiringIn: 600)
        let offer = try XCTUnwrap(reader.offers.first)
        let storage = SyncTVReaderStorage(keychain: keychain)
        try storage.replace([], with: [reader])
        let frame = SyncFrame(key: reader.key, salt: reader.inbox, label: "entry", inbox: true)
        let removal: SyncJSON = ["type": "removeServer", "serverId": offer.scope.server, "accountId": offer.scope.account,
                                 "joinId": offer.scope.join, "issuedAt": issued]
        let entry: SyncJSON = ["position": 2, "entry": try frame.seal(removal, number: 1).syncEncoded]
        let held = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var reads = 0
        var polls = 0
        let epoch = UUID()
        let inboxes = SyncTVInboxes(keychain: keychain, persist: { _ in
            .init(serverId: "media", localAccountId: "a", epoch: epoch)
        }, request: { _, method, path, _, _ in
            if path == ServerIdentity.identityPath { return ["server_id": "deployment"] }
            if path == "/api/v2/auth/device/poll" {
                polls += 1
                let tokens: SyncJSON = ["user": ["id": "a", "username": "Sam"],
                                        "access_token": "synthetic", "refresh_token": "synthetic"]
                return ["status": "approved", "tokens": tokens]
            }
            if method == "GET" {
                reads += 1
                if reads == 1 {
                    await withCheckedContinuation { _ = held.continuation.yield($0) }
                    if withdrawn { return ["entries": [entry]] }
                } else if failRecheck { throw SyncFailure.unavailable }
            }
            return ["entries": [SyncJSON]()]
        })
        let refresh = Task {
            await inboxes.refresh()
            held.continuation.finish()
        }
        var iterator = held.stream.makeAsyncIterator()
        let pending = await iterator.next()
        let release = try XCTUnwrap(pending)
        // This main actor task only runs once decide suspends behind the read.
        Task { @MainActor in
            XCTAssertTrue(inboxes.deciding(reader.id, offer: offer))
            release.resume()
        }
        await inboxes.decide(reader.id, offer: offer, accept: accept)
        await refresh.value
        XCTAssertFalse(inboxes.working)
        XCTAssertFalse(inboxes.deciding(reader.id, offer: offer))
        XCTAssertEqual(inboxes.failed, failRecheck)
        XCTAssertEqual(reads, withdrawn ? 1 : 2)
        let saved = try XCTUnwrap(storage.read().first)
        XCTAssertEqual(saved.offers, failRecheck ? [offer] : [])
        XCTAssertEqual(saved.removed, withdrawn ? [offer.scope] : [])
        XCTAssertEqual(saved.declined ?? [], accept || failRecheck ? [] : [offer.id])
        XCTAssertEqual(polls, accept && !withdrawn ? 1 : 0)
        XCTAssertEqual(saved.sessions.map(\.epoch), accept && !withdrawn ? [epoch] : [])
    }

    @MainActor func testSavedLegacyRoutesRetireAndOnlyCurrentOfferPollsItsOwnRoute() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        var reader = try readerWithOffer(expiringIn: 600)
        let current = try XCTUnwrap(reader.offers.first)
        let others = Array(reader.secrets.keys.filter { $0 != current.id }.prefix(2))
        for (index, key) in others.enumerated() {
            reader.offers.append(.init(scope: current.scope, position: index + 2, name: "Old", endpoint: "https://old.example",
                                       code: "legacy", fingerprint: key, expiry: current.expiry,
                                       alternatives: index == 0 ? [] : ["https://other.example"]))
        }
        reader.after = 3
        let initial = try JSONEncoder().encode([reader]).syncEncoded
        XCTAssertTrue(keychain.set(initial, for: storage))
        var polls = [String]()
        let epoch = UUID()
        let inboxes = SyncTVInboxes(keychain: keychain, persist: { pairing in
            XCTAssertEqual(pairing.url, current.endpoint)
            return .init(serverId: "media", localAccountId: "a", epoch: epoch)
        }, request: { transport, _, path, _, body in
            if path == ServerIdentity.identityPath { return ["server_id": "deployment"] }
            if path == "/api/v2/auth/device/poll" {
                polls.append(transport.destination)
                XCTAssertEqual(body?["device_code"] as? String, current.code)
                let tokens: SyncJSON = ["user": ["id": "a", "username": "Sam"],
                                        "access_token": "synthetic", "refresh_token": "synthetic"]
                return ["status": "approved", "tokens": tokens]
            }
            return ["entries": [SyncJSON]()]
        })
        await inboxes.refresh()
        XCTAssertEqual(inboxes.slots.first?.offers, [current])
        XCTAssertEqual(inboxes.slots.first?.declined, others)
        await inboxes.decide(reader.id, offer: reader.offers[1], accept: true)
        XCTAssertTrue(polls.isEmpty)
        await inboxes.decide(reader.id, offer: current, accept: true)
        XCTAssertEqual(polls, [current.endpoint])
        XCTAssertEqual(inboxes.slots.first?.sessions.first?.epoch, epoch)
        XCTAssertFalse(inboxes.hasPendingWork)
    }

    func testQueuedRemovalCannotClearReplacementLoginOnActiveOrInactiveServer() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let shared = SharedDefaults(suite: defaults, standard: defaults)
        let keychain = SharedKeychain(service: suite, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: shared)
        defer { _ = try? accounts.removeServer("server") }
        let store = TokenStore(keychain: keychain, defaults: shared, accounts: accounts)
        await store.switchActiveServer(serverId: "server")
        await store.setServerUrl("https://server.example")
        let old = try await store.installAccountSession(accessToken: "old", refreshToken: "one", accountID: "a").account
        let current = try await store.installAccountSession(accessToken: "new", refreshToken: "two", accountID: "a").account
        XCTAssertEqual(old.localAccountId, current.localAccountId)
        XCTAssertNotEqual(old.epoch, current.epoch)
        await store.setProfileId("viewer")
        _ = await store.setProfileToken("proof")
        let active = await store.signOutActiveAccount(expected: old)
        XCTAssertFalse(active.durable)
        XCTAssertNil(active.localAccountId)
        let proof = await store.getProfileToken()
        let auth = await store.captureDurableAccountAuth()
        XCTAssertEqual(proof, "proof")
        XCTAssertEqual(auth?.request.accessToken, "new")
        XCTAssertEqual(auth?.accountEpoch, current.epoch)

        // A store write can also outrun the token actor's cached login.
        let latest = try accounts.saveSignIn(serverId: "server", origin: current.origin, serverUserId: "a",
                                             username: nil, accessToken: "latest", refreshToken: "three",
                                             replacingOtherAccounts: false).account
        XCTAssertEqual(current.localAccountId, latest.localAccountId)
        let stale = await store.signOutActiveAccount(expected: current)
        XCTAssertFalse(stale.durable)
        await store.switchActiveServer(serverId: "other")
        let id = latest.localAccountId
        let inactive = await store.signOutInactiveAccount(current, paired: true)
        XCTAssertFalse(inactive.durable)
        XCTAssertEqual(try accounts.account(id, onServer: "server")?.epoch, latest.epoch)
        let removed = await store.signOutInactiveAccount(latest, paired: true)
        XCTAssertTrue(removed.durable)
        XCTAssertNil(try accounts.account(id, onServer: "server"))

        await store.switchActiveServer(serverId: "server")
        await store.setServerUrl("https://server.example")
        let next = try await store.installAccountSession(accessToken: "next", refreshToken: "four", accountID: "a").account
        XCTAssertNotEqual(next.localAccountId, id)
        let signedOut = await store.signOutActiveAccount(expected: next)
        XCTAssertTrue(signedOut.durable)
        XCTAssertEqual(signedOut.localAccountId, next.localAccountId)
        XCTAssertNil(try accounts.account(next.localAccountId, onServer: "server"))
    }

    #if os(iOS)
    func testRemovedLoginCleansOwnedLegacyDownloadsAndPreservesAnotherAccount() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: { root }, legacyOwner: { _ in nil })
        let legacy = DownloadFilePaths.serverPath(serverId: "server", root: root).appendingPathComponent("default")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let other = DownloadFilePaths.scopeDirectory(serverId: "server", localAccountId: "other",
                                                     profileId: "viewer", root: root)
        _ = await store.removeAccount(serverId: "server", localAccountId: "removed", ownedLegacyData: true)
        XCTAssertFalse(files.fileExists(atPath: legacy.path))
        XCTAssertTrue(files.fileExists(atPath: other.path))
    }
    #endif

    @MainActor func testOverdueReaderDoesNotHideNextExpiry() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        let overdue = try readerWithOffer(expiringIn: -1)
        let next = try readerWithOffer(expiringIn: 10, id: "next")
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, _, _, _, _ in
            XCTFail("Waiting should not poll a mailbox")
            return [:]
        })
        for readers in [[overdue, next], [overdue]] {
            let initial = try JSONEncoder().encode(readers).syncEncoded
            XCTAssertTrue(keychain.set(initial, for: storage))
            _ = try inboxes.profileMembers()
            var delay: TimeInterval?
            await inboxes.retryPending { delay = $0; throw CancellationError() }
            let actual = try XCTUnwrap(delay)
            if readers.count == 2 {
                XCTAssertGreaterThan(actual, 0)
                XCTAssertLessThanOrEqual(actual, 10)
            } else {
                XCTAssertEqual(actual, 60)
            }
        }
    }

    @MainActor func testOfferDeadlineRetiresOfflineAndRetriesOnlyUntilAcknowledged() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        let idle = try slot("idle")
        let reader = try readerWithOffer(expiringIn: 30)
        let expired = try readerWithOffer(expiringIn: -1)
        let initial = try JSONEncoder().encode([idle, reader]).syncEncoded
        let later = try JSONEncoder().encode([idle, expired]).syncEncoded
        XCTAssertTrue(keychain.set(initial, for: storage))
        var reads = 0
        var notes = 0
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, method, path, _, _ in
            if method == "GET" {
                reads += 1
                if reads > 2 { XCTAssertFalse(path.hasPrefix(idle.path)) }
                if reads == 3 { throw URLError(.notConnectedToInternet) }
                return ["entries": [SyncJSON]()]
            }
            notes += 1
            return [:]
        })
        await inboxes.refresh()
        var waits = 0
        await inboxes.retryPending { delay in
            waits += 1
            if waits == 1 {
                XCTAssertGreaterThan(delay, 0)
                XCTAssertLessThanOrEqual(delay, 30)
                XCTAssertTrue(keychain.set(later, for: storage))
            } else if waits == 2 {
                XCTAssertTrue(inboxes.offerEnded)
                XCTAssertTrue(inboxes.slots.allSatisfy { $0.offers.isEmpty })
                XCTAssertEqual(delay, 60)
            } else {
                XCTFail("Idle readers must not schedule another read")
                throw CancellationError()
            }
        }
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(notes, 1)
        XCTAssertFalse(inboxes.hasPendingWork)
    }

    @MainActor func testFailedLogoutStopsBeforeNextJobWhenReaderChanged() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        var reader = try slot()
        reader.closeReader()
        reader.logouts = ["first", "second"].map { .init(origin: "https://media.example", token: $0, epoch: UUID()) }
        let replacement = try slot()
        let initial = try JSONEncoder().encode([reader]).syncEncoded
        let changed = try JSONEncoder().encode([replacement]).syncEncoded
        XCTAssertTrue(keychain.set(initial, for: storage))
        weak var current: SyncTVInboxes?
        var attempts = 0
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, _, path, _, _ in
            XCTAssertEqual(path, "/api/v2/auth/logout")
            attempts += 1
            if attempts == 1 {
                XCTAssertTrue(keychain.set(changed, for: storage))
                await current?.refresh()
                throw URLError(.networkConnectionLost)
            }
            return [:]
        })
        current = inboxes
        await inboxes.refresh(pendingOnly: true)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(inboxes.slots, [replacement])
        XCTAssertEqual(try keychain.getChecked(storage), changed)
        XCTAssertFalse(inboxes.hasPendingWork)
    }

    @MainActor func testInboxObserversCanReadDurableChangesWithoutTheCredentialLock() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        defer { _ = keychain.delete("silo.sync.tv.inboxes") }
        let storage = SyncTVReaderStorage(keychain: keychain)
        var reader = try readerWithOffer(expiringIn: 600)
        reader.offers[0].validatedSingleRoute = nil
        try storage.replace([], with: [reader])
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, _, _, _, _ in throw SyncFailure.server(404) })
        let observed = expectation(description: "Reader load, retirement and mailbox closure")
        observed.expectedFulfillmentCount = 3
        let check: @Sendable (Bool) -> Void = { closed in
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { read.signal() }
                do {
                    let rows = try AccountStore.withCredentialLock { try storage.read() }
                    let saved = try XCTUnwrap(rows.first)
                    XCTAssertTrue(saved.offers.isEmpty)
                    XCTAssertEqual(saved.closed == true, closed)
                } catch { XCTFail("Failed to read committed reader") }
            }
            XCTAssertEqual(read.wait(timeout: .now() + 3), .success)
            observed.fulfill()
        }
        withObservationTracking { _ = inboxes.slots } onChange: { check(false) }
        withObservationTracking { _ = inboxes.offerEnded } onChange: { check(false) }
        _ = try inboxes.profileMembers()
        XCTAssertTrue(inboxes.offerEnded)
        withObservationTracking { _ = inboxes.slots } onChange: { check(true) }
        await inboxes.refresh()
        await fulfillment(of: [observed], timeout: 2)
        XCTAssertEqual(inboxes.slots.first?.closed, true)
    }

    func testReaderReplacementWaitsForTheAccountCommit() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = SharedKeychain(service: suite, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: SharedDefaults(suite: defaults, standard: defaults))
        defer { _ = keychain.delete("silo.sync.tv.inboxes"); _ = try? accounts.removeServer("server") }
        let storage = SyncTVReaderStorage(keychain: keychain)
        let reader = try slot()
        let replacement = try slot()
        try storage.replace([], with: [reader])
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let check: @Sendable () -> Bool = {
            let current = (try? storage.read()) == [reader]
            // Start a second writer after checking the reader, before writeRecord.
            DispatchQueue.global().async {
                defer { finished.signal() }
                started.signal()
                do { try storage.replace([reader], with: [replacement]) }
                catch { XCTFail("Reader replacement failed: \(error)") }
            }
            XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(finished.wait(timeout: .now() + 0.2), .timedOut)
            return current
        }
        let saved = try TVPairingWriteExpectation.$isCurrent.withValue(check) {
            try accounts.saveSignIn(serverId: "server", origin: "https://media.example", serverUserId: "a",
                                    username: "Sam", accessToken: "synthetic", refreshToken: nil,
                                    replacingOtherAccounts: false).account
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try accounts.accounts().first?.epoch, saved.epoch)
        XCTAssertEqual(try storage.read(), [replacement])
        XCTAssertThrowsError(try storage.replace([reader], with: [])) {
            XCTAssertEqual($0 as? SyncFailure, .changed)
        }
        XCTAssertEqual(try storage.read(), [replacement])
    }

    @MainActor func testPersistedReaderReplacementRejectsApprovalWithoutReload() async throws {
        try await assertReplacedReaderCannotSave(reload: false)
    }

    @MainActor func testApprovedOfferCannotSaveAfterReaderReplacement() async throws {
        try await assertReplacedReaderCannotSave(reload: true)
    }

    @MainActor private func assertReplacedReaderCannotSave(reload: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = SharedKeychain(service: suite, accessGroup: nil)
        let accounts = AccountStore(keychain: keychain, defaults: SharedDefaults(suite: defaults, standard: defaults))
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage); _ = try? accounts.removeServer("server") }
        let reader = try readerWithOffer(expiringIn: 600)
        let replacement = try slot()
        let initial = try JSONEncoder().encode([reader]).syncEncoded
        let changed = try JSONEncoder().encode([replacement]).syncEncoded
        XCTAssertTrue(keychain.set(initial, for: storage))
        weak var current: SyncTVInboxes?
        var attempted = false
        let inboxes = SyncTVInboxes(keychain: keychain, persist: { pairing in
            attempted = true
            XCTAssertEqual(TVPairingWriteExpectation.isCurrent?(), true)
            XCTAssertTrue(keychain.set(changed, for: storage))
            if reload { await current?.refresh() }
            XCTAssertEqual(TVPairingWriteExpectation.isCurrent?(), false)
            do {
                _ = try accounts.saveSignIn(serverId: "server", origin: pairing.url, serverUserId: pairing.accountID,
                                            username: pairing.username, accessToken: pairing.accessToken,
                                            refreshToken: pairing.refreshToken, replacingOtherAccounts: false)
                XCTFail("Stale approval installed an account")
            } catch {
                XCTAssertEqual(error as? AccountStoreError, .credentialsChanged)
            }
            return nil
        }) { _, _, path, _, _ in
            if path == ServerIdentity.identityPath { return ["server_id": "deployment"] }
            if path == "/api/v2/auth/device/poll" {
                let tokens: SyncJSON = ["user": ["id": "a", "username": "Sam"],
                                        "access_token": "synthetic", "refresh_token": "synthetic"]
                return ["status": "approved", "tokens": tokens]
            }
            return ["entries": [SyncJSON]()]
        }
        current = inboxes
        await inboxes.refresh()
        let pending = try XCTUnwrap(inboxes.slots.first?.offers.first)
        await inboxes.decide(reader.id, offer: pending, accept: true)
        XCTAssertTrue(attempted)
        XCTAssertTrue(try accounts.accounts().isEmpty)
        XCTAssertFalse(inboxes.hasPendingWork)
        XCTAssertEqual(inboxes.slots, [replacement])
        XCTAssertEqual(try keychain.getChecked(storage), changed)
    }

    @MainActor func testRetryReadsOnlyFailedReaderUntilNextFullRefresh() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        let idle = try slot("idle")
        let retry = try slot("retry")
        let encoded = try JSONEncoder().encode([idle, retry]).syncEncoded
        XCTAssertTrue(keychain.set(encoded, for: storage))
        var reads = [String]()
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, _, path, _, _ in
            reads.append(path.hasPrefix(idle.path) ? idle.id : retry.id)
            if reads.count == 2 { throw URLError(.networkConnectionLost) }
            return ["entries": [SyncJSON]()]
        })
        await inboxes.refresh()
        XCTAssertTrue(inboxes.failed)
        await inboxes.refresh(pendingOnly: true)
        XCTAssertFalse(inboxes.hasPendingWork)
        await inboxes.refresh(pendingOnly: true)
        XCTAssertEqual(reads, ["idle", "retry", "retry"])
        await inboxes.refresh()
        XCTAssertEqual(reads.suffix(2).sorted(), ["idle", "retry"])
    }

    @MainActor func testLateNotFoundCannotCloseReplacedReader() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        let original = try slot()
        let replacement = try slot()
        let encoded = try JSONEncoder().encode([original]).syncEncoded
        XCTAssertTrue(keychain.set(encoded, for: storage))
        weak var current: SyncTVInboxes?
        let inboxes = SyncTVInboxes(keychain: keychain, request: { _, _, _, _, _ in
            let changed = try JSONEncoder().encode([replacement]).syncEncoded
            XCTAssertTrue(keychain.set(changed, for: storage))
            await current?.refresh()
            throw SyncFailure.server(404)
        })
        current = inboxes
        await inboxes.refresh()
        XCTAssertEqual(inboxes.slots, [replacement])
        let data = try Data(syncEncoded: XCTUnwrap(keychain.getChecked(storage)))
        XCTAssertEqual(try JSONDecoder().decode([SyncTVSlot].self, from: data), [replacement])
    }

    @MainActor
    func testIndependentReadersAndExactNoteReplayAfterRestart() async throws {
        let keychain = SharedKeychain(service: UUID().uuidString, accessGroup: nil)
        let storage = "silo.sync.tv.inboxes"
        defer { _ = keychain.delete(storage) }
        let first = try slot("closed")
        let other = try slot("unavailable")
        var live = try slot("live")
        let logoutEpoch = UUID()
        live.logouts = [.init(origin: "https://logout.example", token: "captured", epoch: logoutEpoch)]
        let hashes = Array(live.secrets.keys)
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for index in 0..<2 {
            var message = offer(hashes[index], account: String(index))
            message["issuedAt"] = stamp.string(from: Date())
            message["expiresAt"] = stamp.string(from: Date().addingTimeInterval(600))
            live.after += 1
            try live.process(message, now: Date())
        }
        let rows = try JSONEncoder().encode([first, other, live]).syncEncoded
        XCTAssertTrue(keychain.set(rows, for: storage))
        var notes = [String]()
        var logoutAttempts = 0
        let request: SyncTVInboxes.Request = { _, _, path, headers, body in
            if path.hasPrefix(first.path) { throw SyncFailure.server(404) }
            if path.hasPrefix(other.path) { throw URLError(.notConnectedToInternet) }
            if path == "/api/v2/auth/logout" {
                XCTAssertEqual(headers["Authorization"], "Bearer captured")
                logoutAttempts += 1
                if logoutAttempts == 1 { throw URLError(.notConnectedToInternet) }
                return [:]
            }
            if path.contains("/ack") {
                notes.append(try XCTUnwrap(body?["note"] as? String))
                if notes.count == 1 { throw URLError(.networkConnectionLost) }
                return [:]
            }
            return ["entries": [SyncJSON]()]
        }
        let initial = SyncTVInboxes(keychain: keychain, request: request)
        await initial.refresh()
        XCTAssertEqual(initial.slots.first { $0.id == first.id }?.closed, true)
        XCTAssertTrue(initial.failed)
        await initial.decide(live.id, offer: live.offers[1], accept: false)
        XCTAssertEqual(notes.count, 1)
        let restarted = SyncTVInboxes(keychain: keychain, request: request)
        await restarted.refresh()
        XCTAssertEqual(notes.count, 2)
        XCTAssertEqual(notes.first, notes.last)
        XCTAssertEqual(logoutAttempts, 2)
        let updated = try XCTUnwrap(restarted.slots.first { $0.id == live.id })
        XCTAssertTrue(updated.logouts?.isEmpty == true)
        XCTAssertEqual(updated.offers.map(\.id), [hashes[0]])
        XCTAssertEqual(updated.declined, [hashes[1]])
        XCTAssertNil(updated.pendingAck)
    }
}
#endif

#if os(tvOS)
import SwiftUI

final class TVSetupWelcomeTests: XCTestCase {
    func testNearbyConsentAndScanExcludeOneAnother() {
        var choice = TVPairingChoice()
        let first = choice.attempt
        XCTAssertTrue(choice.claim(.found, attempt: first))
        XCTAssertFalse(choice.claim(.scanned, attempt: first))
        choice.restart()
        let next = choice.attempt
        XCTAssertFalse(choice.claim(.scanned, attempt: first))
        XCTAssertTrue(choice.claim(.scanned, attempt: next))
        XCTAssertFalse(choice.claim(.found, attempt: next))
        XCTAssertFalse(choice.claim(.leaving, attempt: next))
        XCTAssertEqual(choice.route, .scanned)
    }

    func testRemoteRetiresBothRoutesAndExpiredCodeStaysRetired() {
        var choice = TVPairingChoice()
        let expired = choice.attempt
        choice.restart()
        XCTAssertFalse(choice.claim(.scanned, attempt: expired))
        let current = choice.attempt
        XCTAssertTrue(choice.claim(.leaving, attempt: current))
        XCTAssertFalse(choice.claim(.scanned, attempt: current))
        XCTAssertFalse(choice.claim(.found, attempt: choice.attempt))
    }

    @MainActor
    func testWelcomeWithSyntheticCodeAndUnavailableRelay() async throws {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for unavailable in [false, true] {
            let welcome = TVSetupWelcome(
                name: "Office TV",
                code: unavailable ? nil : "https://example.invalid/pair#" + String(repeating: "fixture", count: 19),
                unavailable: unavailable, retry: {}, useRemote: {}
            )
            .background(MarqueeBackdrop())
            .environment(\.colorScheme, .dark)
            window.rootViewController = UIHostingController(rootView: welcome)
            window.isHidden = false
            window.layoutIfNeeded()
            await Task.yield()
            let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: screenshot)
            attachment.name = unavailable ? "tv-welcome-unavailable" : "tv-welcome"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif

import AuthenticationServices
import CryptoKit
import XCTest
@testable import Silo

/// Public, synthetic data from silo-sync vectors/v2. The list example
/// stores compressed bytes instead of 128 KiB of authenticated padding.
final class AppleSyncTests: XCTestCase {
    private func fixtures() throws -> SyncJSON {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AppleSyncVectors", withExtension: "json"))
        return try Data(contentsOf: url).syncObject
    }

    func testSharedRecordAndCapacityBoundaries() throws {
        let v = try XCTUnwrap(fixtures()["list"] as? SyncJSON)
        let data = try Data(v.syncString("list_json").utf8)
        let packed = try v.syncBytes("packed")
        XCTAssertEqual(SyncListCodec.pack(data), packed)
        let compressed = try v.syncBytes("compressed")
        var body = Data("SL02".utf8)
        for n in [compressed.count, packed.count, data.count] { body.append(.syncBE(UInt32(n))) }
        body.append(compressed)
        body.append(Data(count: 131_044 - body.count))
        XCTAssertEqual(body.syncHash.syncEncoded, try v.syncString("padded_sha256"))
        XCTAssertEqual(try SyncListCodec.unpad(body), data)
        let sealed = try AES.GCM.seal(body, using: SymmetricKey(data: v.syncBytes("list_key")),
                                      nonce: .init(data: v.syncBytes("nonce")),
                                      authenticating: SyncCrypto.aad("list", v.syncBytes("record_id"), v.syncNumber("key_epoch")))
        XCTAssertEqual(sealed.combined?.count, 131_072)
        XCTAssertEqual(sealed.combined?.syncHash.syncEncoded, try v.syncString("sealed_sha256"))
        XCTAssertEqual(try SyncListCodec.unpad(SyncListCodec.pad(data)), data)
        body[body.count - 1] = 1
        XCTAssertThrowsError(try SyncListCodec.unpad(body))
        body[body.count - 1] = 0
        body.replaceSubrange(4..<8, with: Data.syncBE(UInt32(compressed.count + 1)))
        XCTAssertThrowsError(try SyncListCodec.unpad(body))
        XCTAssertThrowsError(try SyncListCodec.unpack(Data([255, 0, 1]), expected: 24))
        XCTAssertThrowsError(try SyncListCodec.unpack(Data([255, 255, 255]), expected: 24))
        let reserve = Data(repeating: 32, count: 917_505)
        XCTAssertThrowsError(try SyncListCodec.pad(reserve))
        XCTAssertEqual(try SyncListCodec.unpad(SyncListCodec.pad(reserve, revoking: true)), reserve)
        let old = Data.syncBE(UInt32(data.count)) + data + Data(count: 65_504 - data.count)
        XCTAssertEqual(try SyncListCodec.unpad(old), data)
    }

    func testSharedRecoveryVectors() throws {
        for v in try fixtures().syncObjects("recovery") {
            let record = try v.syncBytes("record_id")
            let raw = try v.syncBytes("key")
            let secret = try (v["password"] as? String).map {
                try SyncCrypto.recoverySecret(raw, record: record, password: $0)
            } ?? raw
            XCTAssertEqual(secret, try v.syncBytes("secret"))
            XCTAssertEqual(SyncCrypto.derive(secret, record, "silo-sync-v1.recovery.token"), try v.syncBytes("recovery_token"))
            XCTAssertThrowsError(try SyncCrypto.recoverySecret(raw, record: record, password: " \n "))
        }
    }

    #if !os(tvOS)
    func testSharedOpenerAndDeviceWrappingVectors() throws {
        let all = try fixtures()
        for v in try all.syncObjects("opener") + all.syncObjects("wrapped-key") {
            let privateKey = try SyncKEMKey(seed: v.syncBytes("wrapping_private_key"))
            let record = try v.syncBytes("record_id")
            let secret = try v.syncBytes("wrap_secret")
            XCTAssertEqual(privateKey.publicKey, try v.syncBytes("wrapping_public_key"))
            if let type = v["opener_type"] as? String {
                let key = try SyncCrypto.derive(v.syncBytes("secret"), record, "silo-sync-v2.opener." + type)
                let contents = try SyncCrypto.open(v.syncBytes("box", 1308), key: key, aad: Data("silo-sync-v1.opener-key".utf8))
                XCTAssertTrue(contents == privateKey.seed + privateKey.publicKey + secret)
            }
            let wrapped = try v.syncBytes("wrapped", 1148)
            let epoch = try v.syncNumber("key_epoch")
            let result = try? SyncCrypto.unseal(wrapped, with: privateKey, salt: record, wrap: (secret, epoch))
            if v["valid"] as? Bool == true { XCTAssertEqual(result, try v.syncBytes("list_key")) }
            else { XCTAssertNil(result) }
        }
    }

    func testRecordOpenerMustMatchTheAuthenticatedList() throws {
        for v in try fixtures().syncObjects("record-open") {
            var record = try XCTUnwrap(v["record"] as? SyncJSON)
            let input = try XCTUnwrap(v["sealed_list"] as? SyncJSON)
            let opener = try XCTUnwrap(v["opener"] as? SyncJSON)
            let id = try record.syncBytes("record_id")
            let json = try Data(input.syncString("list_json").utf8)
            let padded = Data.syncBE(UInt32(json.count)) + json + Data(count: 65_504 - json.count)
            let box = try AES.GCM.seal(padded, using: SymmetricKey(data: input.syncBytes("list_key")),
                                       nonce: .init(data: input.syncBytes("nonce")),
                                       authenticating: SyncCrypto.aad("list", id, record.syncNumber("key_epoch")))
            let bytes = try XCTUnwrap(box.combined)
            XCTAssertEqual(bytes.syncHash, try input.syncBytes("sha256"))
            record["sealed_list"] = bytes.syncEncoded
            let remote = try SyncVault.Remote(store: "https://example.org", record: id, token: .syncRandom(),
                                              wrappingKey: .syncRandom(64), listKey: Data(), epoch: 0, version: 0)
            let type = try opener.syncString("type")
            let key = try opener.syncBytes("secret")
            let credential = try opener.syncString("id")
            if v["valid"] as? Bool == true {
                let (restored, list) = try remote.openWithOpener(record, secret: key, type: type, credential: credential)
                let output = try XCTUnwrap(v["out"] as? SyncJSON)
                XCTAssertEqual(restored.listKey, try output.syncBytes("list_key"))
                XCTAssertEqual(try list.syncNumber("version"), try output.syncNumber("list_version"))
                XCTAssertThrowsError(try remote.openWithOpener(record, secret: key, type: type, credential: credential + "A"))
            } else {
                XCTAssertThrowsError(try remote.openWithOpener(record, secret: key, type: type, credential: credential))
            }
        }
    }

    @MainActor
    func testPasskeyOpenBindsTheDeviceAndKeepsThePRFLocal() throws {
        let v = try XCTUnwrap(fixtures().syncObjects("store-proofs").first { $0["type"] as? String == "passkey-proof" })
        let assertion = try SyncPasskeys.Assertion(userID: v.syncBytes("record_id"), credentialID: v.syncBytes("credential_id"),
                                                  rawClientDataJSON: Data([1]), signature: Data([2]),
                                                  rawAuthenticatorData: Data([3]), secret: v.syncBytes("prf"))
        let proof = try assertion.openProof(challenge: v.syncBytes("challenge"), tokenHash: v.syncBytes("token_hash"))
        XCTAssertEqual(Set(proof.keys), ["type", "credential_id", "user_handle", "signature", "client_data_json",
                                         "authenticator_data", "pq_sig"])
        XCTAssertNil(try proof.syncData.range(of: Data(assertion.secret.syncEncoded.utf8)))
        let signature = try proof.syncBytes("pq_sig")
        let publicKey = try v.syncBytes("pq_key")
        let message = try Data(v.syncString("signing_input").utf8)
        XCTAssertTrue(SyncSigningKey.verify(signature, for: message, commitment: publicKey))
        let other = try assertion.openProof(challenge: v.syncBytes("challenge"), tokenHash: .syncRandom())
        XCTAssertFalse(try SyncSigningKey.verify(other.syncBytes("pq_sig"), for: message, commitment: publicKey))
    }

    func testV1LocalVaultCannotBeOpenedAsV2() throws {
        let key = try Data.syncRandom()
        let state = try SyncVault.fresh()
        let previous = try SyncCrypto.seal(JSONEncoder().encode(state), key: key,
                                           aad: Data("org.siloserver.silo.sync.local.v1".utf8))
        XCTAssertThrowsError(try SyncVault.openSnapshot(previous, key: key)) {
            XCTAssertEqual($0 as? SyncFailure, .legacySync)
        }
        let current = try state.snapshot(key: key)
        XCTAssertEqual(try SyncVault.openSnapshot(current, key: key).id, state.id)
        XCTAssertThrowsError(try SyncVault.openSnapshot(current, key: Data(count: 32)))
    }

    @MainActor
    func testRegistrationBindsThePasskeyAndChecksALostReceiptWithoutRegisteringAgain() async throws {
        for dropped in [false, true] {
            let remote = try SyncVault.Remote(store: "https://example.org", record: .syncRandom(16), token: .syncRandom(),
                                              wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 1)
            var state = try SyncVault.fresh()
            var list = try state.list
            list["devices"] = [try remote.device(state.id)]
            if dropped {
                let owner = try SyncSigningKey()
                let admin: SyncJSON = ["account_id": "owner", "role": "admin", "person_key": owner.seed.syncEncoded,
                                       "person_public_key": owner.commitment.syncEncoded]
                list["servers"] = [["server_id": "cabin", "addresses": [SyncJSON](), "accounts": [admin]] as SyncJSON]
            }
            try state.adopt(list, remote: remote)
            let store = SyncStore(vault: state, persist: { _ in })
            let id = try Data.syncRandom().syncEncoded
            let secret = try Data.syncRandom()
            let expected = try SyncCrypto.passkey(secret, record: remote.record).commitment
            var calls = [String]()
            var accepted = SyncJSON()
            store.recordRequest = { current, method, _, body in
                calls.append(method)
                if method == "GET" { return accepted }
                let submission = try XCTUnwrap(body)
                let registration = try submission.syncObjects("add_openers")[0]
                let proof = try XCTUnwrap(registration["passkey"] as? SyncJSON)
                XCTAssertEqual(try proof.syncBytes("pq_key"), expected)
                XCTAssertNil(try submission.syncData.range(of: Data(secret.syncEncoded.utf8)))
                let wrapped = try current.deviceCopy(list.syncBytes("wrap_secret", 32))
                accepted = try ["record_id": current.record.syncEncoded, "key_epoch": 1, "version": 2,
                                "openers": [registration], "sealed_list": submission.syncString("sealed_list"),
                                "device_wrapped": wrapped.syncString("wrapped")]
                if dropped { throw URLError(.networkConnectionLost) }
                return ["version": 2]
            }
            do {
                try await store.publishPasskey((id, secret, [:]), remote: remote, securityKey: true)
                XCTAssertFalse(dropped)
            } catch SyncPasskeyIssue.uncertain { XCTAssertTrue(dropped) }
            XCTAssertEqual(calls, dropped ? ["PUT", "GET"] : ["PUT"])
            XCTAssertEqual(store.registeredPasskeys.map(\.id), [id])
            XCTAssertFalse(try XCTUnwrap(store.registeredPasskeys.first).verified)
            XCTAssertNil(store.passkeyApproval)
            XCTAssertNil(store.vault?.pendingAdminCredential)
            XCTAssertEqual(store.needsPasskeyApproval(id), dropped)
            let (verified, _) = try remote.openWithOpener(accepted, secret: secret, type: "passkey", credential: id)
            XCTAssertTrue(verified.listKey == remote.listKey)
        }
    }
    #endif

    func testSharedReplies() throws {
        for v in try fixtures().syncObjects("sealed-reply") {
            let box = try XCTUnwrap(v["sealed"] as? SyncJSON)
            let bytes = try box.syncBytes("epk") + box.syncBytes("nonce") + box.syncBytes("ciphertext")
            let key = try SyncKEMKey(seed: v.syncBytes("reply_private_key"))
            XCTAssertEqual(key.publicKey, try v.syncBytes("reply_public_key"))
            XCTAssertEqual(try SyncCrypto.unseal(bytes, with: key, salt: v.syncBytes("challenge")),
                           try Data(v.syncString("plaintext_json").utf8))
            XCTAssertThrowsError(try SyncCrypto.unseal(bytes, with: key, salt: Data(count: 32)))
        }
    }

    func testSharedSigningKeysAndStoreProofs() throws {
        let all = try fixtures()
        for v in try all.syncObjects("keys") {
            let key = try SyncSigningKey(seed: v.syncBytes("private_key"))
            XCTAssertEqual(key.commitment, try v.syncBytes("public_key"))
            XCTAssertEqual(key.commitment.syncHash.prefix(16), try v.syncBytes("kid"))
        }
        for v in try all.syncObjects("store-proofs") {
            let passkey = v["type"] as? String == "passkey-proof"
            let key = try passkey ? SyncCrypto.passkey(v.syncBytes("prf"), record: v.syncBytes("record_id"))
                                  : SyncCrypto.appKey(v.syncBytes("app_secret"))
            XCTAssertEqual(key.commitment, try v.syncBytes(passkey ? "pq_key" : "public_key"))
            let input = try Data(v.syncString("signing_input").utf8)
            let reference = try v.syncBytes(passkey ? "pq_sig" : "sig")
            XCTAssertTrue(SyncSigningKey.verify(reference, for: input, commitment: key.commitment))
            XCTAssertFalse(SyncSigningKey.verify(reference, for: input + Data([0]), commitment: key.commitment))
            XCTAssertFalse(SyncSigningKey.verify(reference, for: input, commitment: Data(count: 32)))
            XCTAssertFalse(SyncSigningKey.verify(reference.dropLast(), for: input, commitment: key.commitment))
            let signature = try key.sign(input)
            XCTAssertTrue(SyncSigningKey.verify(signature, for: input, commitment: key.commitment))
            XCTAssertNotEqual(try key.sign(input), signature)
        }
    }

    func testLocalDeviceKeyRestoresTheSameSigningIdentity() throws {
        let key = try SyncDeviceKey()
        let restored = try JSONDecoder().decode(SyncDeviceKey.self, from: JSONEncoder().encode(key))
        let message = Data("device sign-in".utf8)
        XCTAssertTrue(try SyncSigningKey.verify(restored.sign(message), for: message, commitment: key.point))
        let legacy: SyncJSON = ["enclave": false, "reference": Data(count: 32).base64EncodedString()]
        XCTAssertThrowsError(try JSONDecoder().decode(SyncDeviceKey.self, from: legacy.syncData))
    }

    func testWrapRequiresValidRecipientAndTheRightEpochAndSecret() throws {
        let local = try SyncKEMKey()
        let key = try Data.syncRandom(), record = try Data.syncRandom(16), secret = try Data.syncRandom()
        let wrapped = try SyncCrypto.wrap(key, for: local.publicKey, record: record, epoch: 2, secret: secret)
        XCTAssertEqual(try SyncCrypto.unseal(wrapped, with: local, salt: record, wrap: (secret, 2)), key)
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped, with: local, salt: record, wrap: (secret, 1)))
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped, with: local, salt: record, wrap: (key, 2)))
        XCTAssertThrowsError(try SyncKEMKey(seed: Data(count: 32)))
        for recipient in [Data(count: 65), Data(repeating: 255, count: 1_184)] {
            XCTAssertThrowsError(try SyncKEMKey.validate(publicKey: recipient))
            XCTAssertThrowsError(try SyncCrypto.wrap(key, for: recipient, record: record, epoch: 2, secret: secret))
        }
    }

    func testSharedFrameAuthentication() throws {
        for family in ["pairing-frames", "inbox"] {
            let inbox = family == "inbox"
            for v in try fixtures().syncObjects(family) {
                let codec = try SyncFrame(key: v.syncBytes(inbox ? "inbox_key" : "qr_key"),
                                          salt: v.syncBytes(inbox ? "inbox_id" : "session_id"),
                                          label: v.syncString(inbox ? "kind" : "direction"), inbox: inbox)
                var bytes = try v.syncBytes(inbox ? "blob" : "frame")
                let (number, object) = try codec.open(bytes)
                XCTAssertEqual(number, try v.syncNumber(inbox ? "number" : "seq"))
                XCTAssertEqual(try object.syncData, try Data(v.syncString("plaintext_json").utf8).syncObject.syncData)
                let own = try codec.seal(object, number: number)
                XCTAssertEqual(try codec.open(own).1.syncData, try object.syncData)
                bytes[0] ^= 1
                XCTAssertThrowsError(try codec.open(bytes))
            }
        }
    }

    func testJoinIdentityAndOrigin() throws {
        let address = "https://silo.example/media"
        let code = Data(repeating: 255, count: 32)
        let fragment = "v1." + Data(address.utf8).syncEncoded + "." + code.syncEncoded
        let join = try SyncJoin("silo://join#" + fragment)
        XCTAssertEqual(try SyncJoin("https://siloserver.org/join#" + fragment), join)
        XCTAssertEqual(try SyncTransport(join.address).origin, "https://silo.example")
        let letters = (code + Data(address.utf8)).flatMap { [65 + ($0 >> 4), 65 + ($0 & 15)] }
        let scan = "SILOSCANA " + String(decoding: letters.prefix(64), as: UTF8.self) +
            " " + String(decoding: letters.dropFirst(64), as: UTF8.self)
        XCTAssertEqual(try SyncJoin(scan), join)
        XCTAssertThrowsError(try SyncJoin("silo://join#" + fragment + "="))
        for invalid in ["https://user@server", "https://server/#x", "https://server/a/../b", "https://server?q", "http://server"] {
            XCTAssertThrowsError(try SyncTransport(invalid))
        }
    }

    func testTVOffersAndRemovalStayWithTheirJoin() throws {
        let join = "2026-12-13T12:00:00.000Z"
        let future = "2026-12-14T12:00:00.000Z"
        let now = try SyncTVSlot.parseTime(join)
        var slot = SyncTVSlot(id: "first", store: SyncPlatform.store, inbox: Data(), key: Data(),
                              token: Data(), sessions: [], secrets: [:])
        try slot.refill()
        let fingerprint = try XCTUnwrap(slot.secrets.keys.first)
        var offer: SyncJSON = ["type": "addServer", "serverId": "server", "accountId": "one", "joinId": join,
                               "issuedAt": join, "expiresAt": future, "fingerprint": fingerprint, "serverName": "Example",
                               "endpoints": [["url": "https://example.org"]], "deviceCode": "test"]
        try slot.process(offer, now: SyncTVSlot.parseTime(future))
        XCTAssertTrue(slot.offers.isEmpty)
        slot.after = 3
        try slot.process(offer, now: now)
        XCTAssertEqual(slot.through, 2)
        XCTAssertEqual(slot.offers.count, 1)
        var removal: SyncJSON = ["type": "removeServer", "serverId": "server", "accountId": "one", "issuedAt": join]
        XCTAssertThrowsError(try slot.process(removal, now: now))
        slot.after = 5
        removal["joinId"] = future
        try slot.process(removal, now: now)
        XCTAssertEqual(slot.offers.count, 1)
        XCTAssertEqual(slot.through, 2)
        removal["joinId"] = join
        try slot.process(removal, now: now.addingTimeInterval(7_000_000))
        try slot.process(offer, now: now)
        XCTAssertTrue(slot.offers.isEmpty)
        XCTAssertEqual(slot.through, 5)
        offer["accountId"] = "two"
        XCTAssertNil(slot.secrets[fingerprint])
        offer["fingerprint"] = try XCTUnwrap(slot.secrets.keys.first)
        try slot.process(offer, now: now)
        XCTAssertEqual(slot.offers.first?.scope.account, "two")
    }

    #if !os(tvOS)
    @MainActor
    func testEditChecksLaterDeviceRemovalBeforeSaving() async throws {
        let state = try SyncVault.fresh()
        let store = SyncStore(vault: state, persist: { _ in XCTFail("Saved an unrevokable edit") })
        let ids = (0..<7000).map { (Data(count: 8) + Data.syncBE(UInt64($0))).syncEncoded }
        var candidate = try state.list
        candidate["servers"] = [["server_id": "s", "accounts": [
            ["account_id": "a", "retired_person_key_ids": ids]
        ]]] as [SyncJSON]
        // Removing the first device frees enough room for the history.
        // Removing the second retains the first device's extension data.
        candidate["devices"] = [
            ["id": "first", "kind": "phone", "extension": String(repeating: "x", count: 60_000)],
            ["id": "second", "kind": "phone"]
        ]
        candidate["padding"] = String(repeating: "a", count: 665_000)
        var first = candidate
        try SyncDeviceRemoval.apply(to: &first, own: "", removing: "first", openers: [], now: SyncPlatform.now)
        first["version"] = 3
        _ = try SyncListCodec.pad(first.syncData, revoking: true)
        _ = try SyncListCodec.pad(candidate.syncData)
        do {
            try await store.edit(offline: true) { list, _ in
                list = candidate
                return [:]
            }
            XCTFail("The second removal exceeds the expanded limit")
        } catch SyncFailure.tooLarge {}
        XCTAssertEqual(store.vault?.listBytes, state.listBytes)
    }

    @MainActor
    func testAccountEditPreservesOtherAccountsAndRejectsStaleJoin() throws {
        let state = try SyncVault.fresh()
        var list = try state.list
        let timestamp = "2026-12-13T12:00:00.000Z"
        var patch: SyncJSON = ["server_id": "a", "name": "Example", "address": "https://example.org",
                               "fields": ["account_id": "1"], "kid": "one", "at": timestamp]
        try SyncStore.applyAccount(patch, list: &list, device: state.id)
        patch["fields"] = ["account_id": "2"]
        patch["kid"] = "two"
        try SyncStore.applyAccount(patch, list: &list, device: state.id)
        let servers = try list.syncObjects("servers")
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(try servers[0].syncObjects("accounts").count, 2)
        patch["prior"] = "2026-12-10T12:00:00.000Z"
        patch["at"] = "2026-12-14T12:00:00.000Z"
        XCTAssertThrowsError(try SyncStore.applyAccount(patch, list: &list, device: state.id))
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testActivationDiagnosticExcludesURLsAndMessages() {
        let error = NSError(domain: NSURLErrorDomain, code: -1005, userInfo: [
            NSLocalizedDescriptionKey: "private details",
            NSURLErrorFailingURLStringErrorKey: "https://example.invalid/private"
        ])
        XCTAssertEqual(SyncStore.activationCode("07", error: error), "SYNC-07-URL-1005")
        XCTAssertEqual(SyncStore.activationCode("02", error: SyncFailure.server(429)), "SYNC-02-HTTP429")
        XCTAssertEqual(SyncStore.activationCode("E01", error: SyncFailure.serverKeyChanged), "SYNC-E01-serverKeyChanged")
        let provider = NSError(domain: ASAuthorizationError.errorDomain, code: 1004, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "private", code: -42),
            NSLocalizedDescriptionKey: "private details"
        ])
        XCTAssertEqual(SyncStore.activationCode("P03", error: provider), "SYNC-P03-AUTH1004/-42")
    }

    /// Set TEST_RUNNER_SILO_SYNC_DEV_E2E=1 for an explicit development run.
    /// No login session, disk vault or personal account participates.
    @MainActor
    func testDisposableDevelopmentRecord() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SILO_SYNC_DEV_E2E"] == "1")
        let first = try SyncStore(vault: .fresh(), persist: { _ in })
        let second = try SyncStore(vault: .fresh(), persist: { _ in })
        try await first.enable(at: "https://syncstore.dev.siloserver.org")
        do {
            try await first.refresh(force: true)
            let draft = try first.prepareRecovery(password: "  Cafe\u{301} ☀  ")
            XCTAssertFalse(first.hasRecovery)
            try await first.addRecovery(password: "  Cafe\u{301} ☀  ", draft: draft)
            XCTAssertTrue(first.hasRecovery)
            let code = try XCTUnwrap(first.recoveryCode)
            try await second.recover(item: code, password: "  Café ☀  ")
            XCTAssertEqual(second.devices.count, 2)
            try await first.edit { list, _ in
                list["apple_test"] = "A"
                return [:]
            }
            try await second.refresh()
            XCTAssertEqual(try second.vault?.list.syncString("apple_test"), "A")
            XCTAssertEqual(first.devices.count, 2)
            try await first.addRecovery(password: "", replacing: true)
            let fresh = try XCTUnwrap(first.recoveryCode)
            let third = try SyncStore(vault: .fresh(), persist: { _ in })
            do {
                try await third.recover(item: code, password: "  Café ☀  ")
                XCTFail("Replaced recovery key still accepted")
            } catch SyncFailure.server(404) {}
            try await third.recover(item: fresh, password: "")
            XCTAssertEqual(third.devices.count, 3)
            try await second.refresh(force: true)
            XCTAssertEqual(second.devices.count, 3)
            let remote = try XCTUnwrap(third.vault?.remote)
            let transport = try SyncTransport(remote.store)
            let token = try Data.syncRandom()
            let key = try Data.syncRandom()
            let box = try await transport.request("POST", remote.path + "/inboxes", headers: remote.headers,
                body: ["reader_token_hash": token.syncHash.syncEncoded])
            let inbox = try box.syncBytes("inbox_id", 32)
            let time = SyncPlatform.now
            try await third.edit { list, _ in
                let entry: SyncJSON = ["id": inbox.syncEncoded, "key": key.syncEncoded, "reader_token_hash": token.syncHash.syncEncoded,
                                       "fingerprints": [String](), "used_fingerprints": [String](), "last_entry": 0, "last_note": 0]
                let tv: SyncJSON = ["id": try Data.syncRandom(16).syncEncoded, "kind": "tv", "inbox": entry, "added_at": time]
                list["devices"] = try list.syncObjects("devices") + [tv]
                let account = ["added_at": time, "account_id": "sample"]
                list["servers"] = [["server_id": "server", "accounts": [account], "addresses": [SyncJSON]()] as SyncJSON]
                return [:]
            }
            try await third.removeFromSync(XCTUnwrap(third.accounts.first))
            XCTAssertTrue(third.pendingNotices.isEmpty)
            let reader = ["Sync-Inbox-Token": token.syncEncoded]
            let path = "/v1/inboxes/" + inbox.syncEncoded
            let response = try await transport.request("GET", path + "?after=0&v=2", headers: reader)
            let entry = try XCTUnwrap(response.syncObjects("entries").first)
            let opened = try SyncFrame(key: key, salt: inbox, label: "entry", inbox: true).open(entry.syncBytes("entry", 2040))
            XCTAssertEqual(try opened.1.syncString("type"), "removeServer")
            XCTAssertEqual(try opened.1.syncString("accountId"), "sample")
            XCTAssertEqual(try opened.1.syncString("joinId"), time)
            XCTAssertNil(opened.1["expiresAt"])
            try third.turnOffHere()
            XCTAssertFalse(third.enabled)
            XCTAssertTrue(try third.vault?.list.syncObjects("openers").isEmpty == true)
            try await first.refresh(force: true)
            XCTAssertTrue(first.enabled)
            try await transport.request("POST", path + "/ack?v=2", headers: reader, body: ["through": entry.syncNumber("position")])

        } catch {
            try await first.delete()
            throw error
        }
        try await first.delete()
        do {
            try await second.refresh(force: true)
            XCTFail("Deleted record still readable")
        } catch SyncFailure.server(404) {}
    }
    #endif
    #endif

    #if os(iOS) && DEBUG && targetEnvironment(simulator)
    /// Only an invitation to a new disposable account is suitable here.
    /// The one-off password has no persistence on the test host.
    @MainActor
    func testDisposableSharedDevExit() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SILO_SYNC_DEV_E2E"] == "1" && environment["SILO_SYNC_EXIT_CODE_FILE"] != nil)
        let path = try XCTUnwrap(environment["SILO_SYNC_EXIT_CODE_FILE"])
        let address = try XCTUnwrap(environment["SILO_SYNC_DEV_SERVER"])
        let code = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let link = try SyncJoin("silo://join#v1." + Data(address.utf8).syncEncoded + "." + code)
        let primary = try SyncStore(vault: .fresh(), persist: { _ in })
        var phase = "create"
        try await primary.enable(at: "https://syncstore.dev.siloserver.org")
        do {
            phase = "redeem"
            try await primary.newSession(link: link)
            let account = try XCTUnwrap(primary.accounts.first)
            let remote = try XCTUnwrap(primary.vault?.remote)
            phase = "check first password"
            let initial = try await primary.reviewExit(account)
            guard initial.canAddPassword, !initial.needsPIN else { throw SyncFailure.changed }
            phase = "set first password"
            let password = try Data.syncRandom().syncEncoded + "aA0!"
            let review = try await primary.reviewExit(account, newPassword: password)
            XCTAssertFalse(review.canAddPassword)
            phase = "recheck access"
            let updated = try await primary.reviewExit(account)
            XCTAssertFalse(updated.canAddPassword)
            phase = "check unconfirmed exit"
            do {
                try await primary.stop(reviews: [account.id: updated], confirmed: [], keepKeys: false)
                XCTFail("Unconfirmed account allowed exit")
            } catch SyncFailure.changed {}
            phase = "stop"
            try await primary.stop(reviews: [account.id: updated], confirmed: [account.id], keepKeys: false)
            XCTAssertFalse(primary.enabled)
            XCTAssertTrue(primary.vault?.keys.isEmpty == true)
            XCTAssertTrue(primary.accounts.first?.person == nil)
            let local = try XCTUnwrap(AccountStore.shared.accounts().first {
                $0.serverUserId == account.account && $0.origin == account.address
            })
            XCTAssertTrue(local.isSignedIn)
            phase = "check deleted"
            do {
                try await SyncTransport(remote.store).request("GET", remote.path, headers: remote.headers)
                XCTFail("Record readable after stopping Sync")
            } catch SyncFailure.server(404) {}
            _ = await AccountSessions.signOut(account: local.localAccountId, onServer: local.serverId)
        } catch {
            if primary.enabled { try await primary.delete() }
            if let failure = error as? SyncFailure { XCTFail("Stop Sync \(phase) failed: \(failure)") }
            else { XCTFail("Stop Sync \(phase) failed") }
        }
    }

    /// A one-use code supplied in a private host file by the development
    /// runner. The runner resets the disposable server account afterwards.
    @MainActor
    func testDisposableSharedDevAccount() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SILO_SYNC_DEV_E2E"] == "1" && environment["SILO_SYNC_DEV_CODE_FILE"] != nil)
        let path = try XCTUnwrap(environment["SILO_SYNC_DEV_CODE_FILE"])
        let address = try XCTUnwrap(environment["SILO_SYNC_DEV_SERVER"])
        let code = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let join = try SyncJoin("silo://join#v1." + Data(address.utf8).syncEncoded + "." + code)
        let primary = try SyncStore(vault: .fresh(), persist: { _ in })
        let secondary = try SyncStore(vault: .fresh(), persist: { _ in })
        try await primary.enable(at: "https://syncstore.dev.siloserver.org")
        let created = try XCTUnwrap(primary.vault?.remote)
        @MainActor func deleteTestRecord(checkRemoval: Bool) async throws {
            // Recovery and the second device's final refresh can advance the record.
            try await primary.refresh(force: true)
            guard let current = primary.vault?.remote, current.store == created.store,
                  current.record == created.record else { throw SyncFailure.changed }
            if checkRemoval { XCTAssertTrue(primary.accounts.isEmpty) }
            try await primary.delete(expectedVersion: current.version)
        }
        do {
            try await primary.newSession(link: join)
            let first = try XCTUnwrap(primary.accounts.first)
            XCTAssertNotNil(first.person)
            XCTAssertTrue(first.consent == nil)
            XCTAssertEqual(primary.accounts.count, 1)
            try await primary.addRecovery(password: "")
            let kit = try XCTUnwrap(primary.recoveryCode)
            try await secondary.recover(item: kit, password: "")
            let restored = try XCTUnwrap(secondary.accounts.first)
            XCTAssertTrue(restored.id == first.id)
            try await secondary.newSession(synced: restored)
            let primaryKey = try XCTUnwrap(primary.vault?.keys[first.id])
            let secondaryKey = try XCTUnwrap(secondary.vault?.keys[first.id])
            XCTAssertNotEqual(try primaryKey.point, try secondaryKey.point)
            try await primary.refresh(force: true)
            try await primary.newSession(synced: first)
            XCTAssertEqual(primary.accounts.count, 1)
            let key = try XCTUnwrap(primary.vault?.keys[first.id])
            let local = try XCTUnwrap(AccountStore.shared.accounts().first {
                $0.serverUserId == first.account && $0.origin == first.address
            })
            XCTAssertTrue(local.isSignedIn)
            XCTAssertEqual(try key.point.count, 32)
            XCTAssertNil(primary.vault?.listBytes.range(of: Data((local.accessToken ?? "").utf8)))
            var phase = "read"
            do {
                let draft = try await primary.profileReview(first)
                XCTAssertFalse(draft.items.isEmpty)
                XCTAssertFalse(draft.main.isEmpty)
                phase = "opt in"
                try await primary.applyProfiles(draft, pin: "", accept: false)
                phase = "read participating"
                let active = try await primary.profileReview(first)
                XCTAssertTrue(active.active)
                phase = "detach"
                try await primary.chooseSeparate(active.account, pin: "")
                phase = "read detached"
                let detached = try await primary.profileReview(first)
                XCTAssertFalse(detached.active)
                XCTAssertFalse(detached.locals.isEmpty)
            } catch let error as SyncFailure {
                XCTFail("Profile step \(phase) did not complete: \(error)")
            } catch {
                XCTFail("Profile step \(phase) did not complete")
            }
            try await primary.removeFromSync(first)
            try await secondary.refresh(force: true)
            XCTAssertTrue(secondary.accounts.isEmpty)
            let left = try AccountStore.shared.account(local.localAccountId, onServer: local.serverId)
            XCTAssertFalse(left?.isSignedIn == true)
        } catch {
            try await deleteTestRecord(checkRemoval: false)
            throw error
        }
        try await deleteTestRecord(checkRemoval: true)
    }
    #endif

    #if !os(tvOS)
    func testCustomServiceBoundaryAndRefreshDecision() throws {
        let deployment = SyncServices(store: "https://storage.example.org/personal", relay: "https://relay.example.org",
                                      page: "https://page.example.org")
        XCTAssertNoThrow(try deployment.validate())
        var wrong = deployment
        wrong.page += "/path"
        XCTAssertThrowsError(try wrong.validate())
        wrong = deployment
        wrong.relay = "http://relay.example.org"
        XCTAssertThrowsError(try wrong.validate())
        let token: SyncJSON = ["status": 401, "title": "Rejected", "detail": "Expired",
                               "type": "https://example.org/problems/invalid_token"]
        XCTAssertTrue(try SyncRefresh.permitsKeySignIn(status: 401, response: token.syncData))
        XCTAssertFalse(try SyncRefresh.permitsKeySignIn(status: 403, response: token.syncData))
        var revoked = token
        revoked["type"] = "https://example.org/problems/session_expired"
        XCTAssertFalse(try SyncRefresh.permitsKeySignIn(status: 401, response: revoked.syncData))
    }

    func testPageAndGrantProjectionExcludeAccountSecretsAndAdmins() throws {
        var vault = try SyncVault.fresh()
        let key = try SyncSigningKey()
        let now = SyncPlatform.now
        let user: SyncJSON = ["account_id": "one", "name": "Example", "added_at": now, "role": "user",
                              "person_key": key.seed.syncEncoded,
                              "person_public_key": key.commitment.syncEncoded]
        var admin = user
        admin["account_id"] = "two"
        admin["role"] = "admin"
        let server: SyncJSON = ["server_id": "fixture", "sign_in": "key", "accounts": [user, admin],
                                "addresses": [["url": "https://example.org/base", "source": "reached"]]]
        var list = try vault.list
        list["servers"] = [server]
        let profile: SyncJSON = ["sync_id": "demo", "name": "Example", "pin": ["set": "1234"], "picture": "sha256:custom"]
        list["profiles"] = ["items": [profile]]
        vault.listBytes = try list.syncData
        let projection = try SyncPage.project(vault)
        let displayed = try projection.syncObjects("servers")[0].syncObjects("accounts")
        XCTAssertEqual(displayed.map { $0["canGrant"] as? Bool }, [true, false])
        let text = try String(decoding: projection.syncData, as: UTF8.self)
        for privateField in ["person_key", "wrap_secret", "pin", "sha256:custom", key.seed.syncEncoded] {
            XCTAssertFalse(text.contains(privateField))
        }
        let options = try SyncGrantTarget.choices([server])
        XCTAssertEqual(options.count, 1)
        let app = try SyncSigningKey().commitment
        let grant = try options[0].sign(for: "Example", key: app, time: 100)
        let fields = try grant.syncBytes("payload").syncObject
        XCTAssertEqual(try fields.syncNumber("exp"), 400)
        XCTAssertEqual(fields["origins"] as? [String], ["https://example.org"])
        XCTAssertEqual(try fields.syncBytes("app_key", 32), app)
        XCTAssertEqual(try grant.syncString("kid"), key.commitment.syncHash.prefix(16).syncEncoded)
        let message = try Data(("silo-sync-v2.grant." + grant.syncString("payload")).utf8)
        XCTAssertTrue(try SyncSigningKey.verify(grant.syncBytes("sig", 3_732), for: message, commitment: key.commitment))
        XCTAssertThrowsError(try SyncPage.selected([["serverId": "fixture", "accountId": "two"]], options: options))
        var passwordOnly = server
        passwordOnly["sign_in"] = "password"
        let addresses = try SyncGrantTarget.choices([passwordOnly])
        let share: SyncJSON = ["serverId": "fixture", "addressesOnly": true]
        XCTAssertEqual(try SyncPage.selected([share], options: addresses).count, 1)
        XCTAssertThrowsError(try SyncPage.selected([["serverId": "fixture", "addressesOnly": 1]], options: addresses))
        XCTAssertThrowsError(try SyncPage.selected([["serverId": "fixture", "addressesOnly": true,
                                                    "accountId": NSNull()]], options: addresses))
        XCTAssertEqual(try SyncSignIn.accountTime("2026-01-02T03:04:05.1Z"), "2026-01-02T03:04:05.100000Z")
    }
    #endif
}

#if os(iOS) && DEBUG && targetEnvironment(simulator)
extension AppleSyncTests {
    /// Exercise the phone's real sender with a synthetic TV speaking the
    /// public protocol. This peer runs in memory and cannot replace a saved
    /// phone account with the tokens it receives as a TV.
    @MainActor
    func testDisposableTVSetup() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SILO_SYNC_DEV_E2E"] == "1" && environment["SILO_SYNC_TV_CODE_FILE"] != nil)
        let path = try XCTUnwrap(environment["SILO_SYNC_TV_CODE_FILE"])
        let address = try XCTUnwrap(environment["SILO_SYNC_DEV_SERVER"])
        let code = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let join = try SyncJoin("silo://join#v1." + Data(address.utf8).syncEncoded + "." + code)
        let primary = try SyncStore(vault: .fresh(), persist: { _ in })
        try await primary.enable(at: "https://syncstore.dev.siloserver.org")
        var phase = "redeem"
        do {
            try await primary.newSession(link: join)
            let account = try XCTUnwrap(primary.accounts.first)
            let tv = try SyncRelay()
            let link = try await tv.start(directly: false)
            let receiving = Task { try await self.receiveTV(tv, account: account) }
            defer { receiving.cancel() }
            phase = "approve"
            let channel = try SyncRelay(scanned: link)
            let sender = try SyncTVSender(await channel.select(nil))
            let coordinator = sender.start(on: channel, store: primary)
            defer { Task { await coordinator.cancel() } }
            try await waitUntil("TV account chooser") {
                if case .pickAccounts = coordinator.state { return true }
                return false
            }
            guard case let .pickAccounts(name, sections) = coordinator.state, name == "Development TV",
                  let section = sections.first(where: { $0.server.verifiedServerId == account.server }),
                  let local = try AccountStore.shared.accounts(onServer: section.server.id).first(where: {
                      $0.serverUserId == account.account
                  }) else { throw SyncFailure.identity }
            await coordinator.pushSelected([.init(serverId: section.id, localAccountId: local.localAccountId)])
            try await waitUntil("TV code comparison", timeout: .seconds(30)) {
                if case .confirmMatch = coordinator.state { return true }
                return false
            }
            guard case let .confirmMatch(_, _, _, _, value, _, _) = coordinator.state,
                  !value.isEmpty else { throw SyncFailure.identity }
            await coordinator.confirmMatch()
            try await waitUntil("TV setup", timeout: .seconds(45)) {
                if case .finished = coordinator.state { return true }
                return false
            }
            guard case let .finished(signedIn, failed) = coordinator.state, signedIn.count == 1,
                  failed.isEmpty, !coordinator.missingInbox else { throw SyncFailure.unavailable }
            phase = "check session"
            let (slot, tvToken) = try await receiving.value
            let server = try SyncTransport(address)
            let me = try await server.request("GET", "/api/v2/account/me", headers: ["Authorization": "Bearer " + tvToken])
            XCTAssertTrue(try me.syncString("id") == account.account)
            XCTAssertEqual(primary.pairedTVs.count, 1)
            phase = "remove"
            try await primary.removeFromSync(account)
            XCTAssertTrue(primary.pendingNotices.isEmpty)
            XCTAssertTrue(primary.vault?.departures?.isEmpty == true)
            phase = "read inbox"
            let storage = try SyncTransport(slot.store)
            let entries = try await storage.request("GET", slot.path + "?after=0&v=2", headers: slot.reader)
            let entry = try XCTUnwrap(entries.syncObjects("entries").first)
            let opened = try SyncFrame(key: slot.key, salt: slot.inbox, label: "entry", inbox: true)
                .open(entry.syncBytes("entry", 2040))
            let scope = try SyncTVSlot.Scope(opened.1)
            XCTAssertTrue(scope.server == account.server && scope.account == account.account && scope.join == account.join)
            XCTAssertEqual(try opened.1.syncString("type"), "removeServer")
            try await storage.request("POST", slot.path + "/ack?v=2", headers: slot.reader,
                                      body: ["through": entry.syncNumber("position")])
            phase = "verify session revocation"
            do {
                try await server.request("GET", "/api/v2/account/me", headers: ["Authorization": "Bearer " + tvToken])
                XCTFail("TV session still active")
            } catch SyncFailure.server(401) {}
        } catch {
            try await primary.delete()
            if let failure = error as? SyncFailure { XCTFail("TV setup \(phase) failed: \(failure)") }
            else { XCTFail("TV setup \(phase) failed") }
            return
        }
        try await primary.delete()
    }

    @MainActor
    private func receiveTV(_ tv: SyncRelay, account: SyncAccount) async throws -> (SyncTVSlot, String) {
        let selected = try await tv.acceptSelection()
        let id = try Data.syncRandom(16).syncEncoded
        try await tv.send("hello", ["intent": "tv", "tvDeviceId": id, "state": "setup", "tvPlatform": "tvos",
                                    "supportedVersions": [2], "selectNonce": selected.syncEncoded, "tvName": "Development TV"])
        let push = try await tv.next("pushServer")
        let scope = try SyncTVSlot.Scope(push, serverKey: "serverIdentity")
        guard scope.server == account.server, scope.account == account.account, scope.join == account.join,
              try push.syncString("serverURL") == account.address else { throw SyncFailure.identity }
        let secret = try Data.syncRandom()
        let server = try SyncTransport(account.address)
        let headers = ["X-Silo-Device-Id": id, "X-Silo-Device-Name": "Development TV", "X-Silo-Device-Platform": "tvos"]
        let started = try await server.request("POST", "/api/v2/auth/device/start", headers: headers,
            body: ["device_name": "Development TV", "device_platform": "tvos", "binding": secret.syncHash.syncEncoded])
        try await tv.send("deviceStarted", ["serverURL": account.address, "userCode": started.syncString("user_code"),
            "matchCode": started.syncString("match_code"), "binding": secret.syncHash.syncEncoded])
        var bearer: String?
        for _ in 0..<5 {
            try await Task.sleep(for: .seconds(2))
            let answer = try await server.request("POST", "/api/v2/auth/device/poll", headers: headers,
                body: ["device_code": started.syncString("device_code"), "binding_secret": secret.syncEncoded])
            if answer["status"] as? String == "pending" { continue }
            guard answer["status"] as? String == "approved", let tokens = answer["tokens"] as? SyncJSON,
                  let user = tokens["user"] as? SyncJSON, user["id"] as? String == account.account
            else { throw SyncFailure.identity }
            bearer = try tokens.syncString("access_token")
            break
        }
        guard let bearer else { throw SyncFailure.unavailable }
        try await tv.send("serverResult", ["serverURL": account.address, "status": "signedIn"])
        let inbox = try await tv.next("tvInbox")
        var slot = try SyncTVSlot(id: id, store: inbox.syncString("storeURL"), inbox: inbox.syncBytes("inboxId", 32),
                                  key: inbox.syncBytes("inboxKey", 32), token: inbox.syncBytes("readerToken", 32),
                                  sessions: [], secrets: [:])
        try slot.refill()
        try await tv.send("tvFingerprints", ["fingerprints": slot.secrets.keys.sorted()])
        _ = try await tv.next("done")
        try await tv.finish()
        return (slot, bearer)
    }
}
#endif

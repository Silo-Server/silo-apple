import XCTest
@testable import Silo

/// Silo Sync v2 against the published vectors (silo-sync vectors/v2, the same
/// files as silo-server internal/appkeys/testdata/vectors/v2). Each family is
/// copied case by case into AppleSyncVectors.json.
final class SyncV2CryptoTests: XCTestCase {
    private func fixtures(_ family: String) throws -> [SyncJSON] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AppleSyncVectors", withExtension: "json"))
        return try Data(contentsOf: url).syncObject.syncObjects(family)
    }

    private func bytes(_ value: Any?) throws -> Data {
        try Data(syncEncoded: XCTUnwrap(value as? String))
    }

    func testSigningKeysAndCommitments() throws {
        var checked = 0
        for v in try fixtures("keys") {
            let name = try v.syncString("name")
            switch try v.syncString("type") {
            case "key":
                let key = try SyncSigningKey(seed: v.syncBytes("private_key", SyncCrypto.seedLength))
                XCTAssertEqual(key.commitment, try v.syncBytes("public_key", SyncCrypto.commitmentLength), name)
                XCTAssertEqual(key.kid, try v.syncString("kid"), name)
                XCTAssertEqual(SyncCrypto.kid(key.commitment), try v.syncString("kid"), name)
                checked += 1
            case "token-hash":
                XCTAssertEqual(try v.syncBytes("token").syncHash.syncEncoded, try v.syncString("token_hash"), name)
            case "public-key":
                XCTAssertFalse(v["valid"] as? Bool == true, name)
                XCTAssertThrowsError(try v.syncBytes("public_key", SyncCrypto.commitmentLength), name)
            default:
                XCTFail("unknown key case \(name)")
            }
        }
        XCTAssertEqual(checked, 3)
        XCTAssertThrowsError(try SyncSigningKey(seed: Data(count: 31)))
    }

    func testKDFOneBlockPerLabel() throws {
        let cases = try fixtures("kdf")
        XCTAssertEqual(cases.count, 22)
        for v in cases {
            let name = try v.syncString("name")
            if try v.syncString("type") == "app-key" {
                let key = try SyncCrypto.appKey(v.syncBytes("secret", 32))
                XCTAssertEqual(key.seed, try v.syncBytes("seed", 32), name)
                XCTAssertEqual(key.commitment, try v.syncBytes("public_key", 32), name)
                XCTAssertEqual(key.kid, try v.syncString("kid"), name)
                continue
            }
            let salt = try Data(syncEncoded: v["salt"] as? String ?? "")
            XCTAssertEqual(SyncCrypto.derive(try v.syncBytes("input"), salt, try v.syncString("label")),
                           try v.syncBytes("output", 32), name)
        }
    }

    func testStoreProofs() throws {
        let cases = try fixtures("store-proofs")
        XCTAssertEqual(cases.count, 3)
        for v in cases {
            let name = try v.syncString("name")
            if try v.syncString("type") == "passkey-proof" {
                let prf = try v.syncBytes("prf", 32)
                let record = try v.syncBytes("record_id", 16)
                let commitment = try v.syncBytes("pq_key", SyncCrypto.commitmentLength)
                XCTAssertEqual(try SyncCrypto.passkeyKey(prf, record: record).commitment, commitment, name)
                let input = try "silo-sync-v2.passkey.open.\(v.syncString("challenge")).\(record.syncEncoded)." +
                    "\(v.syncString("credential_id")).\(v.syncString("token_hash"))"
                XCTAssertEqual(input, try v.syncString("signing_input"), name)
                let published = try v.syncBytes("pq_sig", SyncCrypto.signatureLength)
                XCTAssertTrue(SyncCrypto.verify(published, of: Data(input.utf8), by: commitment), name)
                let own = try SyncCrypto.passkeyOpenProof(prf, record: record, challenge: v.syncString("challenge"),
                                                          credential: v.syncString("credential_id"),
                                                          tokenHash: v.syncString("token_hash"))
                XCTAssertTrue(SyncCrypto.verify(own, of: Data(input.utf8), by: commitment), name)
                XCTAssertFalse(SyncCrypto.verify(own, of: Data((input + "x").utf8), by: commitment), name)
                continue
            }
            let key = try SyncCrypto.appKey(v.syncBytes("app_secret", 32))
            XCTAssertEqual(key.seed, try v.syncBytes("seed", 32), name)
            XCTAssertEqual(key.commitment, try v.syncBytes("public_key", 32), name)
            XCTAssertEqual(key.kid, try v.syncString("kid"), name)
            let input = try Data(v.syncString("signing_input").utf8)
            let expected = try v.syncString("proof") == "opener"
                ? "silo-sync-v2.opener.\(v.syncString("challenge")).\(v.syncString("record_id"))"
                : "silo-sync-v2.open.\(v.syncString("challenge")).\(v.syncString("record_id"))."
            XCTAssertTrue(try v.syncString("signing_input").hasPrefix(expected), name)
            XCTAssertTrue(SyncCrypto.verify(try v.syncBytes("sig"), of: input, by: key.commitment), name)
            XCTAssertTrue(SyncCrypto.verify(try key.sign(input), of: input, by: key.commitment), name)
        }
    }

    func testPasskeyApproval() throws {
        for v in try fixtures("passkey-approval") {
            let name = try v.syncString("name")
            let scope = try SyncPasskeyApproval(server: v.syncString("server_id"), account: v.syncString("account_id"),
                                                personKid: v.syncString("person_key_id"))
            let credential = try v.syncBytes("credential_id")
            let prf = try v.syncBytes("prf", 32)
            let record = try v.syncBytes("record_id", 16)
            let key = try v.syncBytes("key", 32)
            XCTAssertEqual(try scope.tag(credential: credential), try v.syncString("tag"), name)
            let binding = try scope.binding(credential: credential, prf: prf, record: record)
            XCTAssertEqual(binding["key"] as? String, key.syncEncoded, name)
            XCTAssertEqual(binding["tag"] as? String, try v.syncString("tag"), name)
            XCTAssertNil(try scope.retirement(credential: credential)["key"], name)
            XCTAssertEqual(try SyncSigningKey(seed: v.syncBytes("seed", 32)).commitment, key, name)
            let input = try SyncPasskeyApproval.input(purpose: v.syncString("purpose"), scope: scope,
                                                      deviceKey: v.syncString("device_key"),
                                                      challenge: v.syncString("challenge"),
                                                      replyKey: v.syncString("reply_key"))
            XCTAssertEqual(String(decoding: input, as: UTF8.self), try v.syncString("input"), name)
            let published = try v.syncBytes("sig", SyncCrypto.signatureLength)
            XCTAssertEqual(SyncCrypto.verify(published, of: input, by: key), v["valid"] as? Bool == true, name)
            let own = try scope.approve(purpose: v.syncString("purpose"), deviceKey: v.syncString("device_key"),
                                        challenge: v.syncString("challenge"), replyKey: v.syncString("reply_key"),
                                        credential: credential, prf: prf, record: record)
            XCTAssertEqual(own["tag"] as? String, try v.syncString("tag"), name)
            XCTAssertTrue(SyncCrypto.verify(try bytes(own["sig"]), of: input, by: key), name)
            XCTAssertThrowsError(try SyncPasskeyApproval.input(purpose: "enroll", scope: scope,
                                                               deviceKey: v.syncString("device_key"),
                                                               challenge: v.syncString("challenge"),
                                                               replyKey: v.syncString("reply_key")), name)
        }
    }

    func testSignedMessageEnvelopes() throws {
        let cases = try fixtures("signed-messages")
        XCTAssertEqual(cases.count, 11)
        for v in cases {
            let name = try v.syncString("name")
            let purpose = try v.syncString("purpose")
            let envelope = try XCTUnwrap(v["envelope"] as? SyncJSON, name)
            let payload = try envelope.syncString("payload")
            let input = Data("silo-sync-v2.\(purpose).\(payload)".utf8)
            let verifyKey: Data
            if purpose == "enroll" || purpose == "redeem" {
                let body = try XCTUnwrap(v["body"] as? SyncJSON, name)
                verifyKey = try body.syncBytes("person_key", 32)
                XCTAssertEqual(verifyKey, try v.syncBytes("signer_public_key", 32), name)
            } else {
                verifyKey = try v.syncBytes("verify_key", 32)
            }
            let sig = try bytes(envelope["sig"])
            let kidMatches = envelope["kid"] as? String == SyncCrypto.kid(verifyKey)
            let signatureMatches = SyncCrypto.verify(sig, of: input, by: verifyKey)
            var deviceMatches = true
            if let deviceSig = envelope["device_sig"] as? String {
                let device = try Data(syncEncoded: payload).syncObject.syncBytes("device_key", 32)
                deviceMatches = SyncCrypto.verify(try Data(syncEncoded: deviceSig), of: input, by: device)
            }
            guard v["valid"] as? Bool == true else {
                switch try v.syncString("error") {
                case "kid_mismatch": XCTAssertFalse(kidMatches, name)
                case "device_signature_invalid": XCTAssertFalse(deviceMatches, name)
                default: XCTAssertFalse(signatureMatches, name)
                }
                continue
            }
            XCTAssertEqual(String(decoding: input, as: UTF8.self), try v.syncString("signing_input"), name)
            XCTAssertTrue(kidMatches && signatureMatches && deviceMatches, name)
            // This client signs the same input with the same keys; ML-DSA here is hedged, so the bytes differ.
            let signer = try SyncSigningKey(seed: v.syncBytes("signer_private_key", 32))
            XCTAssertEqual(signer.commitment, try v.syncBytes("signer_public_key", 32), name)
            XCTAssertTrue(SyncCrypto.verify(try signer.sign(input), of: input, by: verifyKey), name)
            if v["device_private_key"] != nil {
                let device = try SyncSigningKey(seed: v.syncBytes("device_private_key", 32))
                XCTAssertEqual(device.commitment, try v.syncBytes("device_public_key", 32), name)
            }
        }
    }

    func testSignatureFieldIsVerificationKeyThenSignature() throws {
        let key = try SyncSigningKey.generate()
        let other = try SyncSigningKey.generate()
        let message = Data("silo-sync-v2.sign-in.payload".utf8)
        let signature = try key.sign(message)
        XCTAssertEqual(signature.count, SyncCrypto.signatureLength)
        XCTAssertEqual(signature.prefix(SyncCrypto.verificationKeyLength), key.verificationKey)
        XCTAssertTrue(SyncCrypto.verify(signature, of: message, by: key.commitment))
        XCTAssertFalse(SyncCrypto.verify(signature, of: message, by: other.commitment))
        XCTAssertFalse(SyncCrypto.verify(signature.dropLast(), of: message, by: key.commitment))
        var flipped = signature
        flipped[flipped.count - 1] ^= 1
        XCTAssertFalse(SyncCrypto.verify(flipped, of: message, by: key.commitment))
        // A signature by another key with this key's VK attached fails the ML-DSA check.
        let forged = key.verificationKey + (try other.sign(message)).dropFirst(SyncCrypto.verificationKeyLength)
        XCTAssertFalse(SyncCrypto.verify(Data(forged), of: message, by: key.commitment))
    }

    func testSealingToAPublicKeyAndWrappingTheListKey() throws {
        let recipient = try SyncKEMKey.generate()
        XCTAssertEqual(recipient.publicKey.count, SyncCrypto.kemPublicKeyLength)
        XCTAssertEqual(try SyncKEMKey(seed: recipient.seed).publicKey, recipient.publicKey)
        let challenge = try Data.syncRandom()
        let reply = try SyncCrypto.seal(Data("{}".utf8), to: recipient.publicKey, salt: challenge, label: "silo-sync-v2.reply")
        XCTAssertEqual(try SyncCrypto.unseal(reply, with: recipient, salt: challenge), Data("{}".utf8))
        XCTAssertThrowsError(try SyncCrypto.unseal(reply, with: SyncKEMKey.generate(), salt: challenge))

        let record = try Data.syncRandom(16)
        let listKey = try Data.syncRandom()
        let secret = try Data.syncRandom()
        let wrapped = try SyncCrypto.wrap(listKey, for: recipient.publicKey, record: record, epoch: 3, secret: secret)
        XCTAssertEqual(wrapped.count, SyncCrypto.wrappedLength)
        XCTAssertEqual(try SyncCrypto.unseal(wrapped, with: recipient, salt: record, wrap: (secret, 3)), listKey)
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped, with: recipient, salt: record, wrap: (secret, 4)))
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped, with: recipient, salt: record, wrap: (Data.syncRandom(), 3)))
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped, with: recipient, salt: Data.syncRandom(16), wrap: (secret, 3)))
        XCTAssertThrowsError(try SyncCrypto.unseal(wrapped.dropLast(), with: recipient, salt: record, wrap: (secret, 3)))
    }

    func testWrappingKeysMustBeReducedModQ() throws {
        let key = try SyncKEMKey.generate().publicKey
        XCTAssertTrue(SyncCrypto.isKEMPublicKey(key))
        XCTAssertNoThrow(try SyncCrypto.kemPublicKey(key.syncEncoded))
        var unreduced = key
        unreduced[unreduced.startIndex] = 0xFF
        unreduced[unreduced.startIndex + 1] |= 0x0F
        XCTAssertFalse(SyncCrypto.isKEMPublicKey(unreduced))
        XCTAssertThrowsError(try SyncCrypto.kemPublicKey(unreduced.syncEncoded))
        XCTAssertThrowsError(try SyncCrypto.wrap(Data(count: 32), for: unreduced, record: Data(count: 16), epoch: 1,
                                                 secret: Data(count: 32)))
        XCTAssertFalse(SyncCrypto.isKEMPublicKey(key.dropLast()))
        // A v1 P-256 point is the wrong length and is refused, never used.
        XCTAssertThrowsError(try SyncCrypto.kemPublicKey(Data(repeating: 4, count: 65).syncEncoded))
    }

    func testDeviceKeyKeepsOnlyItsSeed() throws {
        let key = try SyncDeviceKey()
        let saved = try JSONEncoder().encode(key)
        let object = try saved.syncObject
        XCTAssertEqual(Set(object.keys), ["seed"])
        let restored = try JSONDecoder().decode(SyncDeviceKey.self, from: saved)
        XCTAssertEqual(try restored.commitment, try key.commitment)
        XCTAssertEqual(try restored.kid, SyncCrypto.kid(try key.commitment))
        let message = Data("silo-sync-v2.sign-in.x".utf8)
        XCTAssertTrue(SyncCrypto.verify(try restored.sign(message), of: message, by: try key.commitment))
        XCTAssertNotEqual(try SyncDeviceKey().commitment, try key.commitment)
    }

    #if !os(tvOS)
    func testAcceptsV2AndOnlyAnEmptyLegacySnapshot() throws {
        let vault = try SyncVault.fresh()
        XCTAssertEqual(vault.format, SyncVault.currentFormat)
        let saved = try JSONEncoder().encode(vault)
        XCTAssertEqual(try saved.syncObject["format"] as? Int, 2)
        XCTAssertEqual(try SyncVault.decode(saved).id, vault.id)
        // A v1 snapshot (no format) and one from a newer build are refused as
        // they are: no reset, no migration, nothing written in their place.
        var legacy = try saved.syncObject
        legacy["format"] = nil
        let pristine = try SyncVault.decode(legacy.syncData)
        XCTAssertEqual(pristine.format, SyncVault.currentFormat)
        XCTAssertEqual(pristine.id, vault.id)
        XCTAssertEqual(pristine.listBytes, vault.listBytes)
        var unknown = legacy
        unknown["other"] = true
        var work = legacy
        var changed = try vault.list
        changed["version"] = 2
        work["listBytes"] = try changed.syncData.base64EncodedString()
        legacy["keys"] = ["s/a": ["enclave": true, "reference": Data(count: 8).base64EncodedString()]]
        var newer = try saved.syncObject
        newer["format"] = 3
        for snapshot in [legacy, newer, unknown, work] {
            let bytes = try snapshot.syncData
            XCTAssertThrowsError(try SyncVault.decode(bytes)) { error in
                XCTAssertEqual(error as? SyncFailure, .unsupported)
            }
            XCTAssertEqual(try snapshot.syncData, bytes)
        }
    }

    func testRetirementRequiresACompleteServerKeyList() throws {
        let kid = try Data.syncRandom(16).syncEncoded
        var listed: SyncJSON = ["devices": [SyncJSON]()]
        XCTAssertTrue(try SyncStore.personKeyGone(kid, in: listed))
        listed["person_key"] = ["kid": kid]
        XCTAssertFalse(try SyncStore.personKeyGone(kid, in: listed))
        listed["person_key"] = ["kid": try Data.syncRandom(16).syncEncoded]
        XCTAssertTrue(try SyncStore.personKeyGone(kid, in: listed))
        for invalid in [NSNull(), ["kid": "invalid"], SyncJSON()] as [Any] {
            listed["person_key"] = invalid
            XCTAssertThrowsError(try SyncStore.personKeyGone(kid, in: listed))
        }
        XCTAssertThrowsError(try SyncStore.personKeyGone(kid, in: [:]))
    }

    func testOnlyTheV2SuitesAreAccepted() throws {
        let current: SyncJSON = ["state": "available", "protocol": "silo-sync-v2",
                                 "signature_suites": ["ML-DSA-44-SHA256-KID"],
                                 "sealed_reply_suites": ["MLKEM768-HKDF-SHA256-AES256GCM"]]
        XCTAssertNoThrow(try SyncSignIn.requireSuites(current))
        XCTAssertFalse(SyncSignIn.offersApproval(current))
        var approval = current
        approval["signature_suites"] = ["ML-DSA-44-SHA256-KID", "ML-DSA-44-PASSKEY-APPROVAL-V1"]
        XCTAssertTrue(SyncSignIn.offersApproval(approval))
        let refused: [(String, Any?)] = [
            ("protocol", nil), ("protocol", "silo-sync-v1"),
            ("signature_suites", ["ES256"]), ("sealed_reply_suites", ["P256-HKDF-SHA256-AES256GCM"]),
            ("signature_suites", nil),
        ]
        for (field, value) in refused {
            var capability = current
            capability[field] = value
            XCTAssertThrowsError(try SyncSignIn.requireSuites(capability), field) { error in
                XCTAssertEqual(error as? SyncFailure, .unsupported)
            }
        }
    }

    func testLargeGrantAnswersTravelInOrderedPieces() throws {
        let small: [SyncJSON] = [["serverId": "s", "name": "Example", "addresses": ["https://example.org"]]]
        let single = try SyncStore.grantFrames(small, id: "g1")
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0]["id"] as? String, "g1")
        XCTAssertNotNil(single[0]["servers"])

        let grant: SyncJSON = ["kid": "k", "payload": "p", "sig": String(repeating: "A", count: 4976)]
        let large = (0..<8).map { index -> SyncJSON in
            ["serverId": "s", "accountId": String(index), "name": "Example", "addresses": ["https://example.org"], "grant": grant]
        }
        let pieces = try SyncStore.grantFrames(large)
        XCTAssertGreaterThan(pieces.count, 1)
        var joined = Data()
        for (index, piece) in pieces.enumerated() {
            XCTAssertEqual(piece["index"] as? Int, index)
            XCTAssertEqual(piece["count"] as? Int, pieces.count)
            XCTAssertNil(piece["servers"])
            XCTAssertNil(piece["id"])
            let data = try piece.syncBytes("data")
            XCTAssertTrue(index + 1 == pieces.count ? data.count <= 8192 : data.count == 8192)
            joined += data
        }
        XCTAssertEqual(try joined.syncObject.syncData, try (["servers": large] as SyncJSON).syncData)

        let oversized = (0..<40).map { index -> SyncJSON in
            ["serverId": "s", "accountId": String(index), "grant": grant]
        }
        XCTAssertThrowsError(try SyncStore.grantFrames(oversized)) { error in
            XCTAssertEqual(error as? SyncFailure, .tooLarge)
        }
    }

    private struct Fixture {
        var state: SyncVault
        let remote: SyncVault.Remote
        let person: SyncSigningKey
        let credential: Data
        let now: String
    }

    /// A hosted vault whose list holds one passkey opener and the given accounts.
    private func fixture(_ members: [(id: String, role: String?)]) throws -> Fixture {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16), token: .syncRandom(),
                                          wrappingKey: SyncKEMKey.generate().seed, listKey: .syncRandom(), epoch: 1, version: 1)
        let person = try SyncSigningKey.generate()
        let credential = try Data.syncRandom(20)
        let now = SyncPlatform.now
        var list = try state.list
        list["devices"] = [try remote.device(state.id)]
        list["openers"] = [["type": "passkey", "id": credential.syncEncoded, "added_at": now,
                            "public_key": try SyncKEMKey.generate().publicKey.syncEncoded]]
        list["servers"] = [["server_id": "s", "name": "Example", "sign_in": "key", "added_at": now,
                            "addresses": [["url": "https://example.org", "source": "reached", "seen_at": now]],
                            "accounts": members.map { member -> SyncJSON in
                                var entry: SyncJSON = ["account_id": member.id, "added_at": now,
                                                       "person_key": person.seed.syncEncoded,
                                                       "person_public_key": person.commitment.syncEncoded]
                                entry["role"] = member.role
                                return entry
                            }] as SyncJSON]
        try state.adopt(list, remote: remote)
        return Fixture(state: state, remote: remote, person: person, credential: credential, now: now)
    }

    @MainActor
    func testRestoreApprovalScopeIsFixedWhenThePasskeyOpensTheRecord() throws {
        let f = try fixture([("admin", "admin"), ("user", "user"), ("late", "admin")])
        // The passkey's own list held "admin" and "user". "late" arrived with a local import.
        var opened = try f.state.list
        var rows = try opened.syncObjects("servers")
        rows[0]["accounts"] = try rows[0].syncObjects("accounts").filter { $0["account_id"] as? String != "late" }
        opened["servers"] = rows
        let snapshot = SyncApprovalMembership.admins(in: opened)
        XCTAssertEqual(snapshot.map(\.account), ["admin"])

        let store = SyncStore(vault: f.state, persist: { _ in })
        let admin = try XCTUnwrap(store.accounts.first { $0.account == "admin" })
        let user = try XCTUnwrap(store.accounts.first { $0.account == "user" })
        let late = try XCTUnwrap(store.accounts.first { $0.account == "late" })
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "introduce", pendingKey: false))

        let prf = try Data.syncRandom()
        func hold(record: Data? = nil, expires: ContinuousClock.Instant = .now.advanced(by: SyncApprovalSecret.lifetime)) {
            store.holdApprovalSecret(.init(prf: prf, credential: f.credential, record: record ?? f.remote.record,
                                           memberships: snapshot, expires: expires))
        }
        hold()
        XCTAssertNil(store.passkeyApproval(for: user, purpose: "introduce", pendingKey: false))
        XCTAssertNil(store.passkeyApproval(for: late, purpose: "introduce", pendingKey: false))
        // A sign-in carries an approval only for a key that still waits.
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "sign-in", pendingKey: false))
        XCTAssertNotNil(store.passkeyApproval(for: admin, purpose: "sign-in", pendingKey: true))
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "enroll", pendingKey: true))

        let sign = try XCTUnwrap(store.passkeyApproval(for: admin, purpose: "introduce", pendingKey: false))
        let device = try SyncDeviceKey().commitment.syncEncoded
        let challenge = try Data.syncRandom().syncEncoded
        let reply = try SyncKEMKey.generate().publicKey.syncEncoded
        let approval = try XCTUnwrap(sign("introduce", device, challenge, reply))
        let scope = try SyncPasskeyApproval(server: "s", account: "admin", personKid: f.person.kid)
        let key = try XCTUnwrap(scope.binding(credential: f.credential, prf: prf, record: f.remote.record)["key"] as? String)
        let input = try SyncPasskeyApproval.input(purpose: "introduce", scope: scope, deviceKey: device,
                                                  challenge: challenge, replyKey: reply)
        XCTAssertEqual(Set(approval.keys), ["tag", "sig"])
        XCTAssertEqual(approval["tag"] as? String, try scope.tag(credential: f.credential))
        XCTAssertTrue(SyncCrypto.verify(try bytes(approval["sig"]), of: input, by: try Data(syncEncoded: key)))
        // The signer is fixed to its purpose.
        XCTAssertNil(try sign("sign-in", device, challenge, reply))

        // Each check runs again at signing time, so a retry can't use a changed membership.
        var changed = f.state
        var list = try changed.list
        list["openers"] = [SyncJSON]()
        changed.listBytes = try list.syncData
        try store.save(changed)
        XCTAssertNil(try sign("introduce", device, challenge, reply))
        list = try f.state.list
        rows = try list.syncObjects("servers")
        var accounts = try rows[0].syncObjects("accounts")
        accounts[0]["person_public_key"] = try SyncSigningKey.generate().commitment.syncEncoded
        rows[0]["accounts"] = accounts
        list["servers"] = rows
        changed.listBytes = try list.syncData
        try store.save(changed)
        XCTAssertNil(try sign("introduce", device, challenge, reply))
        try store.save(f.state)
        XCTAssertNotNil(try sign("introduce", device, challenge, reply))

        hold(record: try .syncRandom(16))
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "introduce", pendingKey: false))
        hold(expires: .now.advanced(by: .seconds(-1)))
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "introduce", pendingKey: false))
        XCTAssertNil(store.approvalSecret)
        hold()
        store.discardApprovalSecret()
        XCTAssertNil(try sign("introduce", device, challenge, reply))
    }

    func testOnlyARecordedPasskeyRemovalQueuesRetirements() throws {
        var f = try fixture([("admin", "admin"), ("user", "user"), ("unknown", nil)])
        var list = try f.state.list
        // An opener missing from a read, and an account leaving, retire nothing.
        list["openers"] = [SyncJSON]()
        var reduced = list
        var rows = try reduced.syncObjects("servers")
        rows[0]["accounts"] = try rows[0].syncObjects("accounts").filter { $0["account_id"] as? String != "user" }
        reduced["servers"] = rows
        try f.state.adopt(reduced, remote: f.remote)
        XCTAssertNil(f.state.passkeyRetirements)

        // The removal record of a passkey owes a retirement per membership that
        // isn't a plain user.
        var next = list
        var removed = next.mergeMap("removed")
        removed["openers"] = [["id": "passkey/" + f.credential.syncEncoded, "at": f.now]]
        next["removed"] = removed
        try f.state.adopt(next, remote: f.remote)
        let tasks = try XCTUnwrap(f.state.passkeyRetirements)
        XCTAssertEqual(Set(tasks.map(\.account)), ["admin", "unknown"])
        XCTAssertTrue(tasks.allSatisfy {
            $0.credential == f.credential.syncEncoded && $0.commitment == f.person.commitment.syncEncoded &&
                $0.personKid == f.person.kid && $0.server == "s" && $0.join == f.now && $0.serverJoin == f.now
        })
        // Seen once, queued once.
        try f.state.adopt(next, remote: f.remote)
        XCTAssertEqual(f.state.passkeyRetirements?.count, 2)

        var g = try fixture([("admin", "admin"), ("held", "admin")])
        g.state.keys["s/held"] = try SyncDeviceKey()
        let before = try SyncAccount.all(g.state.list.syncObjects("servers"))
        var departing = try g.state.list
        rows = try departing.syncObjects("servers")
        rows[0]["accounts"] = try rows[0].syncObjects("accounts").filter { $0["account_id"] as? String != "held" }
        departing["servers"] = rows
        removed = departing.mergeMap("removed")
        removed["openers"] = [["id": "passkey/" + g.credential.syncEncoded, "at": g.now]]
        departing["removed"] = removed
        try g.state.adopt(departing, remote: g.remote)
        XCTAssertEqual(Set(g.state.passkeyRetirements?.map(\.account) ?? []), ["admin", "held"])
        // The membership that left in the same read is retired by its departure.
        let held = try XCTUnwrap(g.state.passkeyRetirements?.first { $0.account == "held" })
        XCTAssertTrue(held.covers(try XCTUnwrap(before.first { $0.account == "held" })))
        XCTAssertFalse(held.covers(try XCTUnwrap(before.first { $0.account == "admin" })))
    }

    @MainActor
    func testDemotionAndPasskeyRemovalInOneReadKeepTheAdminRetirement() throws {
        var f = try fixture([("held", "admin")])
        f.state.keys["s/held"] = try SyncDeviceKey()
        var list = try f.state.list
        var servers = try list.syncObjects("servers")
        var members = try servers[0].syncObjects("accounts")
        members[0]["role"] = "user"
        servers[0]["accounts"] = members
        list["servers"] = servers
        var removed = list.mergeMap("removed")
        removed["openers"] = [["id": "passkey/" + f.credential.syncEncoded, "at": f.now]]
        list["removed"] = removed
        try f.state.adopt(list, remote: f.remote)
        XCTAssertEqual(f.state.passkeyRetirements?.map(\.personKid), [f.person.kid])
    }

    @MainActor
    func testDeletionWaitsUntilEveryPasskeyRetirementIsConfirmed() async throws {
        let f = try fixture([("admin", "admin")])
        let store = SyncStore(vault: f.state, persist: { _ in })
        var methods = [String]()
        store.recordRequest = { _, method, _, _ in
            methods.append(method)
            return [:]
        }
        do {
            try await store.delete()
            XCTFail("the record must stay until the approval tag is retired")
        } catch {}
        XCTAssertFalse(methods.contains("DELETE"))
        XCTAssertNil(store.vault?.uncertainDelete)
        let task = try XCTUnwrap(store.vault?.passkeyRetirements?.first)
        XCTAssertEqual(task.account, "admin")
        XCTAssertEqual(task.credential, f.credential.syncEncoded)
        XCTAssertNotNil(store.vault?.remote)
    }

    @MainActor
    func testPendingApprovalKeySurvivesOfflineRetryAndRejectsOtherKeysJoinsOrActiveSessions() throws {
        var f = try fixture([("admin", "admin"), ("other", "admin")])
        let accounts = try SyncAccount.all(f.state.list.syncObjects("servers"))
        let admin = try XCTUnwrap(accounts.first { $0.account == "admin" })
        let other = try XCTUnwrap(accounts.first { $0.account == "other" })
        let pending = try SyncDeviceKey()
        let differentKey = try SyncDeviceKey()

        f.state.keys[admin.id] = pending
        try f.state.recordPendingApprovalKey(pending, for: admin)
        f.state.restoration = [admin.id: .init(join: admin.join, status: .approval)]
        // A transient retry error overwrites restoration status to `.offline`;
        // eligibility for the exact same pending key, account and join survives,
        // including across vault encode/decode.
        f.state.restoration?[admin.id] = .init(join: admin.join, status: .offline)
        let persisted = try SyncVault.decode(JSONEncoder().encode(f.state))
        XCTAssertTrue(persisted.isPendingApprovalKey(pending, for: admin))
        XCTAssertFalse(persisted.isPendingApprovalKey(differentKey, for: admin))
        XCTAssertFalse(persisted.isPendingApprovalKey(pending, for: other))

        let store = SyncStore(vault: persisted, persist: { _ in })
        let prf = try Data.syncRandom()
        let snapshot = SyncApprovalMembership.admins(in: try persisted.list)
        store.holdApprovalSecret(.init(prf: prf, credential: f.credential, record: f.remote.record,
                                       memberships: snapshot, expires: .now.advanced(by: SyncApprovalSecret.lifetime)))

        // Still eligible on sign-in while status is `.offline`.
        let sign = try XCTUnwrap(store.passkeyApproval(for: admin, purpose: "sign-in", device: pending))
        let challenge = try Data.syncRandom().syncEncoded
        let reply = try SyncKEMKey.generate().publicKey.syncEncoded
        XCTAssertNotNil(try sign("sign-in", try pending.commitment.syncEncoded, challenge, reply))
        // Rejects a different device key commitment even at signing time.
        XCTAssertNil(try sign("sign-in", try differentKey.commitment.syncEncoded, challenge, reply))
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "sign-in", device: differentKey))
        XCTAssertNil(store.passkeyApproval(for: other, purpose: "sign-in", device: pending))

        // Different join timestamp on the same account is not eligible.
        var rejoined = persisted
        var list = try rejoined.list
        var rows = try list.syncObjects("servers")
        var members = try rows[0].syncObjects("accounts")
        members[0]["added_at"] = "2099-01-01T00:00:00.000Z"
        rows[0]["accounts"] = members
        list["servers"] = rows
        rejoined.listBytes = try list.syncData
        let rejoinedAdmin = try XCTUnwrap(SyncAccount.all(rejoined.list.syncObjects("servers")).first { $0.account == "admin" })
        XCTAssertFalse(rejoined.isPendingApprovalKey(pending, for: rejoinedAdmin))

        // Signing-time recheck rejects once promoted to an active session or cleared.
        var promoted = persisted
        promoted.sessionEpochs = [admin.id: UUID()]
        XCTAssertFalse(promoted.isPendingApprovalKey(pending, for: admin))
        try store.save(promoted)
        XCTAssertNil(try sign("sign-in", try pending.commitment.syncEncoded, challenge, reply))
        XCTAssertNil(store.passkeyApproval(for: admin, purpose: "sign-in", device: pending))

        var cleared = persisted
        cleared.clearPendingApprovalKey(admin.id)
        XCTAssertNil(cleared.pendingApprovalKeys)
        XCTAssertFalse(cleared.isPendingApprovalKey(pending, for: admin))

        // Pre-upgrade vault already in `.approval` keeps eligibility only for its stored key.
        var legacy = persisted
        legacy.pendingApprovalKeys = nil
        legacy.restoration = [admin.id: .init(join: admin.join, status: .approval)]
        XCTAssertTrue(legacy.isPendingApprovalKey(pending, for: admin))
        XCTAssertFalse(legacy.isPendingApprovalKey(differentKey, for: admin))
    }
    #endif
}

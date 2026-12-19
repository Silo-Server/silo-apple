#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncPasskeyApprovalTests: XCTestCase {
    func testV2AndPasskeySupportAreCheckedIndependently() throws {
        let base: SyncJSON = [
            "state": "available", "server_id": "server", "protocol": "silo-sync-v2",
            "sign_in": true, "app_codes": true, "introduce": true,
            "signature_suites": ["ML-DSA-44-SHA256-KID"],
            "sealed_reply_suites": ["MLKEM768-HKDF-SHA256-AES256GCM"]
        ]
        for purpose in ["introduce", "sign-in", "redeem"] {
            try SyncSignIn.requireCapability(base, server: "server", purpose: purpose)
        }
        XCTAssertThrowsError(try SyncSignIn.requireCapability(base, server: "other", purpose: "introduce"))
        for key in ["protocol", "signature_suites", "sealed_reply_suites", "introduce"] {
            var invalid = base
            invalid[key] = nil
            XCTAssertThrowsError(try SyncSignIn.requireCapability(invalid, server: "server", purpose: "introduce"))
        }
        var advertised = base
        XCTAssertFalse(try SyncPasskeyApproval.requiresBinding(base, previouslySupported: false))
        XCTAssertThrowsError(try SyncPasskeyApproval.requiresBinding(base, previouslySupported: true))
        XCTAssertFalse(SyncPasskeyApproval.supported(advertised))
        advertised["signature_suites"] = ["ML-DSA-44-PASSKEY-APPROVAL-V1"]
        XCTAssertFalse(SyncPasskeyApproval.supported(advertised))
        advertised["signature_suites"] = ["ML-DSA-44-SHA256-KID", "ML-DSA-44-PASSKEY-APPROVAL-V1"]
        XCTAssertTrue(SyncPasskeyApproval.supported(advertised))
        XCTAssertTrue(try SyncPasskeyApproval.requiresBinding(advertised, previouslySupported: true))
        advertised["protocol"] = "silo-sync-v1"
        XCTAssertThrowsError(try SyncPasskeyApproval.requiresBinding(advertised, previouslySupported: false))
        XCTAssertFalse(SyncPasskeyApproval.supported(advertised))
        XCTAssertThrowsError(try SyncSignIn.requireCapability(advertised, server: "server", purpose: "introduce"))
    }

    func testSharedApprovalVectors() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "AppleSyncVectors", withExtension: "json"))
        let cases = try Data(contentsOf: url).syncObject.syncObjects("passkey-approval")
        XCTAssertFalse(cases.isEmpty)
        for v in cases {
            let binding = try SyncPasskeyApproval.Binding(server: v.syncString("server_id"), account: v.syncString("account_id"),
                personKeyID: v.syncString("person_key_id"), credential: v.syncBytes("credential_id"))
            let signer = try SyncPasskeyApproval.Signer(binding: binding, record: v.syncBytes("record_id"), secret: v.syncBytes("prf"))
            XCTAssertEqual(binding.tag, try v.syncString("tag"))
            XCTAssertEqual(signer.key.seed, try v.syncBytes("seed"))
            XCTAssertEqual(signer.key.commitment, try v.syncBytes("key"))
            let input = try binding.input(purpose: v.syncString("purpose"), device: v.syncBytes("device_key"),
                                          challenge: v.syncBytes("challenge"), reply: v.syncBytes("reply_key"))
            XCTAssertEqual(input, try Data(v.syncString("input").utf8))
            XCTAssertEqual(SyncSigningKey.verify(try v.syncBytes("sig"), for: input, commitment: signer.key.commitment),
                           try XCTUnwrap(v["valid"] as? Bool))
            let revocation = binding.body(key: nil)
            XCTAssertEqual(Set(revocation.keys), ["person_key_id", "tag"])
        }
    }

    func testApprovalIsInsideBothSignaturesAndBoundToOneChallenge() throws {
        let person = try SyncSigningKey()
        let device = try SyncDeviceKey()
        let reply = try SyncKEMKey()
        let challenge = try Data.syncRandom()
        let credential = try Data.syncRandom()
        let binding = try SyncPasskeyApproval.Binding(server: "s", account: "4",
            personKeyID: person.commitment.syncHash.prefix(16).syncEncoded, credential: credential)
        let signer = try SyncPasskeyApproval.Signer(binding: binding, record: .syncRandom(16), secret: .syncRandom())
        func body(_ purpose: String, approving: Bool) throws -> SyncJSON {
            try SyncSignIn.signedBody(server: "s", origin: "https://home.example", purpose: purpose, timestamp: 12,
                                      challenge: challenge, reply: reply, person: person, device: device, code: nil,
                                      approval: approving ? signer : nil)
        }
        for purpose in ["introduce", "sign-in"] {
            let envelope = try body(purpose, approving: true)
            XCTAssertLessThanOrEqual(try envelope.syncData.count, 32 * 1024)
            let input = try Data(("silo-sync-v2." + purpose + "." + envelope.syncString("payload")).utf8)
            let point = try device.point
            let payload = try envelope.syncBytes("payload").syncObject
            XCTAssertEqual(try payload.syncBytes("reply_key"), reply.publicKey)
            let proof = try XCTUnwrap(payload["passkey_approval"] as? SyncJSON)
            XCTAssertEqual(Set(proof.keys), ["tag", "sig"])
            XCTAssertEqual(try proof.syncString("tag"), binding.tag)
            XCTAssertNotEqual(try proof.syncString("tag"), credential.syncEncoded)
            let sig = try proof.syncBytes("sig")
            func verify(_ challenge: Data) throws -> Bool {
                let bytes = try binding.input(purpose: purpose, device: point, challenge: challenge, reply: reply.publicKey)
                return SyncSigningKey.verify(sig, for: bytes, commitment: signer.key.commitment)
            }
            XCTAssertTrue(try verify(challenge))
            XCTAssertFalse(try verify(.syncRandom()))
            if purpose == "introduce" {
                XCTAssertTrue(SyncSigningKey.verify(try envelope.syncBytes("sig"), for: input, commitment: person.commitment))
                XCTAssertTrue(SyncSigningKey.verify(try envelope.syncBytes("device_sig"), for: input, commitment: point))
            } else {
                XCTAssertTrue(SyncSigningKey.verify(try envelope.syncBytes("sig"), for: input, commitment: point))
                XCTAssertNil(envelope["device_sig"])
            }
            XCTAssertNil(try body(purpose, approving: false).syncBytes("payload").syncObject["passkey_approval"])
        }
        XCTAssertThrowsError(try body("enroll", approving: true))
    }

    private func restoring(_ credential: Data) throws -> (SyncVault, SyncAccount) {
        var state = try SyncVault.fresh()
        state.remote = try .init(store: "https://sync.example", record: .syncRandom(16), token: .syncRandom(),
                                 wrappingKey: .syncRandom(64), listKey: .syncRandom(), epoch: 1, version: 1)
        let person = try SyncSigningKey()
        let entry: SyncJSON = ["account_id": "4", "added_at": SyncPlatform.now, "role": "admin",
                               "person_key": person.seed.syncEncoded, "person_public_key": person.commitment.syncEncoded]
        let server: SyncJSON = ["server_id": "s", "addresses": [SyncJSON](), "accounts": [entry]]
        var list = try state.list
        list["servers"] = [server]
        list["openers"] = [["type": "passkey", "id": credential.syncEncoded, "added_at": SyncPlatform.now]]
        state.listBytes = try list.syncData
        try state.queueIntroductions()
        return (state, try SyncAccount(server: server, account: entry))
    }

    @MainActor
    func testTemporaryProofExpiresAndDoesNotSurviveARevocationOrRestart() throws {
        let credential = try Data.syncRandom()
        let (state, member) = try restoring(credential)
        let store = SyncStore(vault: state, persist: { _ in })
        let record = try XCTUnwrap(state.remote?.record)
        let start = ContinuousClock.now
        try store.beginPasskeyApproval(record: record, credential: credential, secret: .syncRandom(), started: start)
        let proof = try XCTUnwrap(store.passkeyApproval)
        XCTAssertNotNil(try proof.signer(for: member, in: state, now: start))
        XCTAssertNil(try proof.signer(for: member, in: state, now: start.advanced(by: .seconds(300))))
        var stale = state
        stale.restoration?[member.id] = .init(join: member.join, status: .denied)
        XCTAssertNil(try proof.signer(for: member, in: stale))
        stale = state
        stale.skippedOpeners = ["passkey/" + credential.syncEncoded]
        XCTAssertNil(try proof.signer(for: member, in: stale))
        stale = state
        var list = try state.list
        list["openers"] = [SyncJSON]()
        stale.listBytes = try list.syncData
        XCTAssertNil(try proof.signer(for: member, in: stale))
        let saved = try JSONEncoder().encode(XCTUnwrap(store.vault))
        let restarted = try SyncStore(vault: JSONDecoder().decode(SyncVault.self, from: saved), persist: { _ in })
        XCTAssertNil(restarted.passkeyApproval)
    }

    @MainActor
    func testVerifyOnlyRetriesOutstandingAdministratorsAndDeleteStagesRepairs() async throws {
        let credential = try Data.syncRandom()
        var (state, member) = try restoring(credential)
        let scope = try member.id + "/" + XCTUnwrap(member.personKeyID)
        var list = try state.list
        let server = try XCTUnwrap(list.syncObjects("servers").first)
        var other = server
        other["server_id"] = "other"
        let due = try "other/4/" + XCTUnwrap(member.personKeyID)
        list["servers"] = [server, other]
        state.listBytes = try list.syncData
        state.approvalServers = [scope, due]
        state.pendingPasskeyApprovals = [credential.syncEncoded: [due]]
        let store = SyncStore(vault: state, persist: { _ in })
        let complete = try await store.registerPasskeyApproval(record: XCTUnwrap(state.remote?.record),
                                                                credential: credential, secret: .syncRandom())
        XCTAssertFalse(complete)
        XCTAssertEqual(store.vault?.pendingPasskeyApprovals?[credential.syncEncoded], [due])
        // Start deletion with the pre-retry work even on a build which
        // incorrectly expanded the pending set above.
        try store.save(state)
        var revision = store.vaultRevision
        do {
            try await store.revokePasskeyApprovalsForDelete(XCTUnwrap(store.vault), revision: &revision)
            XCTFail("No session for the first administrator")
        } catch SyncFailure.changed {}
        let saved = try JSONEncoder().encode(XCTUnwrap(store.vault))
        let restarted = try JSONDecoder().decode(SyncVault.self, from: saved)
        XCTAssertEqual(restarted.pendingPasskeyApprovals?[credential.syncEncoded], [due, scope])
    }

    @MainActor
    func testPendingRestoreDisablesReceiveAndReviewAllowsDirectSignIn() throws {
        var (state, _) = try restoring(.syncRandom())
        state.remote = nil
        let store = SyncStore(vault: state, persist: { _ in })
        XCTAssertFalse(store.restoringAccounts.isEmpty)
        XCTAssertFalse(store.canReceiveDevice)
        XCTAssertTrue(SyncOverview.State.restore(.review).requiresDirectSignIn)
        XCTAssertFalse(SyncOverview.State.restore(.denied).requiresDirectSignIn)
    }

    @MainActor
    func testRecoveryWithoutAdminSessionCannotBindOrBypassRemovalReview() async throws {
        let credential = try Data.syncRandom()
        let (state, _) = try restoring(credential)
        let store = SyncStore(vault: state, persist: { _ in })
        let registered = try await store.registerPasskeyApproval(record: XCTUnwrap(state.remote?.record),
                                                               credential: credential, secret: .syncRandom())
        XCTAssertFalse(registered)
        XCTAssertNil(store.passkeyApproval)
        XCTAssertTrue(store.needsPasskeyApproval(credential.syncEncoded))
        do {
            try await store.performRekey(removing: nil, opener: "passkey/" + credential.syncEncoded) { _, _ in
                XCTFail("Cannot rotate without a review")
                throw SyncFailure.unavailable
            }
            XCTFail("No review")
        } catch SyncFailure.changed {}
    }

    @MainActor
    func testRetryRequiresAnUnfinishedAdminAndRejectsAnotherRecordAndBackgrounding() async throws {
        let credential = try Data.syncRandom()
        let (original, member) = try restoring(credential)
        var state = original
        let store = SyncStore(vault: state, persist: { _ in })
        for status in [SyncRestoreResult.Status.pending, .manual, .denied, .connected, .offline, .approval] {
            state.restoration?[member.id] = .init(join: member.join, status: status)
            try store.save(state)
            XCTAssertEqual(store.canRetryWithPasskey(member), status.canRetry)
            if status == .pending {
                store.activeRestore = Task {}
                XCTAssertFalse(store.canRetryWithPasskey(member))
                store.endRestore()
                XCTAssertTrue(store.canRetryWithPasskey(member))
            }
        }
        let remote = try XCTUnwrap(state.remote)
        store.recordRequest = { _, _, _, _ in XCTFail("Unusable prompt reached the store"); return [:] }
        for background in [false, true] {
            var calls = 0
            do {
                try await store.retryWithPasskey(member, securityKey: true) { service, securityKey in
                    calls += 1
                    XCTAssertEqual(service, remote.store)
                    XCTAssertTrue(securityKey)
                    if background { store.endRestore() }
                    return try .init(userID: background ? remote.record : .syncRandom(16), credentialID: credential,
                                     rawClientDataJSON: Data(), signature: Data(), rawAuthenticatorData: Data(),
                                     secret: .syncRandom())
                }
                XCTFail("Accepted an unrelated or abandoned assertion")
            } catch SyncFailure.changed {}
            XCTAssertEqual(calls, 1)
            XCTAssertNil(store.passkeyApproval)
            XCTAssertEqual(store.restoreStatus(for: member), .approval)
        }
        state.sessionEpochs = [member.id: UUID()]
        try store.save(state)
        XCTAssertFalse(store.canRetryWithPasskey(member))
    }

    @MainActor
    func testRememberedApprovalSupportSurvivesAnInterruptedOperationAndIsScopedToOnePerson() throws {
        let (state, member) = try restoring(.syncRandom())
        var saved = Data()
        let store = SyncStore(vault: state, persist: { saved = try JSONEncoder().encode($0) })
        try store.rememberApprovalSupport(member, in: state)
        var restored = try JSONDecoder().decode(SyncVault.self, from: saved)
        let scope = try member.id + "/" + XCTUnwrap(member.personKeyID)
        XCTAssertEqual(restored.approvalServers, [scope])
        var list = try restored.list
        list["servers"] = [SyncJSON]()
        try restored.reconcilePasskeyApprovals(in: list, remote: restored.remote)
        XCTAssertFalse(restored.approvalServers?.contains(scope) == true)
    }

    @MainActor
    func testAddingAnAdminToAnExistingListRetainsVerificationReminderUntilRemoval() throws {
        let credential = try Data.syncRandom()
        var (state, _) = try restoring(credential)
        let withAdmin = try state.list
        var before = withAdmin
        before["servers"] = [SyncJSON]()
        state.listBytes = try before.syncData
        try state.adopt(withAdmin, remote: state.remote)
        XCTAssertNotNil(state.pendingPasskeyApprovals?[credential.syncEncoded])
        let bytes = try JSONEncoder().encode(state)
        let persisted = try JSONDecoder().decode(SyncVault.self, from: bytes)
        let store = SyncStore(vault: persisted, persist: { _ in })
        XCTAssertTrue(store.hasUnboundAdminPasskeys)
        XCTAssertTrue(store.needsPasskeyApproval(credential.syncEncoded))
        XCTAssertFalse(store.needsPasskeyApproval("different-credential"))
        var after = withAdmin
        after["openers"] = [SyncJSON]()
        try state.adopt(after, remote: state.remote)
        XCTAssertNil(state.pendingPasskeyApprovals)
    }

    func testRetirementRequiresConfirmationWhenAnotherPhoneCouldHaveBoundThePasskey() throws {
        let (state, member) = try restoring(.syncRandom())
        var list = try state.list
        let here: SyncJSON = ["id": state.id, "kind": "phone"]
        let peer: SyncJSON = ["id": "other", "kind": "phone"]
        list["devices"] = [here]
        XCTAssertFalse(state.mayHaveApproval(member, in: list))
        list["devices"] = [here, peer]
        XCTAssertTrue(state.mayHaveApproval(member, in: list))
        list["devices"] = [here]
        var removed = list.mergeMap("removed")
        removed["devices"] = [peer]
        list["removed"] = removed
        XCTAssertTrue(state.mayHaveApproval(member, in: list))
    }

    func testRetirementFollowsTheOriginalDepartureThroughRestart() throws {
        for simultaneous in [true, false] {
            let credential = try Data.syncRandom()
            var (state, member) = try restoring(credential)
            let retirement = try SyncPasskeyRetirement(member, credential: credential)
            let epoch = UUID()
            var list = try state.list
            list["openers"] = [SyncJSON]()
            var removed = list.mergeMap("removed")
            let at = "2099-01-01T00:00:00.000Z"
            removed["openers"] = [["id": "passkey/" + credential.syncEncoded, "at": at]]
            list["removed"] = removed
            if !simultaneous {
                try state.adopt(list, remote: state.remote)
                XCTAssertEqual(state.passkeyRetirements, [retirement])
            }
            removed["accounts"] = [["id": member.id, "at": at]]
            list["removed"] = removed
            list["servers"] = [SyncJSON]()
            // Start at the boundary after captureDepartures. The fixture owns
            // the old session and never consults the system account store.
            var original = member
            original.person = nil
            let job = SyncDeparture(account: original, epoch: epoch, bindings: [], keys: [], own: "")
            state.departures = [job.id: job]
            try state.reconcilePasskeyApprovals(in: list, remote: state.remote)
            state.listBytes = try list.syncData
            let saved = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
            let work = try XCTUnwrap(saved.departures?.values.first)
            XCTAssertEqual(work.epoch, epoch)
            XCTAssertEqual(work.account.personKeyID, retirement.personKeyID)
            XCTAssertNil(work.account.person)
            XCTAssertEqual(work.approvalTags, [retirement.tag])
            XCTAssertNil(saved.passkeyRetirements)
            var stale = work
            stale.approvalTags = nil
            XCTAssertFalse(work.sameWork(as: stale))
        }
    }

    func testLostRegistrationAndIntroductionRepliesSurviveOnlyMatchingMemberships() throws {
        let credential = try Data.syncRandom()
        var (state, member) = try restoring(credential)
        let accepted = try state.list
        var prior = accepted
        prior["openers"] = [SyncJSON]()
        state.listBytes = try prior.syncData
        state.pendingAdminCredential = credential.syncEncoded
        let device = try SyncDeviceKey()
        state.pendingIntroductions = [member.id: try SyncIntroduction(account: member, device: device)]
        let restarted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(state))
        state = restarted
        try state.adopt(accepted, remote: state.remote)
        XCTAssertNil(state.pendingAdminCredential)
        XCTAssertNotNil(state.pendingPasskeyApprovals?[credential.syncEncoded])
        let retry = try XCTUnwrap(state.pendingIntroductions?[member.id])
        XCTAssertTrue(retry.matches(member))
        XCTAssertEqual(try retry.device.point, try device.point)

        var changed = accepted
        var servers = try changed.syncObjects("servers")
        var entries = try servers[0].syncObjects("accounts")
        entries[0]["role"] = "user"
        servers[0]["accounts"] = entries
        changed["servers"] = servers
        try state.adopt(changed, remote: state.remote)
        XCTAssertNil(state.pendingIntroductions?[member.id])
        XCTAssertNil(state.pendingPasskeyApprovals)
    }
}
#endif

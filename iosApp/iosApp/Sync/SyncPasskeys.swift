#if !os(tvOS)
import AuthenticationServices
import CryptoKit
import Foundation
#if os(iOS)
import DeviceCheck
import UIKit
#else
import AppKit
#endif

/// The passkey's PRF output, kept in memory only for the restore in progress
/// so admin devices can be approved on fresh challenges. Never persisted.
struct SyncApprovalSecret {
    static let lifetime: Duration = .seconds(300)
    let prf: Data
    let credential: Data
    let record: Data
    /// The admin memberships of the list this passkey opened, captured
    /// before local accounts were merged in.
    let memberships: [SyncApprovalMembership]
    let expires: ContinuousClock.Instant
}

/// One server account as a list holds it: both join times and the full
/// person key commitment. A later join or another person key is another
/// membership, even under the same account ID.
struct SyncApprovalMembership: Equatable {
    let server: String
    let account: String
    let serverJoin: String
    let join: String
    let commitment: String

    static func all(in list: SyncJSON, where admit: (SyncJSON) -> Bool) -> [Self] {
        let rows = (try? list.syncObjects("servers")) ?? []
        return rows.flatMap { row -> [Self] in
            // A missing stamp reads as the earliest time, as SyncAccount reads it.
            guard let server = row["server_id"] as? String else { return [] }
            let serverJoin = row["added_at"] as? String ?? SyncMerge.earliest
            return ((try? row.syncObjects("accounts")) ?? []).compactMap { entry in
                let join = entry["added_at"] as? String ?? SyncMerge.earliest
                guard admit(entry), let account = entry["account_id"] as? String,
                      entry["person_key"] is String, let commitment = entry["person_public_key"] as? String,
                      (try? Data(syncEncoded: commitment, length: SyncCrypto.commitmentLength)) != nil else { return nil }
                return Self(server: server, account: account, serverJoin: serverJoin, join: join, commitment: commitment)
            }
        }
    }

    /// Accounts whose role is admin: the only ones a passkey can approve for.
    static func admins(in list: SyncJSON) -> [Self] { all(in: list) { $0.syncAccountRole == .admin } }
}

/// WebAuthn proof and PRF output have different destinations. Only the
/// proof goes to the store. Use the PRF output locally to open the box.
@MainActor
private final class SyncPasskeys: NSObject, ASAuthorizationControllerDelegate,
                                   ASAuthorizationControllerPresentationContextProviding {
    private let provider: ASAuthorizationPlatformPublicKeyCredentialProvider
    private let challenge: Data
    private let salt = Data("silo-sync-v1.prf".utf8)
    private var controller: ASAuthorizationController?
    private var continuation: CheckedContinuation<ASAuthorization, Error>?

    init(_ options: SyncJSON, base: String) throws {
        let rp = try options.syncString("rp_id")
        // Only the app's associated domains can request their passkeys.
        let services = SyncServices.selected
        try services.validate()
        guard base == services.store, rp == URL(string: services.page)?.host
        else { throw SyncFailure.serviceMismatch }
        provider = .init(relyingPartyIdentifier: rp)
        challenge = try options.syncBytes("challenge")
    }

    func register(record: Data) async throws -> (id: String, credential: Data, secret: Data, proof: SyncJSON) {
        let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: AppLanguage.string(.siloSyncTitle),
                                                                   userID: record)
        request.userVerificationPreference = .required
        request.prf = .inputValues(.saltInput1(salt))
        guard let credential = try await authorize(request).credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject, credential.prf?.isSupported == true else { throw SyncFailure.unsupported }
        // The store saves `pq_key` beside the ES256 key and later requires an
        // ML-DSA-44 proof made from the same PRF output (sync-store.md).
        func result(_ secret: Data) throws -> (id: String, credential: Data, secret: Data, proof: SyncJSON) {
            let proof = try ["challenge": challenge.syncEncoded, "attestation_object": attestation.syncEncoded,
                             "client_data_json": credential.rawClientDataJSON.syncEncoded,
                             "pq_key": SyncCrypto.passkeyKey(secret, record: record).commitment.syncEncoded]
            return (credential.credentialID.syncEncoded, credential.credentialID, secret, proof)
        }
        if let secret = credential.prf?.first {
            return try result(secret.withUnsafeBytes { Data($0) })
        }
        let assertion = try await assert(credential: credential.credentialID)
        guard assertion.userID == record, assertion.credentialID == credential.credentialID
        else { throw SyncFailure.identity }
        guard let secret = assertion.prf?.first else { throw SyncFailure.unsupported }
        return try result(secret.withUnsafeBytes { Data($0) })
    }

    func assert(credential: Data? = nil) async throws -> ASAuthorizationPlatformPublicKeyCredentialAssertion {
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        if let credential { request.allowedCredentials = [.init(credentialID: credential)] }
        request.userVerificationPreference = .required
        request.prf = .inputValues(.saltInput1(salt))
        guard let credential = try await authorize(request).credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion
        else { throw SyncFailure.unsupported }
        return credential
    }

    private func authorize(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let controller = ASAuthorizationController(authorizationRequests: [request])
                self.controller = controller
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor in self.controller?.cancel() }
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard self.controller === controller else { return }
        self.controller = nil
        continuation?.resume(returning: authorization)
        continuation = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        guard self.controller === controller else { return }
        self.controller = nil
        if (error as? ASAuthorizationError)?.code == .canceled { continuation?.resume(throwing: CancellationError()) }
        else { continuation?.resume(throwing: error) }
        continuation = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
        #else
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #endif
    }
}

extension SyncStore {
    func addPasskey() async throws {
        guard let remote = vault?.remote else { throw SyncFailure.changed }
        markActivation("P01")
        let options = try await SyncTransport(remote.store).request("POST", "/v1/open/options", body: [:])
        markActivation("P02")
        let passkeys = try SyncPasskeys(options, base: remote.store)
        markActivation("P03")
        let registration = try await passkeys.register(record: remote.record)
        markActivation("P04")
        try await installPasskey(registration.id, secret: registration.secret, proof: registration.proof, for: remote)
        markActivation(nil)
    }

    /// Registration binds no approval key. Remember only the local credential
    /// ID, before the store can accept a write whose answer we might lose.
    func installPasskey(_ id: String, secret: Data, proof: SyncJSON, for remote: SyncVault.Remote) async throws {
        func check(_ state: SyncVault, list: SyncJSON) throws -> SyncVault.Remote {
            guard let current = state.remote, current.store == remote.store, current.record == remote.record,
                  current.token == remote.token, state.uncertainDelete == nil,
                  !list.mergeRows("openers").contains(where: { SyncMerge.openerID($0) == "passkey/" + id }),
                  !list.mergeMap("removed").mergeRows("openers").contains(where: { $0.mergeText("id") == "passkey/" + id })
            else { throw SyncFailure.changed }
            return current
        }
        guard var state = vault else { throw SyncFailure.changed }
        _ = try check(state, list: state.list)
        if state.localPasskeys?.contains(id) != true {
            state.localPasskeys = (state.localPasskeys ?? []) + [id]
            try save(state)
        }
        do {
            try await edit { list, latest in
                let current = try check(latest, list: list)
                guard latest.localPasskeys?.contains(id) == true else { throw SyncFailure.changed }
                let (entry, opener) = try current.makeOpener(type: "passkey", id: id,
                    secret: secret, wrapSecret: list.syncBytes("wrap_secret", 32), proof: proof)
                list["openers"] = try list.syncObjects("openers") + [entry]
                return ["add_openers": [opener]]
            }
        } catch SyncFailure.server(let status) where (400..<500).contains(status) && status != 408 {
            // A definitive refusal cannot have installed this opener. A lost
            // reply, by contrast, must retain the ID through a later read.
            if var current = vault, current.remote?.record == remote.record,
               current.remote?.store == remote.store, current.remote?.token == remote.token,
               let list = try? current.list, (try? check(current, list: list)) != nil {
                current.localPasskeys?.removeAll { $0 == id }
                if current.localPasskeys?.isEmpty == true { current.localPasskeys = nil }
                try save(current)
            }
            throw SyncFailure.server(status)
        }
    }

    func usePasskey(store: String) async throws {
        // A new ceremony replaces any earlier restore's secret.
        discardApprovalSecret()
        // An earlier unanswered registration is settled first. Its passkey
        // secret was never kept, so a confirmed one restores without approvals.
        if try await resolvePendingAttach() { return }
        guard canReceiveDevice else { throw SyncFailure.changed }
        let transport = try SyncTransport(store)
        markActivation("U01")
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        markActivation("U02")
        let passkeys = try SyncPasskeys(options, base: store)
        markActivation("U03")
        let credential = try await passkeys.assert()
        // One monotonic deadline, from the moment the PRF output arrives.
        let expires = ContinuousClock.now.advanced(by: SyncApprovalSecret.lifetime)
        guard credential.userID.count == 16 else { throw SyncFailure.identity }
        guard let prf = credential.prf?.first else { throw SyncFailure.unsupported }
        let secret = prf.withUnsafeBytes { Data($0) }
        let device = try Data.syncRandom()
        let challenge = try options.syncString("challenge")
        let tokenHash = device.syncHash.syncEncoded
        let credentialID = credential.credentialID.syncEncoded
        let pqSig = try SyncCrypto.passkeyOpenProof(secret, record: credential.userID, challenge: challenge,
                                                    credential: credentialID, tokenHash: tokenHash)
        let proof = ["type": "passkey", "credential_id": credentialID,
                     "client_data_json": credential.rawClientDataJSON.syncEncoded, "signature": credential.signature.syncEncoded,
                     "authenticator_data": credential.rawAuthenticatorData.syncEncoded, "user_handle": credential.userID.syncEncoded,
                     "pq_sig": pqSig.syncEncoded]
        markActivation("U04")
        let response = try await transport.request("POST", "/v1/open", body: [
            "challenge": challenge, "proof": proof, "device": ["token_hash": tokenHash]
        ])
        // The memberships the passkey itself opened, before any local
        // account is merged in. Only these can ever be approved.
        var opened = [SyncApprovalMembership]()
        try await attach(transport, record: response, id: credential.userID, device: device,
                         secret: secret, type: "passkey", credential: credentialID) { list in
            opened = SyncApprovalMembership.admins(in: list)
        }
        if !opened.isEmpty, ContinuousClock.now < expires {
            holdApprovalSecret(.init(prf: secret, credential: credential.credentialID, record: credential.userID,
                                     memberships: opened, expires: expires))
        }
        markActivation(nil)
    }

    /// Replaces any earlier secret and drops this one at its deadline.
    func holdApprovalSecret(_ secret: SyncApprovalSecret) {
        approvalSecret = secret
        let expires = secret.expires
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: expires, clock: .continuous)
            if self?.approvalSecret?.expires == expires { self?.approvalSecret = nil }
        }
    }

    func discardApprovalSecret() { approvalSecret = nil }

    /// The restore's approval signer for one account, or nil. The scope is
    /// fixed when the passkey opens the record and never widens: the account
    /// must be an admin membership the passkey's own list held, with the same
    /// server and account join times and the same full person key commitment,
    /// and the passkey must still be an opener of the same record. A sign-in
    /// carries an approval only for a device key that is still waiting.
    func passkeyApproval(for account: SyncAccount, purpose: String, pendingKey: Bool) -> SyncSignIn.Approval? {
        guard purpose == "introduce" || (purpose == "sign-in" && pendingKey),
              approvalScope(for: account) != nil else { return nil }
        return { [weak self] signed, deviceKey, challenge, replyKey in
            // Checked again at signing time: a retry on a fresh challenge
            // gets no wider scope and no longer deadline.
            guard signed == purpose, let self, let found = self.approvalScope(for: account) else { return nil }
            let (secret, scope) = found
            return try scope.approve(purpose: signed, deviceKey: deviceKey, challenge: challenge, replyKey: replyKey,
                                     credential: secret.credential, prf: secret.prf, record: secret.record)
        }
    }

    /// Approval signer bound to a specific local device key: on `sign-in`,
    /// verifies both up front and at signing time that `device` is still the
    /// exact pending key recorded for this account and join.
    func passkeyApproval(for account: SyncAccount, purpose: String, device: SyncDeviceKey) -> SyncSignIn.Approval? {
        guard purpose == "introduce" || (purpose == "sign-in" && vault?.isPendingApprovalKey(device, for: account) == true),
              let inner = passkeyApproval(for: account, purpose: purpose, pendingKey: true) else { return nil }
        return { [weak self] signed, deviceKey, challenge, replyKey in
            if signed == "sign-in" {
                guard let self, self.vault?.isPendingApprovalKey(device, for: account) == true,
                      let expected = try? device.commitment.syncEncoded, deviceKey == expected else { return nil }
            }
            return try inner(signed, deviceKey, challenge, replyKey)
        }
    }

    private func approvalScope(for account: SyncAccount) -> (SyncApprovalSecret, SyncPasskeyApproval)? {
        guard let secret = approvalSecret else { return nil }
        guard ContinuousClock.now < secret.expires else {
            approvalSecret = nil
            return nil
        }
        guard let state = vault, state.remote?.record == secret.record, let list = try? state.list,
              (try? list.syncObjects("openers"))?.contains(where: {
                  $0["type"] as? String == "passkey" && $0["id"] as? String == secret.credential.syncEncoded
              }) == true,
              let held = secret.memberships.first(where: { $0.server == account.server && $0.account == account.account }),
              SyncApprovalMembership.admins(in: list).contains(held),
              account.join == held.join, let seed = account.person,
              let person = try? SyncSigningKey(seed: seed), person.commitment.syncEncoded == held.commitment,
              let scope = try? SyncPasskeyApproval(server: held.server, account: held.account, personKid: person.kid)
        else { return nil }
        return (secret, scope)
    }

    /// Retires every approval tag owed by a passkey removal that this device
    /// can confirm now. A task stays queued, in the encrypted vault, until its
    /// own server confirms the retirement or the replacement of the person
    /// key it was bound to. A membership that left the list is retired by its
    /// departure, before that departure signs out.
    /// Answers why each task still waits.
    @discardableResult
    func settlePasskeyRetirements(pins: [String: String] = [:]) async throws -> [SyncFailure] {
        guard let tasks = vault?.passkeyRetirements, !tasks.isEmpty else { return [] }
        var waiting = [SyncFailure]()
        for task in tasks {
            try Task.checkCancellation()
            guard vault?.departures?.values.contains(where: { task.covers($0.account) }) != true else {
                waiting.append(.changed)
                continue
            }
            do {
                guard try await retire(task, pin: pins[task.server + "/" + task.account] ?? "") else {
                    waiting.append(.unavailable)
                    continue
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                waiting.append(error as? SyncFailure ?? .unavailable)
                continue
            }
            guard var state = vault else { throw SyncFailure.storage }
            state.passkeyRetirements?.removeAll { $0 == task }
            if state.passkeyRetirements?.isEmpty == true { state.passkeyRetirements = nil }
            try save(state)
        }
        pruneLocalPasskeys()
        return waiting
    }

    private func pruneLocalPasskeys() {
        guard var state = vault, let local = state.localPasskeys, let list = try? state.list else { return }
        let active = Set(((try? list.syncObjects("openers")) ?? []).compactMap {
            $0["type"] as? String == "passkey" ? $0["id"] as? String : nil
        })
        // Absence alone cannot distinguish an in-flight registration from
        // a removed opener. Only a recorded removal can retire its provenance.
        let removed = Set(list.mergeMap("removed").mergeRows("openers").map { $0.mergeText("id") })
        let kept = local.filter { id in
            !removed.contains("passkey/" + id) || active.contains(id) ||
                state.passkeyRetirements?.contains { $0.credential == id } == true
        }
        guard kept != local else { return }
        state.localPasskeys = kept.isEmpty ? nil : kept
        try? save(state)
    }

    /// One task on this device's own live login for the same membership.
    /// Nothing is retired for a membership this device can't match exactly.
    private func retire(_ task: SyncPasskeyRetirement, pin: String) async throws -> Bool {
        guard let list = try vault?.list,
              let row = try list.syncObjects("servers").first(where: { $0["server_id"] as? String == task.server }),
              (row["added_at"] as? String ?? SyncMerge.earliest) == task.serverJoin,
              let account = accounts.first(where: { $0.server == task.server && $0.account == task.account && $0.join == task.join })
        else { return false }
        // A changed person key is settled by the server's own key list (below).
        let (server, session) = try await removalSession(account)
        return try await retire(task, server: server, session: session, pin: pin)
    }

    /// `PUT /auth/keys/passkey-approval` without `key`, on a session already
    /// authenticated for this membership. False when it can't be confirmed now.
    func retire(_ task: SyncPasskeyRetirement, server: SyncTransport, session: [String: String], pin: String) async throws -> Bool {
        // Only over validated HTTPS or the held TLS pin.
        guard server.proof == .validated || server.proof == .matched else { return false }
        let capability = try await server.request("GET", "/api/v2/auth/keys/capability")
        guard capability["server_id"] as? String == task.server else { throw SyncFailure.identity }
        guard SyncSignIn.offersApproval(capability) else {
            // A missing suite or route cannot prove that no binding exists,
            // unless only this device ever knew the passkey.
            return capability["state"] as? String == "available" && onlyThisDeviceKnew(task.credential)
        }
        let me = try await server.request("GET", "/api/v2/account/me", headers: session)
        guard try me.syncString("id") == task.account,
              me["impersonation"] == nil || me["impersonation"] is NSNull else { throw SyncFailure.identity }
        // A demoted account's person key, and every binding on it, is gone.
        if me.syncAccountRole == .user { return true }
        // Bindings live only under the account's current person key. Once the
        // server holds another one, nothing under the old key can approve.
        let listed = try await server.request("GET", "/api/v2/auth/keys", headers: session)
        if try Self.personKeyGone(task.personKid, in: listed) { return true }
        guard let main = try await mainProfileHeaders(server: server, session: session, pin: pin)
        else { throw SyncFailure.profilePINRequired }
        let scope = try SyncPasskeyApproval(server: task.server, account: task.account, personKid: task.personKid)
        _ = try await server.request("PUT", "/api/v2/auth/keys/passkey-approval", headers: main,
                                     body: scope.retirement(credential: Data(syncEncoded: task.credential)))
        return true
    }

    /// A keyless account omits person_key from a complete key list.
    /// Explicit null or a truncated ID cannot confirm retirement.
    nonisolated static func personKeyGone(_ original: String, in listed: SyncJSON) throws -> Bool {
        _ = try listed.syncObjects("devices")
        guard let person = listed["person_key"] else { return true }
        guard let key = person as? SyncJSON else { throw SyncFailure.malformed }
        return try key.syncBytes("kid", 16).syncEncoded != original
    }

    private func onlyThisDeviceKnew(_ credential: String) -> Bool {
        guard let state = vault, state.localPasskeys?.contains(credential) == true, let list = try? state.list,
              let devices = try? list.syncObjects("devices"), devices.count == 1,
              devices.first?["id"] as? String == state.id,
              list.mergeMap("removed").mergeRows("devices").isEmpty else { return false }
        return true
    }

    /// A departing membership's owed tags, on that departure's own session.
    /// False while any of them still waits.
    /// A PIN-protected main profile throws `profilePINRequired` until the
    /// person supplies `pin`; the PIN is used for this call only.
    func retireDeparting(_ account: SyncAccount, server: SyncTransport, session: [String: String],
                         pin: String = "") async throws -> Bool {
        guard let tasks = vault?.passkeyRetirements?.filter({ $0.covers(account) }), !tasks.isEmpty else { return true }
        for task in tasks {
            guard try await retire(task, server: server, session: session, pin: pin) else { return false }
            guard var state = vault else { throw SyncFailure.storage }
            state.passkeyRetirements?.removeAll { $0 == task }
            if state.passkeyRetirements?.isEmpty == true { state.passkeyRetirements = nil }
            try save(state)
        }
        return true
    }

    /// Before the record is deleted, every passkey opener it holds is about to
    /// disappear, so each one owes its retirements first. Deletion waits until
    /// all of them are confirmed.
    func retirePasskeysBeforeDeletion(pins: [String: String]) async throws {
        func refuse(_ waiting: [SyncFailure]) -> SyncFailure {
            waiting.contains(.profilePINRequired) ? .profilePINRequired : .unavailable
        }
        let earlier = try await settlePasskeyRetirements(pins: pins)
        guard var state = vault else { throw SyncFailure.storage }
        if state.passkeyRetirements?.isEmpty == false { throw refuse(earlier) }
        let list = try state.list
        let passkeys = try list.syncObjects("openers").filter { $0["type"] as? String == "passkey" }
        guard !passkeys.isEmpty else { return }
        for opener in passkeys {
            state.enqueue(try SyncPasskeyRetirement.targets(in: list, credential: opener.syncString("id")))
        }
        try save(state)
        let waiting = try await settlePasskeyRetirements(pins: pins)
        if vault?.passkeyRetirements?.isEmpty == false { throw refuse(waiting) }
    }

    // Custom stores can disable proof. Only contact Apple if the selected
    // store explicitly requires it. A refused create hasn't spent the challenge.
    static func createRecord(at base: String, challenge: Data, body: SyncJSON,
                             attest: (Data) async throws -> SyncJSON = SyncStore.attest,
                             send: (SyncJSON) async throws -> SyncJSON) async throws -> SyncJSON {
        if base != SyncPlatform.hosted {
            do { return try await send(body) }
            catch SyncFailure.appCheckRequired {}
        }
        try Task.checkCancellation()
        var checked = body
        checked["app_check"] = try await attest(challenge.syncHash)
        try Task.checkCancellation()
        return try await send(checked)
    }

    nonisolated static func attest(_ hash: Data) async throws -> SyncJSON {
        #if os(iOS)
        let service = DCAppAttestService.shared
        guard service.isSupported else { throw SyncFailure.appCheckRequired }
        let keyID = try await service.generateKey()
        guard let key = Data(base64Encoded: keyID), key.count == 32 else { throw SyncFailure.malformed }
        let assertion = try await service.attestKey(keyID, clientDataHash: hash)
        guard (1...32768).contains(assertion.count) else { throw SyncFailure.malformed }
        return ["platform": "ios", "key_id": key.syncEncoded, "attestation": assertion.syncEncoded]
        #else
        throw SyncFailure.appCheckRequired
        #endif
    }
}
#endif

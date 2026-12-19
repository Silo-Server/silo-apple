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

/// WebAuthn proof and PRF output have different destinations. Only the
/// proof goes to the store. Use the PRF output locally to open the box.
@MainActor
final class SyncPasskeys: NSObject, ASAuthorizationControllerDelegate,
                          ASAuthorizationControllerPresentationContextProviding {
    struct Assertion {
        let userID: Data
        let credentialID: Data
        let rawClientDataJSON: Data
        let signature: Data
        let rawAuthenticatorData: Data
        let secret: Data
    }

    private typealias Descriptor = ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor
    private let relyingParty: String
    private let securityKey: Bool
    private let challenge: Data
    private let salt = Data("silo-sync-v1.prf".utf8)
    private var controller: ASAuthorizationController?
    private var continuation: CheckedContinuation<ASAuthorization, Error>?

    static var supportsSecurityKeys: Bool {
        if #available(iOS 26.4, macOS 26.4, *) { return !Descriptor.Transport.allSupported.isEmpty }
        return false
    }

    init(_ options: SyncJSON, base: String, securityKey: Bool = false) throws {
        let rp = try options.syncString("rp_id")
        // Only the app's associated domains can request their passkeys.
        let services = SyncServices.selected
        try services.validate()
        guard base == services.store, rp == URL(string: services.page)?.host
        else { throw SyncFailure.serviceMismatch }
        guard !securityKey || Self.supportsSecurityKeys else { throw SyncFailure.unsupported }
        self.securityKey = securityKey
        relyingParty = rp
        challenge = try options.syncBytes("challenge")
    }

    func register(record: Data, excluding ids: [Data] = []) async throws -> (id: String, secret: Data, proof: SyncJSON) {
        let name = AppLanguage.string(.siloSyncTitle)
        let registration: any ASAuthorizationPublicKeyCredentialRegistration
        let output: ASAuthorizationPublicKeyCredentialPRFRegistrationOutput?
        if securityKey {
            guard #available(iOS 26.4, macOS 26.4, *) else { throw SyncFailure.unsupported }
            let provider = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
            let request = provider.createCredentialRegistrationRequest(challenge: challenge, displayName: name,
                                                                       name: name, userID: record)
            request.credentialParameters = [.init(algorithm: .ES256)]
            request.residentKeyPreference = .required
            request.userVerificationPreference = .required
            request.excludedCredentials = ids.map { Descriptor(credentialID: $0, transports: Descriptor.Transport.allSupported) }
            request.prf = .inputValues(.saltInput1(salt))
            guard let key = try await authorize(request).credential as? ASAuthorizationSecurityKeyPublicKeyCredentialRegistration
            else { throw SyncFailure.unsupported }
            registration = key
            output = key.prf
        } else {
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
            let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: name, userID: record)
            request.userVerificationPreference = .required
            request.excludedCredentials = ids.map { .init(credentialID: $0) }
            request.prf = .inputValues(.saltInput1(salt))
            guard let key = try await authorize(request).credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration
            else { throw SyncFailure.unsupported }
            registration = key
            output = key.prf
        }

        let id = registration.credentialID
        guard !ids.contains(id) else { throw SyncPasskeyIssue.duplicate }
        guard let attestation = registration.rawAttestationObject, output?.isSupported == true
        else { throw SyncFailure.unsupported }
        let proof = ["challenge": challenge.syncEncoded, "attestation_object": attestation.syncEncoded,
                     "client_data_json": registration.rawClientDataJSON.syncEncoded]
        if let secret = output?.first {
            return (id.syncEncoded, secret.withUnsafeBytes { Data($0) }, proof)
        }
        // Some authenticators only produce PRF output on a subsequent assertion.
        let assertion = try await assert(credential: id, registrationRecord: record)
        guard assertion.userID == record else { throw SyncFailure.identity }
        return (id.syncEncoded, assertion.secret, proof)
    }

    func assert(credential: Data? = nil, immediatelyAvailable: Bool = false) async throws -> Assertion {
        try await assert(credential: credential, registrationRecord: nil, immediatelyAvailable: immediatelyAvailable)
    }

    private func assert(credential: Data?, registrationRecord: Data?,
                        immediatelyAvailable: Bool = false) async throws -> Assertion {
        let result: any ASAuthorizationPublicKeyCredentialAssertion
        let output: ASAuthorizationPublicKeyCredentialPRFAssertionOutput?
        if securityKey {
            guard #available(iOS 26.4, macOS 26.4, *) else { throw SyncFailure.unsupported }
            let provider = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
            let request = provider.createCredentialAssertionRequest(challenge: challenge)
            if let credential {
                request.allowedCredentials = [Descriptor(credentialID: credential, transports: Descriptor.Transport.allSupported)]
            }
            request.userVerificationPreference = .required
            request.prf = .inputValues(.saltInput1(salt))
            guard let key = try await authorize(request).credential as? ASAuthorizationSecurityKeyPublicKeyCredentialAssertion
            else { throw SyncFailure.unsupported }
            result = key
            output = key.prf
        } else {
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
            let request = provider.createCredentialAssertionRequest(challenge: challenge)
            if let credential { request.allowedCredentials = [.init(credentialID: credential)] }
            request.userVerificationPreference = .required
            request.prf = .inputValues(.saltInput1(salt))
            guard let key = try await authorize(request, immediatelyAvailable: immediatelyAvailable).credential
                    as? ASAuthorizationPlatformPublicKeyCredentialAssertion else { throw SyncFailure.unsupported }
            result = key
            output = key.prf
        }
        guard credential == nil || result.credentialID == credential else { throw SyncFailure.identity }
        guard let secret = output?.first else { throw SyncFailure.unsupported }
        // A hardware key can omit the handle for a credential in an allow list.
        // Only registration knows the record of the exact key just created.
        let handle: Data? = result.userID
        guard let userID = handle ?? (securityKey && credential != nil ? registrationRecord : nil),
              !userID.isEmpty else { throw SyncFailure.identity }
        return Assertion(userID: userID, credentialID: result.credentialID,
                         rawClientDataJSON: result.rawClientDataJSON, signature: result.signature,
                         rawAuthenticatorData: result.rawAuthenticatorData, secret: secret.withUnsafeBytes { Data($0) })
    }

    static func reportRetired(_ id: Data, store: String) async {
        let services = SyncServices.selected
        guard store == services.store, let rp = URL(string: services.page)?.host else { return }
        if #available(iOS 26.2, macOS 26.2, *) {
            try? await ASCredentialDataManager().reportUnknownPublicKeyCredential(relyingPartyIdentifier: rp, credentialID: id)
        } else if #available(iOS 26, macOS 26, *) {
            try? await ASCredentialUpdater().reportUnknownPublicKeyCredential(relyingPartyIdentifier: rp, credentialID: id)
        }
    }

    private func authorize(_ request: ASAuthorizationRequest, immediatelyAvailable: Bool = false) async throws -> ASAuthorization {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let controller = ASAuthorizationController(authorizationRequests: [request])
                self.controller = controller
                controller.delegate = self
                controller.presentationContextProvider = self
                if immediatelyAvailable { controller.performRequests(options: .preferImmediatelyAvailableCredentials) }
                else { controller.performRequests() }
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
        switch (error as? ASAuthorizationError)?.code {
        case .canceled: continuation?.resume(throwing: CancellationError())
        case .matchedExcludedCredential: continuation?.resume(throwing: SyncPasskeyIssue.duplicate)
        case .notHandled, .notInteractive: continuation?.resume(throwing: SyncFailure.unsupported)
        default: continuation?.resume(throwing: error)
        }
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

extension SyncPasskeys.Assertion {
    func openProof(challenge: Data, tokenHash: Data) throws -> SyncJSON {
        guard userID.count == 16, secret.count == 32, (1...1023).contains(credentialID.count),
              tokenHash.count == 32, !challenge.isEmpty else { throw SyncFailure.identity }
        let signer = try SyncCrypto.passkey(secret, record: userID)
        let message = ["silo-sync-v2.passkey.open", challenge.syncEncoded, userID.syncEncoded,
                       credentialID.syncEncoded, tokenHash.syncEncoded].joined(separator: ".")
        return ["type": "passkey", "credential_id": credentialID.syncEncoded, "user_handle": userID.syncEncoded,
                "client_data_json": rawClientDataJSON.syncEncoded, "signature": signature.syncEncoded,
                "authenticator_data": rawAuthenticatorData.syncEncoded,
                "pq_sig": try signer.sign(Data(message.utf8)).syncEncoded]
    }
}

extension SyncStore {
    func addPasskey(securityKey: Bool = false) async throws {
        guard let state = vault, let remote = state.remote else { throw SyncFailure.changed }
        passkeyApprovalIncomplete = false
        let openers = try state.list.syncObjects("openers")
        guard openers.count < 16 else { throw SyncPasskeyIssue.capacity }
        let ids = try openers.filter { $0["type"] as? String == "passkey" }.map { try $0.syncBytes("id") }
        markActivation("P01")
        let options = try await SyncTransport(remote.store).request("POST", "/v1/open/options", body: [:])
        markActivation("P02")
        let passkeys = try SyncPasskeys(options, base: remote.store, securityKey: securityKey)
        markActivation("P03")
        let registration = try await passkeys.register(record: remote.record, excluding: ids)
        try Task.checkCancellation()
        markActivation("P04")
        try await publishPasskey(registration, remote: remote, securityKey: securityKey)
        markActivation(nil)
    }

    func publishPasskey(_ registration: (id: String, secret: Data, proof: SyncJSON),
                        remote: SyncVault.Remote, securityKey: Bool) async throws {
        let credential = try Data(syncEncoded: registration.id)
        guard (1...1023).contains(credential.count), registration.secret.count == 32 else { throw SyncFailure.identity }
        var proof = registration.proof
        proof["pq_key"] = try SyncCrypto.passkey(registration.secret, record: remote.record).commitment.syncEncoded
        try rememberPendingAdminCredential(id: registration.id, remote: remote)
        var submitted = false
        do {
            try await edit(willWrite: { submitted = true }) { list, state in
                guard let current = state.remote else { throw SyncFailure.changed }
                try validatePasskeyRegistration(id: registration.id, remote: remote, in: state)
                let (entry, opener) = try current.makeOpener(type: "passkey", id: registration.id,
                    secret: registration.secret, wrapSecret: list.syncBytes("wrap_secret", 32), proof: proof)
                list["openers"] = try list.syncObjects("openers") + [entry]
                return ["add_openers": [opener]]
            }
        } catch let refusal as SyncPasskeyIssue {
            try? clearPendingAdminCredential(id: registration.id, remote: remote)
            throw refusal
        } catch SyncFailure.rateLimited(let deadline) {
            try? clearPendingAdminCredential(id: registration.id, remote: remote)
            throw SyncFailure.rateLimited(until: deadline)
        } catch SyncFailure.server(let status) where (400...499).contains(status) {
            try? clearPendingAdminCredential(id: registration.id, remote: remote)
            throw SyncFailure.server(status)
        } catch {
            if !submitted {
                try? clearPendingAdminCredential(id: registration.id, remote: remote)
                throw error
            }
            guard let current = vault?.remote, current.record == remote.record,
                  current.store == remote.store, current.token == remote.token else { throw error }
            // The first PUT may have succeeded. Never register a second
            // credential or approve an account on the strength of that guess.
            try? await refresh(force: true, settle: false)
            throw SyncPasskeyIssue.uncertain
        }
        try rememberPasskey(id: registration.id, record: remote.record, securityKey: securityKey, verified: false)
        await updatePasskeyApproval(record: remote.record, credential: credential, secret: registration.secret)
    }

    // The store already accepted this passkey. Report a server that still
    // needs verification separately so a retry won't register it again.
    func updatePasskeyApproval(record: Data, credential: Data, secret: Data) async {
        let ready = try? await registerPasskeyApproval(record: record, credential: credential, secret: secret)
        if vault?.remote?.record == record { passkeyApprovalIncomplete = ready != true }
    }

    func usePasskey(store: String, securityKey: Bool = false, immediatelyAvailable: Bool = false) async throws {
        guard canReceiveDevice else { throw SyncFailure.changed }
        passkeyApproval = nil
        let transport = try SyncTransport(store)
        markActivation("U01")
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        markActivation("U02")
        let passkeys = try SyncPasskeys(options, base: store, securityKey: securityKey)
        markActivation("U03")
        let credential = try await passkeys.assert(immediatelyAvailable: immediatelyAvailable)
        let started = ContinuousClock.now
        try Task.checkCancellation()
        guard canReceiveDevice, SyncServices.selected.store == store else { throw SyncFailure.changed }
        let device = try Data.syncRandom()
        let challenge = try options.syncBytes("challenge")
        let proof = try credential.openProof(challenge: challenge, tokenHash: device.syncHash)
        markActivation("U04")
        let response = try await transport.request("POST", "/v1/open", body: [
            "challenge": challenge.syncEncoded, "proof": proof, "device": ["token_hash": device.syncHash.syncEncoded]
        ])
        try await attach(transport, record: response, id: credential.userID, device: device,
                         secret: credential.secret, type: "passkey", credential: credential.credentialID.syncEncoded)
        try rememberPasskey(id: credential.credentialID.syncEncoded, record: credential.userID,
                            securityKey: securityKey, verified: true)
        try Task.checkCancellation()
        try beginPasskeyApproval(record: credential.userID, credential: credential.credentialID,
                                 secret: credential.secret, started: started)
        markActivation(nil)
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

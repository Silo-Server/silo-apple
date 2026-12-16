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

    func register(record: Data) async throws -> (id: String, secret: Data, proof: SyncJSON) {
        let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: AppLanguage.string(.siloSyncTitle),
                                                                   userID: record)
        request.userVerificationPreference = .required
        request.prf = .inputValues(.saltInput1(salt))
        guard let credential = try await authorize(request).credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject, credential.prf?.isSupported == true else { throw SyncFailure.unsupported }
        let proof = ["challenge": challenge.syncEncoded, "attestation_object": attestation.syncEncoded,
                     "client_data_json": credential.rawClientDataJSON.syncEncoded]
        if let secret = credential.prf?.first {
            return (credential.credentialID.syncEncoded, secret.withUnsafeBytes { Data($0) }, proof)
        }
        let assertion = try await assert(credential: credential.credentialID)
        guard assertion.userID == record, assertion.credentialID == credential.credentialID
        else { throw SyncFailure.identity }
        guard let secret = assertion.prf?.first else { throw SyncFailure.unsupported }
        return (credential.credentialID.syncEncoded, secret.withUnsafeBytes { Data($0) }, proof)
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
        try await edit { list, state in
            guard let current = state.remote else { throw SyncFailure.changed }
            let (entry, opener) = try current.makeOpener(type: "passkey", id: registration.id,
                secret: registration.secret, wrapSecret: list.syncBytes("wrap_secret", 32), proof: registration.proof)
            list["openers"] = try list.syncObjects("openers") + [entry]
            return ["add_openers": [opener]]
        }
        markActivation(nil)
    }

    func usePasskey(store: String) async throws {
        guard canReceiveDevice else { throw SyncFailure.changed }
        let transport = try SyncTransport(store)
        markActivation("U01")
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        markActivation("U02")
        let passkeys = try SyncPasskeys(options, base: store)
        markActivation("U03")
        let credential = try await passkeys.assert()
        guard credential.userID.count == 16 else { throw SyncFailure.identity }
        guard let prf = credential.prf?.first else { throw SyncFailure.unsupported }
        let device = try Data.syncRandom()
        let proof = ["type": "passkey", "credential_id": credential.credentialID.syncEncoded,
                     "client_data_json": credential.rawClientDataJSON.syncEncoded, "signature": credential.signature.syncEncoded,
                     "authenticator_data": credential.rawAuthenticatorData.syncEncoded, "user_handle": credential.userID.syncEncoded]
        markActivation("U04")
        let response = try await transport.request("POST", "/v1/open", body: [
            "challenge": options.syncString("challenge"), "proof": proof, "device": ["token_hash": device.syncHash.syncEncoded]
        ])
        try await attach(transport, record: response, id: credential.userID, device: device,
                         secret: prf.withUnsafeBytes { Data($0) }, type: "passkey", credential: credential.credentialID.syncEncoded)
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

import Foundation
import Observation
import os

/// A setup code waiting for the sign-in screen: from the App Clip's
/// handoff, a scanned scan code, or a pasted one. Memory only, never
/// logged, for one server, and read once.
@MainActor
final class PendingSetupCode {
    static let shared = PendingSetupCode()
    private var held: (server: String, code: String)?

    func hold(_ code: String, server: String) {
        held = (ServerRegistry.normalize(url: server), code)
    }

    /// The code for `server`, removed as it is read. A code for another server is dropped.
    func take(server: String) -> String? {
        defer { held = nil }
        guard let held, held.server == ServerRegistry.normalize(url: server) else { return nil }
        return held.code
    }

    func clear() { held = nil }
}

/// The calls one-tap sign-in makes.
protocol SetupCodeSignInAPI: Sendable {
    func setupCodeCapability() async throws -> APIv2SetupCodeCapability
    func previewSetupCode(_ code: String) async throws -> APIv2SetupCodePreview
    /// Redeems the code through `method` and installs the session.
    func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws
}

extension AuthService: SetupCodeSignInAPI {
    func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws {
        switch method {
        case .session:
            try await signInWithSetupCode(code)
        case .appKey:
            // Never chosen in a build without Silo Sync (`SetupCodeRedeem.appSupportsSync`).
            // Sync supplies its app-key redeem here.
            throw SetupCodeError.invalid
        }
    }
}

/// "Continue as Alex" on the sign-in screen (decision D1, contract C1): a
/// setup code the person brought from their computer signs them in with one
/// tap. The app checks that the server signs in with setup codes, previews
/// whose code it is without spending it, and redeems it only when the person
/// taps. Anything that doesn't work (no capability, an expired, used or
/// refused code, a code for another server, a network failure) leaves the
/// normal sign-in, with the server already filled in, and says why when it
/// helps.
@MainActor
@Observable
final class SetupCodeSignInModel {
    enum State: Equatable {
        case none
        case checking
        /// "Continue as `name`".
        case offer(name: String)
        case signingIn(name: String)
        /// The code expired, was used, or was refused: scan a new one.
        case refused
        /// The code is for another server.
        case wrongServer
        /// The check couldn't finish; normal sign-in is below.
        case failed
    }

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "setupCode")
    private(set) var state: State = .none
    /// The server signs in with setup codes, so the screen offers "Scan the
    /// code on your computer".
    private(set) var offersScan = false
    private var code: String?
    /// How the code signs in on this server, from its capability.
    private var method: SetupCodeRedeem?
    private let api: any SetupCodeSignInAPI
    private let appSupportsSync: Bool
    private let pending: PendingSetupCode

    init(api: any SetupCodeSignInAPI = AuthService.shared, pending: PendingSetupCode = .shared,
         appSupportsSync: Bool = SetupCodeRedeem.appSupportsSync) {
        self.api = api
        self.pending = pending
        self.appSupportsSync = appSupportsSync
    }

    /// On the sign-in screen for `serverURL`, whose verified identity is
    /// `serverId` when known: picks up a code brought here and offers it.
    func load(serverURL: String, serverId: String?) async {
        let held = pending.take(server: serverURL)
        let capability: APIv2SetupCodeCapability
        do {
            capability = try await api.setupCodeCapability()
        } catch {
            // An older server, or offline: normal sign-in.
            if held != nil { state = .failed }
            return
        }
        method = SetupCodeRedeem.choose(capability, appSupportsSync: appSupportsSync)
        // The capability names the deployment answering at this address. A
        // different one than the app connected to gets no one-tap at all.
        if let serverId, let answering = capability.serverId, !answering.isEmpty, answering != serverId {
            method = nil
            offersScan = false
            if held != nil { state = .wrongServer }
            return
        }
        offersScan = method != nil
        guard let held else { return }
        guard method != nil else {
            // This server doesn't sign in with setup codes; the code is dropped unread.
            state = .none
            return
        }
        await preview(held)
    }

    /// A code scanned on the sign-in screen ("Scan the code on your computer").
    func scanned(code: String, server: String, currentServerURL: String, serverId: String?) async {
        guard ServerRegistry.normalize(url: server) == ServerRegistry.normalize(url: currentServerURL) else {
            state = .wrongServer
            return
        }
        guard method != nil else { return }
        await preview(code)
    }

    private func preview(_ candidate: String) async {
        state = .checking
        do {
            let preview = try await api.previewSetupCode(candidate)
            code = candidate
            state = .offer(name: preview.accountName)
        } catch SetupCodeError.invalid {
            state = .refused
        } catch {
            Self.logger.error("Setup code preview failed: \(String(describing: type(of: error)), privacy: .public)")
            state = .failed
        }
    }

    /// The tap. Returns true once the session is installed.
    func continueSignIn() async -> Bool {
        guard case .offer(let name) = state, let code, let method else { return false }
        state = .signingIn(name: name)
        do {
            try await api.redeemSetupCode(code, using: method)
            self.code = nil
            state = .none
            return true
        } catch SetupCodeError.invalid {
            self.code = nil
            state = .refused
        } catch {
            Self.logger.error("Setup code sign-in failed: \(String(describing: type(of: error)), privacy: .public)")
            state = .offer(name: name)
            failedOnce = true
        }
        return false
    }

    /// A network failure on the tap keeps the offer and says so once.
    private(set) var failedOnce = false

    /// "Use a different account": the code is dropped.
    func useDifferentAccount() {
        code = nil
        state = .none
    }
}

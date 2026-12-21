import Foundation
import Observation
import os

/// A setup code waiting for the sign-in screen: from the App Clip's
/// handoff, a scanned scan code, or a pasted one. Memory only, never
/// logged, for one server, read once, and gone after the code's ten minutes.
@MainActor
final class PendingSetupCode {
    static let shared = PendingSetupCode()
    /// A setup code is good for ten minutes from when the web issued it.
    static let lifetime: TimeInterval = 600
    private var held: (server: String, code: String, expires: Date)?
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func hold(_ code: String, server: String, expires: Date? = nil) {
        held = (ServerRegistry.normalize(url: server), code, expires ?? now().addingTimeInterval(Self.lifetime))
    }

    /// The code for `server`, removed as it is read. A code for another
    /// server, or past its lifetime, is dropped.
    func take(server: String) -> String? {
        defer { held = nil }
        guard let held, held.expires > now(), Self.sameServer(held.server, ServerRegistry.normalize(url: server)) else {
            return nil
        }
        return held.code
    }

    /// The same address, or the HTTPS address connecting upgraded an
    /// `http://` one to on the same host.
    static func sameServer(_ held: String, _ target: String) -> Bool {
        if held == target { return true }
        guard let from = URLComponents(string: held), let to = URLComponents(string: target),
              from.scheme == "http", to.scheme == "https",
              let host = from.host?.lowercased(), host == to.host?.lowercased() else { return false }
        return true
    }

    func clear() { held = nil }

    /// Whether a code is held for `server`, without taking it.
    func holds(server: String) -> Bool {
        guard let held, held.expires > now() else { return false }
        return Self.sameServer(held.server, ServerRegistry.normalize(url: server))
    }
}

/// The calls one-tap sign-in makes.
protocol SetupCodeSignInAPI: Sendable {
    func setupCodeCapability() async throws -> APIv2SetupCodeCapability
    /// `redeem` names the redeem the tap will use, so the preview refuses
    /// what that redeem would.
    func previewSetupCode(_ code: String, redeem: SetupCodeRedeem) async throws -> APIv2SetupCodePreview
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
        /// The server couldn't check the code just now (503), or too many
        /// tries (429). The code is kept for Try again.
        case tryLater(rateLimited: Bool)
        /// The check couldn't finish; normal sign-in is below.
        case failed
        /// The code is for an account already signed in on this server: the
        /// app switches to it and leaves the code unused.
        case alreadySignedIn(name: String, accountId: String, serverId: String)
    }

    /// A signed-in account saved on the active server for a code's account
    /// name, if any: (local account ID, registry server ID).
    typealias SavedAccountLookup = @MainActor (_ name: String) -> (accountId: String, serverId: String)?

    /// The preview names the account only by username, which the server
    /// keeps unique without regard to case, so the match is the username on
    /// the server the code is for. Only a signed-in account counts: one that
    /// must sign in again is better served by the code itself.
    static func matchingAccount(named name: String, among accounts: [SavedAccountSummary]) -> SavedAccountSummary? {
        accounts.first { !$0.needsSignIn && $0.username?.caseInsensitiveCompare(name) == .orderedSame }
    }

    static let activeServerLookup: SavedAccountLookup = { name in
        guard let serverId = ServerRegistry.shared.activeServerId,
              let match = matchingAccount(named: name, among: AccountDirectory.shared.accounts(onServer: serverId))
        else { return nil }
        return (match.localAccountId, serverId)
    }

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "setupCode")
    private(set) var state: State = .none
    /// The server signs in with setup codes, so the screen offers "Scan the
    /// code on your computer".
    private(set) var offersScan = false
    private var code: String?
    /// When the offered code stops working (the preview's `expires_in`).
    private var codeExpires: Date?
    /// A code whose check couldn't run, for Try again.
    private var retryCode: String?
    /// The server the held code was taken for, to put it back if the
    /// screen goes away before the check answers.
    private var heldServer: String?
    /// How the code signs in on this server, from its capability.
    private var method: SetupCodeRedeem?
    private let api: any SetupCodeSignInAPI
    private let appSupportsSync: Bool
    private let pending: PendingSetupCode

    private let savedAccount: SavedAccountLookup

    init(api: any SetupCodeSignInAPI = AuthService.shared, pending: PendingSetupCode = .shared,
         appSupportsSync: Bool = SetupCodeRedeem.appSupportsSync,
         savedAccount: @escaping SavedAccountLookup = SetupCodeSignInModel.activeServerLookup) {
        self.api = api
        self.pending = pending
        self.appSupportsSync = appSupportsSync
        self.savedAccount = savedAccount
    }

    /// On the sign-in screen for `serverURL`, whose verified identity is
    /// `serverId` when known: picks up a code brought here and offers it.
    func load(serverURL: String, serverId: String?) async {
        let held = pending.take(server: serverURL)
        heldServer = serverURL
        let capability: APIv2SetupCodeCapability
        do {
            capability = try await api.setupCodeCapability()
        } catch {
            if let held, Self.isCancellation(error) {
                // The screen went away mid-check: keep the code for the next one.
                pending.hold(held, server: serverURL)
                return
            }
            // An older server, or offline: normal sign-in. Offline keeps the
            // code for Try again.
            if let held {
                if error is URLError {
                    retryCode = held
                    retryNeedsCapability = (serverURL, serverId)
                    state = .tryLater(rateLimited: false)
                } else {
                    state = .failed
                }
            }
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
        guard PendingSetupCode.sameServer(ServerRegistry.normalize(url: server),
                                          ServerRegistry.normalize(url: currentServerURL)) else {
            state = .wrongServer
            return
        }
        guard method != nil else { return }
        await preview(code)
    }

    private func preview(_ candidate: String) async {
        state = .checking
        do {
            guard let method else { return }
            let preview = try await api.previewSetupCode(candidate, redeem: method)
            // Same person as an account already signed in here: switch to it
            // and leave the code unused (setup-signin-spec.md).
            if let match = savedAccount(preview.accountName) {
                code = nil
                state = .alreadySignedIn(name: preview.accountName, accountId: match.accountId, serverId: match.serverId)
                return
            }
            code = candidate
            codeExpires = preview.expiresIn.map { Date().addingTimeInterval(TimeInterval(max($0, 0))) }
            // A new code focuses the screen on it again.
            showsOtherSignIn = false
            state = .offer(name: preview.accountName)
        } catch SetupCodeError.invalid {
            state = .refused
        } catch SetupCodeError.unavailable {
            retryCode = candidate
            state = .tryLater(rateLimited: false)
        } catch SetupCodeError.rateLimited {
            retryCode = candidate
            state = .tryLater(rateLimited: true)
        } catch where Self.isCancellation(error) {
            // The screen went away mid-check: keep the code for the next one.
            if let heldServer { pending.hold(candidate, server: heldServer) }
            state = .none
        } catch is URLError {
            // Offline or timed out: not a refusal.
            retryCode = candidate
            state = .tryLater(rateLimited: false)
        } catch {
            Self.logger.error("Setup code preview failed: \(String(describing: type(of: error)), privacy: .public)")
            state = .failed
        }
    }

    /// The capability read failed offline; Try again reads it first.
    private var retryNeedsCapability: (server: String, serverId: String?)?

    /// Try again after `.tryLater`.
    func retry() async {
        guard case .tryLater = state, let candidate = retryCode else { return }
        retryCode = nil
        if let target = retryNeedsCapability {
            retryNeedsCapability = nil
            pending.hold(candidate, server: target.server)
            await load(serverURL: target.server, serverId: target.serverId)
            return
        }
        await preview(candidate)
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }

    /// The tap. Returns true once the session is installed.
    func continueSignIn() async -> Bool {
        guard case .offer(let name) = state, let code, let method else { return false }
        if let codeExpires, codeExpires <= Date() {
            // Past its ten minutes: don't send it.
            self.code = nil
            state = .refused
            return false
        }
        state = .signingIn(name: name)
        notice = nil
        do {
            try await api.redeemSetupCode(code, using: method)
            self.code = nil
            state = .none
            return true
        } catch SetupCodeError.invalid {
            self.code = nil
            state = .refused
        } catch SetupCodeError.unavailable {
            // Not a refusal: keep the offer and say to try again later.
            state = .offer(name: name)
            notice = .tryLater
        } catch SetupCodeError.rateLimited {
            state = .offer(name: name)
            notice = .rateLimited
        } catch {
            Self.logger.error("Setup code sign-in failed: \(String(describing: type(of: error)), privacy: .public)")
            state = .offer(name: name)
            notice = .failed
        }
        return false
    }

    /// Why the last tap didn't sign in; the offer stays.
    enum Notice: Equatable { case failed, tryLater, rateLimited }

    var isSigningIn: Bool {
        if case .signingIn = state { return true }
        return false
    }
    private(set) var notice: Notice?

    /// "Use a different account" was tapped: the other ways to sign in show
    /// below, and Continue stays available above.
    private(set) var showsOtherSignIn = false

    /// While Continue is offered, the screen shows only it and "Use a
    /// different account" (setup-signin-spec.md); the fields, the other
    /// sign-in buttons and the footnote wait for that tap. Any other state,
    /// a failed code included, shows normal sign-in with the server filled in.
    var hidesOtherSignIn: Bool {
        guard !showsOtherSignIn else { return false }
        switch state {
        case .offer, .signingIn, .alreadySignedIn: return true
        default: return false
        }
    }

    /// "Use a different account": shows the other ways to sign in. The code
    /// is kept, so Continue still works.
    func useDifferentAccount() {
        showsOtherSignIn = true
    }
}

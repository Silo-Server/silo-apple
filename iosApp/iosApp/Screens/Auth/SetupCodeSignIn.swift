import Foundation
import Observation
import os

/// A setup code waiting for the sign-in screen: from a setup link (the App
/// Clip's or one opened in the app), or a scanned or pasted code. Memory
/// only, never logged, for one exact server, read once, and gone at its one
/// expiry.
@MainActor
final class PendingSetupCode {
    static let shared = PendingSetupCode()
    /// A setup code is good for ten minutes from when the web issued it.
    static let lifetime: TimeInterval = SetupHandoff.codeLifetime

    struct Held: Equatable, Sendable {
        /// The exact address the code is for, normalized.
        let server: String
        let code: String
        /// One expiry for the code's whole life: storage, setup, retry.
        let expires: Date
        /// The setup link it came with, if any.
        let linkID: String?
        /// The deployment the App Clip found at `server`, if it checked.
        let verifiedServerID: String?
    }

    private var held: Held?
    /// Bumped whenever the slot is emptied on purpose, so a screen that
    /// read the code earlier can't put an abandoned code back.
    private(set) var generation = 0
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func hold(_ code: String, server: String, expires: Date? = nil, linkID: String? = nil,
              verifiedServerID: String? = nil) {
        held = Held(server: ServerRegistry.normalize(url: server), code: code,
                    expires: expires ?? now().addingTimeInterval(Self.lifetime), linkID: linkID,
                    verifiedServerID: verifiedServerID)
    }

    /// Puts back a code read at `generation`, unless the slot was emptied or
    /// refilled since, or the code has expired.
    func restore(_ code: Held, readAt generation: Int) {
        guard generation == self.generation, held == nil, code.expires > now() else { return }
        held = code
    }

    /// The code for exactly `server`, removed as it is read. A code for
    /// another server, or past its expiry, is dropped.
    func take(server: String) -> Held? {
        defer { held = nil }
        guard let held, held.expires > now(), held.server == ServerRegistry.normalize(url: server) else { return nil }
        return held
    }

    /// Connecting to `candidate` verified that the server lives at `saved`
    /// (an `http://` address its overlay provider upgraded to HTTPS): a code
    /// held for `candidate` is for `saved` now. The only upgrade accepted.
    func follow(from candidate: String, to saved: String) {
        guard let current = held, current.server == ServerRegistry.normalize(url: candidate) else { return }
        held = Held(server: ServerRegistry.normalize(url: saved), code: current.code, expires: current.expires,
                    linkID: current.linkID, verifiedServerID: current.verifiedServerID)
    }

    /// Exactly the same server; an upgrade counts only through `follow`.
    static func sameServer(_ held: String, _ target: String) -> Bool {
        ServerRegistry.normalize(url: held) == ServerRegistry.normalize(url: target)
    }

    func clear() {
        held = nil
        generation += 1
    }

    /// The setup link of the code held, if any.
    var linkID: String? { held?.linkID }

    /// Whether a code is held for exactly `server`, without taking it.
    func holds(server: String) -> Bool {
        guard let held, held.expires > now() else { return false }
        return held.server == ServerRegistry.normalize(url: server)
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
    /// The server signs in with setup codes and its identity checked out, so
    /// the screen offers "Scan the code on your computer".
    private(set) var offersScan = false
    /// The code this screen is working with: offered, being checked, kept
    /// for Try again, or set aside while switching to its account. One
    /// expiry for its whole life.
    private var current: PendingSetupCode.Held?
    /// When `current` was read from the shared slot, so a screen that goes
    /// away puts it back only if nothing has replaced or cleared it since.
    private var readAt: Int?
    /// The capability read failed offline; Try again reads it first.
    private var retryNeedsCapability: (server: String, serverId: String?)?
    /// How the code signs in on this server, from its capability.
    private var method: SetupCodeRedeem?
    private let api: any SetupCodeSignInAPI
    private let appSupportsSync: Bool
    private let pending: PendingSetupCode
    private let now: () -> Date

    private let savedAccount: SavedAccountLookup

    init(api: any SetupCodeSignInAPI = AuthService.shared, pending: PendingSetupCode = .shared,
         appSupportsSync: Bool = SetupCodeRedeem.appSupportsSync,
         savedAccount: @escaping SavedAccountLookup = SetupCodeSignInModel.activeServerLookup,
         now: @escaping () -> Date = Date.init) {
        self.api = api
        self.pending = pending
        self.appSupportsSync = appSupportsSync
        self.savedAccount = savedAccount
        self.now = now
    }

    /// The setup link the code came with, so finishing sign-in, or a code
    /// that can't sign in, finishes that link and no newer one.
    var linkID: String? { current?.linkID }

    /// Takes a code brought for `serverURL` before anything else on the
    /// screen loads, so the fields and browser sign-in wait for its check.
    func claim(serverURL: String) {
        guard current == nil else { return }
        readAt = pending.generation
        guard let held = pending.take(server: serverURL) else { return }
        current = held
        state = .checking
    }

    /// On the sign-in screen for `serverURL`, whose verified identity is
    /// `serverId` when known: checks a code brought here and offers it.
    func load(serverURL: String, serverId: String?) async {
        claim(serverURL: serverURL)
        let held = current
        let capability: APIv2SetupCodeCapability
        do {
            capability = try await api.setupCodeCapability()
        } catch {
            guard let held else { return }
            if Self.isCancellation(error) {
                // The screen went away mid-check: keep the code for the next
                // one, unless the person left it on purpose.
                putBack(held)
                return
            }
            // An older server, or offline: normal sign-in. Offline keeps the
            // code for Try again.
            if error is URLError {
                retryNeedsCapability = (serverURL, serverId)
                state = .tryLater(rateLimited: false)
            } else {
                forget()
                state = .failed
            }
            return
        }
        method = SetupCodeRedeem.choose(capability, appSupportsSync: appSupportsSync)
        // A code goes only to the deployment the app connected to: the
        // capability must name it, and so must what the App Clip checked.
        // A different one gets no one-tap at all; an unknown one gets
        // normal sign-in.
        let connected = ServerIdentity.usable(serverId)
        let answering = ServerIdentity.usable(capability.serverId)
        let clipChecked = ServerIdentity.usable(held?.verifiedServerID)
        if let connected, let answering, connected != answering
            || (clipChecked != nil && clipChecked != connected) {
            method = nil
            offersScan = false
            if held != nil {
                forget()
                state = .wrongServer
            }
            return
        }
        guard method != nil else {
            // This server doesn't sign in with setup codes; the code is dropped unread.
            offersScan = false
            if held != nil {
                forget()
                state = .none
            }
            return
        }
        guard connected != nil, answering != nil else {
            method = nil
            offersScan = false
            if held != nil {
                forget()
                state = .failed
            }
            return
        }
        offersScan = true
        guard let held else { return }
        await preview(held)
    }

    /// A code scanned on the sign-in screen ("Scan the code on your computer").
    /// Only offered once the server's identity checked out (`offersScan`).
    func scanned(code: String, server: String, currentServerURL: String) async {
        guard PendingSetupCode.sameServer(server, currentServerURL) else {
            state = .wrongServer
            return
        }
        guard method != nil, offersScan else { return }
        let held = PendingSetupCode.Held(server: ServerRegistry.normalize(url: server), code: code,
                                         expires: now().addingTimeInterval(PendingSetupCode.lifetime),
                                         linkID: nil, verifiedServerID: nil)
        current = held
        readAt = nil
        await preview(held)
    }

    private func preview(_ candidate: PendingSetupCode.Held) async {
        guard candidate.expires > now() else {
            // Past its ten minutes: never sent.
            forget()
            state = .refused
            return
        }
        state = .checking
        do {
            guard let method else { return }
            let preview = try await api.previewSetupCode(candidate.code, redeem: method)
            // Same person as an account already signed in here: switch to it
            // and leave the code unused (setup-signin-spec.md). The code is
            // set aside until the switch opens the account.
            if let match = savedAccount(preview.accountName) {
                state = .alreadySignedIn(name: preview.accountName, accountId: match.accountId, serverId: match.serverId)
                return
            }
            // The server may know the code ends sooner; it never lasts longer.
            if let seconds = preview.expiresIn {
                let serverExpiry = now().addingTimeInterval(TimeInterval(max(seconds, 0)))
                if serverExpiry < candidate.expires {
                    current = PendingSetupCode.Held(server: candidate.server, code: candidate.code,
                                                    expires: serverExpiry, linkID: candidate.linkID,
                                                    verifiedServerID: candidate.verifiedServerID)
                }
            }
            // A new code focuses the screen on it again.
            showsOtherSignIn = false
            state = .offer(name: preview.accountName)
        } catch SetupCodeError.invalid {
            forget()
            state = .refused
        } catch SetupCodeError.unavailable {
            state = .tryLater(rateLimited: false)
        } catch SetupCodeError.rateLimited {
            state = .tryLater(rateLimited: true)
        } catch where Self.isCancellation(error) {
            // The screen went away mid-check: keep the code for the next
            // one, unless the person left it on purpose.
            putBack(candidate)
            state = .none
        } catch is URLError {
            // Offline or timed out: not a refusal.
            state = .tryLater(rateLimited: false)
        } catch {
            Self.logger.error("Setup code preview failed: \(String(describing: type(of: error)), privacy: .public)")
            forget()
            state = .failed
        }
    }

    /// Try again after `.tryLater`.
    func retry() async {
        guard case .tryLater = state, let candidate = current else { return }
        if let target = retryNeedsCapability {
            retryNeedsCapability = nil
            current = nil
            readAt = pending.generation
            pending.restore(candidate, readAt: pending.generation)
            await load(serverURL: target.server, serverId: target.serverId)
            return
        }
        await preview(candidate)
    }

    /// Switching to the code's account opened it: the code stays unused.
    func switchOpened() {
        forget()
    }

    /// Switching to the code's account didn't open it (its session was
    /// refused on the way, so it needs signing in again): the code is still
    /// good for it, so it goes back for the sign-in screen to offer.
    func switchDidNotOpen() {
        guard case .alreadySignedIn = state, let held = current else { return }
        current = nil
        state = .none
        pending.clear()
        pending.hold(held.code, server: held.server, expires: held.expires, linkID: held.linkID,
                     verifiedServerID: held.verifiedServerID)
    }

    private func putBack(_ held: PendingSetupCode.Held) {
        current = nil
        if let readAt { pending.restore(held, readAt: readAt) }
    }

    private func forget() {
        current = nil
        retryNeedsCapability = nil
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }

    /// The tap. Returns true once the session is installed.
    func continueSignIn() async -> Bool {
        guard case .offer(let name) = state, let held = current, let method else { return false }
        guard held.expires > now() else {
            // Past its ten minutes: don't send it.
            forget()
            state = .refused
            return false
        }
        state = .signingIn(name: name)
        notice = nil
        do {
            try await api.redeemSetupCode(held.code, using: method)
            state = .none
            return true
        } catch SetupCodeError.invalid {
            forget()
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
        case .checking, .offer, .signingIn, .alreadySignedIn: return true
        default: return false
        }
    }

    /// A setup code is being checked or offered: browser sign-in doesn't
    /// start by itself until that settles or the person asks for another way.
    var holdsBackAutoStart: Bool { hidesOtherSignIn }

    /// "Use a different account": shows the other ways to sign in. The code
    /// is kept, so Continue still works.
    func useDifferentAccount() {
        showsOtherSignIn = true
    }
}

import Foundation
import Observation
import os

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
    /// The server signs in with setup codes, makes them too, and its
    /// identity checked out, so the screen offers "Scan the code on your
    /// computer".
    private(set) var offersScan = false
    /// The setup attempt this screen is working on (`SetupAttempt`), kept
    /// through every ending so the right attempt is the one finished.
    private(set) var attemptID: String?
    /// The attempt came with a code, even if it has expired since.
    private var claimedCode = false
    /// The capability read failed offline; Try again reads it first.
    private var retryNeedsCapability: (server: String, serverId: String?)?
    /// How the code signs in on this server, from its capability.
    private var method: SetupCodeRedeem?
    private let api: any SetupCodeSignInAPI
    private let appSupportsSync: Bool
    private let attempts: SetupAttempt
    private let now: () -> Date
    private let savedAccount: SavedAccountLookup

    /// The account the server says a session belongs to, after a switch.
    struct SwitchedSession: Equatable, Sendable {
        let username: String?
        let localAccountId: String?
        let serverId: String?
    }
    typealias SessionCheck = @MainActor () async -> SwitchedSession?
    static let liveSessionCheck: SessionCheck = {
        guard let account = try? await AuthService.shared.currentAccount(),
              let open = AuthService.shared.openAccount else { return nil }
        return SwitchedSession(username: account.username, localAccountId: open.localAccountId,
                               serverId: ServerRegistry.shared.activeServerId)
    }
    private let sessionCheck: SessionCheck

    init(api: any SetupCodeSignInAPI = AuthService.shared, attempts: SetupAttempt = .shared,
         appSupportsSync: Bool = SetupCodeRedeem.appSupportsSync,
         savedAccount: @escaping SavedAccountLookup = SetupCodeSignInModel.activeServerLookup,
         sessionCheck: @escaping SessionCheck = SetupCodeSignInModel.liveSessionCheck,
         now: @escaping () -> Date = Date.init) {
        self.api = api
        self.attempts = attempts
        self.appSupportsSync = appSupportsSync
        self.savedAccount = savedAccount
        self.sessionCheck = sessionCheck
        self.now = now
    }

    /// The attempt's code while it is still this screen's attempt and good.
    private var attempt: SetupAttempt.Current? {
        guard let attemptID, let current = attempts.current, current.id == attemptID else { return nil }
        return current
    }

    /// Picks up the attempt that leads to sign-in on `serverURL` before
    /// anything else on the screen loads, so the fields and browser sign-in
    /// wait for its code's check.
    ///
    /// A newer attempt for this server replaces the one the screen had:
    /// SwiftUI can keep the same sign-in screen through setup's quick round
    /// trip for a second link, and that screen must offer the newer code.
    func claim(serverURL: String) {
        guard let current = attempts.forSignIn(server: serverURL), current.id != attemptID else { return }
        attemptID = current.id
        claimedCode = current.code != nil
        retryNeedsCapability = nil
        serverExpiry = nil
        notice = nil
        showsOtherSignIn = false
        state = claimedCode ? .checking : .none
    }

    /// On the sign-in screen for `serverURL`, whose verified identity is
    /// `serverId` when known: checks the attempt's code and offers it.
    func load(serverURL: String, serverId: String?) async {
        claim(serverURL: serverURL)
        // Everything after an await is for this attempt only: the screen may
        // have moved to a newer one meanwhile (`claim`).
        let id = attemptID
        let hasCode = claimedCode
        let capability: APIv2SetupCodeCapability
        do {
            capability = try await api.setupCodeCapability()
        } catch {
            guard attemptID == id, hasCode, !Self.isCancellation(error) else { return }
            // An older server, or offline: normal sign-in. Offline keeps the
            // code for Try again.
            if error is URLError {
                retryNeedsCapability = (serverURL, serverId)
                state = .tryLater(rateLimited: false)
            } else {
                end(.failed, for: id)
            }
            return
        }
        guard attemptID == id else { return }
        method = SetupCodeRedeem.choose(capability, appSupportsSync: appSupportsSync)
        // A code goes only to the deployment the app connected to: the
        // capability must name it, and so must what the App Clip checked.
        // A different one gets no one-tap at all; an unknown one gets
        // normal sign-in.
        let connected = ServerIdentity.usable(serverId)
        let answering = ServerIdentity.usable(capability.serverId)
        let clipChecked = ServerIdentity.usable(attempt?.verifiedServerID)
        if let connected, let answering, connected != answering
            || (clipChecked != nil && clipChecked != connected) {
            method = nil
            offersScan = false
            if hasCode { end(.wrongServer, for: id) }
            return
        }
        guard method != nil else {
            // This server doesn't sign in with setup codes; the code is dropped unread.
            offersScan = false
            if hasCode { end(.none, for: id) }
            return
        }
        guard connected != nil, answering != nil else {
            method = nil
            offersScan = false
            if hasCode { end(.failed, for: id) }
            return
        }
        // "Scan the code on your computer" only where the server also makes
        // setup codes: a first-step server accepts them but has no panel to
        // show one. A code brought here still works on either.
        offersScan = capability.setupCodes == true
        guard hasCode else { return }
        await preview()
    }

    /// A code scanned on the sign-in screen ("Scan the code on your
    /// computer"). It starts a new attempt here, replacing any other. Only
    /// offered once the server's identity checked out (`offersScan`).
    func scanned(code: String, server: String, currentServerURL: String) async {
        guard ServerRegistry.normalize(url: server) == ServerRegistry.normalize(url: currentServerURL) else {
            state = .wrongServer
            return
        }
        guard method != nil, offersScan,
              let started = attempts.startOnSignIn(server: currentServerURL, code: code) else { return }
        attemptID = started.id
        claimedCode = true
        await preview()
    }

    private func preview() async {
        guard let attempt, let code = attempt.usableCode(now: now()) else {
            // Past its ten minutes, or the attempt was replaced: never sent.
            end(.refused, for: attemptID)
            return
        }
        let id = attempt.id
        guard let method else { return }
        state = .checking
        let answer: Result<APIv2SetupCodePreview, Error>
        do {
            answer = .success(try await api.previewSetupCode(code, redeem: method))
        } catch {
            answer = .failure(error)
        }
        // An answer for an attempt the screen has left changes nothing here.
        guard attemptID == id, self.attempt != nil else { return }
        do {
            let preview = try answer.get()
            // The server may know the code ends sooner; it never lasts longer.
            serverExpiry = preview.expiresIn.map { now().addingTimeInterval(TimeInterval(max($0, 0))) }
            // Same person as an account already signed in here: switch to it
            // once and leave the code unused (setup-signin-spec.md). After a
            // switch that didn't work, Continue is offered instead.
            if let match = savedAccount(preview.accountName), attempts.beginSwitch(id: id) {
                state = .alreadySignedIn(name: preview.accountName, accountId: match.accountId, serverId: match.serverId)
                return
            }
            // A new code focuses the screen on it again.
            showsOtherSignIn = false
            state = .offer(name: preview.accountName)
        } catch SetupCodeError.invalid {
            end(.refused, for: id)
        } catch SetupCodeError.unavailable {
            state = .tryLater(rateLimited: false)
        } catch SetupCodeError.rateLimited {
            state = .tryLater(rateLimited: true)
        } catch where Self.isCancellation(error) {
            // The screen went away mid-check; the attempt keeps the code.
            state = .none
        } catch is URLError {
            // Offline or timed out: not a refusal.
            state = .tryLater(rateLimited: false)
        } catch {
            Self.logger.error("Setup code preview failed: \(String(describing: type(of: error)), privacy: .public)")
            end(.failed, for: id)
        }
    }

    /// When the preview said the code ends, if sooner than the attempt's expiry.
    private var serverExpiry: Date?

    /// Try again after `.tryLater`.
    func retry() async {
        guard case .tryLater = state, attempt != nil else { return }
        if let target = retryNeedsCapability {
            retryNeedsCapability = nil
            await load(serverURL: target.server, serverId: target.serverId)
            return
        }
        await preview()
    }

    /// The switch to the code's account came back: `opened` is whether the
    /// account opened. It counts only once the server accepts its session.
    /// Returns whether it was confirmed.
    @discardableResult
    func switchFinished(opened: Bool) async -> Bool {
        guard case .alreadySignedIn(let name, let accountId, let serverId) = state, let id = attemptID else { return false }
        var confirmed = false
        if opened, let session = await sessionCheck() {
            // The account that opened must be the code's: its name (a saved
            // account renamed since may match the old one), on the account
            // and server the switch was for.
            confirmed = session.username?.caseInsensitiveCompare(name) == .orderedSame
                && session.localAccountId == accountId && session.serverId == serverId
        }
        switchEnded(confirmed: confirmed, for: id)
        return confirmed
    }

    /// The switch to the code's account ended. `confirmed`: the account
    /// opened and the server accepted its session, so the code stays unused
    /// and the attempt is done. Otherwise, for any reason, Continue is
    /// offered with the code, and the switch isn't tried again.
    /// `id` is the attempt the switch was for; if the screen has moved to a
    /// newer one meanwhile, only that attempt hears the result.
    func switchEnded(confirmed: Bool, for id: String) {
        attempts.switchEnded(id: id, confirmed: confirmed)
        guard attemptID == id, case .alreadySignedIn(let name, _, _) = state else { return }
        state = confirmed ? .none : .offer(name: name)
    }

    /// Attempt `id`'s code can't sign in: that attempt ends, and, while it is
    /// still the screen's, `state` says why.
    private func end(_ state: State, for id: String?) {
        attempts.finish(id)
        guard attemptID == id else { return }
        retryNeedsCapability = nil
        self.state = state
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }

    /// The tap. Returns true once the session is installed; the attempt is
    /// then done.
    func continueSignIn() async -> Bool {
        guard case .offer(let name) = state, let attempt, let method else { return false }
        let id = attempt.id
        guard let code = attempt.usableCode(now: now()), serverExpiry.map({ $0 > now() }) ?? true else {
            // Past its ten minutes: don't send it.
            end(.refused, for: id)
            return false
        }
        state = .signingIn(name: name)
        notice = nil
        let failure: Error?
        do {
            try await api.redeemSetupCode(code, using: method)
            failure = nil
        } catch {
            failure = error
        }
        guard let failure else {
            // A real session, even if a newer attempt reached this screen
            // meanwhile: this attempt is done, and the newer one opens setup
            // as a new link does.
            attempts.finish(id)
            if attemptID == id { state = .none }
            return true
        }
        // A failure for an attempt the screen has left changes nothing here.
        guard attemptID == id else { return false }
        switch failure {
        case SetupCodeError.invalid:
            end(.refused, for: id)
        case SetupCodeError.unavailable:
            // Not a refusal: keep the offer and say to try again later.
            state = .offer(name: name)
            notice = .tryLater
        case SetupCodeError.rateLimited:
            state = .offer(name: name)
            notice = .rateLimited
        default:
            Self.logger.error("Setup code sign-in failed: \(String(describing: type(of: failure)), privacy: .public)")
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

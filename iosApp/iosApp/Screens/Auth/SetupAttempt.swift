import Foundation
import Observation

/// The one setup attempt in progress, from a link tapped (or a code scanned
/// or pasted) to its sign-in, and its only owner. A fresh link wins (decided
/// 21 Dec, setup-signin-spec.md): it opens server setup and offers "Continue
/// as …", even when other accounts are saved.
///
/// The attempt's server, code, expiry and what the App Clip verified live in
/// its saved record (`SetupHandoffStore`), so a relaunch or the Clip's
/// handoff picks it up. Its progress (how far it got, the address connecting
/// saved, whether an account switch was tried) lives here. Screens read the
/// attempt from here and report back with its ID; anything reported for an
/// attempt that is no longer the current one is ignored. Only this starts,
/// replaces, finishes or abandons an attempt, and the code never leaves it.
@MainActor
@Observable
final class SetupAttempt {
    static let shared = SetupAttempt()

    enum Stage: Equatable, Sendable {
        /// Saved, and setup hasn't taken it yet.
        case waiting
        /// Setup is connecting to it.
        case connecting
        /// Connected: sign-in on `savedServer` is where it leads.
        case signIn
        /// The code is for an account already signed in here, and the app is
        /// switching to it. The screens it passes through don't reopen setup.
        case switching
    }

    struct Current: Equatable, Sendable {
        let id: String
        /// The address the link or code named.
        let server: String
        /// The address connecting saved: `server`, or the HTTPS origin an
        /// overlay provider upgraded an `http://` address to. Normalized.
        let savedServer: String
        let code: String?
        let codeExpires: Date?
        /// The deployment the App Clip found at `server`, if it checked.
        let verifiedServerID: String?
        let savedAt: Date
        let stage: Stage
        /// "Same person, switch to their account" was tried for this
        /// attempt. It isn't tried again: Continue is offered instead.
        let triedSwitch: Bool

        func usableCode(now: Date = Date()) -> String? {
            guard let code, let codeExpires, codeExpires > now else { return nil }
            return code
        }
    }

    /// Bumped when a link arrives while the app runs, so the app routes to
    /// setup and a setup screen already showing takes it.
    private(set) var arrivals = 0
    /// Bumped each time the app goes back to setup for the attempt. A setup
    /// screen SwiftUI kept on through a quick leave-and-return hears it.
    private(set) var reopens = 0
    /// Bumped when an attempt reaches sign-in, so a sign-in screen already
    /// showing for its server (the launch may have put one up first) takes it.
    private(set) var readyForSignIn = 0

    private struct Progress {
        let id: String
        var stage: Stage
        var savedServer: String?
    }

    /// Memory only: after a relaunch, a saved attempt starts over at
    /// `.waiting`, so setup opens for it again.
    private var progress: Progress?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let now: () -> Date

    init(defaults: UserDefaults? = SetupHandoffStore.shared, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    /// The attempt, if one is under way and not finished. Read from its
    /// saved record each time, so the Clip's check and the code's expiry
    /// always show.
    var current: Current? {
        guard let record = SetupHandoffStore.current(now: now(), defaults: defaults) else { return nil }
        let progress = progress?.id == record.id ? progress : nil
        return Current(id: record.id, server: record.server,
                       savedServer: progress?.savedServer ?? ServerRegistry.normalize(url: record.server),
                       code: record.code, codeExpires: record.codeExpires, verifiedServerID: record.serverID,
                       savedAt: record.savedAt, stage: progress?.stage ?? .waiting,
                       triedSwitch: record.switchTried == true)
    }

    // MARK: Starting

    /// A link opened in the app (or by the Clip, which saves it itself):
    /// it replaces any attempt under way.
    @discardableResult
    func start(_ handoff: SetupHandoff, arrived: Bool = true) -> String {
        SetupHandoffStore.save(handoff, defaults: defaults)
        progress = Progress(id: handoff.id, stage: .waiting)
        if arrived { arrivals += 1 }
        return handoff.id
    }

    /// A code scanned or pasted on setup: an attempt like a link's, which
    /// setup connects to straight away.
    func startScanned(server: String, code: String) -> Current? {
        let id = start(.opened(server: server, code: code, now: now()), arrived: false)
        progress?.stage = .connecting
        return current.flatMap { $0.id == id ? $0 : nil }
    }

    /// A code scanned on the sign-in screen for the server it shows: the
    /// attempt starts already connected there.
    func startOnSignIn(server: String, code: String) -> Current? {
        let id = start(.opened(server: server, code: code, now: now()), arrived: false)
        progress?.stage = .signIn
        progress?.savedServer = ServerRegistry.normalize(url: server)
        return current.flatMap { $0.id == id ? $0 : nil }
    }

    // MARK: Setup

    /// Setup takes the attempt to connect to it. A server the person brought
    /// to setup another way (`hasPrefill`) wins, and the attempt is dropped.
    func takeForSetup(hasPrefill: Bool) -> Current? {
        guard !hasPrefill else {
            abandon(current?.id)
            return nil
        }
        guard let attempt = current else { return nil }
        progress = Progress(id: attempt.id, stage: .connecting)
        return current
    }

    enum Connected: Equatable {
        /// Not the current attempt any more: a newer one replaced it.
        case stale
        /// No sign-in follows: the server is signed in and no code came. The
        /// attempt is finished.
        case profiles
        /// The server is signed in, and the code may be for someone else:
        /// sign-in as another account decides.
        case addAccount
        case signIn
    }

    /// Setup connected attempt `id`'s address and the server was saved as
    /// `saved`. Says where the app goes next.
    func connected(id: String, saved: String, signedIn: Bool) -> Connected {
        guard let attempt = current, attempt.id == id else { return .stale }
        progress = Progress(id: id, stage: .signIn, savedServer: ServerRegistry.normalize(url: saved))
        readyForSignIn += 1
        guard signedIn else { return .signIn }
        guard attempt.usableCode(now: now()) != nil else {
            finish(id)
            return .profiles
        }
        return .addAccount
    }

    // MARK: Sign-in

    /// The attempt that leads to sign-in on `server`, if any.
    func forSignIn(server: String) -> Current? {
        guard let attempt = current, attempt.stage == .signIn,
              attempt.savedServer == ServerRegistry.normalize(url: server) else { return nil }
        return attempt
    }

    /// Asks to switch to the code's account for attempt `id`. True once per
    /// attempt; after that, Continue is offered instead.
    func beginSwitch(id: String) -> Bool {
        guard progress?.id == id, let attempt = current, attempt.id == id, !attempt.triedSwitch else { return false }
        // Saved with the attempt, so a relaunch doesn't switch again.
        SetupHandoffStore.markSwitchTried(linkID: id, defaults: defaults)
        progress?.stage = .switching
        return true
    }

    /// The switch for attempt `id` ended. Confirmed (the account opened and
    /// the server accepted its session): the attempt is done and its code
    /// stays unused. Otherwise it goes back to sign-in with the code, and
    /// the app checks again where to go, since the switch may have left it
    /// on Change Account.
    func switchEnded(id: String, confirmed: Bool) {
        guard progress?.id == id, current?.id == id else { return }
        if confirmed {
            finish(id)
        } else {
            progress?.stage = .signIn
            arrivals += 1
            // A sign-in screen the switch passed to (#1524's expiry route)
            // found nothing while it ran: it takes the attempt now.
            readyForSignIn += 1
        }
    }

    // MARK: Ending

    /// Attempt `id` is done: it signed in, switched, its code can't sign
    /// in, or the person left it. Its record and code go. Another attempt is
    /// left alone.
    func finish(_ id: String?) {
        guard let id else { return }
        SetupHandoffStore.discard(linkID: id, defaults: defaults)
        if progress?.id == id { progress = nil }
    }

    /// The person left attempt `id` (Back, Cancel, declining plain HTTP,
    /// another server): the same as finishing it.
    func abandon(_ id: String?) {
        finish(id)
    }

    // MARK: Routing

    /// Whether to leave the current screen for server setup: an attempt is
    /// waiting within its ten minutes, the app has finished deciding where
    /// it starts, and the attempt isn't already where it leads (setup
    /// showing, or its own sign-in). After a late re-route (a session check
    /// of a server that's down), setup opens for it again.
    func opensSetup(authState: AppRouter.AuthState, activeServer: String) -> Bool {
        guard let attempt = current,
              now().timeIntervalSince(attempt.savedAt) < SetupHandoffStore.reopenWindow else { return false }
        guard attempt.stage != .switching, authState != .loading, authState != .needsServerSetup else { return false }
        let onItsSignIn = attempt.stage == .signIn && !activeServer.isEmpty
            && attempt.savedServer == ServerRegistry.normalize(url: activeServer)
        return !(authState == .needsLogin && onItsSignIn)
    }

    func noteReopen() { reopens += 1 }
}

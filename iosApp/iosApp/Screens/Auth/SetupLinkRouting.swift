import Foundation
import Observation

/// A fresh setup link wins (decided 21 Dec, setup-signin-spec.md): a handoff
/// from the App Clip, or a setup link opened in the installed app, opens
/// server setup for that server and offers "Continue as …", even when other
/// accounts are saved. Back from setup still returns to Change Account when
/// a saved account can open a profile.
@MainActor
@Observable
final class SetupLinkRouting {
    static let shared = SetupLinkRouting()

    /// Bumped when a setup link arrives while the app runs, so the app
    /// routes to setup and a setup screen already showing takes it.
    private(set) var arrivals = 0

    /// Bumped each time the app goes back to setup for a waiting link. A
    /// setup screen SwiftUI kept on through a quick leave-and-return (a
    /// launch's late session check landing during the connect) hears it.
    private(set) var reopens = 0

    func noteReopen() { reopens += 1 }

    /// Keeps a setup link opened in the app. Returns false for any other URL.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard let link = SetupLink(url) else { return false }
        SetupHandoffStore.save(link)
        arrivals += 1
        return true
    }

    /// The link setup took and is following to sign-in: its ID, and the
    /// server it leads to (the address connecting saved, which an overlay
    /// provider may have upgraded to HTTPS). Memory only: after a relaunch,
    /// a waiting link opens setup again.
    struct Followed: Equatable, Sendable {
        let id: String
        var server: String
    }

    private(set) var following: Followed?

    /// Setup took `handoff`: it is the link being followed now.
    func follow(_ handoff: SetupHandoff) {
        following = Followed(id: handoff.id, server: ServerRegistry.normalize(url: handoff.server))
    }

    /// Connecting to the followed link's address saved the server as
    /// `saved`: sign-in there is where the link leads.
    func followedLinkConnected(id: String, saved: String) {
        guard following?.id == id else { return }
        following?.server = ServerRegistry.normalize(url: saved)
    }

    /// The link being followed, if it leads to sign-in on `server`.
    func followedLink(on server: String) -> Followed? {
        guard let following, following.server == ServerRegistry.normalize(url: server) else { return nil }
        return following
    }

    /// Whether to leave the current screen for server setup: a fresh link
    /// is waiting, the app has finished deciding where it starts, and that
    /// link isn't already being followed (setup showing takes it; sign-in
    /// for it is where it leads). The link stays saved until sign-in for it
    /// finishes, so a late re-route of the launch (a session check of a
    /// server that's down) opens setup for it again. A newer link, even for
    /// the same server, opens setup for itself.
    static func opensServerSetup(hasFreshHandoff: Bool, authState: AppRouter.AuthState,
                                 signInIsForLink: Bool = false) -> Bool {
        guard hasFreshHandoff, authState != .loading, authState != .needsServerSetup else { return false }
        return !(authState == .needsLogin && signInIsForLink)
    }

    /// Whether the sign-in showing on `activeServer` is the one `fresh`
    /// leads to: setup took that very link and connected it there.
    static func signInIsFor(_ fresh: SetupHandoff?, following: Followed?, activeServer: String) -> Bool {
        guard let fresh, let following, following.id == fresh.id, !activeServer.isEmpty else { return false }
        return following.server == ServerRegistry.normalize(url: activeServer)
    }

    /// The link `id` is finished with: sign-in for it completed, its code
    /// can't sign in, or the person left it. Its record and code go, and it
    /// stops reopening setup. A newer link is left alone.
    static func finish(_ id: String?) {
        guard let id else { return }
        SetupHandoffStore.discard(linkID: id)
        if PendingSetupCode.shared.linkID == id { PendingSetupCode.shared.clear() }
        if shared.following?.id == id { shared.following = nil }
    }

    /// The person left the link being followed ("Use a different server",
    /// Back or Cancel): it and any code waiting in memory go.
    static func abandon() {
        finish(shared.following?.id)
        PendingSetupCode.shared.clear()
    }
}

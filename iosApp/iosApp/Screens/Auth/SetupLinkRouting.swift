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

    /// Keeps a setup link opened in the app. Returns false for any other URL.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard let link = SetupLink(url) else { return false }
        SetupHandoffStore.save(link)
        arrivals += 1
        return true
    }

    /// Whether to leave the current screen for server setup: a fresh link
    /// is waiting, the app has finished deciding where it starts, and the
    /// link isn't already being followed (setup showing takes it; sign-in
    /// for the link's server is where it leads). The link stays saved until
    /// sign-in finishes, so a late re-route of the launch (a session check
    /// of a server that's down) opens setup for it again.
    static func opensServerSetup(hasFreshHandoff: Bool, authState: AppRouter.AuthState,
                                 signInIsForLink: Bool = false) -> Bool {
        guard hasFreshHandoff, authState != .loading, authState != .needsServerSetup else { return false }
        return !(authState == .needsLogin && signInIsForLink)
    }

    /// Whether sign-in showing for `activeServer` is for the link's server.
    static func isLinkServer(_ linkServer: String?, activeServer: String) -> Bool {
        guard let linkServer, !activeServer.isEmpty else { return false }
        return PendingSetupCode.sameServer(ServerRegistry.normalize(url: linkServer),
                                           ServerRegistry.normalize(url: activeServer))
    }

    /// A setup link is finished with: sign-in for it completed, its code
    /// can't sign in, or the person backed out. It stops reopening setup.
    static func linkFinished() {
        SetupHandoffStore.drop()
    }
}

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

    /// Whether to leave the current screen for server setup: a fresh handoff
    /// is waiting, the app has finished deciding where it starts, and setup
    /// isn't showing already (it takes the handoff itself).
    static func opensServerSetup(hasFreshHandoff: Bool, authState: AppRouter.AuthState) -> Bool {
        hasFreshHandoff && authState != .loading && authState != .needsServerSetup
    }
}

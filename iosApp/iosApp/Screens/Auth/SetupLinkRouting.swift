import Foundation

/// Setup links opened in the installed app. Each one starts a setup attempt
/// (`SetupAttempt`), which owns it from there.
@MainActor
enum SetupLinkRouting {
    /// Starts an attempt for a setup link. Returns false for any other URL.
    @discardableResult
    static func receive(_ url: URL, attempts: SetupAttempt = .shared) -> Bool {
        guard let link = SetupLink(url) else { return false }
        attempts.start(.opened(server: link.server, code: link.code))
        return true
    }
}

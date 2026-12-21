import Foundation

/// Setup links opened in the installed app: a connect.siloserver.org setup
/// link, or `silo://connect`. Each one starts a setup attempt
/// (`SetupAttempt`), which owns it from there.
@MainActor
enum SetupLinkRouting {
    /// Starts an attempt for a setup link or a `silo://connect` link.
    /// Returns false for any other URL.
    @discardableResult
    static func receive(_ url: URL, attempts: SetupAttempt = .shared) -> Bool {
        if let link = SetupLink(url) {
            attempts.start(.opened(server: link.server, code: link.code))
        } else if let server = connectServer(url) {
            attempts.start(.opened(server: server, code: nil))
        } else {
            return false
        }
        return true
    }

    /// `silo://connect?server=<url-encoded address>`: the link site's "Already
    /// have Silo? Open it". It names a server and never a code (any app can
    /// claim `silo://`), so setup connects to it and shows normal sign-in.
    /// The address must be in its one canonical spelling; any other
    /// parameter is ignored.
    nonisolated static func connectServer(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "silo", url.host?.lowercased() == "connect",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let server = components.queryItems?.first(where: { $0.name == "server" })?.value,
              server.utf8.count <= SetupLink.maxAddressBytes,
              ScanCode.isServerAddress(server)
        else { return nil }
        return server
    }
}

#if os(iOS)
import Foundation
import os

/// The one way in for links opened in the app, whichever route SwiftUI
/// used: `onOpenURL`, or a Universal Link handed over as a browsing user
/// activity (`onContinueUserActivity`). The same link arriving through both
/// within a moment is taken once.
@MainActor
final class IncomingLinks {
    static let shared = IncomingLinks()

    enum Route: String, Sendable {
        case openURL
        case userActivity
    }

    /// The same link again within this long is the other route's copy.
    static let repeatWindow: TimeInterval = 5

    /// Describes where the app is (its auth state), for the log. Installed
    /// by the root view, which owns the router.
    var describeState: (@MainActor () -> String)?

    private var last: (url: URL, at: Date)?
    private let now: () -> Date
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "IncomingLink")

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Whether `url` is new, not the other route's copy of one just taken.
    func isNew(_ url: URL) -> Bool {
        let time = now()
        if let last, last.url == url, time.timeIntervalSince(last.at) < Self.repeatWindow { return false }
        last = (url, time)
        return true
    }

    /// Takes a link from either route. Logs that it arrived, how, and where
    /// the app was, never the link itself (a setup link carries a code).
    func handle(_ url: URL, via route: Route) {
        let new = isNew(url)
        let isSetupLink = SetupLink(url) != nil || SetupLinkRouting.connectServer(url) != nil
        let state = describeState?() ?? "unknown"
        Self.logger.notice("""
            Link arrived via \(route.rawValue, privacy: .public) in \(state, privacy: .public); \
            setup link: \(isSetupLink, privacy: .public); repeat: \(!new, privacy: .public)
            """)
        guard new else { return }
        // The browser sign-in's app redirect is never a deep link: it goes
        // to the flow in progress, or nowhere.
        if NativeSignIn.isCallback(url) {
            SystemWebAuthenticationRunner.shared.receiveExternalCallback(url)
            return
        }
        if SetupLinkRouting.receive(url) { return }
        SiloDeepLinkCoordinator.shared.receive(url)
    }
}
#endif

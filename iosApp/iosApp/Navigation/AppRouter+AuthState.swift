import Foundation

extension AppRouter {
    enum AuthState: Equatable {
        /// App is launching; checking for stored credentials.
        case loading
        /// No server URL has been configured yet.
        case needsServerSetup
        /// Server known but user is not signed in.
        case needsLogin
        /// A remembered server responded authoritatively but cannot safely use
        /// the restored session. Credentials remain until an explicit removal
        /// or the existing terminal refresh-rejection path clears them.
        case serverRecovery(ServerRecoveryReason)
        /// Signed in with a temporary password an administrator set. The
        /// server refuses everything but the account read, the password
        /// change and sign-out until the account chooses a new one. iPhone,
        /// iPad and Mac only: the Apple TV picker shows the refusal instead.
        case needsPasswordChange
        /// Signed in but no profile has been selected.
        case needsProfile
        /// Fully authenticated with an active profile.
        case authenticated

        /// Stable diagnostics token. Spelled out rather than derived from
        /// `String(describing:)` so a future case rename can't silently break
        /// comparisons against previously collected reports. Carries no
        /// account, profile, or server identity — only which screen tree the
        /// app is showing.
        var diagnosticsState: String {
            switch self {
            case .loading: return "loading"
            case .needsServerSetup: return "needsServerSetup"
            case .needsLogin: return "needsLogin"
            case .serverRecovery(let reason): return "serverRecovery.\(reason.rawValue)"
            case .needsPasswordChange: return "needsPasswordChange"
            case .needsProfile: return "needsProfile"
            case .authenticated: return "authenticated"
            }
        }

        /// The first-run screens draw over the shared brand-light backdrop.
        var showsMarqueeBackdrop: Bool {
            switch self {
            case .needsServerSetup, .needsLogin, .serverRecovery, .needsPasswordChange, .needsProfile: true
            case .loading, .authenticated: false
            }
        }
    }
}

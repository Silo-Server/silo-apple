import Foundation
import SiloDirect

/// The Connection path setting (`playback.connection_path` in the server's
/// settings manifest, where it is client-local). Automatic lets each start
/// take the path the server plans for it. Direct only refuses every remote
/// path but the direct one; the Local route still counts.
enum DirectConnectionPath: String, CaseIterable, Sendable {
    case automatic
    case directOnly = "direct_only"

    /// The setting's choices as the settings screens label them.
    var label: LocalizedStringResource {
        switch self {
        case .automatic: .settingsManifestPlaybackConnectionPathOptionAutomatic
        case .directOnly: .settingsManifestPlaybackConnectionPathOptionDirectOnly
        }
    }

    var engineValue: SiloDirect.ConnectionPath {
        self == .directOnly ? .directOnly : .automatic
    }
}

/// Where the Connection path is kept: on this device, per saved account. It
/// is not a profile's setting. The device enrolls with it, so one that
/// changed with the profile would enroll the device again at every switch.
///
/// The key is one of the account's local keys
/// (``AccountScopedKeyAdoption``), so the choice moves with the account when
/// two saved servers are merged and goes when the account is removed.
struct DirectConnectionPathStore {
    var defaults: SharedDefaults = .shared

    func path(for account: AccountSelection) -> DirectConnectionPath {
        defaults.string(forKey: Self.key(for: account)).flatMap(DirectConnectionPath.init(rawValue:)) ?? .automatic
    }

    /// Automatic is the absence of a choice, so it stores nothing.
    func set(_ path: DirectConnectionPath, for account: AccountSelection) {
        if path == .automatic {
            defaults.removeObject(forKey: Self.key(for: account))
        } else {
            defaults.set(path.rawValue, forKey: Self.key(for: account))
        }
    }

    /// The account's key for the setting. It names no profile: every
    /// profile of the account shares the choice. It names no client either,
    /// so the choice is read for an account that has none.
    static func key(for account: AccountSelection) -> String {
        AccountScopedKeyAdoption.key(
            "silo.directConnections.connectionPath", serverId: account.serverId,
            localAccountId: account.localAccountId, profileId: allProfiles)
    }

    private static let allProfiles = "account"
}

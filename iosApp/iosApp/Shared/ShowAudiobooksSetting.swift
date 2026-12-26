import Foundation

/// Where the app keeps a profile's Show Audiobooks choice. It lives in the
/// App Group, so the Top Shelf extension can follow it. AppNavPreferences
/// writes it.
enum ShowAudiobooksSetting {
    /// Contract default for `nav.show_audiobooks` (manifest revision 37):
    /// audiobooks appear in navigation whenever the server has audiobook
    /// libraries. A stored per-profile choice still wins.
    static let isOnByDefault = true

    static var prefix: String {
        #if os(tvOS)
        "skyline.nav.showAudiobooks"
        #elseif os(iOS)
        "ios.nav.showAudiobooks"
        #else
        "mac.nav.showAudiobooks"
        #endif
    }

    /// The choice of the profile in `scope`, read without moving a value
    /// saved before accounts.
    static func isOn(
        scope: AccountScope?,
        in defaults: UserDefaults = SharedStorage.suite,
        legacyOwner: AccountScopedKeyAdoption.LegacyOwner = LegacyLocalDataOwner.localAccountId(forServer:)
    ) -> Bool {
        guard let scope, let profileId = scope.profileId else { return isOnByDefault }
        let key = AccountScopedKeyAdoption.readableKey(
            prefix,
            serverId: scope.serverId,
            localAccountId: scope.localAccountId,
            profileId: profileId,
            contains: { defaults.object(forKey: $0) != nil },
            legacyOwner: legacyOwner
        )
        guard defaults.object(forKey: key) != nil else { return isOnByDefault }
        return defaults.bool(forKey: key)
    }
}

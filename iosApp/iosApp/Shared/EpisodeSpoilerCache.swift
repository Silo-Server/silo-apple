//
//  EpisodeSpoilerCache.swift
//  Silo (iOS + tvOS + macOS + Top Shelf)
//
//  Where the app keeps the spoiler switches the server last confirmed for
//  each server, account, and profile. The cache lives in the App Group, so
//  the Top Shelf extension can honor the image switch without asking the
//  server. EpisodeSpoilerPreferences writes it.
//

import Foundation

enum EpisodeSpoilerCache {
    static let prefix = "silo.episodeSpoilers"

    static func hidesImages(
        scope: AccountScope?,
        in defaults: UserDefaults = SharedStorage.suite,
        legacyOwner: AccountScopedKeyAdoption.LegacyOwner = LegacyLocalDataOwner.localAccountId(forServer:)
    ) -> Bool {
        guard let scope, scope.profileId != nil else { return false }
        return confirmedImagePolicy(scope: scope, in: defaults, legacyOwner: legacyOwner) ?? true
    }

    /// No answer is distinct from a confirmed "show". Do not rewrite the
    /// record from the extension or adopt another account's legacy setting.
    static func confirmedImagePolicy(
        scope: AccountScope,
        in defaults: UserDefaults = SharedStorage.suite,
        legacyOwner: AccountScopedKeyAdoption.LegacyOwner = LegacyLocalDataOwner.localAccountId(forServer:)
    ) -> Bool? {
        guard let profileId = scope.profileId else { return nil }
        let key = AccountScopedKeyAdoption.readableKey(
            prefix,
            serverId: scope.serverId,
            localAccountId: scope.localAccountId,
            profileId: profileId,
            contains: { defaults.object(forKey: $0) != nil },
            legacyOwner: legacyOwner
        )
        let scopedKey = AccountScopedKeyAdoption.key(prefix, serverId: scope.serverId,
            localAccountId: scope.localAccountId, profileId: profileId)
        if defaults.bool(forKey: scopedKey + ".unsupported") {
            return defaults.object(forKey: key) == nil ? false : nil
        }
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return stored.values.hidesImages
    }

    /// The image switch inside the store's cache record.
    private struct Stored: Decodable {
        struct Values: Decodable {
            let hidesImages: Bool
        }

        let values: Values
    }
}

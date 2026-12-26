import Foundation

/// The audiobook a profile last started, kept so CarPlay can offer it again
/// before, or without, an answer from the server.
struct LastPlayedAudiobook: Codable, Equatable {
    let contentId: String
    let title: String
    let author: String?
    /// The server's cover path or URL. A downloaded book's cover is a file
    /// whose path changes between installs, so it is never stored here; the
    /// download supplies it instead.
    let posterUrl: String?
    let startedAt: Date
}

/// Stores one `LastPlayedAudiobook` per server, account and profile under
/// account-scoped keys, so `AccountLocalData.purge` removes it when the
/// account signs out.
@MainActor
enum LastPlayedAudiobookStore {
    static let prefix = "silo.audiobookLastPlayed"

    static func record(
        _ context: AudiobookPlaybackContext,
        startedAs auth: CapturedOrdinaryRequestAuth?,
        at date: Date = .now,
        defaults: SharedDefaults = .shared
    ) {
        save(
            LastPlayedAudiobook(
                contentId: context.contentId,
                title: context.title,
                author: context.subtitle,
                posterUrl: storablePosterUrl(context.posterUrl),
                startedAt: date
            ),
            serverId: auth?.account.serverId,
            localAccountId: auth?.account.localAccountId,
            profileId: auth?.profileId,
            defaults: defaults
        )
    }

    static func save(
        _ book: LastPlayedAudiobook,
        serverId: String?,
        localAccountId: String?,
        profileId: String?,
        defaults: SharedDefaults = .shared
    ) {
        guard let key = key(serverId: serverId, localAccountId: localAccountId, profileId: profileId),
              let data = try? JSONEncoder().encode(book) else { return }
        defaults.set(data, forKey: key)
    }

    /// The active profile's last started book, if it recorded one.
    static func book(
        for identity: HTTPRequestIdentity?,
        defaults: SharedDefaults = .shared
    ) -> LastPlayedAudiobook? {
        guard let key = key(
            serverId: identity?.serverId,
            localAccountId: identity?.localAccountId,
            profileId: identity?.profileId
        ), let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(LastPlayedAudiobook.self, from: data)
    }

    /// Removes the stored book when it matches `contentId`, such as after
    /// marking the book finished. When `notNewerThan` is provided, a record
    /// started strictly after that timestamp is preserved so a late mutation
    /// cannot erase a newer session of the same book.
    static func clear(
        contentId: String,
        for identity: HTTPRequestIdentity?,
        notNewerThan: Date? = nil,
        defaults: SharedDefaults = .shared
    ) {
        guard let key = key(
            serverId: identity?.serverId,
            localAccountId: identity?.localAccountId,
            profileId: identity?.profileId
        ),
        let data = defaults.data(forKey: key),
        let stored = try? JSONDecoder().decode(LastPlayedAudiobook.self, from: data),
        stored.contentId == contentId,
        notNewerThan.map({ stored.startedAt <= $0 }) ?? true else { return }
        defaults.removeObject(forKey: key)
    }

    static func key(serverId: String?, localAccountId: String?, profileId: String?) -> String? {
        guard let serverId, !serverId.isEmpty,
              let localAccountId, !localAccountId.isEmpty,
              let profileId, !profileId.isEmpty else { return nil }
        return AccountScopedKeyAdoption.key(
            prefix,
            serverId: serverId,
            localAccountId: localAccountId,
            profileId: profileId
        )
    }

    static func storablePosterUrl(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, !raw.hasPrefix("file://") else { return nil }
        return raw
    }
}

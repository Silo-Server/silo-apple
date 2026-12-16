import Foundation

/// The active profile's `ui.disabled_library_ids`: libraries the profile hid
/// from its own navigation in the web app's library settings.
///
/// The server's catalog reads already leave a hidden library's titles out, but
/// `GET /api/v2/user/libraries` still lists the library for a profile without
/// a library limit. The app's library list drops these IDs, as the web app's
/// `filterVisibleLibraries` does, so navigation and library pickers don't
/// offer a library that opens empty. Profile creation's library-access picker
/// grants access rather than navigating, so it keeps the unfiltered list.
///
/// Session events invalidate this read. Foreground and demand refreshes
/// cover missed changes and servers without event support.
@MainActor
enum HiddenLibraryPreference {
    /// The profile's hidden library IDs. A failed read keeps this profile's
    /// last answer, so a dropped request doesn't bring a hidden library back.
    /// With no answer yet, or on a server that doesn't serve the setting, it
    /// hides nothing, as the web app does.
    static func hiddenLibraryIds(
        defaults: SharedDefaults = .shared,
        requestIdentity: @MainActor () -> HTTPRequestIdentity? = HTTPRequestIdentity.activeProfile,
        isCurrent: @MainActor () -> Bool = { true },
        read: (HTTPRequestIdentity?) async throws -> EffectiveSettingValuesResponse = {
            try await SiloAPI.shared.getEffectiveValues(
                keys: [.uiDisabledLibraryIds],
                requestIdentity: $0
            )
        }
    ) async -> Set<Int> {
        guard !Task.isCancelled, isCurrent() else { return [] }
        let identity = requestIdentity()
        let cacheKey = identity.map { $0.adoptedAccountScopedKey(cachePrefix, defaults: defaults) }
        do {
            let response = try await read(identity)
            guard !Task.isCancelled, isCurrent(), requestIdentity() == identity else { return [] }
            if let identity, !AccountLocalData.permitsWrite(identity) { return [] }
            guard let value = response.value(for: .uiDisabledLibraryIds)?.value,
                  let ids = decodedIDs(value) else {
                return cacheKey.flatMap { cachedIds(for: $0, defaults: defaults) } ?? []
            }
            if let cacheKey, let data = try? JSONEncoder().encode(ids.sorted()) {
                defaults.set(data, forKey: cacheKey)
            }
            return ids
        } catch {
            guard !Task.isCancelled, isCurrent(), requestIdentity() == identity else { return [] }
            switch SettingsAPIError.from(error) {
            case .serverUpgradeRequired, .unknownSetting:
                if let cacheKey { defaults.removeObject(forKey: cacheKey) }
                return []
            default:
                return cacheKey.flatMap { cachedIds(for: $0, defaults: defaults) } ?? []
            }
        }
    }

    static func visibleLibraries(_ libraries: [Library], hiding hidden: Set<Int>) -> [Library] {
        libraries.filter { !hidden.contains($0.id) }
    }

    /// Accepts the canonical array value, the legacy JSON-string encoding, or
    /// null (the contract default), matching the web's `parseLibraryIDList`.
    nonisolated static func libraryIds(from value: SettingJSONValue) -> Set<Int> {
        decodedIDs(value) ?? []
    }

    private nonisolated static func decodedIDs(_ value: SettingJSONValue) -> Set<Int>? {
        let entries: [SettingJSONValue]
        switch value {
        case .array(let array):
            entries = array
        case .string(let text):
            guard let data = text.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(SettingJSONValue.self, from: data),
                  let array = decoded.arrayValue else { return nil }
            entries = array
        case .null:
            return []
        default:
            return nil
        }
        return Set(entries.compactMap(\.intValue).filter { $0 > 0 })
    }

    private static func cachedIds(for key: String, defaults: SharedDefaults) -> Set<Int>? {
        defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([Int].self, from: $0) }
            .map(Set.init)
    }

    /// Keys are `silo.hiddenLibraryIds.v2.<server>.<account>.<profile>`.
    nonisolated static let cachePrefix = "silo.hiddenLibraryIds"
}
